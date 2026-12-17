#!/usr/bin/env bash
# End-to-end test: real Go server plus the Swift client.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
SERVER_PID=""

cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

(cd "$ROOT/server" && go build -o "$TMP/openjournal" ./cmd/openjournal)

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
export OPENJOURNAL_DATA="$TMP/data"
export OPENJOURNAL_LISTEN="127.0.0.1:$PORT"
mkdir -p "$OPENJOURNAL_DATA"

"$TMP/openjournal" serve >"$TMP/server.log" 2>&1 &
SERVER_PID=$!

URL="http://127.0.0.1:$PORT"
ready=0
for _ in $(seq 1 100); do
  if curl -fsS "$URL/v1/health" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.1
done
if [ "$ready" != 1 ]; then
  echo "server did not become ready" >&2
  cat "$TMP/server.log" >&2
  exit 1
fi

INVITE="$("$TMP/openjournal" invite)"

OJ_E2E_URL="$URL" OJ_E2E_INVITE="$INVITE" \
  swift test --package-path "$ROOT/Packages/OpenJournalCore" --filter E2ETests
