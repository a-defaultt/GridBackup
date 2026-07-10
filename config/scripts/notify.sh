#!/usr/bin/env bash
# =============================================================================
# notify.sh — Multi-Channel Alert Dispatcher
# =============================================================================
# usage: notify.sh <info|warn|critical> <title> <body>
#
# Channels (each active only when configured in .env, all failures non-fatal):
#   Slack   — SLACK_WEBHOOK_URL            all levels (colour-coded)
#   Email   — SMTP_URL + EMAIL_TO          CRITICAL level only
#   ntfy    — NOTIFY_WEBHOOK_URL           all levels (priority-mapped)
#
# Email vars: SMTP_URL (smtp://host:587 or smtps://host:465), EMAIL_TO
# (comma-separated), EMAIL_FROM, SMTP_USERNAME/SMTP_PASSWORD (optional for
# unauthenticated relays), SMTP_ALLOW_PLAINTEXT=true to skip TLS (local
# relays only).
# =============================================================================
set -euo pipefail

LEVEL="${1:-info}"
TITLE="${2:-GridBackup}"
BODY="${3:-}"

ENV_FILE="${GRIDBACKUP_ENV:-/etc/resticprofile/.env}"
if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
fi

# --- Slack (incoming webhook) — all levels -----------------------------------
if [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
    case "$LEVEL" in
        critical) COLOR="#d63031"; EMOJI="🔥" ;;
        warn)     COLOR="#fdcb6e"; EMOJI="⚠️" ;;
        *)        COLOR="#00b894"; EMOJI="✅" ;;
    esac
    PAYLOAD=$(jq -n --arg t "$EMOJI $TITLE" --arg b "$BODY" --arg c "$COLOR" \
        '{attachments: [{color: $c, title: $t, text: $b, fallback: ($t + " — " + $b)}]}')
    curl -s --max-time 30 -X POST -H 'Content-type: application/json' \
        -d "$PAYLOAD" "$SLACK_WEBHOOK_URL" >/dev/null || true
fi

# --- Email (SMTP via curl) — critical only ------------------------------------
if [ "$LEVEL" = "critical" ] && [ -n "${SMTP_URL:-}" ] && [ -n "${EMAIL_TO:-}" ]; then
    FROM="${EMAIL_FROM:-gridbackup@$(hostname -f 2>/dev/null || hostname)}"
    RCPT_ARGS=()
    IFS=',' read -ra RCPTS <<< "$EMAIL_TO"
    for R in "${RCPTS[@]}"; do
        RCPT_ARGS+=(--mail-rcpt "${R// /}")
    done
    TLS_ARGS=(--ssl-reqd)
    [ "${SMTP_ALLOW_PLAINTEXT:-false}" = "true" ] && TLS_ARGS=()
    AUTH_ARGS=()
    [ -n "${SMTP_USERNAME:-}" ] && AUTH_ARGS=(--user "${SMTP_USERNAME}:${SMTP_PASSWORD:-}")

    {
        printf 'From: GridBackup <%s>\r\n' "$FROM"
        printf 'To: %s\r\n' "$EMAIL_TO"
        printf 'Subject: [CRITICAL] %s\r\n' "$TITLE"
        printf 'MIME-Version: 1.0\r\n'
        printf 'Content-Type: text/plain; charset=utf-8\r\n'
        printf '\r\n'
        printf '%s\r\n' "$BODY"
    } | curl -sS --max-time 60 "$SMTP_URL" \
            --mail-from "$FROM" "${RCPT_ARGS[@]}" \
            "${TLS_ARGS[@]}" "${AUTH_ARGS[@]}" \
            --upload-file - >/dev/null || true
fi

# --- ntfy (optional legacy/mobile channel) — all levels ------------------------
if [ -n "${NOTIFY_WEBHOOK_URL:-}" ]; then
    case "$LEVEL" in
        critical) PRIO="5";       TAGS="x,skull,fire" ;;
        warn)     PRIO="high";    TAGS="warning" ;;
        *)        PRIO="default"; TAGS="white_check_mark,automated" ;;
    esac
    curl -s --max-time 30 \
         -H "Title: $TITLE" \
         -H "Priority: $PRIO" \
         -H "Tags: $TAGS" \
         -d "$BODY" \
         "$NOTIFY_WEBHOOK_URL" >/dev/null || true
fi
