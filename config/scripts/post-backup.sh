#!/usr/bin/env bash
# =============================================================================
# post-backup.sh — Telemetry Routing & Notifications
# =============================================================================
# Invoked by resticprofile backup-section hooks with a single argument:
#
#   success  — run-after:      backup completed cleanly
#   failure  — run-after-fail: backup (or a hook before it) failed
#   finally  — run-finally:    always runs last; wipes the staging directory
#
# Environment provided by resticprofile (see docs/configuration/run_hooks):
#   PROFILE_NAME      — name of the profile being executed
#   PROFILE_COMMAND   — restic command (always "backup" for these hooks)
#   ERROR_MESSAGE / ERROR_EXIT_CODE / ERROR_COMMANDLINE / ERROR_STDERR
#                     — populated for run-after-fail (and run-finally on error)
#
# Notification failures are never fatal: a broken webhook must not turn a
# successful backup into a failed one (and vice versa).
# =============================================================================
set -euo pipefail

EVENT="${1:-}"
ENV_FILE="/etc/resticprofile/.env"
RP_CONFIG="/etc/resticprofile/profiles.yaml"

# 0. Import Environment Directives
if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
fi

PROFILE="${PROFILE_NAME:-unknown}"
TIMESTAMP="[$(date +'%Y-%m-%d %H:%M:%S')]"
AGENT_VERSION=$(cat /etc/resticprofile/VERSION 2>/dev/null || echo "dev")

# notify <title> <priority> <tags> <body>
notify() {
    [ -n "${NOTIFY_WEBHOOK_URL:-}" ] || return 0
    curl -s \
         -H "Title: $1" \
         -H "Priority: $2" \
         -H "Tags: $3" \
         -d "$4" \
         "${NOTIFY_WEBHOOK_URL}" >/dev/null || true
}

# Per-profile healthcheck URLs (HEALTHCHECKS_IO_URL_LOCAL / _CLOUD / _GDRIVE)
# fall back to the shared HEALTHCHECKS_IO_URL. Without per-profile checks, a
# daily success ping from one profile masks another profile dying forever.
healthchecks_url() {
    local suffix var
    suffix=$(echo "$PROFILE" | tr '[:lower:]-' '[:upper:]_' | tr -cd 'A-Z0-9_')
    var="HEALTHCHECKS_IO_URL_${suffix}"
    echo "${!var:-${HEALTHCHECKS_IO_URL:-}}"
}

ping_healthchecks() {
    # $1 = "" (success) or "/fail"
    local url; url=$(healthchecks_url)
    [ -n "$url" ] || return 0
    curl -fsS --retry 3 --max-time 30 "${url}$1" >/dev/null || true
}

# Prometheus node_exporter textfile metrics — written only when the collector
# directory exists (or NODE_EXPORTER_TEXTFILE_DIR points somewhere).
write_metrics() {
    # $1 = 1 (success) | 0 (failure)
    local dir="${NODE_EXPORTER_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
    [ -d "$dir" ] || return 0
    local out="${dir}/gridbackup_${PROFILE}.prom"
    {
        echo "# HELP gridbackup_last_run_timestamp_seconds Unix time of the last backup run"
        echo "# TYPE gridbackup_last_run_timestamp_seconds gauge"
        echo "gridbackup_last_run_timestamp_seconds{profile=\"${PROFILE}\"} $(date +%s)"
        echo "# HELP gridbackup_last_run_success Whether the last backup run succeeded"
        echo "# TYPE gridbackup_last_run_success gauge"
        echo "gridbackup_last_run_success{profile=\"${PROFILE}\"} $1"
    } > "${out}.tmp" && mv "${out}.tmp" "$out"
}

case "$EVENT" in

    success)
        echo "${TIMESTAMP} SUCCESS: Profile [${PROFILE}] completed cleanly."
        ping_healthchecks ""
        write_metrics 1

        # Metadata is best-effort: a hiccup here must never fail the hook.
        # --quiet keeps resticprofile's own log lines out of the JSON stream.
        SNAPSHOT_ID=$(resticprofile --quiet --config "$RP_CONFIG" --name "$PROFILE" \
            snapshots --latest 1 --json 2>/dev/null \
            | jq -r '.[0].short_id // "unknown"' 2>/dev/null || echo "unknown")

        notify "Backup Successful - ${CLIENT_NAME:-GridBackup}" \
               "default" \
               "white_check_mark,automated" \
               "Host [${HOST_IDENTIFIER:-$(hostname)}] completed a scheduled backup.
Status: SUCCESS
Profile: ${PROFILE}
Snapshot ID: ${SNAPSHOT_ID}
Agent Version: ${AGENT_VERSION}
Completed At: $(date +'%Y-%m-%d %H:%M %Z')"
        ;;

    failure)
        echo "${TIMESTAMP} CRITICAL: Profile [${PROFILE}] reported failure \
(Exit: ${ERROR_EXIT_CODE:-unknown})" >&2
        ping_healthchecks "/fail"
        write_metrics 0

        notify "BACKUP FAILED - ${CLIENT_NAME:-GridBackup}" \
               "5" \
               "x,skull,fire" \
               "Host [${HOST_IDENTIFIER:-$(hostname)}] backup pipeline reported a failure.
Status: FAILED
Profile: ${PROFILE}
Exit Code: ${ERROR_EXIT_CODE:-unknown}
Failed Command: ${ERROR_COMMANDLINE:-unknown}
Error: ${ERROR_MESSAGE:-unknown}
Time: $(date +'%Y-%m-%d %H:%M %Z')"
        ;;

    finally)
        # Always wipe the staging area, success or failure. The :? guard makes
        # an unset/empty TEMPORARY_DUMP_DIR a hard error instead of `rm -rf /*`.
        if [ -n "${TEMPORARY_DUMP_DIR:-}" ] && [ -d "${TEMPORARY_DUMP_DIR}" ]; then
            rm -rf "${TEMPORARY_DUMP_DIR:?}"/*
            echo "${TIMESTAMP} Staging directory wiped: ${TEMPORARY_DUMP_DIR}"
        fi
        ;;

    *)
        echo "usage: $0 success|failure|finally" >&2
        exit 64
        ;;
esac
