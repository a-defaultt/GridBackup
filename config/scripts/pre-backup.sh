#!/usr/bin/env bash
# =============================================================================
# pre-backup.sh — Pre-flight Checks, DB Autodiscovery & Staging
# =============================================================================
# Executed by resticprofile's backup.run-before hook before every snapshot.
#
# Responsibilities:
#   1. Import runtime environment variables from /etc/resticprofile/.env
#   2. Verify the filesystems we write to have sufficient free space
#   3. Re-initialise a clean transient staging directory for database dumps
#   4. Autodiscover running database containers via Docker label inspection
#   5. Dump PostgreSQL / MySQL / MariaDB engines PER DATABASE so restores can
#      target a single database without replaying a full-cluster dump
#   6. Validate every dump (non-empty + engine completion marker)
#   7. Alert on database containers lacking the mandatory backup.db label
#
# Staging layout (consumed by restore.sh — keep in sync):
#   <container>__globals.pg.sql    pg_dumpall --globals-only (roles, tablespaces)
#   <container>__<db>.pg.sql       pg_dump of one PostgreSQL database
#   <container>__<db>.mysql.sql    mysqldump of one MySQL/MariaDB database
#
# Exit codes:
#   0  — All pre-flight checks passed, backup can proceed
#   1  — Disk space below threshold
#   2  — PostgreSQL dump failed, timed out, or failed validation
#   3  — MySQL / MariaDB dump failed, timed out, or failed validation
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# 0. Import Environment Directives
# -----------------------------------------------------------------------------
if [ -f /etc/resticprofile/.env ]; then
    set -a
    # shellcheck disable=SC1091
    source /etc/resticprofile/.env
    set +a
fi

echo "[$(date +'%Y-%m-%d %H:%M:%S')] Starting pre-backup procedures..."

# notify <info|warn|critical> <title> <body> — Slack / email / ntfy dispatch
NOTIFY="$(dirname "${BASH_SOURCE[0]}")/notify.sh"
notify() { bash "$NOTIFY" "$1" "$2" "$3" || true; }

# Shared constants (DB_IMAGE_REGEX, BACKUP_SOURCES) — also consumed by
# discover.sh; kept in one place so the two can never silently drift apart.
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib-common.sh"

# -----------------------------------------------------------------------------
# 1. Host Infrastructure Safety Verification
# -----------------------------------------------------------------------------
# Check every filesystem the backup writes to: the dump staging area and the
# local restic repository. A path that does not exist yet is checked via its
# nearest existing parent.
USED_THRESHOLD=$((100 - MIN_FREE_DISK_PERCENT))
MIN_FREE_GB="${MIN_FREE_DISK_GB:-5}"

check_disk_capacity() {
    local path="$1"
    local probe="$path"
    while [ ! -e "$probe" ]; do
        probe=$(dirname "$probe")
    done

    local used_pct avail_gb
    used_pct=$(df -P "$probe" | awk 'NR==2 {gsub("%","",$5); print $5}')
    avail_gb=$(df -PBG "$probe" | awk 'NR==2 {gsub("G","",$4); print $4}')

    if [ "$used_pct" -gt "$USED_THRESHOLD" ]; then
        echo "CRITICAL ERROR: Filesystem hosting [$path] is ${used_pct}% full \
(requires at least ${MIN_FREE_DISK_PERCENT}% free). Aborting backup sequence." >&2
        exit 1
    fi
    if [ "$avail_gb" -lt "$MIN_FREE_GB" ]; then
        echo "CRITICAL ERROR: Filesystem hosting [$path] has only ${avail_gb}G \
available (requires at least ${MIN_FREE_GB}G). Aborting backup sequence." >&2
        exit 1
    fi
    echo "Disk safety check passed for [$path]: ${used_pct}% used, ${avail_gb}G available"
}

check_disk_capacity "${TEMPORARY_DUMP_DIR}"
if [ -n "${LOCAL_REPO_PATH:-}" ]; then
    check_disk_capacity "${LOCAL_REPO_PATH}"
fi

# Reinitialise the transient staging area safely
rm -rf "${TEMPORARY_DUMP_DIR}"
mkdir -p "${TEMPORARY_DUMP_DIR}"
chmod 700 "${TEMPORARY_DUMP_DIR}"
echo "Staging directory initialised: ${TEMPORARY_DUMP_DIR}"

DUMP_TIMEOUT="${MAX_DB_DUMP_DURATION_MINUTES}m"

# -----------------------------------------------------------------------------
# 2. Dump Validation
# -----------------------------------------------------------------------------
# A dump that exists but is empty or truncated must count as a failure —
# otherwise a broken dump silently becomes the only "backup" of a database.
validate_dump() {
    local file="$1" marker="$2" what="$3"
    if [ ! -s "$file" ]; then
        echo "ERROR: Dump validation failed for ${what}: file is empty (${file})" >&2
        return 1
    fi
    if [ -n "$marker" ] && ! tail -n 5 "$file" | grep -q "$marker"; then
        echo "ERROR: Dump validation failed for ${what}: completion marker \
'${marker}' missing — dump is likely truncated (${file})" >&2
        return 1
    fi
    echo "  ✓ ${what} validated ($(du -sh "$file" | cut -f1))"
}

# -----------------------------------------------------------------------------
# 3. Engine Dump Functions (per-database)
# -----------------------------------------------------------------------------
dump_postgres() {
    local container="$1"
    echo "Executing per-database PostgreSQL extraction for [$container]..."

    local db_user
    db_user=$(docker exec "$container" sh -c 'echo "${POSTGRES_USER:-postgres}"')

    # Roles and tablespaces (cluster-wide objects)
    local globals_file="${TEMPORARY_DUMP_DIR}/${container}__globals.pg.sql"
    if ! timeout "$DUMP_TIMEOUT" docker exec "$container" \
         pg_dumpall -U "$db_user" --globals-only > "$globals_file"; then
        echo "ERROR: pg_dumpall --globals-only failed on container [$container]" >&2
        exit 2
    fi
    validate_dump "$globals_file" "" "globals of [$container]" || exit 2

    # Every non-template database, dumped individually
    local databases
    databases=$(docker exec "$container" psql -U "$db_user" -At \
        -c "SELECT datname FROM pg_database WHERE NOT datistemplate;")

    local db dump_file
    for db in $databases; do
        if ! [[ "$db" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
            echo "WARNING: Skipping database with unsupported name [$db] in \
[$container] — rename it or dump it manually." >&2
            continue
        fi
        # NOTE: no --create/--clean — the dump must stay database-agnostic
        # (no CREATE DATABASE / \connect) so restore.sh can import it into a
        # timestamped copy without touching the original database.
        dump_file="${TEMPORARY_DUMP_DIR}/${container}__${db}.pg.sql"
        if ! timeout "$DUMP_TIMEOUT" docker exec "$container" \
             pg_dump -U "$db_user" "$db" > "$dump_file"; then
            echo "ERROR: pg_dump failed or timed out for database [$db] on \
container [$container]" >&2
            exit 2
        fi
        validate_dump "$dump_file" "PostgreSQL database dump complete" \
            "database [$db] of [$container]" || exit 2
    done
}

dump_mysql() {
    local container="$1"
    echo "Executing per-database MySQL/MariaDB extraction for [$container]..."

    # Modern MariaDB images ship `mariadb`/`mariadb-dump` and no longer provide
    # the `mysql`/`mysqldump` names — detect which client exists in-container.
    local client="mysql" dumper="mysqldump"
    if ! docker exec "$container" sh -c 'command -v mysql' >/dev/null 2>&1; then
        client="mariadb"; dumper="mariadb-dump"
    fi

    # Credentials are resolved INSIDE the container (root password lives in the
    # container environment, never in the host .env). Fall back to socket auth.
    local use_password=true
    if ! docker exec "$container" sh -c \
        "exec $client -uroot -p\"\${MYSQL_ROOT_PASSWORD:-\${MARIADB_ROOT_PASSWORD:-}}\" -N -e 'SELECT 1'" \
        >/dev/null 2>&1; then
        if docker exec "$container" "$client" -uroot -N -e "SELECT 1" >/dev/null 2>&1; then
            use_password=false
            echo "  ↪ Using unix-socket authentication for [$container]"
        else
            echo "ERROR: Cannot authenticate to MySQL/MariaDB in [$container] \
(tried MYSQL_ROOT_PASSWORD/MARIADB_ROOT_PASSWORD env and socket auth)" >&2
            exit 3
        fi
    fi

    mysql_exec() {
        # $1 = in-container command; auth args are provided as "$@", the client
        # binaries as $CLIENT/$DUMPER, and the target database as $DB.
        # (timeout lives here because it cannot wrap a shell function)
        timeout "$DUMP_TIMEOUT" \
        docker exec -e DB="${2:-}" -e CLIENT="$client" -e DUMPER="$dumper" \
            -e USE_PW="$use_password" "$container" sh -c "
            if [ \"\$USE_PW\" = true ]; then
                set -- -uroot -p\"\${MYSQL_ROOT_PASSWORD:-\${MARIADB_ROOT_PASSWORD:-}}\"
            else
                set -- -uroot
            fi
            $1"
    }

    local databases
    databases=$(mysql_exec 'exec "$CLIENT" "$@" -N -e "SHOW DATABASES"' 2>/dev/null \
        | grep -vE '^(information_schema|performance_schema|sys|mysql)$' || true)

    if [ -z "$databases" ]; then
        echo "WARNING: No user databases found in [$container]; nothing to dump." >&2
        return 0
    fi

    local db dump_file
    for db in $databases; do
        if ! [[ "$db" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
            echo "WARNING: Skipping database with unsupported name [$db] in \
[$container] — rename it or dump it manually." >&2
            continue
        fi
        dump_file="${TEMPORARY_DUMP_DIR}/${container}__${db}.mysql.sql"
        if ! mysql_exec \
             'exec "$DUMPER" "$@" --single-transaction --quick --routines --triggers --events "$DB"' \
             "$db" > "$dump_file"; then
            echo "ERROR: mysqldump failed or timed out for database [$db] on \
container [$container]" >&2
            exit 3
        fi
        validate_dump "$dump_file" "Dump completed" \
            "database [$db] of [$container]" || exit 3
    done
}

# -----------------------------------------------------------------------------
# 4. Database Container Autodiscovery (label-first)
# -----------------------------------------------------------------------------
# Pass 1: every container carrying a backup.db label is handled by its label,
# regardless of image name (covers custom-built DB images).
# Pass 2: unlabelled containers whose image LOOKS like a database engine only
# trigger a warning — detection heuristics never decide what gets dumped.
LABELLED_CONTAINERS=$(docker ps --filter "label=backup.db" --format "{{.Names}}")
MUTED_WARNINGS=0

for CONTAINER in $LABELLED_CONTAINERS; do
    BACKUP_LABEL=$(docker inspect --format='{{index .Config.Labels "backup.db"}}' "$CONTAINER")

    case "$BACKUP_LABEL" in
        "postgres")
            dump_postgres "$CONTAINER"
            ;;
        "mysql"|"mariadb")
            dump_mysql "$CONTAINER"
            ;;
        "skip")
            echo "Container [$CONTAINER] explicitly opted out via backup.db=skip. Skipping."
            ;;
        *)
            echo "WARNING: Container [$CONTAINER] has backup.db=${BACKUP_LABEL} \
which is not a recognised engine. Skipping dump." >&2
            ;;
    esac
done

# Image-signature scan for UNLABELLED database lookalikes (warn-only).
# DB_IMAGE_REGEX comes from lib-common.sh (sourced above).
ALL_CONTAINERS=$(docker ps --format "{{.Names}}")

for CONTAINER in $ALL_CONTAINERS; do
    grep -qx "$CONTAINER" <<< "$LABELLED_CONTAINERS" && continue
    IMAGE_NAME=$(docker inspect --format='{{.Config.Image}}' "$CONTAINER")

    if [[ "$IMAGE_NAME" =~ $DB_IMAGE_REGEX ]]; then
        echo "WARNING: Untagged database engine discovered in container [$CONTAINER]. \
Backup state is unknown!" >&2

        notify warn "UNPROTECTED DATABASE FOUND" \
            "Container [$CONTAINER] (image: ${IMAGE_NAME}) matches a database \
image signature but lacks the required 'backup.db' label. Please label it with \
'backup.db=postgres|mysql|mariadb' or 'backup.db=skip' to silence this alert."

        MUTED_WARNINGS=$((MUTED_WARNINGS + 1))
    fi
done

if [ "$MUTED_WARNINGS" -gt 0 ]; then
    echo "WARNING: ${MUTED_WARNINGS} unlabelled database container(s) detected. \
Review notifications." >&2
fi

# -----------------------------------------------------------------------------
# 5. Mount-Boundary Guard
# -----------------------------------------------------------------------------
# The backup runs with one-file-system enabled, so any filesystem MOUNTED
# BELOW a source path is silently skipped. Surface that loudly instead of
# letting a data disk vanish from backups unnoticed.
# BACKUP_SOURCES comes from lib-common.sh (sourced above).

for SRC in "${BACKUP_SOURCES[@]}"; do
    [ -d "$SRC" ] || continue
    NESTED=$(findmnt -rn -o TARGET | awk -v src="$SRC/" 'index($0, src) == 1' || true)
    if [ -n "$NESTED" ]; then
        echo "WARNING: Nested mount(s) under [$SRC] will be SKIPPED by \
one-file-system: $(echo "$NESTED" | tr '\n' ' ')" >&2
        notify warn "BACKUP SOURCE HAS NESTED MOUNTS" \
            "These filesystems are mounted below backup source [$SRC] and \
are EXCLUDED by the one-file-system safety setting: ${NESTED}
Add them as explicit sources in profiles.yaml if they must be backed up."
    fi
done

echo "[$(date +'%Y-%m-%d %H:%M:%S')] Pre-backup processing successfully finished."
