#!/bin/bash
# The helper's whole suite (vibe-host-tests) in parts side by side. Same cases as scripts/test_mac.sh runs in one go.
#   bash scripts/test_mac_shards.sh [parts, default 3]      logs: build/test-mac-shards/<n>.log
set -euo pipefail
# Each part in a terminal session of its own: closing a session ends the processes that share one with it
# (Reaper.members), and side by side the parts would end each other.
part() { VT_TEST_SHARD=$1 exec python3 -I -c 'import subprocess,sys; sys.exit(abs(subprocess.call(sys.argv[1:], start_new_session=True)))' mac/.build/debug/vibe-host-tests; }
cd "$(dirname "$0")/.."
ulimit -n 8192 2>/dev/null || true
n=${1:-3}; out=build/test-mac-shards; mkdir -p "$out"
swift build -j "${KITE_BUILD_JOBS:-4}" -c debug --package-path mac --disable-sandbox --scratch-path mac/.build --product vibe-host-tests >/dev/null
swift build -j "${KITE_BUILD_JOBS:-4}" -c debug --package-path mac --disable-sandbox --scratch-path mac/.build --product vibe-host >/dev/null
pids=()
for i in $(seq 1 "$n"); do part "$i/$n" >"$out/$i.log" 2>&1 & pids+=($!); done
bad=0
for p in "${pids[@]}"; do wait "$p" || bad=1; done
for i in $(seq 1 "$n"); do grep -E '^FAIL ' "$out/$i.log" || true; r=$(tail -1 "$out/$i.log"); echo "$i/$n $r"; [[ $r == RESULT* ]] || bad=1; done
exit $bad
