# Changelog

All notable changes to GridBackup are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/); versions follow SemVer.

## [1.1.0] — 2026-07-10

### Added
- Multi-channel alerting via `scripts/notify.sh`: **Slack** incoming
  webhook (all events, colour-coded by severity), **email over SMTP for
  critical alerts only** (backup failures, failed restore drills), and
  ntfy as an optional mobile channel. All hook warnings and the drill
  now route through the same dispatcher; channel failures remain
  non-fatal. Integration suite asserts Slack delivery on success and
  failure paths (21 assertions).

## [1.0.5] — 2026-07-10

### Added
- Installer also provisions `rsync` and Docker Compose (v2 package with v1
  fallback) — both are used by the disaster-recovery runbook. Findings
  from a live bare-metal recovery drill.

## [1.0.4] — 2026-07-10

### Added
- `gridbackup rp <args...>`: raw resticprofile passthrough with the
  environment loaded. Direct resticprofile invocations silently break
  because config variables like `${SEAFILE_REMOTE}` expand before its
  env-file is read; all documented commands now go through the CLI.

## [1.0.3] — 2026-07-09

### Fixed
- Recovery wizard profile menu was hardcoded to local/cloud — it now
  offers every profile enabled in .env (seafile/gdrive included).

## [1.0.2] — 2026-07-09

### Added
- Full dependency audit: the installer now also auto-installs `logrotate`
  (the deployed rotation policy was inert without it), `fuse3` (backs the
  documented `restic mount` runbook), `gzip`, `openssl`, and the
  `ca-certificates` trust store on minimal images.
- Explicit systemd presence check with a clear error (the one prerequisite
  that cannot be auto-installed), plus a warning when running in a
  container/chroot where timers cannot activate.

## [1.0.1] — 2026-07-09

### Changed
- `install.sh` installs rclone unconditionally (plus `findmnt`/`hostname`
  used by the hook scripts), so enabling the seafile or gdrive remote
  later is a pure `.env` edit — no re-provisioning. All dependencies are
  auto-installed via apt/dnf/yum on bare hosts.

## [1.0.0] — 2026-07-08

First audited, enterprise-hardened release.

### Fixed
- **Failed backups no longer report as successful.** `post-backup.sh`
  previously branched on environment variables resticprofile never sets, so
  failures pinged Healthchecks as alive and pushed success notifications.
  Telemetry now uses the hook argument and the real `PROFILE_NAME` /
  `ERROR_EXIT_CODE` / `ERROR_MESSAGE` variables.
- **Hook scoping.** Lifecycle hooks moved from the profile root into the
  `backup:` section — previously every `snapshots`/`restore`/`check`
  invocation re-dumped all databases, wiped staging, and post-backup's own
  snapshot lookup recursed infinitely.
- Removed invalid config keys (`password-env`, `global.restic-arguments`);
  added profile `env-file` so manual runbook commands load `.env`.
- Fragile `export $(grep | xargs)` env parsing replaced with
  `set -a; source; set +a` in all scripts.
- MariaDB 11+ images (which dropped the `mysql` client name) are supported.

### Changed
- **Per-database dumps** (`pg_dump` per DB + globals; `mysqldump` per DB)
  replace full-cluster dumps, with validation (non-empty + completion
  marker). Full-cluster dumps could not be safely restored into a copy.
- **Cloud repository is now write-only from the host**: retention/prune
  removed from the cloud profile; retention is an admin-side task with a
  separate privileged key (see README runbook). This makes the ransomware
  claim real — stolen host credentials cannot delete the vault.
- **Recovery Engine rewritten** (`agent-restore`): validated snapshot
  selection, typed confirmation for live paths, dry-run gate, container
  isolation with trap-guaranteed restart, pre-restore checkpointing,
  TIMESTAMP_COPY / OVERWRITE / SKIP conflict modes, `--file` direct
  restores, and non-interactive `--drill` verification.
- gdrive destination is **opt-in** (`ENABLE_GDRIVE` / `GDRIVE_REMOTE`).
- Disk gate checks the staging and repository filesystems (percentage +
  absolute GB floor), not just `/`.
- Database discovery is label-first; image-signature matching is warn-only
  with word boundaries (no more exporter false positives).

### Added
- **Unified `gridbackup` CLI** — the whole lifecycle in one command:
  `gridbackup backup` (all enabled profiles, repositories auto-initialised
  on first use), `gridbackup restore` (wizard / `--file` / `--drill`),
  plus `snapshots`, `check`, `drill`, `status`, `version`.
- **Opt-in Seafile destination** (rclone-backed, daily 04:30) for
  company-hosted Seafile servers, with monthly structural checks. All
  remote destinations (S3, Seafile, Google Drive) are now gated by their
  `.env` configuration — unconfigured remotes get no timers.
- Checksum verification of restic/resticprofile downloads; in-place
  upgrades; architecture auto-detection.
- Host-wide flock serialisation of all GridBackup jobs (kills the
  02:00/04:00 staging race).
- Scheduled integrity checks: weekly 5% read-data (local), monthly
  structural (cloud).
- Monthly restore drill timer (`gridbackup-drill.timer`).
- Per-profile Healthchecks.io URLs; Prometheus node_exporter textfile
  metrics; mount-boundary alerts; agent version in notifications.
- Logrotate policy for `/var/log/gridbackup`.
- CI (shellcheck + config validation + full docker-based integration test)
  and `test/integration.sh` for local verification.
