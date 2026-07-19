#!/usr/bin/env bash
# =============================================================================
# discover.sh — GridBackup Host Discovery / Pre-Flight Report
# =============================================================================
# Read-only, on-demand host inventory: what's running, what's already
# protected, what needs a decision, and what's missing entirely. Designed to
# run BEFORE a server is even configured, to inform how you write .env and
# customize profiles.yaml — the same manual inventory an operator would do by
# hand before a new deployment, automated.
#
# Usage:
#   sudo gridbackup discover                    (post-install)
#   sudo bash config/scripts/discover.sh         (pre-install, from a checkout)
#
# This is an ADVISORY report, not an enforcement path — it never modifies
# anything. Deliberately NOT `set -e`: a missing crontab, a permission-denied
# subtree, or a grep with no match are routine here, not fatal, and must
# never abort the report partway through. Do not "fix" this with -e.
# =============================================================================
set -uo pipefail

LOG_FILE="/var/log/gridbackup/discover.log"

# Colour helpers (same convention as restore.sh)
if [ -t 1 ]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
fi

log() {
    local type="$1"; shift
    local msg="$*"
    local ts; ts=$(date +'%Y-%m-%d %H:%M:%S')

    case "$type" in
        "INFO")  echo -e "${CYAN}[INFO]${RESET}  $msg" ;;
        "OK")    echo -e "${GREEN}[OK]${RESET}    $msg" ;;
        "WARN")  echo -e "${YELLOW}[WARN]${RESET}  $msg" ;;
        "FLAG")  echo -e "${RED}[FLAG]${RESET}  $msg" ;;
        "STEP")  echo -e "\n${BOLD}--- $msg ---${RESET}" ;;
    esac

    if [ -w "$(dirname "$LOG_FILE")" ] || [ -w "$LOG_FILE" ] 2>/dev/null; then
        echo "[$ts] [$type] $msg" >> "$LOG_FILE"
    fi
}

if [ "$EUID" -ne 0 ]; then
    echo "ERROR: discover requires root (docker inspection, restricted-dir du," >&2
    echo "       other users' crontabs). Re-run with sudo." >&2
    exit 1
fi
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

# Load .env if this host has already been configured; harmless if not.
ENV_FILE="/etc/resticprofile/.env"
if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
fi

# Shared constants (DB_IMAGE_REGEX, BACKUP_SOURCES) — same source of truth
# pre-backup.sh enforces against, so this report can never silently diverge.
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/lib-common.sh"

# Resolve the active profiles.yaml: the deployed copy if installed, else the
# repo-local copy — so this works identically pre- and post-install.
if [ -f /etc/resticprofile/profiles.yaml ]; then
    PROFILES_YAML="/etc/resticprofile/profiles.yaml"
else
    PROFILES_YAML="$(dirname "${BASH_SOURCE[0]}")/../profiles.yaml"
fi

# Counters for the closing summary
UNLABELLED_DB_COUNT=0
NATIVE_DB_COUNT=0
NESTED_MOUNT_COUNT=0
GAP_COUNT=0
GAP_LINES=()

# Directories smaller than this are never worth flagging as a coverage gap —
# without a floor, near-empty system dirs (/var/spool, /var/mail, ...) would
# drown out the findings that actually matter (e.g. a 20G SIEM data dir).
GAP_MIN_SIZE_MB=100

echo ""
echo "GridBackup Discover — read-only host inventory"
echo "Report also written to: $LOG_FILE (if writable)"

# -----------------------------------------------------------------------------
# 1. Host basics
# -----------------------------------------------------------------------------
log "STEP" "Host Basics"
log "INFO" "Hostname: $(hostname -f 2>/dev/null || hostname)"
log "INFO" "OS: $(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')"
log "INFO" "Kernel: $(uname -sr)"
log "INFO" "Architecture: $(uname -m)"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    log "OK"   "systemd: present and running"
else
    log "FLAG" "systemd: NOT detected — GridBackup's timers require systemd"
fi
log "INFO" "Uptime: $(uptime -p 2>/dev/null || echo unknown)"

# -----------------------------------------------------------------------------
# 2. Disk & mounts
# -----------------------------------------------------------------------------
log "STEP" "Disk & Mounts"
log "INFO" "Filesystem summary:"
df -h 2>/dev/null | grep -vE '^(tmpfs|udev|overlay|shm)' || true

for TOP in / /var /opt /home /srv; do
    [ -d "$TOP" ] || continue
    log "INFO" "Largest directories under [$TOP] (one filesystem, top 15):"
    timeout 60s du -x -h --max-depth=1 "$TOP" 2>/dev/null | sort -rh | head -15
done

log "INFO" "Checking for nested mounts under declared backup sources..."
for SRC in "${BACKUP_SOURCES[@]}"; do
    [ -d "$SRC" ] || continue
    NESTED=$(findmnt -rn -o TARGET 2>/dev/null | awk -v src="$SRC/" 'index($0, src) == 1' || true)
    if [ -n "$NESTED" ]; then
        log "FLAG" "Nested mount(s) under [$SRC] would be SKIPPED by one-file-system: $(echo "$NESTED" | tr '\n' ' ')"
        NESTED_MOUNT_COUNT=$((NESTED_MOUNT_COUNT + 1))
    fi
done
[ "$NESTED_MOUNT_COUNT" -eq 0 ] && log "OK" "No nested mounts found under declared backup sources."

# -----------------------------------------------------------------------------
# 3. Docker database discovery (label-first, same logic as pre-backup.sh)
# -----------------------------------------------------------------------------
log "STEP" "Docker Database Discovery"
if ! command -v docker >/dev/null 2>&1; then
    log "INFO" "Docker not found — skipping container discovery."
else
    LABELLED_CONTAINERS=$(docker ps --filter "label=backup.db" --format "{{.Names}}" 2>/dev/null || true)
    ALL_CONTAINERS=$(docker ps --format "{{.Names}}" 2>/dev/null || true)

    log "INFO" "Labelled & protected containers (dumped per-database on every backup):"
    if [ -n "$LABELLED_CONTAINERS" ]; then
        for CONTAINER in $LABELLED_CONTAINERS; do
            LABEL=$(docker inspect --format='{{index .Config.Labels "backup.db"}}' "$CONTAINER" 2>/dev/null || echo "?")
            case "$LABEL" in
                postgres|mysql|mariadb) echo "  ✓ $CONTAINER (backup.db=$LABEL)" ;;
                skip)                   echo "  ○ $CONTAINER (backup.db=skip — opted out)" ;;
                *)                      echo "  ? $CONTAINER (backup.db=$LABEL — not a recognised engine)" ;;
            esac
        done
    else
        echo "  (none)"
    fi

    log "INFO" "Unlabelled containers whose image looks like a database — NEEDS DECISION:"
    FOUND_LOOKALIKE=false
    for CONTAINER in $ALL_CONTAINERS; do
        grep -qx "$CONTAINER" <<< "$LABELLED_CONTAINERS" && continue
        IMAGE_NAME=$(docker inspect --format='{{.Config.Image}}' "$CONTAINER" 2>/dev/null || echo "")
        if [[ "$IMAGE_NAME" =~ $DB_IMAGE_REGEX ]]; then
            echo "  ! $CONTAINER (image: $IMAGE_NAME) — label it backup.db=postgres|mysql|mariadb, or backup.db=skip"
            UNLABELLED_DB_COUNT=$((UNLABELLED_DB_COUNT + 1))
            FOUND_LOOKALIKE=true
        fi
    done
    $FOUND_LOOKALIKE || echo "  (none)"

    log "INFO" "Other containers (informational only):"
    FOUND_OTHER=false
    for CONTAINER in $ALL_CONTAINERS; do
        grep -qx "$CONTAINER" <<< "$LABELLED_CONTAINERS" && continue
        IMAGE_NAME=$(docker inspect --format='{{.Config.Image}}' "$CONTAINER" 2>/dev/null || echo "")
        [[ "$IMAGE_NAME" =~ $DB_IMAGE_REGEX ]] && continue
        echo "  - $CONTAINER ($IMAGE_NAME)"
        FOUND_OTHER=true
    done
    $FOUND_OTHER || echo "  (none)"
fi

# -----------------------------------------------------------------------------
# 4. Native (non-Docker) database services
# -----------------------------------------------------------------------------
log "STEP" "Native (Non-Docker) Database Services"
if command -v systemctl >/dev/null 2>&1; then
    NATIVE_UNITS=$(systemctl list-unit-files 'mysql*.service' 'mariadb*.service' \
        'postgresql*.service' 'mongod*.service' --no-legend 2>/dev/null \
        | awk '{print $1}' || true)
    if [ -n "$NATIVE_UNITS" ]; then
        for UNIT in $NATIVE_UNITS; do
            STATE=$(systemctl is-active "$UNIT" 2>/dev/null || echo unknown)
            log "FLAG" "Native service [$UNIT] ($STATE) — NOT supported by GridBackup's \
dump logic today. Its data directory is only protected if it falls under an \
existing backup source, and even then WITHOUT dump-time consistency."
            NATIVE_DB_COUNT=$((NATIVE_DB_COUNT + 1))
        done
    else
        log "OK" "No native MySQL/MariaDB/PostgreSQL/MongoDB services detected."
    fi
else
    log "INFO" "systemctl not available — skipping native service detection."
fi

# -----------------------------------------------------------------------------
# 5. Existing backup-related artifacts
# -----------------------------------------------------------------------------
log "STEP" "Existing Backup-Related Artifacts"

log "INFO" "Crontab (root):"
crontab -l 2>/dev/null | grep -vE '^#|^$' || echo "  (none)"

if [ -d /etc/cron.d ]; then
    log "INFO" "/etc/cron.d entries:"
    find /etc/cron.d -maxdepth 1 -type f 2>/dev/null | sed 's/^/  /' || true
fi

log "INFO" "Other backup tools present on this host:"
FOUND_TOOL=false
for TOOL in restic borg duplicity rclone; do
    if command -v "$TOOL" >/dev/null 2>&1; then
        echo "  - $TOOL ($(command -v "$TOOL"))"
        FOUND_TOOL=true
    fi
done
$FOUND_TOOL || echo "  (none found)"

if command -v rclone >/dev/null 2>&1; then
    REMOTES=$(rclone listremotes 2>/dev/null || true)
    if [ -n "$REMOTES" ]; then
        log "INFO" "Existing rclone remotes configured:"
        echo "$REMOTES" | sed 's/^/  - /'
    fi
fi

log "INFO" "Shallow directories that look like existing backup folders:"
timeout 30s find / -maxdepth 3 -iname 'backup*' -type d 2>/dev/null \
    | grep -vE '^/(proc|sys)' | sed 's/^/  /' || true

# -----------------------------------------------------------------------------
# 6. Coverage gap analysis
# -----------------------------------------------------------------------------
log "STEP" "Coverage Gap Analysis"

extract_source_list() {
    # Deliberately a bespoke, structure-aware parser tied to this repo's
    # known, stable profiles.yaml layout — not a general YAML parser, and no
    # new `yq` dependency for what is an advisory-only report. If
    # profiles.yaml's layout changes, this needs updating in lockstep.
    local yaml="$1" profile="$2"
    awk -v profile="$profile" '
        BEGIN { in_profile=0; in_source=0 }
        /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
            key = $0; sub(/^  /, "", key); sub(/:.*/, "", key)
            if (key == profile) { in_profile=1; in_source=0; next }
            else if (in_profile) { exit }
        }
        in_profile && /^ *source:[[:space:]]*$/ { in_source=1; next }
        in_profile && in_source {
            if ($0 ~ /^ *- /) {
                line = $0
                sub(/^ *- */, "", line)
                sub(/#.*/, "", line)
                gsub(/"/, "", line)
                gsub(/^[ \t]+|[ \t]+$/, "", line)
                if (line !~ /\$\{/) print line
            } else {
                in_source=0
            }
        }
    ' "$yaml" 2>/dev/null
}

if [ ! -f "$PROFILES_YAML" ]; then
    log "WARN" "No profiles.yaml found at all — nothing to compare against."
else
    DECLARED_SOURCES=()
    mapfile -t BASE_SOURCES < <(extract_source_list "$PROFILES_YAML" base)
    DECLARED_SOURCES+=("${BASE_SOURCES[@]}")

    if [ "${ENABLE_AUDIT_BACKUP:-}" = "true" ]; then
        mapfile -t AUDIT_SOURCES < <(extract_source_list "$PROFILES_YAML" base-audit)
        DECLARED_SOURCES+=("${AUDIT_SOURCES[@]}")
    fi

    if [ "${#DECLARED_SOURCES[@]}" -eq 0 ]; then
        log "WARN" "Could not extract any source paths from $PROFILES_YAML — skipping gap analysis."
    else
        log "INFO" "Currently declared backup sources: ${DECLARED_SOURCES[*]}"
        if [ ! -f "$ENV_FILE" ]; then
            log "INFO" "No .env found yet — this is expected pre-install; re-run after \
install.sh for a fully configured coverage check."
        fi

        # -B1M (plain MiB integers) so the threshold comparison below is a
        # simple numeric test — the human-readable "-h" listing in section 2
        # is for eyeballing, this one is for filtering.
        for TOP in /var /opt /home /srv; do
            [ -d "$TOP" ] || continue
            while IFS= read -r ENTRY; do
                SIZE_MB=$(echo "$ENTRY" | awk '{print $1}')
                DIR=$(echo "$ENTRY" | awk '{$1=""; print $0}' | sed 's/^[ \t]*//')
                [ -z "$DIR" ] && continue
                [ "$DIR" = "$TOP" ] && continue
                [ "${SIZE_MB:-0}" -lt "$GAP_MIN_SIZE_MB" ] && continue
                COVERED=false
                for SRC in "${DECLARED_SOURCES[@]}"; do
                    case "$DIR" in
                        "$SRC"|"$SRC"/*) COVERED=true; break ;;
                    esac
                done
                if ! $COVERED; then
                    log "FLAG" "Directory [$DIR] (${SIZE_MB}M) is not covered by any declared backup source"
                    GAP_LINES+=("$DIR (${SIZE_MB}M)")
                    GAP_COUNT=$((GAP_COUNT + 1))
                fi
            done < <(timeout 60s du -x -B1M --max-depth=1 "$TOP" 2>/dev/null | sort -rn | head -15)
        done
        [ "$GAP_COUNT" -eq 0 ] && log "OK" "No large (>=${GAP_MIN_SIZE_MB}M), uncovered directories found."
    fi
fi

# -----------------------------------------------------------------------------
# 7. Summary
# -----------------------------------------------------------------------------
log "STEP" "Summary"
if [ "$UNLABELLED_DB_COUNT" -eq 0 ] && [ "$NATIVE_DB_COUNT" -eq 0 ] \
    && [ "$NESTED_MOUNT_COUNT" -eq 0 ] && [ "$GAP_COUNT" -eq 0 ]; then
    log "OK" "Nothing actionable found — this host looks well-covered."
else
    [ "$UNLABELLED_DB_COUNT" -gt 0 ] && echo "  - $UNLABELLED_DB_COUNT unlabelled DB-lookalike container(s) — label them or set backup.db=skip"
    [ "$NATIVE_DB_COUNT" -gt 0 ] && echo "  - $NATIVE_DB_COUNT native (non-Docker) database service(s) — dumps unsupported today"
    [ "$NESTED_MOUNT_COUNT" -gt 0 ] && echo "  - $NESTED_MOUNT_COUNT backup source(s) with nested mounts — add explicit sources if needed"
    for L in "${GAP_LINES[@]:-}"; do
        [ -n "$L" ] && echo "  - Directory not covered by any source: $L"
    done
fi

echo ""
log "OK" "Discover finished."
