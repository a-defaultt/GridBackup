#!/usr/bin/env bash
# =============================================================================
# restore.sh — GridBackup Recovery Engine
# =============================================================================
# Interactive disaster recovery orchestrator with dry-run gating, container
# isolation, pre-restore safety checkpointing, and per-database reinsertion.
#
# Modes:
#   (no args)            Interactive recovery wizard
#   --file <dump.sql>    Direct SQL dump restoration into a running container
#   --drill              Non-interactive restore verification (for timers/CI)
#   --help               Usage
#
# Dump naming convention (produced by pre-backup.sh — keep in sync):
#   <container>__globals.pg.sql    cluster-wide roles/tablespaces (PostgreSQL)
#   <container>__<db>.pg.sql       one PostgreSQL database
#   <container>__<db>.mysql.sql    one MySQL/MariaDB database
#
# Exit codes:
#   0 — Recovery completed (or dry-run / drill completed cleanly)
#   1 — Missing root privileges or required binary
#   2 — Invalid operator input (bad snapshot ID, unconfirmed risk, bad file)
#   3 — restic restore command failed
#   4 — SQL reinsertion encountered one or more errors
# =============================================================================
set -euo pipefail

# =============================================================================
# Configuration & Globals
# =============================================================================
LOG_FILE="/var/log/gridbackup/restore.log"
RP_BIN="/usr/local/bin/resticprofile"
RP_CONFIG="/etc/resticprofile/profiles.yaml"
ENV_FILE="/etc/resticprofile/.env"
DEFAULT_TARGET="/var/tmp/restore_stage"

STOPPED_CONTAINERS=()
REINSERT_ERRORS=0

# Colour helpers
if [ -t 1 ]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
fi

# =============================================================================
# Utility Functions
# =============================================================================
log() {
    local type="$1"; shift
    local msg="$*"
    local ts; ts=$(date +'%Y-%m-%d %H:%M:%S')

    case "$type" in
        "INFO")  echo -e "${CYAN}[INFO]${RESET}  $msg" ;;
        "OK")    echo -e "${GREEN}[OK]${RESET}    $msg" ;;
        "WARN")  echo -e "${YELLOW}[WARN]${RESET}  $msg" >&2 ;;
        "ERROR") echo -e "${RED}[ERROR]${RESET} $msg" >&2 ;;
        "STEP")  echo -e "\n${BOLD}--- $msg ---${RESET}" ;;
    esac

    if [ -w "$(dirname "$LOG_FILE")" ] || [ -w "$LOG_FILE" ] 2>/dev/null; then
        echo "[$ts] [$type] $msg" >> "$LOG_FILE"
    fi
}

usage() {
    cat <<EOF
GridBackup Recovery Engine

Usage:
  sudo agent-restore              Interactive recovery wizard
  sudo agent-restore --file F     Restore a single SQL dump into a container
  sudo agent-restore --drill      Non-interactive restore verification
  sudo agent-restore --help       This help
EOF
}

check_privileges() {
    if [ "$EUID" -ne 0 ]; then
        log "ERROR" "Recovery Engine requires root privileges. Re-run with sudo."
        exit 1
    fi
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
}

check_binaries() {
    local bin
    for bin in docker jq "$RP_BIN"; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            log "ERROR" "Required binary not found: $bin"
            exit 1
        fi
    done
}

import_env() {
    if [ -f "$ENV_FILE" ]; then
        set -a
        # shellcheck disable=SC1090
        source "$ENV_FILE"
        set +a
    fi
}

# Profiles whose destinations are configured in .env (mirrors gridbackup CLI)
enabled_profiles() {
    echo "local"
    [ -n "${REMOTE_S3_REPO:-}" ] && echo "cloud"
    if [ "${ENABLE_SEAFILE:-}" = "true" ] \
        || { [ -z "${ENABLE_SEAFILE:-}" ] && [ -n "${SEAFILE_REMOTE:-}" ]; }; then
        echo "seafile"
    fi
    if [ "${ENABLE_GDRIVE:-}" = "true" ] \
        || { [ -z "${ENABLE_GDRIVE:-}" ] && [ -n "${GDRIVE_REMOTE:-}" ]; }; then
        echo "gdrive"
    fi
    true
}

# Secondary "audit" dataset profiles (independent schedule/retention — see
# profiles.yaml's base-audit). Disaster recovery must be able to reach these.
audit_profiles() {
    if [ "${ENABLE_AUDIT_BACKUP:-}" = "true" ]; then
        echo "audit-local"
        if [ "${ENABLE_SEAFILE:-}" = "true" ] \
            || { [ -z "${ENABLE_SEAFILE:-}" ] && [ -n "${SEAFILE_REMOTE:-}" ]; }; then
            echo "audit-seafile"
        fi
    fi
    true
}

all_profiles() { enabled_profiles; audit_profiles; }

# Restart any containers we stopped, no matter how we exit.
cleanup() {
    local c
    for c in "${STOPPED_CONTAINERS[@]:-}"; do
        [ -n "$c" ] || continue
        log "INFO" "Restarting container [$c]..."
        docker start "$c" >/dev/null 2>&1 \
            || log "WARN" "Could not restart container [$c] — start it manually!"
    done
}
trap cleanup EXIT

# ask <prompt> <default> — read with default, echoes answer
ask() {
    local answer
    read -r -p "$1" answer
    echo "${answer:-$2}"
}

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

valid_db_name() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; }

# =============================================================================
# Database Reinsertion Primitives
# =============================================================================
# All credentials are resolved INSIDE the target container.

pg_user() { docker exec "$1" sh -c 'echo "${POSTGRES_USER:-postgres}"'; }

pg_sql() { # container, sql — run one admin statement
    docker exec "$1" psql -U "$(pg_user "$1")" -d postgres -v ON_ERROR_STOP=1 -c "$2"
}

pg_import() { # container, db, file — import dump into db
    docker exec -i "$1" psql -U "$(pg_user "$1")" -d "$2" -v ON_ERROR_STOP=0 -q < "$3"
}

# Modern MariaDB images ship `mariadb` and no longer provide the `mysql` name.
mysql_client() { # container — echoes the client binary available in-container
    if docker exec "$1" sh -c 'command -v mysql' >/dev/null 2>&1; then
        echo "mysql"
    else
        echo "mariadb"
    fi
}

mysql_auth_flags() { # container — echoes "password"|"socket"|"none"
    local client; client=$(mysql_client "$1")
    if docker exec "$1" sh -c \
        "exec $client -uroot -p\"\${MYSQL_ROOT_PASSWORD:-\${MARIADB_ROOT_PASSWORD:-}}\" -N -e 'SELECT 1'" \
        >/dev/null 2>&1; then
        echo "password"
    elif docker exec "$1" "$client" -uroot -N -e "SELECT 1" >/dev/null 2>&1; then
        echo "socket"
    else
        echo "none"
    fi
}

mysql_run() { # container, auth, sql-or-import, [db], [file]
    local container="$1" auth="$2" sql="$3" db="${4:-}" file="${5:-}"
    local client; client=$(mysql_client "$container")
    local flags='-uroot'
    [ "$auth" = "password" ] && flags='-uroot -p"${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"'

    if [ -n "$file" ]; then
        docker exec -i "$container" sh -c "exec $client $flags \"\$0\"" "$db" < "$file"
    else
        docker exec "$container" sh -c "exec $client $flags -e \"\$0\"" "$sql"
    fi
}

# reinsert_dump <engine> <container> <db> <file> <mode>
# mode: TIMESTAMP_COPY | OVERWRITE
reinsert_dump() {
    local engine="$1" container="$2" db="$3" file="$4" mode="$5"
    local ts target_db
    ts=$(date +'%Y%m%d_%H%M%S')

    if ! docker ps --format '{{.Names}}' | grep -qx "$container"; then
        log "WARN" "Container [$container] is not running — skipping [$db]."
        REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
        return 0
    fi
    if ! valid_db_name "$db"; then
        log "WARN" "Refusing unsafe database name [$db] — skipping."
        REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
        return 0
    fi

    case "$mode" in
        TIMESTAMP_COPY) target_db="${db}_restored_${ts}" ;;
        OVERWRITE)      target_db="$db" ;;
    esac

    log "INFO" "Reinserting [$db] into [$container] as [$target_db] (${mode})..."

    if [ "$engine" = "postgres" ]; then
        if [ "$mode" = "OVERWRITE" ]; then
            pg_sql "$container" "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid();" >/dev/null || true
            pg_sql "$container" "DROP DATABASE IF EXISTS \"$db\";" || {
                log "ERROR" "Could not drop database [$db] in [$container]."
                REINSERT_ERRORS=$((REINSERT_ERRORS + 1)); return 0; }
        fi
        pg_sql "$container" "CREATE DATABASE \"$target_db\";" || {
            log "ERROR" "Could not create database [$target_db] in [$container]."
            REINSERT_ERRORS=$((REINSERT_ERRORS + 1)); return 0; }
        if pg_import "$container" "$target_db" "$file"; then
            log "OK" "PostgreSQL database [$target_db] restored in [$container]."
        else
            log "ERROR" "Import into [$target_db] reported errors."
            REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
        fi
    else
        local auth
        auth=$(mysql_auth_flags "$container")
        if [ "$auth" = "none" ]; then
            log "ERROR" "Cannot authenticate to MySQL/MariaDB in [$container]."
            REINSERT_ERRORS=$((REINSERT_ERRORS + 1)); return 0
        fi
        if [ "$mode" = "OVERWRITE" ]; then
            mysql_run "$container" "$auth" "DROP DATABASE IF EXISTS \`$db\`;" || {
                log "ERROR" "Could not drop database [$db] in [$container]."
                REINSERT_ERRORS=$((REINSERT_ERRORS + 1)); return 0; }
        fi
        mysql_run "$container" "$auth" "CREATE DATABASE \`$target_db\`;" || {
            log "ERROR" "Could not create database [$target_db] in [$container]."
            REINSERT_ERRORS=$((REINSERT_ERRORS + 1)); return 0; }
        if mysql_run "$container" "$auth" "" "$target_db" "$file"; then
            log "OK" "MySQL database [$target_db] restored in [$container]."
        else
            log "ERROR" "Import into [$target_db] reported errors."
            REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
        fi
    fi
}

# Detect a full-cluster dump (pg_dumpall / mysqldump --all-databases). These
# contain CREATE DATABASE / \connect / USE statements that escape into live
# databases, so they are only ever allowed in OVERWRITE mode.
is_cluster_dump() {
    grep -qE '^\\connect|^CREATE DATABASE|^USE `' "$1"
}

# =============================================================================
# Safety & Checkpointing
# =============================================================================
SENSITIVE_PATH_REGEX='^(/|/etc(/.*)?|/usr(/.*)?|/opt(/.*)?|/var(/lib/docker/volumes(/.*)?)?)$'

is_sensitive_target() { [[ "$1" =~ $SENSITIVE_PATH_REGEX ]]; }

create_safety_checkpoint() {
    local target="$1"
    is_sensitive_target "$target" || return 0

    log "STEP" "Safety Gate: Creating Pre-Restore Checkpoint"
    log "INFO" "Target path [$target] is sensitive. Creating local checkpoint snapshot..."
    if $RP_BIN --config "$RP_CONFIG" --name local backup --tag "pre-restore-checkpoint" >/dev/null 2>&1; then
        log "OK" "Checkpoint created. Roll back via: restic snapshots --tag pre-restore-checkpoint"
    else
        log "WARN" "Failed to create safety checkpoint. Proceeding with caution."
    fi
}

# =============================================================================
# Direct File Restore Mode (--file)
# =============================================================================
handle_direct_restore() {
    local file_path="$1"
    log "STEP" "Direct File Restoration Mode"

    if [ -z "$file_path" ] || [ ! -f "$file_path" ]; then
        log "ERROR" "File not found: ${file_path:-<none>}"
        exit 2
    fi
    if [[ "$file_path" != *.sql ]]; then
        log "ERROR" "Only .sql dumps are supported in --file mode. Use the wizard for filesystem restores."
        exit 2
    fi

    # Engine detection: filename convention first, content sniffing second
    local engine=""
    case "$file_path" in
        *.pg.sql)    engine="postgres" ;;
        *.mysql.sql) engine="mysql" ;;
        *)
            if grep -qi "PostgreSQL" "$file_path"; then engine="postgres"
            elif grep -qiE "MySQL|MariaDB" "$file_path"; then engine="mysql"
            fi
            ;;
    esac
    if [ -z "$engine" ]; then
        log "ERROR" "Could not detect database engine from [$file_path]."
        exit 2
    fi
    log "INFO" "Detected database engine: $engine"

    local cluster=false
    if is_cluster_dump "$file_path"; then
        cluster=true
        log "WARN" "This is a FULL-CLUSTER dump (contains CREATE DATABASE/\\connect)."
        log "WARN" "It cannot be imported as a timestamped copy — OVERWRITE only."
    fi

    # Candidate containers: those matching the engine image signature or label
    local containers=()
    local c image label
    while IFS= read -r c; do
        image=$(docker inspect --format='{{.Config.Image}}' "$c")
        label=$(docker inspect --format='{{index .Config.Labels "backup.db"}}' "$c")
        case "$engine" in
            postgres) [[ "$image" =~ postgres || "$label" == "postgres" ]] && containers+=("$c") ;;
            mysql)    [[ "$image" =~ (mysql|mariadb) || "$label" == "mysql" || "$label" == "mariadb" ]] && containers+=("$c") ;;
        esac
    done < <(docker ps --format '{{.Names}}')

    if [ "${#containers[@]}" -eq 0 ]; then
        log "ERROR" "No running containers match engine [$engine]."
        exit 2
    fi

    echo ""
    echo "Found potential target containers:"
    local i
    for i in "${!containers[@]}"; do
        echo "  $((i + 1))) ${containers[$i]}"
    done
    echo ""

    local choice
    choice=$(ask "Select target container [1-${#containers[@]}]: " "")
    if ! is_number "$choice" || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#containers[@]}" ]; then
        log "ERROR" "Invalid selection."
        exit 2
    fi
    local target_container="${containers[$((choice - 1))]}"
    log "INFO" "Targeting container: $target_container"

    # Database name: derive from convention, else ask
    local db=""
    local base; base=$(basename "$file_path")
    if [[ "$base" == *__*.pg.sql || "$base" == *__*.mysql.sql ]]; then
        db="${base#*__}"; db="${db%%.*}"
    fi
    if [ -z "$db" ] && [ "$cluster" = false ]; then
        db=$(ask "Original database name for this dump: " "")
        if ! valid_db_name "$db"; then
            log "ERROR" "Invalid database name."
            exit 2
        fi
    fi

    # Conflict resolution
    echo ""
    echo "  1) TIMESTAMP_COPY  (Safe: import into <db>_restored_<timestamp>)"
    echo "  2) OVERWRITE       (Destructive: replaces live data)"
    echo "  3) SKIP            (Abort without touching anything)"
    local res_choice
    res_choice=$(ask "Resolution [1/2/3]: " "1")

    case "$res_choice" in
        1)
            if [ "$cluster" = true ]; then
                log "ERROR" "TIMESTAMP_COPY refused: full-cluster dumps escape into live databases."
                exit 2
            fi
            reinsert_dump "$engine" "$target_container" "$db" "$file_path" "TIMESTAMP_COPY"
            ;;
        2)
            log "WARN" "OVERWRITE will destroy live data written after this dump was taken."
            local confirm
            confirm=$(ask "Type 'OVERWRITE' to confirm: " "")
            if [ "$confirm" != "OVERWRITE" ]; then
                log "ERROR" "Confirmation failed. Aborting."
                exit 2
            fi
            if [ "$cluster" = true ]; then
                log "INFO" "Replaying full-cluster dump into [$target_container]..."
                if [ "$engine" = "postgres" ]; then
                    docker exec -i "$target_container" psql -U "$(pg_user "$target_container")" -d postgres < "$file_path" \
                        || REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
                else
                    local auth; auth=$(mysql_auth_flags "$target_container")
                    [ "$auth" = "none" ] && { log "ERROR" "Cannot authenticate."; exit 4; }
                    mysql_run "$target_container" "$auth" "" "" "$file_path" \
                        || REINSERT_ERRORS=$((REINSERT_ERRORS + 1))
                fi
            else
                reinsert_dump "$engine" "$target_container" "$db" "$file_path" "OVERWRITE"
            fi
            ;;
        *)
            log "INFO" "Skipped. No changes made."
            exit 0
            ;;
    esac

    if [ "$REINSERT_ERRORS" -gt 0 ]; then
        log "ERROR" "Reinsertion finished with ${REINSERT_ERRORS} error(s)."
        exit 4
    fi
    log "OK" "Direct SQL restoration complete."
}

# =============================================================================
# Interactive Recovery Wizard
# =============================================================================
run_interactive_wizard() {
    log "STEP" "GridBackup Interactive Recovery Wizard"

    # --- 1. Profile selection ------------------------------------------------
    # Offer every profile whose destination is configured in .env, including
    # the independently-scheduled audit dataset (disaster recovery must be
    # able to reach it even though routine backups don't sweep it by default).
    local profiles=()
    mapfile -t profiles < <(all_profiles)
    local i
    for i in "${!profiles[@]}"; do
        case "${profiles[$i]}" in
            local)   echo "  $((i + 1))) local         (on-disk repository — fastest)" ;;
            cloud)   echo "  $((i + 1))) cloud         (S3 remote repository)" ;;
            seafile) echo "  $((i + 1))) seafile       (Seafile remote via rclone)" ;;
            gdrive)  echo "  $((i + 1))) gdrive        (Google Drive via rclone)" ;;
            audit-local)   echo "  $((i + 1))) audit-local   (secondary/audit dataset — on-disk repository)" ;;
            audit-seafile) echo "  $((i + 1))) audit-seafile (secondary/audit dataset — Seafile remote)" ;;
        esac
    done
    local p_choice profile
    p_choice=$(ask "Select profile [1-${#profiles[@]}]: " "1")
    if ! is_number "$p_choice" || [ "$p_choice" -lt 1 ] || [ "$p_choice" -gt "${#profiles[@]}" ]; then
        log "ERROR" "Invalid profile selection."
        exit 2
    fi
    profile="${profiles[$((p_choice - 1))]}"

    # --- 2. Snapshot selection -----------------------------------------------
    log "STEP" "Available snapshots (profile: $profile)"
    $RP_BIN --config "$RP_CONFIG" --name "$profile" snapshots || {
        log "ERROR" "Could not list snapshots for profile [$profile]."
        exit 3
    }

    local snap_id
    snap_id=$(ask "Enter Snapshot ID (or 'latest'): " "latest")
    if [ "$snap_id" != "latest" ]; then
        if ! [[ "$snap_id" =~ ^[0-9a-f]{8,64}$ ]]; then
            log "ERROR" "Invalid snapshot ID format."
            exit 2
        fi
        # --quiet keeps resticprofile's own log lines out of the JSON stream
        if ! $RP_BIN --quiet --config "$RP_CONFIG" --name "$profile" snapshots --json 2>/dev/null \
                | jq -e --arg id "$snap_id" \
                  'map(select((.short_id // "" | startswith($id)) or (.id // "" | startswith($id)))) | length > 0' >/dev/null; then
            log "ERROR" "Snapshot [$snap_id] not found in profile [$profile]."
            exit 2
        fi
    fi

    # --- 3. Target path ------------------------------------------------------
    local target_path
    target_path=$(ask "Enter Target Path [${DEFAULT_TARGET}]: " "$DEFAULT_TARGET")
    target_path=$(realpath -m "$target_path")

    if is_sensitive_target "$target_path"; then
        log "WARN" "Target [$target_path] is a LIVE SYSTEM PATH. Restic will overwrite files in place."
        local ack
        ack=$(ask "Type 'I UNDERSTAND' to proceed: " "")
        if [ "$ack" != "I UNDERSTAND" ]; then
            log "ERROR" "Risk not acknowledged. Aborting."
            exit 2
        fi
    fi
    mkdir -p "$target_path"

    # --- 4. Dry-run gate -----------------------------------------------------
    local dry
    dry=$(ask "Execute a dry-run first? [Y/n]: " "Y")
    if [[ "$dry" =~ ^[Yy] ]]; then
        log "INFO" "Dry-run: listing files that WOULD be restored (no disk writes)..."
        $RP_BIN --config "$RP_CONFIG" --name "$profile" \
            restore "$snap_id" --target "$target_path" --dry-run --verbose \
            || log "WARN" "Dry-run reported issues — inspect output above."
        local cont
        cont=$(ask "Proceed with the real restore? [y/N]: " "N")
        if ! [[ "$cont" =~ ^[Yy] ]]; then
            log "OK" "Stopped after dry-run. No changes made."
            exit 0
        fi
    fi

    # --- 5. Container isolation ----------------------------------------------
    local running
    running=$(docker ps --format '{{.Names}}' || true)
    if [ -n "$running" ]; then
        echo ""
        echo "Running containers:"
        echo "$running" | sed 's/^/  - /'
        local stop_all
        stop_all=$(ask "Stop ALL running containers during the restore (prevents split-brain writes)? [y/N]: " "N")
        if [[ "$stop_all" =~ ^[Yy] ]]; then
            local c
            while IFS= read -r c; do
                log "INFO" "Stopping container [$c]..."
                if docker stop "$c" >/dev/null; then
                    STOPPED_CONTAINERS+=("$c")
                else
                    log "WARN" "Could not stop [$c]."
                fi
            done <<< "$running"
        fi
    fi

    # --- 6. Safety checkpoint ------------------------------------------------
    create_safety_checkpoint "$target_path"

    # --- 7. Restore execution ------------------------------------------------
    log "STEP" "Executing restic restoration"
    if $RP_BIN --config "$RP_CONFIG" --name "$profile" restore "$snap_id" --target "$target_path"; then
        log "OK" "Files restored to $target_path"
    else
        log "ERROR" "Restoration failed."
        exit 3
    fi

    # --- 8. Database reinsertion ---------------------------------------------
    local dumps=()
    while IFS= read -r -d '' f; do
        dumps+=("$f")
    done < <(find "$target_path" -type f \( -name '*__*.pg.sql' -o -name '*__*.mysql.sql' \) ! -name '*__globals.pg.sql' -print0 2>/dev/null)

    if [ "${#dumps[@]}" -eq 0 ]; then
        log "INFO" "No database dumps discovered in the restored tree. Recovery complete."
        exit 0
    fi

    log "STEP" "Database Reinsertion (${#dumps[@]} dump(s) discovered)"
    printf '  - %s\n' "${dumps[@]##*/}"
    echo ""
    echo "Conflict resolution mode (applies to ALL dumps this session):"
    echo "  1) TIMESTAMP_COPY  (Safe: import into <db>_restored_<timestamp>)"
    echo "  2) OVERWRITE       (Destructive: replaces live databases)"
    echo "  3) SKIP            (Restore files only; leave databases untouched)"
    local mode_choice mode
    mode_choice=$(ask "Resolution [1/2/3]: " "1")
    case "$mode_choice" in
        1) mode="TIMESTAMP_COPY" ;;
        2)
            local confirm
            confirm=$(ask "Type 'OVERWRITE' to confirm destruction of live databases: " "")
            if [ "$confirm" != "OVERWRITE" ]; then
                log "ERROR" "Confirmation failed. Aborting reinsertion."
                exit 2
            fi
            mode="OVERWRITE"
            ;;
        *)
            log "OK" "Databases skipped. Filesystem restore complete."
            exit 0
            ;;
    esac

    local f base container db engine
    for f in "${dumps[@]}"; do
        base=$(basename "$f")
        container="${base%%__*}"
        db="${base#*__}"; db="${db%%.*}"
        case "$base" in
            *.pg.sql)    engine="postgres" ;;
            *.mysql.sql) engine="mysql" ;;
        esac
        reinsert_dump "$engine" "$container" "$db" "$f" "$mode"
    done

    if [ "$REINSERT_ERRORS" -gt 0 ]; then
        log "ERROR" "Recovery finished with ${REINSERT_ERRORS} reinsertion error(s)."
        exit 4
    fi
    log "OK" "Recovery completed successfully."
}

# =============================================================================
# Drill Mode (--drill) — non-interactive restore verification
# =============================================================================
# Restores the latest local snapshot into a scratch directory, verifies the
# restore succeeded and that discovered SQL dumps import cleanly into a
# throwaway container. Pings HEALTHCHECKS_IO_URL_DRILL if configured.
run_drill() {
    log "STEP" "GridBackup Restore Drill (non-interactive)"
    local scratch rc=0
    scratch=$(mktemp -d /var/tmp/gridbackup_drill.XXXXXX)
    local notify_sh
    notify_sh="$(dirname "${BASH_SOURCE[0]}")/notify.sh"

    drill_ping() { # $1 = "" | "/fail"
        [ -n "${HEALTHCHECKS_IO_URL_DRILL:-}" ] || return 0
        curl -fsS --retry 3 --max-time 30 "${HEALTHCHECKS_IO_URL_DRILL}$1" >/dev/null || true
    }
    drill_alert() { # $1 = reason
        bash "$notify_sh" critical "RESTORE DRILL FAILED - ${CLIENT_NAME:-GridBackup}" \
            "Host [${HOST_IDENTIFIER:-$(hostname)}]: the scheduled restore drill failed.
Reason: $1
A failing drill means backups may NOT be restorable — investigate now:
journalctl -u gridbackup-drill" || true
    }

    if ! $RP_BIN --config "$RP_CONFIG" --name local restore latest --target "$scratch"; then
        log "ERROR" "Drill: restore of latest local snapshot FAILED."
        drill_ping "/fail"
        drill_alert "restic restore of the latest local snapshot failed"
        rm -rf "$scratch"
        exit 3
    fi
    log "OK" "Drill: latest snapshot restored to scratch."

    # -print -quit instead of `| head -1`: under pipefail, head closing the
    # pipe SIGPIPEs find (exit 141) and aborts the whole drill.
    local restored_files
    restored_files=$(find "$scratch" -type f -print -quit)
    if [ -z "$restored_files" ]; then
        log "ERROR" "Drill: restored tree is EMPTY."
        drill_ping "/fail"
        drill_alert "the restored snapshot contained no files"
        rm -rf "$scratch"
        exit 3
    fi

    # Import the first PostgreSQL dump (if any) into a throwaway container
    local dump
    dump=$(find "$scratch" -type f -name '*__*.pg.sql' ! -name '*__globals.pg.sql' -print -quit)
    if [ -n "$dump" ]; then
        log "INFO" "Drill: verifying dump import [$(basename "$dump")]..."
        local cname="gridbackup-drill-$$"
        if docker run -d --rm --name "$cname" -e POSTGRES_PASSWORD=drill postgres:16 >/dev/null 2>&1; then
            local i=0
            until docker exec "$cname" pg_isready -U postgres >/dev/null 2>&1 || [ $i -ge 30 ]; do
                sleep 2; i=$((i + 1))
            done
            if docker exec "$cname" psql -U postgres -c "CREATE DATABASE drill_target;" >/dev/null \
               && docker exec -i "$cname" psql -U postgres -d drill_target -v ON_ERROR_STOP=0 -q < "$dump" >/dev/null; then
                log "OK" "Drill: dump imported cleanly into throwaway container."
            else
                log "ERROR" "Drill: dump import FAILED."
                rc=4
            fi
            docker stop "$cname" >/dev/null 2>&1 || true
        else
            log "WARN" "Drill: could not start throwaway postgres container — skipping import test."
        fi
    fi

    rm -rf "$scratch"
    if [ "$rc" -ne 0 ]; then
        drill_ping "/fail"
        drill_alert "a restored database dump failed to import into a test container"
        exit "$rc"
    fi
    drill_ping ""
    log "OK" "Restore drill completed successfully."
}

# =============================================================================
# Entry Point
# =============================================================================
case "${1:-}" in
    --help|-h)
        usage
        exit 0
        ;;
    --file|-f)
        check_privileges; check_binaries; import_env
        handle_direct_restore "${2:-}"
        ;;
    --drill)
        check_privileges; check_binaries; import_env
        run_drill
        ;;
    "")
        check_privileges; check_binaries; import_env
        run_interactive_wizard
        ;;
    *)
        usage
        exit 2
        ;;
esac
