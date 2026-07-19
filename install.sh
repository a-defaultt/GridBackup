#!/usr/bin/env bash
# =============================================================================
# install.sh — Idempotent System Installer & Supervisor
# =============================================================================
# Installs and configures the GridBackup agent on any Debian/Ubuntu-family
# or RHEL/Fedora-family host running systemd and Docker.
#
# This script is fully IDEMPOTENT — safe to re-run after configuration
# changes or binary upgrades without destroying existing state.
#
# What it does:
#   1. Validates the required host primitives are present (curl, jq, docker …)
#   2. Downloads, checksum-verifies, and installs restic + resticprofile
#      (upgrades in place when the pinned version changes)
#   3. Copies config files into /etc/resticprofile/ with correct permissions
#   4. Deploys .env from local .env file (or .env.template as a first-run stub)
#   5. Generates systemd template service + per-profile timer units
#      (backup runs are serialised host-wide via flock)
#   6. Enables the local (02:00) and cloud (04:00) backup timers, plus
#      integrity-check timers (weekly local, monthly cloud)
#   7. Enables the gdrive (05:00) timer ONLY when opted in via .env
#      (ENABLE_GDRIVE=true or a non-empty GDRIVE_REMOTE)
#   8. Enables the audit-local (03:00) / audit-seafile (05:30) secondary
#      dataset timers ONLY when opted in (ENABLE_AUDIT_BACKUP=true;
#      audit-seafile additionally requires seafile to be enabled)
#
# Usage:
#   sudo ./install.sh
# =============================================================================
set -euo pipefail

RESTIC_VERSION="0.17.0"
RESTICPROFILE_VERSION="0.31.0"
LOCK_FILE="/run/gridbackup.lock"

# =============================================================================
# 0. Privilege Guard
# =============================================================================
if [ "$EUID" -ne 0 ]; then
    if command -v sudo &>/dev/null; then
        echo "ERROR: This installer must be run as root (use: sudo ./install.sh)" >&2
    else
        echo "ERROR: This installer must be run as root (switch to a root shell: su -)" >&2
    fi
    exit 1
fi

echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║       GridBackup Agent — System Installer                        ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""

# =============================================================================
# 1. Environment Introspection & Dependency Validation
# =============================================================================
echo "--- [1/6] Validating host dependencies..."

# Read the effective .env (deployed one wins; local one on first install) so
# feature gates like gdrive are known before we lay anything down.
EFFECTIVE_ENV=""
if [ -f /etc/resticprofile/.env ]; then
    EFFECTIVE_ENV="/etc/resticprofile/.env"
elif [ -f .env ]; then
    EFFECTIVE_ENV=".env"
fi
# Remote destinations are opt-in: a timer is only enabled when its remote is
# configured. Opt in explicitly (ENABLE_X=true) or implicitly by setting the
# remote — an explicit ENABLE_X=false always wins.
GDRIVE_ENABLED=false
SEAFILE_ENABLED=false
CLOUD_ENABLED=false
AUDIT_ENABLED=false
if [ -n "$EFFECTIVE_ENV" ]; then
    GATE_VERDICTS=$(
        set -a
        # shellcheck disable=SC1090
        . "$EFFECTIVE_ENV" >/dev/null 2>&1 || true
        set +a
        if [ "${ENABLE_GDRIVE:-}" = "true" ]; then echo gdrive
        elif [ -z "${ENABLE_GDRIVE:-}" ] && [ -n "${GDRIVE_REMOTE:-}" ]; then echo gdrive
        fi
        if [ "${ENABLE_SEAFILE:-}" = "true" ]; then echo seafile
        elif [ -z "${ENABLE_SEAFILE:-}" ] && [ -n "${SEAFILE_REMOTE:-}" ]; then echo seafile
        fi
        if [ -n "${REMOTE_S3_REPO:-}" ]; then echo cloud; fi
        if [ "${ENABLE_AUDIT_BACKUP:-}" = "true" ]; then echo audit; fi
        true
    )
    grep -qx gdrive  <<< "$GATE_VERDICTS" && GDRIVE_ENABLED=true
    grep -qx seafile <<< "$GATE_VERDICTS" && SEAFILE_ENABLED=true
    grep -qx cloud   <<< "$GATE_VERDICTS" && CLOUD_ENABLED=true
    grep -qx audit   <<< "$GATE_VERDICTS" && AUDIT_ENABLED=true
fi

case "$(uname -m)" in
    x86_64)          ARCH="amd64" ;;
    aarch64|arm64)   ARCH="arm64" ;;
    *)
        echo "ERROR: Unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac
echo "  ✓ architecture: $ARCH"

# The agent hard-requires systemd (timers, units) — that cannot be installed.
if ! command -v systemctl &>/dev/null; then
    echo "ERROR: systemd (systemctl) not found. GridBackup requires a systemd-based Linux host." >&2
    exit 1
fi
if [ ! -d /run/systemd/system ]; then
    echo "  ⚠ WARNING: this system does not appear to be booted with systemd" >&2
    echo "    (container or chroot?). Units will be written but timers cannot activate." >&2
fi

# rclone is installed unconditionally so any rclone-backed remote (seafile,
# gdrive) can be enabled later by just editing .env — no re-provisioning.
# fuse3 backs 'restic mount'; logrotate+gzip back the log policy; openssl
# backs the documented RESTIC_PASSWORD generation.
DEPENDENCIES=(curl jq docker sed grep awk bzip2 gzip flock sha256sum tar
              findmnt hostname rclone logrotate openssl fusermount3 rsync)

# Missing dependencies are installed automatically via the host's package
# manager — the installer is a true one-command bootstrap on a bare host.
PKG_UPDATE_DONE=false
detect_pkg_manager() {
    if command -v apt-get &>/dev/null; then echo "apt"
    elif command -v dnf &>/dev/null; then echo "dnf"
    elif command -v yum &>/dev/null; then echo "yum"
    fi
}
PKG_MGR=$(detect_pkg_manager)

package_for() {
    # Map a command name to its package name per family
    case "$1" in
        docker)    [ "$PKG_MGR" = "apt" ] && echo "docker.io" || echo "docker" ;;
        sha256sum) echo "coreutils" ;;
        flock|findmnt) echo "util-linux" ;;
        fusermount3) echo "fuse3" ;;
        awk)       [ "$PKG_MGR" = "apt" ] && echo "mawk" || echo "gawk" ;;
        *)         echo "$1" ;;
    esac
}

install_dependency() {
    local cmd="$1" pkg
    pkg=$(package_for "$cmd")
    if [ -z "$PKG_MGR" ]; then
        echo "ERROR: '$cmd' is missing and no supported package manager was found." >&2
        echo "       Install it manually, then re-run this script." >&2
        exit 1
    fi
    echo "  ↓ '$cmd' missing — installing package '$pkg'..."
    # Failures fall through to the command check below for a clear error.
    case "$PKG_MGR" in
        apt)
            if ! $PKG_UPDATE_DONE; then
                apt-get update -qq || true
                PKG_UPDATE_DONE=true
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" >/dev/null || true
            ;;
        dnf) dnf install -y -q "$pkg" >/dev/null || true ;;
        yum) yum install -y -q "$pkg" >/dev/null || true ;;
    esac
    if ! command -v "$cmd" &>/dev/null; then
        echo "ERROR: Automatic installation of '$cmd' (package '$pkg') failed." >&2
        echo "       Install it manually, then re-run this script." >&2
        exit 1
    fi
}

# ca-certificates is a package with no command of its own — HTTPS downloads
# fail without it on minimal images.
if [ ! -e /etc/ssl/certs/ca-certificates.crt ] && [ ! -e /etc/pki/tls/certs/ca-bundle.crt ]; then
    install_dependency_pkg_only() {
        case "$PKG_MGR" in
            apt) $PKG_UPDATE_DONE || { apt-get update -qq || true; PKG_UPDATE_DONE=true; }
                 DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates >/dev/null || true ;;
            dnf) dnf install -y -q ca-certificates >/dev/null || true ;;
            yum) yum install -y -q ca-certificates >/dev/null || true ;;
        esac
    }
    echo "  ↓ TLS trust store missing — installing ca-certificates..."
    install_dependency_pkg_only
fi
echo "  ✓ ca-certificates"

for CMD in "${DEPENDENCIES[@]}"; do
    if ! command -v "$CMD" &>/dev/null; then
        install_dependency "$CMD"
        # A freshly installed docker daemon must be running for the agent
        if [ "$CMD" = "docker" ]; then
            systemctl enable --now docker >/dev/null 2>&1 || true
        fi
    fi
    echo "  ✓ $CMD"
done

# Docker Compose is needed by the disaster-recovery runbook (docker-ce ships
# the plugin; distro docker.io does not). Best effort: v2 package, then v1.
if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null 2>&1; then
    echo "  ↓ docker compose missing — installing..."
    case "$PKG_MGR" in
        apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-compose-v2 >/dev/null 2>&1 \
             || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-compose >/dev/null 2>&1 || true ;;
        dnf) dnf install -y -q docker-compose-plugin >/dev/null 2>&1 || dnf install -y -q docker-compose >/dev/null 2>&1 || true ;;
        yum) yum install -y -q docker-compose-plugin >/dev/null 2>&1 || yum install -y -q docker-compose >/dev/null 2>&1 || true ;;
    esac
fi
if docker compose version >/dev/null 2>&1 || command -v docker-compose >/dev/null 2>&1; then
    echo "  ✓ docker compose"
else
    echo "  ⚠ docker compose unavailable — needed only for stack recovery (see README)" >&2
fi

# =============================================================================
# 2. Binary Acquisition — restic + resticprofile (checksum-verified)
# =============================================================================
echo ""
echo "--- [2/6] Deploying backup engine binaries..."

WORKDIR=$(mktemp -d /tmp/gridbackup-install.XXXXXX)
trap 'rm -rf "$WORKDIR"' EXIT

# verify_and_extract <url> <sums-url> <artifact-name>
# Downloads artifact + checksum manifest into WORKDIR and verifies.
fetch_verified() {
    local url="$1" sums_url="$2" artifact="$3"
    curl -fsSL "$url" -o "${WORKDIR}/${artifact}"
    curl -fsSL "$sums_url" -o "${WORKDIR}/${artifact}.sums"
    ( cd "$WORKDIR" && grep " ${artifact}\$" "${artifact}.sums" | sha256sum -c --quiet - ) || {
        echo "ERROR: Checksum verification FAILED for ${artifact}. Aborting." >&2
        exit 1
    }
    echo "  ✓ checksum verified: ${artifact}"
}

# --- restic -----------------------------------------------------------------
INSTALLED_RESTIC=""
command -v restic &>/dev/null && \
    INSTALLED_RESTIC=$(restic version 2>/dev/null | awk '{print $2}' | head -n1)

if [ "$INSTALLED_RESTIC" == "$RESTIC_VERSION" ]; then
    echo "  ✓ restic ${RESTIC_VERSION} already installed"
else
    [ -n "$INSTALLED_RESTIC" ] && \
        echo "  ↑ Upgrading restic ${INSTALLED_RESTIC} → ${RESTIC_VERSION}..."
    ARTIFACT="restic_${RESTIC_VERSION}_linux_${ARCH}.bz2"
    BASE="https://github.com/restic/restic/releases/download/v${RESTIC_VERSION}"
    fetch_verified "${BASE}/${ARTIFACT}" "${BASE}/SHA256SUMS" "$ARTIFACT"
    bunzip2 -c "${WORKDIR}/${ARTIFACT}" > "${WORKDIR}/restic"
    install -m 0755 "${WORKDIR}/restic" /usr/local/bin/restic
    echo "  ✓ restic v${RESTIC_VERSION} installed to /usr/local/bin/restic"
fi

# --- resticprofile -----------------------------------------------------------
INSTALLED_RP=""
command -v resticprofile &>/dev/null && \
    INSTALLED_RP=$(resticprofile version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)

if [ "$INSTALLED_RP" == "$RESTICPROFILE_VERSION" ]; then
    echo "  ✓ resticprofile ${RESTICPROFILE_VERSION} already installed"
else
    [ -n "$INSTALLED_RP" ] && \
        echo "  ↑ Upgrading resticprofile ${INSTALLED_RP} → ${RESTICPROFILE_VERSION}..."
    ARTIFACT="resticprofile_${RESTICPROFILE_VERSION}_linux_${ARCH}.tar.gz"
    BASE="https://github.com/creativeprojects/resticprofile/releases/download/v${RESTICPROFILE_VERSION}"
    fetch_verified "${BASE}/${ARTIFACT}" "${BASE}/checksums.txt" "$ARTIFACT"
    tar -xz -C "$WORKDIR" -f "${WORKDIR}/${ARTIFACT}" resticprofile
    install -m 0755 "${WORKDIR}/resticprofile" /usr/local/bin/resticprofile
    echo "  ✓ resticprofile v${RESTICPROFILE_VERSION} installed to /usr/local/bin/resticprofile"
fi

# =============================================================================
# 3. Directory & Configuration Provisioning
# =============================================================================
echo ""
echo "--- [3/6] Provisioning configuration directories..."

mkdir -p /etc/resticprofile/scripts
mkdir -p /var/tmp/backup_stage
chmod 700 /var/tmp/backup_stage
mkdir -p /var/log/gridbackup

echo "  ✓ /etc/resticprofile/scripts"
echo "  ✓ /var/tmp/backup_stage (mode 700)"
echo "  ✓ /var/log/gridbackup"

# Copy configuration modules — overwrite to apply any updates
cp -f config/profiles.yaml  /etc/resticprofile/profiles.yaml
cp -f config/excludes        /etc/resticprofile/excludes
cp -f config/scripts/*.sh    /etc/resticprofile/scripts/
chmod +x /etc/resticprofile/scripts/*.sh
[ -f VERSION ] && cp -f VERSION /etc/resticprofile/VERSION

# Lock down config directory so only root can read secrets
chmod 750 /etc/resticprofile
chmod 640 /etc/resticprofile/profiles.yaml
chmod 640 /etc/resticprofile/excludes

echo "  ✓ profiles.yaml, excludes, and hook scripts deployed"

# Link the recovery framework globally for immediate access during emergencies
ln -sf /etc/resticprofile/scripts/restore.sh /usr/local/bin/agent-restore
chmod +x /etc/resticprofile/scripts/restore.sh
echo "  ✓ agent-restore global alias → /etc/resticprofile/scripts/restore.sh"

# Unified CLI — one command for backup and restore (auto-inits repositories)
install -m 0755 config/scripts/gridbackup /usr/local/bin/gridbackup
echo "  ✓ gridbackup CLI installed → /usr/local/bin/gridbackup"

# Log rotation for the recovery engine log
cat << 'EOF' > /etc/logrotate.d/gridbackup
/var/log/gridbackup/*.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
EOF
echo "  ✓ logrotate policy installed (/etc/logrotate.d/gridbackup)"

# =============================================================================
# 4. Environment File Injection
# =============================================================================
echo ""
echo "--- [4/6] Configuring environment secrets..."

if [ ! -f /etc/resticprofile/.env ]; then
    if [ -f .env ]; then
        cp .env /etc/resticprofile/.env
        echo "  ✓ .env copied from local .env file"
    else
        cp .env.template /etc/resticprofile/.env
        echo ""
        echo "  ⚠ ALERT: No .env file found. The template has been copied to"
        echo "    /etc/resticprofile/.env — you MUST populate all REPLACE_WITH_*"
        echo "    values and run the repository init commands before backups start."
        echo ""
    fi
    chmod 600 /etc/resticprofile/.env
else
    echo "  ✓ /etc/resticprofile/.env already exists — not overwritten"
    echo "    (delete it manually and re-run to force an update)"
fi

# =============================================================================
# 5. Systemd Unit Generation
# =============================================================================
echo ""
echo "--- [5/6] Generating systemd service and timer units..."

# --- Backup service template (parameterised by profile name via %i/%I) ------
# flock serialises all profiles host-wide: the cloud run can never race the
# local run's staging directory (dumps are wiped and re-created per run).
cat << EOF > /etc/systemd/system/resticprofile-backup@.service
[Unit]
Description=GridBackup Backup Agent (Profile: %I)
Documentation=https://github.com/a-defaultt/GridBackup
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=oneshot
# Resource constraints — protect host from RAM / CPU exhaustion
MemoryMax=2G
CPUQuota=40%
# Load secrets from the environment file
EnvironmentFile=-/etc/resticprofile/.env
# Serialise all GridBackup jobs host-wide, then run the profile backup
ExecStart=/usr/bin/flock ${LOCK_FILE} /usr/local/bin/resticprofile \\
    --config /etc/resticprofile/profiles.yaml \\
    --name %i \\
    backup
StandardOutput=journal
StandardError=journal
SyslogIdentifier=resticprofile-%i
User=root
Restart=no
EOF

# --- Integrity check service template ----------------------------------------
cat << EOF > /etc/systemd/system/resticprofile-check@.service
[Unit]
Description=GridBackup Repository Integrity Check (Profile: %I)
Documentation=https://github.com/a-defaultt/GridBackup
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
MemoryMax=2G
CPUQuota=40%
EnvironmentFile=-/etc/resticprofile/.env
ExecStart=/usr/bin/flock ${LOCK_FILE} /usr/local/bin/resticprofile \\
    --config /etc/resticprofile/profiles.yaml \\
    --name %i \\
    check
StandardOutput=journal
StandardError=journal
SyslogIdentifier=resticprofile-check-%i
User=root
Restart=no
EOF

# --- Restore drill service ---------------------------------------------------
# Monthly non-interactive proof that backups actually restore.
cat << EOF > /etc/systemd/system/gridbackup-drill.service
[Unit]
Description=GridBackup Restore Drill (non-interactive verification)
Documentation=https://github.com/a-defaultt/GridBackup
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=oneshot
MemoryMax=2G
CPUQuota=40%
EnvironmentFile=-/etc/resticprofile/.env
ExecStart=/usr/bin/flock ${LOCK_FILE} /etc/resticprofile/scripts/restore.sh --drill
StandardOutput=journal
StandardError=journal
SyslogIdentifier=gridbackup-drill
User=root
Restart=no
EOF

echo "  ✓ resticprofile-backup@.service"
echo "  ✓ resticprofile-check@.service"
echo "  ✓ gridbackup-drill.service"

# write_timer <unit-file> <description> <schedule>
write_timer() {
    cat > "$1" << UNITEOF
[Unit]
Description=$2
Documentation=https://github.com/a-defaultt/GridBackup

[Timer]
OnCalendar=$3
Persistent=true
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
UNITEOF
}

# Backup timers (all serialised behind the shared flock):
#   local   — Daily at 02:00 local time (fast on-disk snapshot)
#   cloud   — Daily at 04:00 local time (S3 upload, opt-in)
#   seafile — Daily at 04:30 local time (Seafile via rclone, opt-in)
#   gdrive  — Daily at 05:00 local time (Google Drive via rclone, opt-in)
write_timer /etc/systemd/system/resticprofile-backup@local.timer \
    "GridBackup Schedule (local)"   "*-*-* 02:00:00"
write_timer /etc/systemd/system/resticprofile-backup@cloud.timer \
    "GridBackup Schedule (cloud)"   "*-*-* 04:00:00"
write_timer /etc/systemd/system/resticprofile-backup@seafile.timer \
    "GridBackup Schedule (seafile)" "*-*-* 04:30:00"
write_timer /etc/systemd/system/resticprofile-backup@gdrive.timer \
    "GridBackup Schedule (gdrive)"  "*-*-* 05:00:00"

# Secondary "audit" dataset task — independent schedule from the main system
# backup above, for bulky data with its own retention (e.g. a SIEM's alert
# history). Opt-in via ENABLE_AUDIT_BACKUP; audit-seafile additionally
# requires seafile itself to be enabled, since it rides that remote.
write_timer /etc/systemd/system/resticprofile-backup@audit-local.timer \
    "GridBackup Audit Schedule (local)"   "*-*-* 03:00:00"
write_timer /etc/systemd/system/resticprofile-backup@audit-seafile.timer \
    "GridBackup Audit Schedule (seafile)" "*-*-* 05:30:00"

# Integrity-check timers: weekly for local, monthly for the remotes
write_timer /etc/systemd/system/resticprofile-check@local.timer \
    "GridBackup Integrity Check (local)" "Sun *-*-* 06:00:00"
write_timer /etc/systemd/system/resticprofile-check@cloud.timer \
    "GridBackup Integrity Check (cloud)" "*-*-01 06:30:00"
write_timer /etc/systemd/system/resticprofile-check@seafile.timer \
    "GridBackup Integrity Check (seafile)" "*-*-01 06:45:00"
write_timer /etc/systemd/system/resticprofile-check@audit-local.timer \
    "GridBackup Audit Integrity Check (local)" "Sun *-*-* 06:15:00"
write_timer /etc/systemd/system/resticprofile-check@audit-seafile.timer \
    "GridBackup Audit Integrity Check (seafile)" "*-*-01 06:50:00"

# Restore drill: monthly, mid-month to stay clear of retention windows
write_timer /etc/systemd/system/gridbackup-drill.timer \
    "GridBackup Restore Drill" "*-*-15 07:00:00"

echo "  ✓ backup timers written (local 02:00, audit-local 03:00, cloud 04:00, seafile 04:30, gdrive 05:00, audit-seafile 05:30)"
echo "  ✓ check timers written (local weekly Sun 06:00, audit-local weekly Sun 06:15, remotes monthly)"
echo "  ✓ drill timer written (monthly 15th 07:00)"

systemctl daemon-reload

# =============================================================================
# 6. Timer Activation
# =============================================================================
echo ""
echo "--- [6/6] Enabling and activating backup timers..."

enable_timer()  { systemctl enable --now "$1" >/dev/null 2>&1; echo "  ✓ $1 — enabled"; }
disable_timer() { systemctl disable --now "$1" >/dev/null 2>&1 || true; }

enable_timer resticprofile-backup@local.timer
enable_timer resticprofile-check@local.timer
enable_timer gridbackup-drill.timer

if $CLOUD_ENABLED; then
    enable_timer resticprofile-backup@cloud.timer
    enable_timer resticprofile-check@cloud.timer
else
    disable_timer resticprofile-backup@cloud.timer
    disable_timer resticprofile-check@cloud.timer
    echo "  ○ cloud timers disabled (set REMOTE_S3_REPO in .env to opt in)"
fi

if $SEAFILE_ENABLED; then
    enable_timer resticprofile-backup@seafile.timer
    enable_timer resticprofile-check@seafile.timer
else
    disable_timer resticprofile-backup@seafile.timer
    disable_timer resticprofile-check@seafile.timer
    echo "  ○ seafile timers disabled (set ENABLE_SEAFILE=true or SEAFILE_REMOTE in .env to opt in)"
fi

if $GDRIVE_ENABLED; then
    enable_timer resticprofile-backup@gdrive.timer
else
    disable_timer resticprofile-backup@gdrive.timer
    echo "  ○ gdrive timer disabled (set ENABLE_GDRIVE=true or GDRIVE_REMOTE in .env to opt in)"
fi

if $AUDIT_ENABLED; then
    enable_timer resticprofile-backup@audit-local.timer
    enable_timer resticprofile-check@audit-local.timer
else
    disable_timer resticprofile-backup@audit-local.timer
    disable_timer resticprofile-check@audit-local.timer
    echo "  ○ audit-local timers disabled (set ENABLE_AUDIT_BACKUP=true in .env to opt in)"
fi

if $AUDIT_ENABLED && $SEAFILE_ENABLED; then
    enable_timer resticprofile-backup@audit-seafile.timer
    enable_timer resticprofile-check@audit-seafile.timer
else
    disable_timer resticprofile-backup@audit-seafile.timer
    disable_timer resticprofile-check@audit-seafile.timer
    if $AUDIT_ENABLED; then
        echo "  ○ audit-seafile timers disabled (also requires seafile enabled — audit-seafile rides that remote)"
    else
        echo "  ○ audit-seafile timers disabled (set ENABLE_AUDIT_BACKUP=true and enable seafile in .env to opt in)"
    fi
fi

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║   Installation Completed Successfully                            ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""
echo "  Next steps:"
echo ""
echo "  1. Edit /etc/resticprofile/.env and populate all secret values"
echo "     (skip if already done)."
echo ""
echo "  2. Back up now — repositories are initialised automatically:"
echo "       sudo gridbackup backup"
echo ""
echo "  3. Restore anything, any time:"
echo "       sudo gridbackup restore"
echo ""
echo "  Everything else:  sudo gridbackup status | snapshots | check | drill"
echo "  Scheduled runs:   systemctl list-timers --all | grep resticprofile"
echo ""
