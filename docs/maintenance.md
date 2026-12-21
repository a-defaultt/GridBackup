[GridBackup](../README.md) / [Operator guide](../HOWTO.md)

# Maintenance and troubleshooting

[Design and security](design.md) · [Setup and configuration](setup.md) · [Operations and recovery](operations.md) · **Maintenance and troubleshooting**

- [13. Upgrade Guide](#13-upgrade-guide)
- [14. Troubleshooting](#14-troubleshooting)
- [15. Uninstallation](#15-uninstallation)
- [16. Glossary](#16-glossary)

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

Expected: the example host key lacks delete permissions. Run retention from the admin machine
(see [runbook](operations.md#admin-side-cloud-retention)).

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
| **Restricted host key** | The example S3 policy permits reads and writes and omits object deletion. See the [security model](design.md#3-security-model). |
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

[Back to GridBackup](../README.md)
