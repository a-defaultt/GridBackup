#!/usr/bin/env bash
# =============================================================================
# uninstall.sh — System Uninstaller for GridBackup
# =============================================================================
# Reverses the installation performed by install.sh.
#
# Usage:
#   sudo ./uninstall.sh          # Removes everything except /etc/resticprofile/.env
#   sudo ./uninstall.sh --purge  # Removes everything including secrets and logs
#
# Note: the restic/resticprofile binaries and the backup repositories are
# never removed — your snapshots stay intact and restorable.
# =============================================================================
set -euo pipefail

# 1. Root Guard
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: This uninstaller must be run as root (use: sudo ./uninstall.sh)" >&2
    exit 1
fi

PURGE=false
if [[ "${1:-}" == "--purge" ]]; then
    PURGE=true
    echo "!!! PURGE MODE ENABLED: Secrets in .env and logs will be deleted !!!"
fi

echo ""
echo "--- Stopping and disabling all GridBackup timers and services..."
# Glob-discover every unit we ever created (backup + check, any profile),
# so profiles added later (e.g. gdrive) are never left behind.
shopt -s nullglob
for UNIT_FILE in /etc/systemd/system/resticprofile-backup@*.timer \
                 /etc/systemd/system/resticprofile-check@*.timer \
                 /etc/systemd/system/gridbackup-drill.timer; do
    UNIT=$(basename "$UNIT_FILE")
    systemctl stop "$UNIT" 2>/dev/null || true
    systemctl disable "$UNIT" 2>/dev/null || true
    echo "  [OK] $UNIT stopped and disabled"
done
shopt -u nullglob

echo "--- Removing systemd unit files..."
rm -f /etc/systemd/system/resticprofile-backup@.service
rm -f /etc/systemd/system/resticprofile-backup@.timer
rm -f /etc/systemd/system/resticprofile-backup@*.timer
rm -f /etc/systemd/system/resticprofile-check@.service
rm -f /etc/systemd/system/resticprofile-check@*.timer
rm -f /etc/systemd/system/gridbackup-drill.service
rm -f /etc/systemd/system/gridbackup-drill.timer

echo "--- Removing global binary aliases..."
rm -f /usr/local/bin/agent-restore
rm -f /usr/local/bin/gridbackup

echo "--- Removing logrotate policy..."
rm -f /etc/logrotate.d/gridbackup

echo "--- Cleaning up staging directory..."
rm -rf /var/tmp/backup_stage

echo "--- Removing configuration directory..."
if [ "$PURGE" = true ]; then
    rm -rf /etc/resticprofile
    rm -rf /var/log/gridbackup
    echo "  [OK] /etc/resticprofile and /var/log/gridbackup completely removed."
else
    # Delete everything in the config dir except the .env file
    if [ -d /etc/resticprofile ]; then
        find /etc/resticprofile -mindepth 1 -not -name ".env" -delete 2>/dev/null || true
        echo "  [OK] /etc/resticprofile contents removed. (.env preserved)"
    fi
    echo "  [OK] /var/log/gridbackup preserved (use --purge to remove)."
fi

echo "--- Purging systemd memory..."
systemctl daemon-reload
systemctl reset-failed

echo ""
echo "=== Uninstallation Completed Successfully ==="
echo ""
echo "  Kept in place: restic/resticprofile binaries and all backup"
echo "  repositories (local and remote). Your snapshots remain restorable."
echo ""
