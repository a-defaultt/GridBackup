#!/usr/bin/env bash
# =============================================================================
# lib-common.sh — Shared Constants
# =============================================================================
# Sourced by pre-backup.sh (enforcement: what gets a warning at backup time)
# and discover.sh (advisory: what gets flagged in a pre-flight report).
# These two consumers must never see different values — a drifted regex or
# source list wouldn't error, it would just silently under-report.
#
# Not an entry point: never invoked directly.
# =============================================================================

# Matches a Docker image name that looks like a database engine — used to
# WARN about unlabelled containers, never to decide what gets dumped.
# shellcheck disable=SC2034  # consumed by scripts that source this file
DB_IMAGE_REGEX='(^|[/_.-])(postgres(ql)?|mysql|mariadb)([:@_.-]|$)'

# Mirrors base.backup.source in profiles.yaml (minus ${TEMPORARY_DUMP_DIR},
# which is never "nested" under itself). Used to detect filesystems mounted
# below a backup source that one-file-system would silently skip.
# shellcheck disable=SC2034  # consumed by scripts that source this file
BACKUP_SOURCES=("/var/lib/docker/volumes" "/opt" "/etc")
