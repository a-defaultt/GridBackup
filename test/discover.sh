#!/usr/bin/env bash
# =============================================================================
# test/discover.sh — GridBackup Discover Report Test
# =============================================================================
# Verifies discover.sh correctly buckets Docker containers into the right
# report sections: labelled & protected, unlabelled DB-lookalike (needs a
# decision), and everything else (informational only).
#
# discover.sh requires root and runs entirely self-contained (no restic/
# resticprofile toolchain needed) — so it's exercised inside a privileged
# container with the host's docker socket mounted, the same technique used
# to validate it during development. This also means the test never touches
# the actual host as root, and works identically in CI and on a workstation
# without passwordless sudo.
#
# Usage: bash test/discover.sh
# =============================================================================
set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d /tmp/gridbackup-discover-test.XXXXXX)
PASS=0
FAIL=0

say()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
ok()   { printf '  \033[0;32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad()  { printf '  \033[0;31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }

assert() { # <description> <command...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

cleanup() {
    docker rm -f dtest-pg-labelled dtest-pg-unlabelled dtest-redis >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Fixtures: one labelled DB, one unlabelled DB-lookalike, one unrelated container
# -----------------------------------------------------------------------------
say "Starting fixtures (labelled postgres, unlabelled postgres, redis)"
docker run -d --name dtest-pg-labelled --label backup.db=postgres \
    -e POSTGRES_PASSWORD=test postgres:16 >/dev/null
docker run -d --name dtest-pg-unlabelled \
    -e POSTGRES_PASSWORD=test postgres:16 >/dev/null
docker run -d --name dtest-redis redis:7 >/dev/null
echo "  fixtures ready (no readiness wait needed — discover.sh only inspects labels/images)"

# -----------------------------------------------------------------------------
# Run discover.sh inside a privileged container with the host's docker socket
# -----------------------------------------------------------------------------
say "Running discover.sh"
docker run --rm --privileged \
    -v "$REPO_DIR:/repo:ro" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    debian:12 bash -c '
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq docker.io findutils util-linux coreutils procps >/dev/null 2>&1
        cp -r /repo /gridbackup
        cd /gridbackup
        bash config/scripts/discover.sh
    ' > "$WORK/report.log" 2>&1
echo "  report written to $WORK/report.log"

# -----------------------------------------------------------------------------
# Assertions: each fixture lands in exactly the right bucket
# -----------------------------------------------------------------------------
say "Verifying report bucketing"
assert "labelled postgres marked protected" \
    grep -qE '✓ dtest-pg-labelled' "$WORK/report.log"
assert "labelled postgres NOT flagged as needing a decision" \
    bash -c '! grep -qE "! dtest-pg-labelled" "$1"' _ "$WORK/report.log"

assert "unlabelled postgres flagged as NEEDS DECISION" \
    grep -qE '! dtest-pg-unlabelled' "$WORK/report.log"
assert "unlabelled postgres NOT marked protected" \
    bash -c '! grep -qE "✓ dtest-pg-unlabelled" "$1"' _ "$WORK/report.log"

assert "redis listed as an other/informational container" \
    grep -qE -- '- dtest-redis' "$WORK/report.log"
assert "redis NOT marked protected" \
    bash -c '! grep -qE "✓ dtest-redis" "$1"' _ "$WORK/report.log"
assert "redis NOT flagged as needing a decision" \
    bash -c '! grep -qE "! dtest-redis" "$1"' _ "$WORK/report.log"

assert "report reaches its closing summary" \
    grep -q "Discover finished" "$WORK/report.log"

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
say "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
