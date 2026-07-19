# GridBackup — The Complete How-To

A practical, step-by-step guide to setting up, backing up, and restoring with
GridBackup. Everything in this document has been executed for real — including
a full bare-metal recovery of a production server. The [README](README.md) is
the reference manual; this is the operator's guide.

**The short version:**

```bash
sudo ./install.sh        # once per server
sudo gridbackup backup   # protect everything, now
sudo gridbackup restore  # get anything back, guided
```

---

## Table of Contents

1. [How GridBackup Protects a Server](#1-how-gridbackup-protects-a-server)
2. [Setup — From Blank Server to Protected](#2-setup--from-blank-server-to-protected)
3. [Configuring Remote Destinations](#3-configuring-remote-destinations)
4. [Backing Up](#4-backing-up)
5. [Monitoring — Know When It Breaks](#5-monitoring--know-when-it-breaks)
6. [Restoring](#6-restoring)
7. [Full Disaster Recovery — Rebuilding a Dead Server](#7-full-disaster-recovery--rebuilding-a-dead-server)
8. [Maintenance](#8-maintenance)
9. [Troubleshooting — Field-Tested](#9-troubleshooting--field-tested)

---

## 1. How GridBackup Protects a Server

Every backup run:

1. **Checks safety gates** — enough free disk on the staging and repository
   filesystems (percentage + absolute GB floor)
2. **Dumps databases per-database** — every Docker container labelled
   `backup.db=postgres|mysql|mariadb` is dumped one database at a time, each
   dump validated for completeness
3. **Snapshots the filesystem** — Docker volumes (`/var/lib/docker/volumes`),
   applications (`/opt`), system config (`/etc`), and the database dumps —
   encrypted, deduplicated, compressed (restic)
4. **Applies retention** and **reports the outcome** — healthcheck ping, push
   notification, Prometheus metric

This happens automatically on systemd timers:

| When | What |
|---|---|
| Daily 02:00 | Backup to the **local** repository (fast restores) |
| Daily 04:00 / 04:30 / 05:00 | Upload to **cloud** (S3) / **seafile** / **gdrive** — whichever you enabled |
| Weekly Sun 06:00 | Integrity check of the local repository (reads 5% of data) |
| Monthly 1st | Structural checks of the remote repositories |
| Monthly 15th 07:00 | **Automated restore drill** — proves backups actually restore |

All jobs share one host-wide lock, so runs never collide. Everything is
encrypted **before** it leaves the server; remote storage only ever sees
opaque blobs.

### The two things you must never lose

1. **`RESTIC_PASSWORD`** — the encryption key. Losing it means every backup
   everywhere becomes permanently unreadable. Store it in a password manager
   the moment you generate it.
2. **Access to a remote copy** (Seafile/Drive/S3 credentials) — so a dead
   server doesn't take its only backups with it.

With those two things, a destroyed server is an inconvenience, not a disaster.

---

## 2. Setup — From Blank Server to Protected

### 2.1 Requirements

- A systemd-based Linux (Debian 12+, Ubuntu 22.04+, RHEL 9+ — bare metal, VM,
  or LXC), with root access
- Docker if you run containers you want protected (the installer can install
  it too)
- That's it. The installer auto-installs everything else (`curl`, `jq`,
  `rclone`, `restic`, …) via apt/dnf/yum.

### 2.2 Get the code

```bash
git clone https://github.com/a-defaultt/GridBackup.git && cd GridBackup
# no git? use: curl -L https://github.com/a-defaultt/GridBackup/archive/refs/heads/main.tar.gz | tar xz
```

### 2.3 Discover your host (recommended)

Before writing `.env`, find out what's actually running on this server —
databases (Docker-labelled and native), disk/mount layout, existing cron
jobs or other backup tools, and directories not covered by the default
source list:

```bash
sudo bash config/scripts/discover.sh
```

Entirely read-only; nothing is modified. Its findings — an unlabelled
database container, a native MySQL install, a large `/home` directory —
directly inform how you fill in `.env` and whether you need to customize
`config/profiles.yaml`'s source lists below.

### 2.4 Create your configuration

```bash
cp .env.template .env
nano .env
```

The values that matter, in order of importance:

| Variable | What to put there |
|---|---|
| `RESTIC_PASSWORD` | Generate: `openssl rand -base64 48`. **Save it in your password manager BEFORE continuing.** |
| `LOCAL_REPO_PATH` | Where local snapshots live, e.g. `/var/backups/gridbackup/local-restic-repo`. A separate disk is ideal; the same disk is acceptable (the remote copy covers disk loss). |
| `CLIENT_NAME` / `HOST_IDENTIFIER` | Names used in alert messages, e.g. `Shopy-Science` / `cti-prod` |
| `NOTIFY_WEBHOOK_URL` | ntfy.sh topic for push alerts — see [Monitoring](#5-monitoring--know-when-it-breaks) |
| `HEALTHCHECKS_IO_URL` (+ per-profile) | Dead-man's-switch pings — see [Monitoring](#5-monitoring--know-when-it-breaks) |
| Remote destination variables | See [next section](#3-configuring-remote-destinations) — enable at least one! |

Leave `MAX_DB_DUMP_DURATION_MINUTES`, `MIN_FREE_DISK_PERCENT`,
`MIN_FREE_DISK_GB`, `TEMPORARY_DUMP_DIR` at their defaults unless you have a
reason not to.

### 2.5 Label your database containers

GridBackup only dumps databases that are **explicitly labelled** — an
unlabelled database triggers alerts until you decide:

```yaml
# docker-compose.yml of YOUR application
services:
  db:
    image: postgres:16
    labels:
      backup.db: "postgres"     # dump this, per-database
  cache:
    image: redis:7
    labels:
      backup.db: "skip"         # volume backup is enough; silence the warning
```

Supported: `postgres`, `mysql`, `mariadb`, `skip`. Database credentials are
read from inside each container — nothing goes in `.env`.

### 2.6 Install

```bash
sudo ./install.sh
```

Idempotent — re-run it any time (after editing `.env`, after `git pull`,
after changing `config/`). It installs dependencies, verifies binaries against
published SHA256 checksums, deploys config to `/etc/resticprofile/`, and arms
the timers for exactly the destinations you enabled.

### 2.7 First backup + verification

```bash
sudo gridbackup backup      # repositories are created automatically
sudo gridbackup status      # profiles, timers, snapshot counts
sudo gridbackup drill       # prove a restore works, right now
```

If `backup` exits 0, `status` shows a snapshot per profile, and `drill` says
`Restore drill completed successfully` — the server is protected. Done.

---

## 3. Configuring Remote Destinations

Remotes are **opt-in via `.env`**: configure one or more, re-run
`sudo ./install.sh`, and only those timers activate. All three can run
side-by-side.

### 3.1 Seafile (company server) — via rclone

**One-time, in the Seafile web UI:** create a dedicated library (e.g.
`Server-Backups`) and set **Library → History → keep ≥ 90 days**. Since
rclone credentials cannot be made delete-proof, the library history is what
lets you recover the repository if the account is compromised.

**On the server, as root:**

```bash
rclone config
#  n) New remote          name: seafile
#  Storage type:          seafile
#  url:                   https://YOUR-SEAFILE-SERVER    ← include https:// !
#  user / password:       the account credentials
#  2fa:                   as appropriate
#  library:               Server-Backups
#  library password:      (blank — restic encrypts client-side)
rclone lsd seafile:        # must list without error
```

**In `.env`:**

```bash
ENABLE_SEAFILE="true"
SEAFILE_REMOTE="seafile"       # = the rclone remote name
SEAFILE_PATH="backups/myserver"
```

> [!NOTE]
> **SSO-only Seafile account?** rclone needs a password or token. In order of
> preference: (1) ask the admin for a dedicated local backup account — best
> practice anyway; (2) ask the admin to enable SeafDAV, then set a "WebDAV
> password" in your profile and use an rclone `webdav` remote; (3) if your
> account can set a password despite SSO, that works with the native backend.

### 3.2 Google Drive — via rclone

Follow [GOOGLE_DRIVE_SETUP.md](GOOGLE_DRIVE_SETUP.md) (headless OAuth: the
`rclone authorize` step runs on your laptop's browser — SSO logins work fine).
Then:

```bash
ENABLE_GDRIVE="true"
GDRIVE_REMOTE="gdrive"
GDRIVE_PATH="backups/myserver"
```

### 3.3 S3-compatible object store (strongest ransomware protection)

The only destination that supports **write-only credentials**: the server can
add backups but can never delete them, so stolen server credentials cannot
destroy the vault. Create two keys (host key without delete permission, admin
key kept off-server — sample policy in [README §3](README.md#3-security-model)), then:

```bash
REMOTE_S3_REPO="s3:s3.eu-central-003.backblazeb2.com/my-bucket"
AWS_ACCESS_KEY_ID="<host key>"
AWS_SECRET_ACCESS_KEY="<host secret>"
```

Retention/prune for this repo runs from a trusted admin machine (runbook in
the README) — a prune "Access Denied" on the server is the design working.

### 3.4 Audit backup (secondary dataset, e.g. Wazuh/SIEM)

A **second, independent backup task** — its own schedule (03:00/05:30) and
its own retention (90 daily / 24 monthly), separate from the main system
backup above. Use this for bulky compliance/security data whose retention
policy shouldn't be tied to your operational backup's short window — shipped
pre-configured for a Wazuh SIEM manager's alert history and search index.

```bash
ENABLE_AUDIT_BACKUP="true"
```

Customize what gets backed up and for how long by editing
`config/profiles.yaml`'s `base-audit`/`audit-local`/`audit-seafile` profiles
directly — both the `source:` list and the `keep-daily`/`keep-monthly`
integers (retention here is **not** `.env`-configurable: resticprofile
doesn't expand `${VAR}` inside numeric fields).

**After any of these: `sudo ./install.sh` to activate the timers, then
`sudo gridbackup backup` to create and fill the repository.**

---

## 4. Backing Up

### Automatic

Nothing to do. Timers fire nightly; check `systemctl list-timers | grep restic`.
Missed windows (server was off) run at next boot (`Persistent=true`).

### Manual

```bash
sudo gridbackup backup            # every enabled profile, in sequence
sudo gridbackup backup seafile    # one profile only
```

Manual and scheduled runs share the same lock — safe to mix.

### Seeing what you have

```bash
sudo gridbackup status                    # the dashboard: profiles, timers, counts
sudo gridbackup snapshots                 # all snapshots, all profiles
sudo gridbackup rp --name local stats     # repository size details
journalctl -u 'resticprofile-backup@*' --since yesterday
```

> [!IMPORTANT]
> Always use `gridbackup` (or `gridbackup rp …` for raw restic access) —
> never call `resticprofile` directly. Direct calls silently misread the
> configuration because variables expand before the env-file loads.

### What gets backed up

`/var/lib/docker/volumes`, `/opt`, `/etc`, plus the per-database dumps staged
in `/var/tmp/backup_stage`. Exclusions (caches, `node_modules`, docker
overlay layers, pseudo-filesystems) live in `config/excludes`.

Nested mounts below a source path are **skipped** by design
(`one-file-system`) — GridBackup alerts you when it detects one, and you add
it as an explicit source in `config/profiles.yaml` if it must be protected.

---

## 5. Monitoring — Know When It Breaks

A backup system nobody watches fails silently. Alerts flow through three
severity levels — **info** (✅ successful backups), **warn** (⚠ unlabelled
databases, nested mounts), **critical** (🔥 backup failures, failed restore
drills) — and fan out to every channel you configure:

| Channel | Receives | Configure |
|---|---|---|
| **Slack** | everything, colour-coded | `SLACK_WEBHOOK_URL` |
| **Email** | **critical only** | `SMTP_URL`, `EMAIL_TO`, … |
| ntfy (optional) | everything, priority-mapped | `NOTIFY_WEBHOOK_URL` |

### Slack

1. In your Slack workspace: **Apps → Incoming Webhooks → Add to a channel**
   (e.g. `#infra-alerts`) — you get a `https://hooks.slack.com/services/…` URL
2. In `.env`: `SLACK_WEBHOOK_URL="https://hooks.slack.com/services/…"`

Successes post green, warnings yellow, criticals red.

### Email (critical alerts only)

Backup failures and failed restore drills also go to email — the escalation
channel that doesn't depend on anyone watching Slack:

```bash
SMTP_URL="smtps://smtp.gmail.com:465"     # or your relay: smtp://mail.corp:587
SMTP_USERNAME="alerts@example.com"
SMTP_PASSWORD="app-password-here"         # Gmail/Google Workspace: use an App Password
EMAIL_FROM="gridbackup@example.com"
EMAIL_TO="ops@example.com, admin@example.com"
```

Test the pipeline end-to-end without waiting for a real failure:

```bash
sudo bash /etc/resticprofile/scripts/notify.sh critical "Test alert" "If you can read this, critical alerting works."
```

### ntfy (optional mobile push — no account needed)

1. Generate a private topic: `echo "gridbackup-$(openssl rand -hex 12)"`
   (the randomness IS the security — treat the topic like a password)
2. `NOTIFY_WEBHOOK_URL="https://ntfy.sh/<topic>"` in `.env`
3. Subscribe to the topic in the ntfy app (Android/iOS/desktop)

### Dead-man's switch (Healthchecks.io — free account)

Push alerts tell you when backups *fail*; a dead-man's switch tells you when
they *stop happening at all* (server dead, timer disabled, DNS broken…).

1. Create one check **per enabled profile** at https://healthchecks.io —
   period `24h`, grace `2h`. One more for the drill (period `31 days`).
2. In `.env`:
   ```bash
   HEALTHCHECKS_IO_URL_LOCAL="https://hc-ping.com/<uuid-1>"
   HEALTHCHECKS_IO_URL_SEAFILE="https://hc-ping.com/<uuid-2>"
   HEALTHCHECKS_IO_URL_DRILL="https://hc-ping.com/<uuid-3>"
   ```

Per-profile checks matter: with a single shared check, the 02:00 local
success ping would mask the seafile profile dying forever.

### Prometheus (optional)

Set `NODE_EXPORTER_TEXTFILE_DIR` and each run writes
`gridbackup_last_run_timestamp_seconds` / `gridbackup_last_run_success`
gauges per profile. Alert on staleness > 26h or success == 0.

---

## 6. Restoring

Four scenarios, ordered by how often they happen.

### 6.1 "I need that file back" (single files/directories)

```bash
sudo gridbackup restore
```

Wizard: pick profile (`local` is fastest) → pick snapshot (`latest` or an ID
from the list) → **keep the default target** `/var/tmp/restore_stage` →
optional dry-run → restore. Then copy what you need back into place. The live
system is never touched unless you explicitly target it.

To browse before restoring:

```bash
mkdir -p /mnt/restic && sudo gridbackup rp --name local mount /mnt/restic
ls /mnt/restic/snapshots/latest/     # umount /mnt/restic when done
```

### 6.2 "The database is corrupted" (single database)

```bash
sudo gridbackup restore
```

Restore to the default staging target; the wizard then discovers every
database dump in the snapshot and asks for a conflict mode:

| Mode | What happens | Use when |
|---|---|---|
| **TIMESTAMP_COPY** (default) | Imports into `<db>_restored_<timestamp>` — live data untouched. Inspect, then promote manually. | Always start here |
| **OVERWRITE** | Drops and re-creates the live database from the dump. Requires typing `OVERWRITE`. | Live DB is beyond saving |
| **SKIP** | Files only, databases untouched | DB is healthy |

Have a specific dump file already? Skip the wizard:

```bash
sudo gridbackup restore --file /var/tmp/restore_stage/.../mycontainer__mydb.pg.sql
```

### 6.3 "The application is broken" (roll a service back)

```bash
cd /opt/yourapp && docker compose down
sudo gridbackup restore
# → snapshot from BEFORE the damage → target / → type I UNDERSTAND
# → say YES to container isolation → restore
docker compose up -d
```

Before touching live paths the engine automatically takes a local
`pre-restore-checkpoint` snapshot — **even a mistaken restore is undoable**.
Containers it stopped are restarted no matter how the restore ends.

### 6.4 Everything died → next section.

---

## 7. Full Disaster Recovery — Rebuilding a Dead Server

This exact procedure was executed against a blank machine and ended with the
production application serving 5.2M restored records. Time: ~30 minutes plus
the download.

**You need:** a fresh Linux machine, the `RESTIC_PASSWORD` (password
manager!), and the remote-storage credentials.

```bash
# 1 — Get GridBackup and install (installs docker + all tools itself)
git clone https://github.com/a-defaultt/GridBackup.git && cd GridBackup
./install.sh

# 2 — Restore the server's identity
nano /etc/resticprofile/.env      # the SAME RESTIC_PASSWORD as before,
                                  # same remote settings (ENABLE_SEAFILE etc.)
rclone config                     # recreate the remote (see section 3)
rclone lsd seafile:               # verify before proceeding

# 3 — Pull everything back
gridbackup restore                # profile: your remote → latest
                                  # target: /var/tmp/restore_stage  ← staging first!

# 4 — Put the data in place
rsync -a --exclude=metadata.db /var/tmp/restore_stage/var/lib/docker/volumes/ /var/lib/docker/volumes/
rsync -a /var/tmp/restore_stage/opt/yourapp /opt/

# 5 — Bring the application up
cd /opt/yourapp && docker compose up -d
```

### Hard-won details (from doing this for real)

- **Restore to staging, not `/`**, on a rebuilt machine. The snapshot's
  `/etc` contains the OLD server's network config (static IP, SSH host keys,
  hostname) — restoring it wholesale can knock the new machine off the
  network or create an **IP conflict with a still-running original**. Cherry-
  pick from `/var/tmp/restore_stage/etc/` instead.
- **Exclude `metadata.db`** when copying volumes back (as above): Docker
  rebuilds its volume metadata; compose adopts the existing data directories.
- **Data-dir ownership:** if a service (Elasticsearch, Postgres) crash-loops
  with *write permission* errors, fix ownership to the container's uid, e.g.
  `chown -R 1000:0 /var/lib/docker/volumes/<vol>/_data`.
- **Unprivileged LXC targets:** services demanding unlimited `memlock`
  (Elasticsearch) can't get it there. Add a compose override:
  ```yaml
  # docker-compose.override.yml
  services:
    elasticsearch:
      ulimits: { memlock: { soft: 8388608, hard: 8388608 } }
  ```
- **Don't run two copies of the same stack long-term** — connectors/ingest
  jobs in a restored copy will pull the same feeds and the datasets diverge.
  Verify, then stop the copy (or its workers).

### Practice it

The monthly drill timer already restores + verifies automatically. Once or
twice a year, do the full rebuild above onto a scratch VM. You'll be calm
during a real disaster precisely because you've done it before.

---

## 8. Maintenance

### Updating GridBackup

```bash
cd GridBackup && git pull && sudo ./install.sh
```

Config, scripts, units, and (if pins changed) checksum-verified binaries are
refreshed. Your `.env` is never overwritten.

### Rotating the restic password

```bash
# 1. Generate and SAVE the new password in your password manager first
NEW=$(openssl rand -base64 48)
# 2. Add it as a new key to EVERY repository, then remove the old key
sudo gridbackup rp --name local key add        # prompts for the new password
sudo gridbackup rp --name local key list
sudo gridbackup rp --name local key remove <old-key-id>
# repeat for each remote profile, then update RESTIC_PASSWORD in .env
```

### Retention tuning

Edit `config/profiles.yaml` (`keep-daily` / `keep-weekly` / `keep-monthly`
per profile), re-run `sudo ./install.sh`. Local default: 14d/4w/12m.

### Uninstalling

```bash
sudo ./uninstall.sh          # removes agent, keeps .env and all repositories
sudo ./uninstall.sh --purge  # also removes .env and logs
```

Snapshots are never deleted by the uninstaller — they stay restorable.

---

## 9. Troubleshooting — Field-Tested

| Symptom | Cause & fix |
|---|---|
| `rclone:::` or `unable to open repository` when running `resticprofile` by hand | Config variables expand before the env-file loads. **Use `gridbackup` / `gridbackup rp` instead** — always. |
| `rclone lsd seafile` → "refers to a local folder" | Missing colon: `rclone lsd seafile:` |
| rclone: `unsupported protocol scheme` | The remote's `url` lacks `https://` — fix with `rclone config update <remote> url https://…` |
| Remote backup fails once, then works | Remote server/line blip — the next scheduled run covers it. Investigate only if the healthcheck stays red. |
| `Dump validation failed … completion marker missing` | The dump was truncated (container OOM, timeout). Raise `MAX_DB_DUMP_DURATION_MINUTES`, check `docker logs` of the DB. Treat as a real failure — that dump is not a backup. |
| Backup aborts: storage below threshold | Free disk space, or prune: `sudo gridbackup rp --name local forget --prune`. Lowering the thresholds is the last resort. |
| Cloud (S3) prune fails "Access Denied" | Expected — the host key is write-only. Retention runs from the admin machine. |
| `install.sh` checksum verification FAILED | Corrupted or tampered download. Re-run; if persistent, inspect your network path (TLS interception?). |
| Restored service crash-loops with permission errors | Data-dir ownership — see [§7](#7-full-disaster-recovery--rebuilding-a-dead-server) |
| ES in LXC: `error setting rlimit` | memlock override — see [§7](#7-full-disaster-recovery--rebuilding-a-dead-server) |
| Restore drill leaves nothing / no notification | Check `HEALTHCHECKS_IO_URL_DRILL` is set, and `journalctl -u gridbackup-drill` |
| Cloned a VM for testing and production went offline | Static-IP conflict — the clone boots with the original's address. Change it before connecting the clone to the network. |

**Where everything lives:** config `/etc/resticprofile/`, logs
`journalctl -u 'resticprofile-*'` + `/var/log/gridbackup/`, code `/opt/gridbackup`
(or wherever you cloned), local repo at `LOCAL_REPO_PATH`.
