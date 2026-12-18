#!/usr/bin/env bash
# End-to-end test: real Go server plus the Swift client.
#   scripts/e2e.sh          the Core suite (E2ETests) against a temp server.
#   scripts/e2e.sh import   the import suite (ImportE2ETests of Tools/openjournal-migrate) against a
#                           temp server. OJ_REAL_EXPORT and OJ_REAL_OUT, when set, pass through: the
#                           real-data test then imports the real export into this temp server only.
#   scripts/e2e.sh places   the places suite (PlacesE2ETests of Tools/openjournal-migrate) against a
#                           temp server. OJ_REAL_TIMELINE (Timeline files, split by ":"), when set,
#                           passes through, and a second temp server starts for the real-data test
#                           (OJ_E2E_URL_REAL), so the real Timeline never shares a journal with the
#                           round trip.
# The temp folder (server data, ports, log) is made with mktemp (mode 700, under $TMPDIR when it is
# set) and removed on exit, also on failure or Ctrl-C.
# Each swift test run has a time limit, the build included (OJ_E2E_TIME_LIMIT seconds, 1200 by
# default): past it, the run and every process under it are killed and the script fails, so a hung
# test fails instead of blocking.
# The sync E2E test calls this script back through OJ_E2E_SNAPSHOT_CMD and OJ_E2E_RESTORE_CMD
# ("e2e.sh snapshot <work dir>", "e2e.sh restore <work dir>") to copy the live database as a nightly
# snapshot would, and to restart the server on that copy, as a restore would. The import suite
# calls it back through OJ_E2E_INVITE_CMD ("e2e.sh invite <work dir>") for each new invite.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Paths and address for the work dir $1 (made by the main run below).
setup() {
  TMP="$1"
  export OPENJOURNAL_DATA="$TMP/data"
  export OPENJOURNAL_LISTEN="127.0.0.1:$(cat "$TMP/port")"
  # The home listener, the only one that gives proofs (POST /v1/proof).
  export OPENJOURNAL_HOME_LISTEN="127.0.0.1:$(cat "$TMP/home_port")"
  URL="http://$OPENJOURNAL_LISTEN"
  HOME_URL="http://$OPENJOURNAL_HOME_LISTEN"
  DB="$OPENJOURNAL_DATA/openjournal.sqlite"
  SNAPSHOT="$TMP/snapshot.sqlite"
}

# Starts the server detached, so that a restart from a test outlives the shell that ran it.
# Its pid goes to $TMP/server.pid, which cleanup reads.
start_server() {
  ("$TMP/openjournal" serve </dev/null >>"$TMP/server.log" 2>&1 & echo $! >"$TMP/server.pid")
  for _ in $(seq 1 100); do
    if curl -fsS "$URL/v1/health" >/dev/null 2>&1 && curl -fsS "$HOME_URL/v1/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "server did not become ready" >&2
  cat "$TMP/server.log" >&2
  return 1
}

# Stops the server of the work dir $1 ($TMP by default) and waits until it has exited (it closes
# the database on SIGTERM).
stop_server() {
  local dir="${1:-$TMP}" pid
  pid="$(cat "$dir/server.pid" 2>/dev/null || true)"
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
  rm -f "$dir/server.pid"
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

# Prints a new single-use invite of the server (the code only).
invite() {
  "$TMP/openjournal" invite
}

# Two free ports for the work dir $1, held together so they differ: the main listener's and the
# home listener's.
pick_ports() {
  python3 -c '
import socket, sys
a, b = socket.socket(), socket.socket()
a.bind(("127.0.0.1", 0)); b.bind(("127.0.0.1", 0))
open(sys.argv[1] + "/port", "w").write("%d\n" % a.getsockname()[1])
open(sys.argv[1] + "/home_port", "w").write("%d\n" % b.getsockname()[1])
' "$1"
}

TIME_LIMIT="${OJ_E2E_TIME_LIMIT:-1200}"
# A value that is not a whole number above 0 would end the watchdog at once (no time limit).
case "$TIME_LIMIT" in
  '' | *[!0-9]*)
    echo "OJ_E2E_TIME_LIMIT must be a whole number of seconds" >&2
    exit 2
    ;;
esac
if [ "$TIME_LIMIT" -le 0 ]; then
  echo "OJ_E2E_TIME_LIMIT must be above 0" >&2
  exit 2
fi
TEST_PID=""
WATCHDOG_PID=""

# Every process under the process $1, then $1: a kill in this order stops $1 last, so a shell that
# waits for $1 wakes only when the processes under it are killed too.
process_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do process_tree "$child"; done
  echo "$1"
}

# Kills the process $1 and every process under it.
kill_tree() {
  # shellcheck disable=SC2046 # one pid per word
  kill -KILL $(process_tree "$1") 2>/dev/null || true
}

# Kills the background job $1 (when set) and every process under it, and reaps it, so the shell
# prints no "Killed" line for it.
stop_job() {
  [ -n "$1" ] || return 0
  kill_tree "$1"
  wait "$1" 2>/dev/null || true
}

# Kills the tests and their watchdog when they still run (cleanup calls it, also after Ctrl-C:
# a background job does not get the terminal's SIGINT).
stop_tests() {
  stop_job "$TEST_PID"
  stop_job "$WATCHDOG_PID"
  TEST_PID=""
  WATCHDOG_PID=""
}

# Runs the command with the time limit and returns its status (137 when the limit killed it).
run_tests() {
  "$@" &
  TEST_PID=$!
  (
    sleep "$TIME_LIMIT"
    echo "the tests did not end within $TIME_LIMIT s (OJ_E2E_TIME_LIMIT): they are stopped" >&2
    kill_tree "$TEST_PID"
  ) &
  WATCHDOG_PID=$!
  local status=0
  wait "$TEST_PID" 2>/dev/null || status=$?
  TEST_PID=""
  stop_tests
  return "$status"
}

MODE=core
case "${1:-}" in
  snapshot | restore | invite)
    setup "${2:?work dir}"
    "$1"
    exit 0
    ;;
  "") ;;
  import) MODE=import ;;
  places) MODE=places ;;
  *)
    echo "usage: scripts/e2e.sh [import|places]" >&2
    exit 2
    ;;
esac

# Under $TMPDIR when it is set: mktemp -d without a template may ignore it (macOS uses the
# user's temp folder).
if [ -n "${TMPDIR:-}" ]; then
  TMP="$(mktemp -d "${TMPDIR%/}/openjournal-e2e.XXXXXXXX")"
else
  TMP="$(mktemp -d)"
fi
cleanup() {
  stop_tests
  stop_server || true
  # The second server of the places mode, when it was started.
  if [ -d "$TMP/real" ]; then stop_server "$TMP/real" || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
# A signal ends the script through exit, so the EXIT trap removes the temp folder.
trap 'exit 130' INT
trap 'exit 143' TERM

(cd "$ROOT/server" && go build -o "$TMP/openjournal" ./cmd/openjournal)

pick_ports "$TMP"
setup "$TMP"
mkdir -p "$OPENJOURNAL_DATA"
start_server

SELF="$ROOT/scripts/e2e.sh"

if [ "$MODE" = import ]; then
  # Every temp folder of the tests (also the real-data copies) goes in $TMP/scratch, so the EXIT
  # trap removes it even when swift test is killed. Each test makes the invites it needs, so none
  # is shared or spent twice.
  mkdir -m 700 "$TMP/scratch"
  run_tests env TMPDIR="$TMP/scratch" OJ_E2E_URL="$URL" \
    OJ_E2E_INVITE_CMD="$(printf '%q invite %q' "$SELF" "$TMP")" \
    swift test --package-path "$ROOT/Tools/openjournal-migrate" --filter ImportE2ETests
  exit 0
fi

if [ "$MODE" = places ]; then
  # Every temp folder of the tests goes in $TMP/scratch, as for the import.
  mkdir -m 700 "$TMP/scratch"
  REAL_URL=""
  REAL_INVITE_CMD=""
  if [ -n "${OJ_REAL_TIMELINE:-}" ]; then
    # The real-data test gets a second, fresh server: its own data, ports and log in $TMP/real.
    mkdir -m 700 "$TMP/real"
    ln -s "$TMP/openjournal" "$TMP/real/openjournal"
    pick_ports "$TMP/real"
    # In a subshell: setup sets TMP and the server variables.
    (
      setup "$TMP/real"
      mkdir -p "$OPENJOURNAL_DATA"
      start_server
    )
    REAL_URL="http://127.0.0.1:$(cat "$TMP/real/port")"
    REAL_INVITE_CMD="$(printf '%q invite %q' "$SELF" "$TMP/real")"
  fi
  run_tests env TMPDIR="$TMP/scratch" OJ_E2E_URL="$URL" \
    OJ_E2E_INVITE_CMD="$(printf '%q invite %q' "$SELF" "$TMP")" \
    OJ_E2E_URL_REAL="$REAL_URL" OJ_E2E_INVITE_CMD_REAL="$REAL_INVITE_CMD" \
    swift test --package-path "$ROOT/Tools/openjournal-migrate" --filter PlacesE2ETests
  exit 0
fi

# One invite for E2ETests, two for the two devices of SyncE2ETests.
INVITE="$("$TMP/openjournal" invite)"
INVITE2="$("$TMP/openjournal" invite)"
INVITE3="$("$TMP/openjournal" invite)"

run_tests env OJ_E2E_URL="$URL" OJ_E2E_HOME_URL="$HOME_URL" \
  OJ_E2E_INVITE="$INVITE" OJ_E2E_INVITE2="$INVITE2" OJ_E2E_INVITE3="$INVITE3" \
  OJ_E2E_SNAPSHOT_CMD="$(printf '%q snapshot %q' "$SELF" "$TMP")" \
  OJ_E2E_RESTORE_CMD="$(printf '%q restore %q' "$SELF" "$TMP")" \
  swift test --package-path "$ROOT/Packages/OpenJournalCore" --filter E2ETests
