[GridBackup](../README.md) / [Operator guide](../HOWTO.md)

# Setup and configuration

[Design and security](design.md) · **Setup and configuration** · [Operations and recovery](operations.md) · [Maintenance and troubleshooting](maintenance.md)

- [4. Prerequisites](#4-prerequisites)
- [5. Repository Layout](#5-repository-layout)
- [6. Quick-Start Guide](#6-quick-start-guide)
- [7. Configuration Reference](#7-configuration-reference)

## 4. Prerequisites

### Host requirements

| Requirement | Minimum |
|---|---|
| OS | Any systemd-based Linux (Ubuntu 22.04+, Debian 12+, RHEL 9+) |
| Architecture | x86_64 (`amd64`) or ARM64 — auto-detected by the installer |
| RAM | 512 MB free during backup window |
| Disk | Enough local free space for database dumps (`MIN_FREE_DISK_PERCENT` / `MIN_FREE_DISK_GB`) |

### Required host tools (auto-installed by the installer when missing)

```
curl  jq  docker  sed  grep  awk  bzip2  gzip  flock  sha256sum  tar
findmnt  hostname  rclone  logrotate  openssl  fuse3  rsync  ca-certificates
```

The installer detects apt/dnf/yum and installs anything missing — a bare
minimal Debian/RHEL image becomes fully operational in one run. The only
hard prerequisite that cannot be auto-installed is **systemd** itself
(checked explicitly with a clear error).

### External accounts

| Service | Purpose | URL |
|---|---|---|
| Wasabi / AWS S3 | Remote backup repository with separate retention credentials | https://wasabi.com |
| Healthchecks.io | Heartbeat uptime monitoring (one check per profile recommended) | https://healthchecks.io |
| ntfy.sh | Push notification channel | https://ntfy.sh |
| Google Drive (optional) | Third backup destination via rclone | https://drive.google.com |

---

## 5. Repository Layout

```text
GridBackup/
├── install.sh                       # Idempotent, checksum-verifying installer
├── uninstall.sh                     # Headless uninstaller (--purge for full removal)
├── .env.template                    # Client configuration blueprint
├── README.md                        # Overview and documentation links
├── GOOGLE_DRIVE_SETUP.md            # Opt-in Google Drive destination guide
├── ProjectSpec.md                   # Historical design document
└── config/
    ├── profiles.yaml                # resticprofile orchestration blueprint
    ├── excludes                     # Global exclusion patterns
    └── scripts/
        ├── pre-backup.sh            # Pre-flight checks, per-DB dumps, validation
        ├── post-backup.sh           # Telemetry: healthchecks, ntfy, metrics, cleanup
        ├── restore.sh               # Recovery Engine (wizard / --file / --drill)
        ├── discover.sh              # Read-only host inventory / pre-flight report
        └── lib-common.sh            # Shared constants (pre-backup.sh + discover.sh)
```

After installation, the agent's runtime configuration lives at:

```text
/etc/resticprofile/
├── .env                             # Populated secrets (chmod 600, root-only)
├── profiles.yaml
├── excludes
└── scripts/
    ├── pre-backup.sh
    ├── post-backup.sh
    └── restore.sh                   # Symlinked to /usr/local/bin/agent-restore

/var/log/gridbackup/                 # Recovery engine log (logrotate-managed)
```

---

## 6. Quick-Start Guide

> [!IMPORTANT]
> All commands must be run as **root** (or via `sudo`). The installer will exit if run without privileges.

### Step 1 — Clone the repository

```bash
git clone https://github.com/a-defaultt/GridBackup.git
cd GridBackup
```

### Step 2 — Discover your host (optional, recommended)

```bash
sudo bash config/scripts/discover.sh
```

Runs entirely read-only, before anything is configured: reports databases
(Docker-labelled and native), disk/mount layout, existing cron/backup tools,
and — most usefully — directories that look significant but aren't covered
by the default source list. Use its findings to inform Step 3.

### Step 3 — Create your `.env` file

```bash
cp .env.template .env
nano .env        # populate every REPLACE_WITH_* value
```

### Step 4 — Run the installer

```bash
sudo ./install.sh
```

The installer will:
- Validate host dependencies and auto-detect the architecture
- Download, **checksum-verify**, and install `restic` + `resticprofile` (upgrading in place when pinned versions change)
- Deploy config files to `/etc/resticprofile/`
- Generate systemd backup + integrity-check units and enable the timers
- Enable the gdrive timer only if you opted in via `.env`

### Step 5 — Back up

```bash
sudo gridbackup backup
```

That's it. Repositories are **initialised automatically on first use** — no
separate init step. Every enabled profile (local + configured remotes) is
backed up in sequence, serialised behind the same lock as the scheduled runs.

### Restoring is one command too

```bash
sudo gridbackup restore                              # guided wizard
sudo gridbackup restore --file /path/to/db.pg.sql    # direct SQL reinsertion
sudo gridbackup drill                                # prove restorability
```

### The full CLI

| Command | Purpose |
|---|---|
| `gridbackup backup [profile]` | Back up now (default: all enabled profiles; auto-init) |
| `gridbackup restore [...]` | Recovery wizard / `--file` / `--drill` |
| `gridbackup snapshots [profile]` | List snapshots |
| `gridbackup check [profile]` | Verify repository integrity |
| `gridbackup drill` | Non-interactive restore verification |
| `gridbackup discover` | Read-only host inventory / pre-flight report |
| `gridbackup status` | Enabled profiles, timers, snapshot counts, last runs |
| `gridbackup version` | Agent version |

---

## 7. Configuration Reference

### `.env` — Environment Variables

Lives at `/etc/resticprofile/.env` on the host (mode `600`).

| Variable | Required | Description |
|---|---|---|
| `CLIENT_NAME` | ✓ | Human-readable client identifier used in notification titles |
| `HOST_IDENTIFIER` | ✓ | Hostname or role label included in alert messages |
| `RESTIC_PASSWORD` | ✓ | Encryption passphrase for all restic repositories. Generate with `openssl rand -base64 48` |
| `LOCAL_REPO_PATH` | ✓ | Absolute filesystem path for the local restic repository |
| `REMOTE_S3_REPO` | opt-in | Full restic S3 URI; leave empty to disable the cloud timers |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | with S3 | Restricted S3 credentials (see [Security Model](design.md#3-security-model)) |
| `ENABLE_SEAFILE` / `SEAFILE_REMOTE` / `SEAFILE_PATH` | opt-in | Seafile destination via rclone (see [Seafile remote setup](#seafile-remote-setup)) |
| `HEALTHCHECKS_IO_URL` | ✓ | Fallback Healthchecks.io ping URL |
| `HEALTHCHECKS_IO_URL_LOCAL` / `_CLOUD` / `_SEAFILE` / `_GDRIVE` | recommended | Per-profile ping URLs — without them, one profile's success ping can mask another profile dying |
| `HEALTHCHECKS_IO_URL_DRILL` | optional | Pinged by `agent-restore --drill` |
| `NOTIFY_WEBHOOK_URL` | ✓ | ntfy.sh topic URL |
| `MAX_DB_DUMP_DURATION_MINUTES` | ✓ | Timeout per database dump before the backup aborts (default `20`) |
| `MIN_FREE_DISK_PERCENT` | ✓ | Minimum free-space percentage on staging/repo filesystems (default `15`) |
| `MIN_FREE_DISK_GB` | optional | Absolute free-space floor in GB (default `5`) |
| `TEMPORARY_DUMP_DIR` | ✓ | Staging directory for database dumps (default `/var/tmp/backup_stage`) |
| `ENABLE_GDRIVE` | optional | `true` enables the gdrive timer; explicit `false` always disables it |
| `GDRIVE_REMOTE` / `GDRIVE_PATH` | optional | rclone remote name and Drive folder for the gdrive profile |
| `ENABLE_AUDIT_BACKUP` | optional | `true` enables the independently-scheduled audit-local/audit-seafile secondary dataset (see [Audit backup setup](#audit-backup-secondary-dataset-setup)) |
| `NODE_EXPORTER_TEXTFILE_DIR` | optional | Prometheus textfile collector directory for metrics |

> [!TIP]
> Store the restic password in a password manager immediately — **a lost restic password means permanent data loss**.

### `config/profiles.yaml` — Backup Profiles

| Profile | Repository | Retention | Notes |
|---|---|---|---|
| `base` | — (abstract) | — | Declares sources, excludes, `env-file`, and the backup-scoped hooks |
| `local` | `local:${LOCAL_REPO_PATH}` | 14 daily / 4 weekly / 12 monthly, prune after backup | 5% read-data integrity check (scheduled weekly) |
| `cloud` | `${REMOTE_S3_REPO}` | **None on host** — admin-side task | Opt-in; restricted host credentials; structural check monthly |
| `seafile` | `rclone:${SEAFILE_REMOTE}:${SEAFILE_PATH}` | 7 daily / 4 weekly / 2 monthly | Opt-in; enable library history (≥90 days) server-side as the deletion-recovery net |
| `gdrive` | `rclone:${GDRIVE_REMOTE}:${GDRIVE_PATH}` | 7 daily / 4 weekly / 2 monthly | Opt-in via `.env` |
| `audit-local` | `local:${LOCAL_REPO_PATH}` | 90 daily / 24 monthly | Opt-in secondary dataset (`ENABLE_AUDIT_BACKUP`); independent schedule from the profiles above |
| `audit-seafile` | `rclone:${SEAFILE_REMOTE}:${SEAFILE_PATH}-audit` | 90 daily / 24 monthly | Opt-in; also requires seafile enabled |

All remote profiles are **opt-in**: the installer only enables a remote's
timers when its variables are set in `.env`.

#### Seafile remote setup

```bash
sudo rclone config        # as root — the agent reads /root/.config/rclone/
#   n) New remote  ->  name: seafile  ->  type: seafile
#   url: https://your-seafile-server.example.com
#   user/password: the backup account credentials
#   library: dedicated backup library (unencrypted; restic encrypts client-side)
sudo rclone lsd seafile:  # verify connectivity
```

Then set `ENABLE_SEAFILE="true"`, `SEAFILE_REMOTE="seafile"`, and
`SEAFILE_PATH` in `.env`, re-run `sudo ./install.sh`, and initialise:

```bash
gridbackup rp --name seafile init
```

> [!TIP]
> In Seafile, enable **library history retention (≥90 days)** for the backup
> library. rclone credentials cannot be made write-only, so the library's
> version history is what lets you recover the repository if the account is
> compromised or the repo is deleted by mistake.

#### Audit backup (secondary dataset) setup

`audit-local`/`audit-seafile` are a **second, independent backup task** —
their own schedule (03:00/05:30, vs. the main system backup's 02:00/04:30)
and their own retention (90 daily / 24 monthly by default), so bulky
compliance/security data doesn't share the main dataset's short retention
window or crowd its snapshot listing. Shipped pre-configured for a Wazuh SIEM
manager's alert history and search index (`base-audit` in `profiles.yaml`);
customize both the `source:` list and the `keep-daily`/`keep-monthly`
integers directly in `profiles.yaml` for your environment — resticprofile
does not expand `${VAR}` references inside numeric fields, so retention here
is not `.env`-configurable, unlike everything else in this table.

Enable with `ENABLE_AUDIT_BACKUP="true"` in `.env`, re-run
`sudo ./install.sh`, then initialise:

```bash
gridbackup rp --name audit-local init
gridbackup rp --name audit-seafile init   # only if seafile is also enabled
```

The `global` block sets `ionice-class: 2 / ionice-level: 6` and `nice: 10` so backup I/O never starves production workloads.

### `config/excludes` — Exclusion Patterns

| Pattern | Reason |
|---|---|
| `/proc/*`, `/sys/*`, `/dev/*`, `/run/*` | Virtual kernel filesystems |
| `/tmp/*`, `/var/tmp/backup_stage/*` | Transient data; staging is snapshotted via its declared source path |
| `**/.cache`, `**/Cache`, `**/caches` | Application caches |
| `**/node_modules`, `**/bower_components` | Dependency trees — restored from lockfiles |
| `/var/lib/docker/overlay2/*`, `/var/lib/docker/containers/*` | Container layer/runtime data — volumes are backed up instead |

[Back to GridBackup](../README.md)
