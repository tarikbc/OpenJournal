#!/usr/bin/env bash
# End-to-end test: real Go server plus the Swift client.
# The sync E2E test calls this script back through OJ_E2E_SNAPSHOT_CMD and OJ_E2E_RESTORE_CMD
# ("e2e.sh snapshot <work dir>", "e2e.sh restore <work dir>") to copy the live database as a nightly
# snapshot would, and to restart the server on that copy, as a restore would.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Paths and address for the work dir $1 (made by the main run below).
setup() {
  TMP="$1"
  export OPENJOURNAL_DATA="$TMP/data"
  export OPENJOURNAL_LISTEN="127.0.0.1:$(cat "$TMP/port")"
  URL="http://$OPENJOURNAL_LISTEN"
  DB="$OPENJOURNAL_DATA/openjournal.sqlite"
  SNAPSHOT="$TMP/snapshot.sqlite"
}

# Starts the server detached, so that a restart from a test outlives the shell that ran it.
# Its pid goes to $TMP/server.pid, which cleanup reads.
start_server() {
  ("$TMP/openjournal" serve </dev/null >>"$TMP/server.log" 2>&1 & echo $! >"$TMP/server.pid")
  for _ in $(seq 1 100); do
    if curl -fsS "$URL/v1/health" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  echo "server did not become ready" >&2
  cat "$TMP/server.log" >&2
  return 1
}

# Stops the server and waits until it has exited (it closes the database on SIGTERM).
stop_server() {
  local pid
  pid="$(cat "$TMP/server.pid" 2>/dev/null || true)"
  [ -n "$pid" ] || return 0
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 100); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null || true
    sleep 0.2
  fi
  rm -f "$TMP/server.pid"
}

# The same SQL as server/internal/store/snapshot.go: a consistent copy, without the feed id.
snapshot() {
  rm -f "$SNAPSHOT"
  sqlite3 "$DB" "VACUUM INTO '$SNAPSHOT'"
  sqlite3 "$SNAPSHOT" "PRAGMA journal_mode = DELETE; DELETE FROM meta WHERE key = 'feed_id';" >/dev/null
}

# Replaces the database with the snapshot and starts the server on it.
restore() {
  stop_server
  rm -f "$DB-wal" "$DB-shm"
  cp "$SNAPSHOT" "$DB"
  start_server
}

case "${1:-}" in
  snapshot | restore)
    setup "${2:?work dir}"
    "$1"
    exit 0
    ;;
  "") ;;
  *)
    echo "usage: scripts/e2e.sh" >&2
    exit 2
    ;;
esac

TMP="$(mktemp -d)"
cleanup() {
  stop_server || true
  rm -rf "$TMP"
}
trap cleanup EXIT

(cd "$ROOT/server" && go build -o "$TMP/openjournal" ./cmd/openjournal)

python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()' >"$TMP/port"
setup "$TMP"
mkdir -p "$OPENJOURNAL_DATA"
start_server

# One invite for E2ETests, two for the two devices of SyncE2ETests.
INVITE="$("$TMP/openjournal" invite)"
INVITE2="$("$TMP/openjournal" invite)"
INVITE3="$("$TMP/openjournal" invite)"
SELF="$ROOT/scripts/e2e.sh"

OJ_E2E_URL="$URL" OJ_E2E_INVITE="$INVITE" OJ_E2E_INVITE2="$INVITE2" OJ_E2E_INVITE3="$INVITE3" \
  OJ_E2E_SNAPSHOT_CMD="$(printf '%q snapshot %q' "$SELF" "$TMP")" \
  OJ_E2E_RESTORE_CMD="$(printf '%q restore %q' "$SELF" "$TMP")" \
  swift test --package-path "$ROOT/Packages/OpenJournalCore" --filter E2ETests
