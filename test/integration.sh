#!/usr/bin/env bash
# =============================================================================
# test/integration.sh — GridBackup End-to-End Integration Test
# =============================================================================
# Exercises the real hook scripts and a real restic/resticprofile pipeline
# against live database containers and a MinIO S3 endpoint, without needing
# root or touching /etc:
#
#   1. Backup pipeline (local repo): pre-backup dumps + validation ->
#      restic snapshot -> post-backup success telemetry -> staging wiped
#   2. S3 pipeline: init + backup against MinIO
#   3. Restore pipeline: restic restore -> dumps match originals ->
#      reinsertion into a fresh container -> row-level data assertion
#   4. Failure pipeline: forced pre-backup failure -> run-after-fail ->
#      /fail healthcheck ping + failure notification (regression test for
#      the "failed backups reported success" defect)
#
# Requirements: docker, jq, curl, python3. Binaries for restic/resticprofile
# are downloaded (checksum-verified) if not already on PATH.
#
# Usage: bash test/integration.sh
# =============================================================================
set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d /tmp/gridbackup-itest.XXXXXX)
BIN="$WORK/bin"
WEBHOOK_PORT=18899
WEBHOOK_LOG="$WORK/webhook.log"
PASS=0
FAIL=0

RESTIC_VERSION="0.17.0"
RESTICPROFILE_VERSION="0.31.0"

# -----------------------------------------------------------------------------
# Harness
# -----------------------------------------------------------------------------
say()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
ok()   { printf '  \033[0;32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad()  { printf '  \033[0;31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }

assert() { # <description> <command...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

cleanup() {
    docker rm -f itest-pg itest-maria itest-minio itest-restore-pg >/dev/null 2>&1 || true
    [ -n "${WEBHOOK_PID:-}" ] && kill "$WEBHOOK_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# 0. Toolchain
# -----------------------------------------------------------------------------
say "Preparing toolchain"
mkdir -p "$BIN"
ARCH=$(uname -m); case "$ARCH" in x86_64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;; esac

fetch_verified() {
    local url="$1" sums_url="$2" artifact="$3"
    curl -fsSL "$url" -o "${WORK}/${artifact}"
    curl -fsSL "$sums_url" -o "${WORK}/${artifact}.sums"
    ( cd "$WORK" && grep " ${artifact}\$" "${artifact}.sums" | sha256sum -c --quiet - )
}

if ! command -v restic >/dev/null; then
    A="restic_${RESTIC_VERSION}_linux_${ARCH}.bz2"
    B="https://github.com/restic/restic/releases/download/v${RESTIC_VERSION}"
    fetch_verified "$B/$A" "$B/SHA256SUMS" "$A"
    bunzip2 -c "$WORK/$A" > "$BIN/restic" && chmod +x "$BIN/restic"
fi
if ! command -v resticprofile >/dev/null; then
    A="resticprofile_${RESTICPROFILE_VERSION}_linux_${ARCH}.tar.gz"
    B="https://github.com/creativeprojects/resticprofile/releases/download/v${RESTICPROFILE_VERSION}"
    fetch_verified "$B/$A" "$B/checksums.txt" "$A"
    tar -xz -C "$BIN" -f "$WORK/$A" resticprofile
fi
export PATH="$BIN:$PATH"
echo "  restic:        $(restic version | head -1)"
echo "  resticprofile: $(resticprofile version | head -1)"

# -----------------------------------------------------------------------------
# 1. Webhook recorder (stands in for Healthchecks.io + ntfy.sh)
# -----------------------------------------------------------------------------
say "Starting webhook recorder on :$WEBHOOK_PORT"
python3 - "$WEBHOOK_PORT" "$WEBHOOK_LOG" <<'PYEOF' &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
log = open(sys.argv[2], "a", buffering=1)
class H(BaseHTTPRequestHandler):
    def _h(self):
        log.write(f"{self.command} {self.path}\n")
        self.send_response(200); self.end_headers()
    do_GET = _h
    do_POST = _h
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PYEOF
WEBHOOK_PID=$!
sleep 1

# -----------------------------------------------------------------------------
# 2. Fixtures: MinIO + labelled databases with seed data
# -----------------------------------------------------------------------------
say "Starting fixtures (MinIO, postgres, mariadb)"
# Docker Hub no longer serves minio/minio. Build the loopback-only fixture
# from the upstream RELEASE.2025-10-15T17-29-55Z commit, checked by Go's
# module checksum database. Docker reuses this layer between local runs.
docker build -t gridbackup-test-minio:9e49d5e7a648 - <<'DOCKERFILE'
FROM golang:1.25-bookworm AS builder
RUN CGO_ENABLED=0 go install github.com/minio/minio@v0.0.0-20251015172955-9e49d5e7a648
FROM debian:bookworm-slim
COPY --from=builder /go/bin/minio /usr/local/bin/minio
ENTRYPOINT ["/usr/local/bin/minio"]
DOCKERFILE
# MinIO uses host networking on loopback: bridge-published ports can be
# blackholed when a VPN (e.g. Tailscale subnet routes) claims the docker
# subnets. Loopback traffic never leaves the host routing table.
docker run -d --name itest-minio --network host \
    -e MINIO_ROOT_USER=itestkey -e MINIO_ROOT_PASSWORD=itestsecret123 \
    gridbackup-test-minio:9e49d5e7a648 server --console-address "127.0.0.1:19001" --address "127.0.0.1:19000" /data >/dev/null
docker run -d --name itest-pg --label backup.db=postgres \
    -e POSTGRES_PASSWORD=test postgres:16 >/dev/null
docker run -d --name itest-maria --label backup.db=mariadb \
    -e MARIADB_ROOT_PASSWORD=test mariadb:11 >/dev/null

for _ in $(seq 1 45); do
    docker exec itest-pg pg_isready -U postgres >/dev/null 2>&1 && break; sleep 2
done
for _ in $(seq 1 45); do
    docker exec itest-maria mariadb -uroot -ptest -N -e "SELECT 1" >/dev/null 2>&1 && break; sleep 2
done
MINIO_URL="http://127.0.0.1:19000"
curl -fsS --max-time 3 --retry 10 --retry-delay 2 --retry-all-errors \
    "${MINIO_URL}/minio/health/live" >/dev/null

docker exec itest-pg psql -U postgres -c "CREATE DATABASE appdb;" >/dev/null
docker exec itest-pg psql -U postgres -d appdb \
    -c "CREATE TABLE t(id int PRIMARY KEY, name text); INSERT INTO t VALUES (1,'alpha'),(2,'beta');" >/dev/null
docker exec itest-maria mariadb -uroot -ptest \
    -e "CREATE DATABASE shopdb; CREATE TABLE shopdb.orders(id INT, item VARCHAR(20)); INSERT INTO shopdb.orders VALUES (1,'widget'),(2,'gadget');"
echo "  fixtures ready"

# -----------------------------------------------------------------------------
# 3. Test configuration (mirrors production profiles.yaml structure)
# -----------------------------------------------------------------------------
STAGE="$WORK/stage"
DATA="$WORK/data"
mkdir -p "$DATA"
echo "important-flat-file" > "$DATA/app.conf"

cat > "$WORK/test.env" <<EOF
CLIENT_NAME="itest-client"
HOST_IDENTIFIER="itest-host"
RESTIC_PASSWORD="itest-password"
LOCAL_REPO_PATH="$WORK/repo"
TEMPORARY_DUMP_DIR="$STAGE"
MAX_DB_DUMP_DURATION_MINUTES="5"
MIN_FREE_DISK_PERCENT="5"
MIN_FREE_DISK_GB="1"
HEALTHCHECKS_IO_URL="http://127.0.0.1:${WEBHOOK_PORT}/hc"
NOTIFY_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/ntfy"
SLACK_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/slack"
AWS_ACCESS_KEY_ID="itestkey"
AWS_SECRET_ACCESS_KEY="itestsecret123"
EOF

# Same structure as config/profiles.yaml (backup-scoped hooks, env-file),
# with test-owned sources and repos so no root is required.
cat > "$WORK/profiles.yaml" <<EOF
version: "2"

profiles:
  base:
    env-file: "$WORK/test.env"
    backup:
      run-before: "bash $REPO_DIR/config/scripts/pre-backup.sh"
      run-after: "bash $REPO_DIR/config/scripts/post-backup.sh success"
      run-after-fail: "bash $REPO_DIR/config/scripts/post-backup.sh failure"
      run-finally: "bash $REPO_DIR/config/scripts/post-backup.sh finally"
      source:
        - "$DATA"
        - "\${TEMPORARY_DUMP_DIR}"
      one-file-system: true
      tag:
        - "itest"

  local:
    inherit: "base"
    repository: "local:\${LOCAL_REPO_PATH}"

  cloud:
    inherit: "base"
    repository: "s3:${MINIO_URL}/itest-bucket"
EOF

RP="resticprofile --config $WORK/profiles.yaml"
set -a; source "$WORK/test.env"; set +a

# -----------------------------------------------------------------------------
# 4. Backup pipeline (local)
# -----------------------------------------------------------------------------
say "Test 1: local backup pipeline"
$RP --name local init >/dev/null
if $RP --name local backup > "$WORK/backup.log" 2>&1; then
    ok "backup run exits 0"
else
    bad "backup run exits 0 (see $WORK/backup.log)"
    tail -20 "$WORK/backup.log"
fi

SNAP_COUNT=$($RP --quiet --name local snapshots --json 2>/dev/null | jq 'length')
assert "exactly one snapshot created" [ "$SNAP_COUNT" = "1" ]
assert "staging wiped by run-finally hook" \
    bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$STAGE"
assert "healthcheck success ping received" grep -q "GET /hc\$" "$WEBHOOK_LOG"
assert "success notification received (ntfy)" grep -q "POST /ntfy" "$WEBHOOK_LOG"
assert "success notification received (slack)" grep -q "POST /slack" "$WEBHOOK_LOG"
assert "no failure ping so far" bash -c '! grep -q "/hc/fail" "$1"' _ "$WEBHOOK_LOG"

# -----------------------------------------------------------------------------
# 5. S3 pipeline (MinIO)
# -----------------------------------------------------------------------------
say "Test 2: S3 backup pipeline (MinIO)"
$RP --name cloud init >/dev/null 2>&1
if $RP --name cloud backup > "$WORK/backup-s3.log" 2>&1; then
    ok "S3 backup run exits 0"
else
    bad "S3 backup run exits 0 (see $WORK/backup-s3.log)"
    tail -20 "$WORK/backup-s3.log"
fi
S3_COUNT=$($RP --quiet --name cloud snapshots --json 2>/dev/null | jq 'length')
assert "S3 snapshot present" [ "$S3_COUNT" = "1" ]

# -----------------------------------------------------------------------------
# 6. Restore pipeline + reinsertion
# -----------------------------------------------------------------------------
say "Test 3: restore + database reinsertion"
RESTORE="$WORK/restore"
$RP --name local restore latest --target "$RESTORE" >/dev/null 2>&1

PG_DUMP=$(find "$RESTORE" -name 'itest-pg__appdb.pg.sql' -print -quit)
MARIA_DUMP=$(find "$RESTORE" -name 'itest-maria__shopdb.mysql.sql' -print -quit)
FLAT=$(find "$RESTORE" -name 'app.conf' -print -quit)
assert "restored postgres dump present" [ -s "$PG_DUMP" ]
assert "restored mariadb dump present" [ -s "$MARIA_DUMP" ]
assert "restored flat file matches original" \
    bash -c '[ "$(cat "$1")" = "important-flat-file" ]' _ "$FLAT"

# Reinsert the restored postgres dump into a FRESH container (simulates
# recovering onto a rebuilt host) and assert row-level equality.
docker run -d --name itest-restore-pg -e POSTGRES_PASSWORD=test postgres:16 >/dev/null
for _ in $(seq 1 45); do
    docker exec itest-restore-pg pg_isready -U postgres >/dev/null 2>&1 && break; sleep 2
done
docker exec itest-restore-pg psql -U postgres -c "CREATE DATABASE appdb;" >/dev/null
docker exec -i itest-restore-pg psql -U postgres -d appdb -q < "$PG_DUMP" >/dev/null
ROWS=$(docker exec itest-restore-pg psql -U postgres -d appdb -At -c "SELECT string_agg(name, ',' ORDER BY id) FROM t;")
assert "postgres data round-trips through backup+restore" [ "$ROWS" = "alpha,beta" ]

# -----------------------------------------------------------------------------
# 7. Failure pipeline (regression: failures must be reported as failures)
# -----------------------------------------------------------------------------
say "Test 4: failure telemetry"
: > "$WEBHOOK_LOG"
# Force the pre-backup disk gate to fail (impossible threshold)
sed -i 's/^MIN_FREE_DISK_PERCENT=.*/MIN_FREE_DISK_PERCENT="100"/' "$WORK/test.env"

if MIN_FREE_DISK_PERCENT=100 $RP --name local backup > "$WORK/backup-fail.log" 2>&1; then
    bad "backup with failing pre-flight must exit non-zero"
else
    ok "backup with failing pre-flight exits non-zero"
fi
assert "failure ping (/hc/fail) received" grep -q "GET /hc/fail\$" "$WEBHOOK_LOG"
assert "failure notification received (ntfy)" grep -q "POST /ntfy" "$WEBHOOK_LOG"
assert "failure notification received (slack)" grep -q "POST /slack" "$WEBHOOK_LOG"
assert "no success ping on failure" bash -c '! grep -qE "GET /hc$" "$1"' _ "$WEBHOOK_LOG"

# -----------------------------------------------------------------------------
# 8. One-command wrapper (gridbackup backup: auto-init + backup)
# -----------------------------------------------------------------------------
say "Test 5: gridbackup one-command wrapper"
# Restore a sane disk gate (Test 4 broke it on purpose) and point the local
# profile at a repository that does NOT exist yet — the wrapper must create it.
sed -i 's/^MIN_FREE_DISK_PERCENT=.*/MIN_FREE_DISK_PERCENT="5"/' "$WORK/test.env"
sed -i "s|^LOCAL_REPO_PATH=.*|LOCAL_REPO_PATH=\"$WORK/repo2\"|" "$WORK/test.env"

if GRIDBACKUP_CONFIG="$WORK/profiles.yaml" GRIDBACKUP_ENV="$WORK/test.env" \
   GRIDBACKUP_LOCK="$WORK/lock" MIN_FREE_DISK_PERCENT=5 \
   bash "$REPO_DIR/config/scripts/gridbackup" backup local > "$WORK/wrapper.log" 2>&1; then
    ok "gridbackup backup exits 0 on a brand-new repository"
else
    bad "gridbackup backup exits 0 on a brand-new repository (see $WORK/wrapper.log)"
    tail -20 "$WORK/wrapper.log"
fi
assert "wrapper auto-initialised the repository" grep -q "not initialised yet" "$WORK/wrapper.log"
WRAP_COUNT=$(LOCAL_REPO_PATH="$WORK/repo2" resticprofile --quiet \
    --config "$WORK/profiles.yaml" --name local snapshots --json 2>/dev/null | jq 'length')
assert "wrapper backup produced a snapshot" [ "$WRAP_COUNT" = "1" ]

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
say "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
