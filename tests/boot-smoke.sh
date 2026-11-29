#!/usr/bin/env bash
# Minimal boot smoke test: import the guest image, run dsh-serve, wait for the port.
# Prints the elapsed seconds and the tail of the server log; no assertions that can
# hide the reason, because the point is to see where the boot stalls.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ISH_BUILD="${ISH_BUILD:-$ROOT/ish-arm64/build-arm64-release}"
TARBALL="${1:-$ROOT/build/root.tar.gz}"
WORK="${WORK:-$ROOT/build/boot-smoke}"
PORT="${DSH_TEST_PORT:-3191}"
LIMIT="${SMOKE_TIMEOUT:-600}"

[ -f "$TARBALL" ] || { echo "missing $TARBALL"; exit 2; }
[ -x "$ISH_BUILD/ish" ] || { echo "missing emulator"; exit 2; }

rm -rf "$WORK"; mkdir -p "$WORK"
echo "== import (size $(du -h "$TARBALL" | cut -f1))"
t0=$(date +%s)
"$ISH_BUILD/tools/fakefsify" "$TARBALL" "$WORK/fakefs" >"$WORK/import.log" 2>&1
if [ $? -ne 0 ]; then echo "import FAILED"; tail -20 "$WORK/import.log"; exit 1; fi
echo "   import took $(( $(date +%s) - t0 ))s"

echo "== launch dsh-serve on $PORT"
( "$ISH_BUILD/ish" -f "$WORK/fakefs" /bin/sh -c "DSH_PORT=$PORT DSH_DEBUG_DUMP=1 dsh-serve" 2>&1 \
    | sed '/expose_wasm/d' > "$WORK/serve.log" ) &
SERVE=$!
cleanup() {
    kill "$SERVE" 2>/dev/null
    pkill -f "$WORK/fakefs" 2>/dev/null
}
trap cleanup EXIT

start=$(date +%s)
ready=0
for i in $(seq 1 "$LIMIT"); do
    # The iSH CLI does not forward the guest loopback the way the app does, so a
    # host curl is not a reliable readiness signal here. The server prints its URL
    # once it is listening, which is what we look for.
    if grep -q 'dsh web: http' "$WORK/serve.log" 2>/dev/null; then
        ready=1
        echo "SERVING after $(( $(date +%s) - start ))s"
        break
    fi
    if [ $((i % 30)) -eq 0 ]; then
        echo "   ...${i}s still waiting; serve.log lines: $(wc -l < "$WORK/serve.log" 2>/dev/null || echo 0)"
    fi
    sleep 1
done

if [ "$ready" -eq 0 ]; then
    echo "NOT READY within ${LIMIT}s" >&2
fi

echo "== serve.log (last 200 lines)"
tail -200 "$WORK/serve.log" 2>/dev/null
echo "== serve.log line count: $(wc -l < "$WORK/serve.log" 2>/dev/null || echo 0)"
echo "== curl /api-free index"
curl -s -o /dev/null -w 'http=%{http_code} bytes=%{size_download}\n' "http://127.0.0.1:$PORT/" || true
# Fail the step when the server never came up. Exiting 0 here made this the one
# check that could never catch the thing it exists to catch.
exit $((1 - ready))
