# ![GridBackup — Backup and recovery](assets/oscilloscope.svg)

GridBackup runs scheduled local and remote backups directly on the host with [Restic](https://restic.net) and [resticprofile](https://github.com/creativeprojects/resticprofile). The recovery guide covers restoring individual files and rebuilding a machine from scratch.

> [!TIP]
> **New here? Start with [HOWTO.md](HOWTO.md)** — the operator's guide to
> setup, backup, restore, and full disaster recovery, written from a real
> production deployment and a rehearsed bare-metal drill. This README is the
> reference manual.

---

## Table of Contents

1. [Overview](#1-overview)
2. [Architecture](#2-architecture)
3. [Security Model](#3-security-model)
4. [Prerequisites](#4-prerequisites)
5. [Repository Layout](#5-repository-layout)
6. [Quick-Start Guide](#6-quick-start-guide)
7. [Configuration Reference](#7-configuration-reference)
8. [Hook Scripts](#8-hook-scripts)
9. [Database Container Labelling](#9-database-container-labelling)
10. [Systemd Integration](#10-systemd-integration)
11. [Monitoring & Alerting](#11-monitoring--alerting)
12. [Operational Runbook](#12-operational-runbook)
13. [Upgrade Guide](#13-upgrade-guide)
14. [Troubleshooting](#14-troubleshooting)
15. [Uninstallation](#15-uninstallation)
16. [Glossary](#16-glossary)

---

## 1. Overview

GridBackup provides a complete, automated backup solution for production Linux hosts. It runs **natively on the host operating system** — not inside a container — giving it unrestricted access to every file, volume, and configuration artefact on the machine without the security hazards of exposing the Docker socket to a networked process.

**Key capabilities:**

| Capability | Detail |
|---|---|
| Incremental snapshots | Restic content-addressed storage eliminates redundant data |
| Database autodiscovery | Dumps PostgreSQL, MySQL, and MariaDB containers **per database** before snapshotting, with dump validation |
| Multi-destination backup | Local disk (fast recovery) + opt-in remotes: S3-compatible object store (write-only credentials), Seafile via rclone, Google Drive via rclone |
| Automated scheduling | Native systemd timers, serialised host-wide via flock — no overlapping runs |
| Scheduled integrity checks | Weekly data verification (local), monthly structural check (cloud) |
| Resource-bounded | Runs inside systemd cgroup limits (CPU 40%, RAM 2 GB) to protect production workloads |
| Multi-channel alerting | Slack (all events, colour-coded), email (critical only), ntfy.sh (optional) — accurate failure detection |
| Uptime monitoring | Healthchecks.io heartbeats — one check per profile |
| Prometheus metrics | node_exporter textfile metrics per profile (opt-in) |
| Checksum-verified installs | Binaries verified against published SHA256 manifests |
| Idempotent installation | Safe to re-run `install.sh` after any configuration change |
| Interactive disaster recovery | Guided `agent-restore` wizard with dry-run, container isolation, safety checkpointing, and three-mode DB conflict resolution |
| Automated restore drills | `agent-restore --drill` verifies restorability non-interactively |

---

## 2. Architecture

```
+------------------------------------------------------------------------+
|                            HOST OPERATING SYSTEM                       |
|                                                                        |
|   +-----------------------+                    +-------------------+   |
|   |   Systemd Engine      |                    |  Docker Engine    |   |
|   |  (Timers & Services)  |                    | (Client Stacks)   |   |
|   +-----------+-----------+                    +---------+---------+   |
|               | (Triggers, flock-serialised)             |             |
|               v                                          | (Queries)   |
|   +-----------+-----------+                              |             |
|   |     resticprofile     +------------------------------+             |
|   |   Execution Engine    |                                            |
|   +-----+-----------+-----+                                            |
|         |           |                                                  |
| (Hooks) |           | (Direct File Reads)                              |
|         v           v                                                  |
|  +------+--+    +---+---------------------+                            |
|  | Bash    |    | /var/lib/docker/volumes |                            |
|  | Hooks   |    | /etc, /opt, etc.        |                            |
|  +---------+    +-------------------------+                            |
|                                                                        |
+-----------------------------------+------------------------------------+
                                    |
                                    | (Secure Uploads via TLS,
                                    |  WRITE-ONLY credentials)
                                    v
                 +------------------+------------------+
                 |            REMOTE STORAGE           |
                 |  (S3 / Wasabi Object-Locked Repo)   |
                 +-------------------------------------+
```

### Execution flow per backup run

1. **systemd timer** fires and starts `resticprofile-backup@{profile}.service`; `flock` guarantees only one GridBackup job runs at a time host-wide
2. **resticprofile** reads `profiles.yaml` and loads `.env` (via both systemd `EnvironmentFile` and the profile's `env-file`)
3. **`pre-backup.sh`** (backup-scoped `run-before` hook) runs:
   - Checks free disk space (percentage **and** absolute GB floor) on the staging and repository filesystems
   - Wipes and re-creates the staging directory
   - Dumps every labelled database container **per database**, validates each dump
   - Warns about unlabelled database lookalikes and nested mounts that `one-file-system` would skip
4. **restic backup** snapshots the declared source paths (volumes, `/opt`, `/etc`, staging dir)
5. **restic forget + prune** applies the retention policy (local profile only — see [Security Model](#3-security-model))
6. **`post-backup.sh success|failure`** runs:
   - Pings the profile's Healthchecks.io check (or `/fail`)
   - Sends a push notification via ntfy.sh
   - Writes Prometheus textfile metrics (if configured)
7. **`post-backup.sh finally`** always wipes the staging directory, success or failure

> [!IMPORTANT]
> Hook scripts are scoped to the **backup command only** (declared inside the
> `backup:` section of `profiles.yaml`). Read-only operations — `snapshots`,
> `check`, `restore`, `mount` — never re-dump databases or touch staging.

---

## 3. Security Model

| Threat Vector | Mitigation |
|---|---|
| Container escape | Agent runs on bare metal; no elevated container privileges needed |
| Docker socket exposure | Agent calls `docker` CLI as root on the host; socket never shared into any container |
| Credential exfiltration | `.env` is stored at `chmod 600` under `/etc/resticprofile/`; readable only by root |
| **Ransomware / stolen host credentials** | The cloud repository is written with **write-only S3 credentials** — the host can add snapshots but can never delete or overwrite them. Retention for the cloud repo is an admin-side task run from a trusted machine with a separate privileged key (see [runbook](#admin-side-cloud-retention)) |
| Supply-chain tampering | `install.sh` verifies restic/resticprofile downloads against the projects' published SHA256 manifests before installing |
| Database credentials | MySQL/MariaDB root passwords are read from **inside** each container's environment — never stored in the host `.env` |
| Resource exhaustion | systemd cgroup enforces `MemoryMax=2G` and `CPUQuota=40%` per backup job |
| Concurrent-run corruption | All GridBackup jobs share a host-wide `flock`; the cloud run can never race the local run's staging directory |
| Filesystem inconsistency | `--one-file-system` prevents cross-mount traversal (nested mounts are detected and alerted); DB dumps are transactional (`pg_dump` / `mysqldump --single-transaction`) |

> [!CAUTION]
> The `/etc/resticprofile/.env` file contains your S3 credentials and restic repository password. **Never commit this file to version control.** The `.env.template` is the only file that should be committed.

### Provisioning the write-only cloud key

Create **two** S3 credentials for the backup bucket:

1. **Host key** (goes in `.env`): allow `s3:PutObject`, `s3:GetObject`, `s3:ListBucket` — deny/omit `s3:DeleteObject`. Restic can back up and restore with this key but never delete packs.
2. **Admin key** (kept off-host): full permissions; used only for the scheduled retention task from a trusted machine.

Example policy fragment for the host key:

```json
{
  "Effect": "Allow",
  "Action": ["s3:PutObject", "s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"],
  "Resource": ["arn:aws:s3:::YOUR-BUCKET", "arn:aws:s3:::YOUR-BUCKET/*"]
}
```

Combine with S3 Object Lock (compliance mode) for defence in depth.

---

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
| Wasabi / AWS S3 | Remote write-only backup repository | https://wasabi.com |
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
├── README.md                        # This document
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
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | with S3 | **Write-only** S3 credentials (see [Security Model](#3-security-model)) |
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
| `cloud` | `${REMOTE_S3_REPO}` | **None on host** — admin-side task | Opt-in; write-only credentials; structural check monthly |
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

---

## 8. Hook Scripts

### `pre-backup.sh`

**Triggered by:** `backup.run-before` in `profiles.yaml`

1. **Disk gate** — checks the filesystems hosting `TEMPORARY_DUMP_DIR` **and** `LOCAL_REPO_PATH` against both `MIN_FREE_DISK_PERCENT` and `MIN_FREE_DISK_GB`
2. **Staging reset** — staging dir deleted and re-created with mode `700`
3. **Label-first DB discovery** — every container with a `backup.db` label is dumped by its label (custom images included); unlabelled containers that merely *look* like databases only trigger alerts
4. **Per-database dumps** with validation (non-empty + engine completion marker):

| File in staging | Content |
|---|---|
| `<container>__globals.pg.sql` | PostgreSQL roles/tablespaces (`pg_dumpall --globals-only`) |
| `<container>__<db>.pg.sql` | One PostgreSQL database (`pg_dump`, database-agnostic) |
| `<container>__<db>.mysql.sql` | One MySQL/MariaDB database (`mysqldump --single-transaction --routines --triggers --events`) |

5. **Mount-boundary guard** — alerts when filesystems are mounted below a backup source (skipped by `one-file-system`)

**Exit codes:** `0` OK · `1` disk space · `2` PostgreSQL dump failure · `3` MySQL/MariaDB dump failure

### `post-backup.sh`

**Triggered by:** `backup.run-after` (`success`), `backup.run-after-fail` (`failure`), `backup.run-finally` (`finally`)

| Argument | Behaviour |
|---|---|
| `success` | Ping per-profile healthcheck, write success metric, send ✅ notification with snapshot ID + agent version |
| `failure` | Ping `<healthcheck>/fail`, write failure metric, send priority-5 🔥 notification with the real `ERROR_EXIT_CODE` / `ERROR_MESSAGE` from resticprofile |
| `finally` | Always wipe the staging directory |

> [!NOTE]
> Notification failures are **non-fatal** (`|| true`): a broken webhook never
> flips a backup's recorded outcome.

### `restore.sh` — The Recovery Engine

**Global alias:** `sudo agent-restore` (symlinked by the installer)

| Mode | Purpose |
|---|---|
| *(none)* | Interactive recovery wizard |
| `--file <dump.sql>` | Direct SQL dump restoration into a running container |
| `--drill` | Non-interactive restore verification (for timers/CI) |

#### Wizard flow

| Step | What happens |
|---|---|
| 1 — Profile | `local` or `cloud` |
| 2 — Snapshot | Listed, then **validated** against the repository (`latest` or hex ID) |
| 3 — Target path | Live system paths (`/`, `/etc`, `/usr`, `/opt`, `/var`) require typing `I UNDERSTAND` |
| 4 — Dry-run gate | Optional `--dry-run` listing before any disk writes |
| 5 — Container isolation | Optionally stop all running containers; they are **always restarted on exit** (trap-guaranteed), even if the restore crashes |
| 6 — Safety checkpoint | Sensitive targets trigger a local snapshot tagged `pre-restore-checkpoint` before anything is written |
| 7 — Restore | `resticprofile restore` with the selected parameters |
| 8 — DB reinsertion | Discovers per-database dumps in the restored tree and reinserts them |

#### Database conflict resolution

| Mode | Behaviour | When to use |
|---|---|---|
| `TIMESTAMP_COPY` **(default)** | Imports each dump into `<db>_restored_<YYYYMMDD_HHMMSS>` — live data is never touched | Always the safest choice; inspect, then promote manually |
| `OVERWRITE` | Drops and re-creates each database from the dump. Requires typing `OVERWRITE` | Only when the live database is corrupt or the snapshot is authoritative |
| `SKIP` | Restores flat files only | Database state is healthy |

> [!CAUTION]
> Full-cluster dumps (legacy `pg_dumpall` / `--all-databases` files) contain
> `CREATE DATABASE` / `\connect` statements that escape into live databases.
> The engine **refuses** them in `TIMESTAMP_COPY` mode — they can only be
> replayed under `OVERWRITE` with explicit confirmation.

**Exit codes:** `0` OK · `1` privileges/binary missing · `2` invalid input · `3` restore failed · `4` reinsertion errors

---

## 9. Database Container Labelling

The agent dumps databases via Docker container labels. **Label every database container** with `backup.db`:

| Label | Behaviour |
|---|---|
| `backup.db=postgres` | Per-database `pg_dump` + globals |
| `backup.db=mysql` / `backup.db=mariadb` | Per-database `mysqldump --single-transaction` |
| `backup.db=skip` | Silences the "unprotected database" warning — no dump taken |

```yaml
# docker-compose.yml
services:
  db:
    image: postgres:16
    volumes:
      - postgres_data:/var/lib/postgresql/data
    labels:
      backup.db: "postgres"          # ← Required for autodiscovery

  cache:
    image: redis:7
    labels:
      backup.db: "skip"              # ← Redis persists via its volume
```

> [!WARNING]
> An unlabelled container whose image looks like a database triggers a
> stderr warning **and** a high-priority ntfy.sh alert on every run. An
> unlabelled database is likely an oversight and is never silently skipped.

---

## 10. Systemd Integration

### Unit files

| File | Purpose | Schedule |
|---|---|---|
| `resticprofile-backup@.service` | Backup template (flock-serialised) | — |
| `resticprofile-backup@local.timer` | Local backup | Daily 02:00 |
| `resticprofile-backup@cloud.timer` | S3 upload (opt-in) | Daily 04:00 |
| `resticprofile-backup@seafile.timer` | Seafile upload (opt-in) | Daily 04:30 |
| `resticprofile-backup@gdrive.timer` | Google Drive upload (opt-in) | Daily 05:00 |
| `resticprofile-backup@audit-local.timer` | Audit dataset, local (opt-in) | Daily 03:00 |
| `resticprofile-backup@audit-seafile.timer` | Audit dataset, Seafile (opt-in) | Daily 05:30 |
| `resticprofile-check@.service` | Integrity-check template | — |
| `resticprofile-check@local.timer` | 5% read-data verification | Weekly Sun 06:00 |
| `resticprofile-check@cloud.timer` | Structural check (opt-in) | Monthly 1st 06:30 |
| `resticprofile-check@seafile.timer` | Structural check (opt-in) | Monthly 1st 06:45 |
| `resticprofile-check@audit-local.timer` | Structural check (opt-in) | Weekly Sun 06:15 |
| `resticprofile-check@audit-seafile.timer` | Structural check (opt-in) | Monthly 1st 06:50 |

All jobs run under `MemoryMax=2G`, `CPUQuota=40%`, and share the
`/run/gridbackup.lock` flock — a long local run simply delays the cloud run
instead of racing it.

### Useful commands

```bash
systemctl list-timers --all | grep resticprofile
systemctl cat resticprofile-backup@local.service
systemctl disable --now resticprofile-backup@cloud.timer   # pause a profile
```

---

## 11. Monitoring & Alerting

### Healthchecks.io

Create **one check per profile** (period `24h`, grace `2h`) plus one for the
restore drill, and set the ping URLs in `.env`:

```
HEALTHCHECKS_IO_URL_LOCAL / _CLOUD / _GDRIVE / _DRILL
```

The shared `HEALTHCHECKS_IO_URL` is used as fallback for any profile without
its own check. The agent pings the check on success and `<url>/fail` on failure.

### Alert channels (Slack / email / ntfy)

All alerts flow through `scripts/notify.sh` with a severity level and fan out
to every configured channel:

| Event | Level | Slack | Email | ntfy |
|---|---|---|---|---|
| Backup success (snapshot ID + agent version) | info | ✅ green | — | `default` |
| Unlabelled database / nested mounts | warn | ⚠ yellow | — | `high` |
| Backup failure (real exit code + error) | critical | 🔥 red | ✉ | `max (5)` |
| Restore drill failure | critical | 🔥 red | ✉ | `max (5)` |

Configure `SLACK_WEBHOOK_URL` (incoming webhook), `SMTP_URL`/`EMAIL_TO` (+
credentials) for critical email, and/or `NOTIFY_WEBHOOK_URL` for ntfy — see
[HOWTO §5](HOWTO.md#5-monitoring--know-when-it-breaks). Channel failures are
always non-fatal to the backup itself.

### Prometheus (optional)

Set `NODE_EXPORTER_TEXTFILE_DIR` (or create the default
`/var/lib/node_exporter/textfile_collector`) and each run writes:

```
gridbackup_last_run_timestamp_seconds{profile="local"} 1767846000
gridbackup_last_run_success{profile="local"} 1
```

Alert on `time() - gridbackup_last_run_timestamp_seconds > 90000` or
`gridbackup_last_run_success == 0`.

---

## 12. Operational Runbook

Day-to-day operations are covered by the unified CLI (`gridbackup backup`,
`gridbackup restore`, `gridbackup status`, …). The commands below are the
lower-level equivalents for advanced use.

### Trigger a manual backup

```bash
sudo gridbackup backup            # all enabled profiles, auto-init included
sudo gridbackup backup local      # one profile
# systemd equivalent:
systemctl start resticprofile-backup@local.service
```

### View logs

```bash
journalctl -u resticprofile-backup@local.service -f
journalctl -u "resticprofile-backup@*.service" --since yesterday
```

### List snapshots

```bash
gridbackup rp --name local snapshots
```

### Browse a snapshot

```bash
mkdir -p /mnt/restic-recovery
gridbackup rp --name local mount /mnt/restic-recovery
ls -la /mnt/restic-recovery/snapshots/latest/
umount /mnt/restic-recovery
```

### Restore

```bash
# Guided wizard (recommended)
sudo agent-restore

# Direct SQL dump reinsertion
sudo agent-restore --file /path/to/container__mydb.pg.sql

# Scripted filesystem restore
gridbackup rp --name local \
              restore latest --target /var/tmp/restore_stage
```

### Verify backup integrity

Scheduled automatically (weekly local, monthly cloud). Manual runs:

```bash
gridbackup rp --name local check
gridbackup rp --name local check --read-data-subset=10%
```

### Run a restore drill

```bash
sudo agent-restore --drill
```

Restores the latest local snapshot to scratch, verifies content exists, and
test-imports a discovered PostgreSQL dump into a throwaway container. Pings
`HEALTHCHECKS_IO_URL_DRILL`. Schedule it monthly for continuous restore
assurance.

### Re-run discover after changes

```bash
sudo gridbackup discover
```

Not just a pre-install tool — re-run it any time the host's workload
changes (new containers, a new native database, a growing data directory)
to catch coverage gaps before they become a real restore surprise.

### Admin-side cloud retention

The host's write-only key cannot prune the cloud repository — run retention
from a **trusted admin machine** with the privileged key:

```bash
export AWS_ACCESS_KEY_ID=<admin-key> AWS_SECRET_ACCESS_KEY=<admin-secret>
export RESTIC_PASSWORD=<repo-password>
restic --repo s3:s3.us-east-1.wasabisys.com/my-bucket \
       forget --keep-daily 7 --keep-weekly 4 --keep-monthly 2 --prune
```

Schedule this monthly (cron/CI on the admin machine). If the bucket uses
Object Lock in compliance mode, set the lock retention shorter than your
prune horizon.

---

## 13. Upgrade Guide

### Upgrading restic or resticprofile

Bump the pinned versions at the top of `install.sh` and re-run it — the
installer checksum-verifies the new binaries and upgrades in place:

```bash
RESTIC_VERSION="0.17.0"
RESTICPROFILE_VERSION="0.31.0"
```

```bash
sudo ./install.sh
```

### Updating configuration

After editing any file in `config/`, re-run the installer to sync changes to
`/etc/resticprofile/`. The installer never overwrites an existing `.env` and
never touches repository data.

---

## 14. Troubleshooting

### `install.sh` fails: missing system primitive

```bash
apt-get install -y bzip2        # Debian / Ubuntu
dnf install -y bzip2            # RHEL / Fedora
```

### `install.sh` fails: checksum verification FAILED

The download was corrupted or tampered with. Re-run; if it persists, verify
your network path (proxy/TLS interception) before trusting the host.

### Backup aborts: storage below threshold

1. Prune local snapshots: `resticprofile --name local forget --prune`
2. Clear old Docker images: `docker image prune -a`
3. Only as a last resort, lower `MIN_FREE_DISK_PERCENT` / `MIN_FREE_DISK_GB`

### Database dump fails or times out

- Increase `MAX_DB_DUMP_DURATION_MINUTES` for very large databases
- Check container health: `docker ps`, `docker logs <container>`
- "Dump validation failed" means the dump was empty or truncated — treat as
  a real failure, not noise

### Notifications not arriving

```bash
curl -d "test" "${NOTIFY_WEBHOOK_URL}"
curl -I https://ntfy.sh
```

Failed backups showing as successes was a defect in versions before the
telemetry rewrite — upgrade the agent if you see it.

### Restic `repo already exists` on `init`

The repository was previously initialised — proceed to running a backup.

### Cloud prune fails with access denied

Expected: the host key is write-only. Run retention from the admin machine
(see [runbook](#admin-side-cloud-retention)).

---

## 15. Uninstallation

```bash
sudo ./uninstall.sh          # keeps /etc/resticprofile/.env and logs
sudo ./uninstall.sh --purge  # removes secrets and logs too
```

The uninstaller discovers and removes **all** GridBackup timers (including
gdrive and the check timers), unit files, the logrotate policy, and staging
directories. Binaries and backup repositories are always preserved — your
snapshots stay restorable.

---

## 16. Glossary

| Term | Definition |
|---|---|
| **Restic** | Fast, secure, deduplicated backup program with content-addressed storage |
| **resticprofile** | YAML orchestration wrapper around restic (profiles, hooks, scheduling) |
| **Snapshot** | Immutable point-in-time copy identified by a unique hash |
| **Repository** | Encrypted, deduplicated store of backup data; one per destination |
| **Retention policy** | Rules for how many snapshots to keep before pruning |
| **Prune** | Removal of pack files no longer referenced by any kept snapshot |
| **Write-only key** | S3 credential that can add objects but never delete them — the host's ransomware guard |
| **Object Lock (WORM)** | S3 feature preventing deletion/overwrite for a retention period |
| **pg_dump / pg_dumpall --globals-only** | Per-database dump + cluster-wide roles, together restorable without cross-database escapes |
| **mysqldump --single-transaction** | Consistent InnoDB dump without table locks |
| **agent-restore** | Global alias for the Recovery Engine (`restore.sh`) |
| **TIMESTAMP_COPY** | Conflict mode importing dumps into `<db>_restored_<ts>`, never touching live data |
| **OVERWRITE** | Conflict mode replacing live databases — requires typed confirmation |
| **Restore drill** | Scheduled non-interactive proof that backups actually restore |
| **flock** | Host-wide lock serialising all GridBackup jobs |
| **Healthchecks.io** | Dead-man's-switch monitoring: alerts when an expected ping never arrives |
| **ntfy.sh** | Push notifications via simple HTTP POST |

---

*Maintained by the infrastructure team. For issues, open a ticket or check the systemd journal first.*
