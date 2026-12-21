[GridBackup](../README.md) / [Operator guide](../HOWTO.md)

# Operations and recovery

[Design and security](design.md) · [Setup and configuration](setup.md) · **Operations and recovery** · [Maintenance and troubleshooting](maintenance.md)

- [8. Hook Scripts](#8-hook-scripts)
- [9. Database Container Labelling](#9-database-container-labelling)
- [10. Systemd Integration](#10-systemd-integration)
- [11. Monitoring & Alerting](#11-monitoring--alerting)
- [12. Operational Runbook](#12-operational-runbook)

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
[HOWTO §5](../HOWTO.md#5-monitoring--know-when-it-breaks). Channel failures are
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

The example host key cannot prune the cloud repository — run retention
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

[Back to GridBackup](../README.md)
