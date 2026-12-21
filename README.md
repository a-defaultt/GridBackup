# ![GridBackup — Backup and recovery](assets/oscilloscope.svg)

[![GridBackup CI](https://github.com/a-defaultt/GridBackup/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/a-defaultt/GridBackup/actions/workflows/ci.yml)

GridBackup schedules backups on Linux hosts with [Restic](https://restic.net) and [resticprofile](https://github.com/creativeprojects/resticprofile). It snapshots files and database dumps, then lets you rehearse a restore before you need one.

**[Set up a host](docs/setup.md#6-quick-start-guide)** · [Restore files and databases](HOWTO.md#6-restoring) · [Rebuild a server](HOWTO.md#7-full-disaster-recovery--rebuilding-a-dead-server)

## How a backup works

1. A systemd timer starts a job. A host-wide lock prevents overlapping runs.
2. The backup hook checks free space and exports labelled PostgreSQL, MySQL and MariaDB databases. Read-only commands skip this step.
3. Restic snapshots the configured paths. You can keep local copies and add S3-compatible storage, Seafile or Google Drive.
4. The final hooks report the outcome and clear temporary exports. A restore drill checks whether the data can be recovered.

## First run

Review the [prerequisites](docs/setup.md#4-prerequisites) and [security model](docs/design.md#3-security-model) before installing. Start with a read-only inventory.

```bash
git clone https://github.com/a-defaultt/GridBackup.git
cd GridBackup
sudo bash config/scripts/discover.sh
```

Compare the inventory with the paths you intend to protect. Follow the [configuration steps](docs/setup.md#step-3--create-your-env-file) to set up destinations, credentials and timers. Once configured, run a backup and a restore drill.

```bash
sudo gridbackup backup
sudo gridbackup snapshots
sudo gridbackup drill
```

## What the integration test proves

The [integration test](test/integration.sh) backs up temporary data, restores files, imports a recovered PostgreSQL dump into a fresh database and checks the records. It also forces a backup failure and checks that the failure is reported correctly.

![Selected checks from a test run, including a PostgreSQL restore, file comparison and failure notification.](assets/restore-checks.png)

[Recorded test run](https://github.com/a-defaultt/GridBackup/actions/runs/50796896324) · [Current CI results](https://github.com/a-defaultt/GridBackup/actions/workflows/ci.yml)

## Documentation

| Task | Guide |
| --- | --- |
| Follow a complete setup or restore | [Operator guide](HOWTO.md) |
| Review data flow, access and retention | [Design and security](docs/design.md) |
| Configure destinations, profiles and exclusions | [Setup and configuration](docs/setup.md) · [Google Drive](GOOGLE_DRIVE_SETUP.md) |
| Inspect hooks, timers, monitoring or restore steps | [Operations and recovery](docs/operations.md) |
| Upgrade, troubleshoot or uninstall | [Maintenance and troubleshooting](docs/maintenance.md) |
| Check release history or license terms | [Changelog](CHANGELOG.md) · [License](LICENSE) |
