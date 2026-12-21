[GridBackup](../README.md) / [Operator guide](../HOWTO.md)

# Design and security

**Design and security** · [Setup and configuration](setup.md) · [Operations and recovery](operations.md) · [Maintenance and troubleshooting](maintenance.md)

- [1. Overview](#1-overview)
- [2. Architecture](#2-architecture)
- [3. Security Model](#3-security-model)

## 1. Overview

GridBackup provides a complete, automated backup solution for production Linux hosts. It runs **natively on the host operating system** — not inside a container — giving it unrestricted access to every file, volume, and configuration artefact on the machine without the security hazards of exposing the Docker socket to a networked process.

**Key capabilities:**

| Capability | Detail |
|---|---|
| Incremental snapshots | Restic content-addressed storage eliminates redundant data |
| Database autodiscovery | Dumps PostgreSQL, MySQL, and MariaDB containers **per database** before snapshotting, with dump validation |
| Multi-destination backup | Local disk (fast recovery) + opt-in remotes: S3-compatible object store (restricted host credentials), Seafile via rclone, Google Drive via rclone |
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

```mermaid
flowchart TD
    T["systemd timer"] --> R["resticprofile"]
    R --> H["Backup hooks"]
    D["Labelled databases"] --> H
    H -->|Validated dumps| S["Restic snapshot"]
    F["Configured files"] --> S
    S --> L["Local storage"]
    S --> C["Optional remote storage"]
    S --> P["Report and clean up"]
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
5. **restic forget + prune** applies the retention policy (local profile only — see [Security Model](design.md#3-security-model))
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
| **Ransomware / stolen host credentials** | The example host policy allows reads, writes and listing. It omits delete permissions. A new write to an existing key can still change the current data. Retention for the cloud repo is an admin-side task run from a trusted machine with a separate privileged key (see [runbook](operations.md#admin-side-cloud-retention)) |
| Supply-chain tampering | `install.sh` verifies restic/resticprofile downloads against the projects' published SHA256 manifests before installing |
| Database credentials | MySQL/MariaDB root passwords are read from **inside** each container's environment — never stored in the host `.env` |
| Resource exhaustion | systemd cgroup enforces `MemoryMax=2G` and `CPUQuota=40%` per backup job |
| Concurrent-run corruption | All GridBackup jobs share a host-wide `flock`; the cloud run can never race the local run's staging directory |
| Filesystem inconsistency | `--one-file-system` prevents cross-mount traversal (nested mounts are detected and alerted); DB dumps are transactional (`pg_dump` / `mysqldump --single-transaction`) |

> [!CAUTION]
> The `/etc/resticprofile/.env` file contains your S3 credentials and restic repository password. **Never commit this file to version control.** The `.env.template` is the only file that should be committed.

### Separating host and retention credentials

Create **two** S3 credentials for the backup bucket:

1. **Host key** (goes in `.env`): allow `s3:PutObject`, `s3:GetObject`, `s3:ListBucket` — deny/omit `s3:DeleteObject`. Check the effective policy, including bucket policies, and test locking and cleanup with a disposable repository.
2. **Admin key** (kept off-host): full permissions; used only for the scheduled retention task from a trusted machine.

Example policy fragment for the host key:

```json
{
  "Effect": "Allow",
  "Action": ["s3:PutObject", "s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"],
  "Resource": ["arn:aws:s3:::YOUR-BUCKET", "arn:aws:s3:::YOUR-BUCKET/*"]
}
```

For recovery from overwrites, evaluate [versioning and Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html). Retention protects individual versions. Test recovery from an older version before relying on this design.

[Back to GridBackup](../README.md)
