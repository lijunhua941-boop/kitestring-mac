#!/bin/bash
# The whole desktop-host-tests suite in parts side by side (the tests mostly wait; one run takes 3.5 minutes).
#   bash scripts/test_desktop_host.sh [parts, default 4]      logs: build/test-desktop-host/<n>.log
set -euo pipefail
cd "$(dirname "$0")/.."
n=${1:-4}; out=build/test-desktop-host; mkdir -p "$out"
swift build --package-path mac --product desktop-host-tests >"$out/build.log" 2>&1 || { grep 'error:' "$out/build.log"; exit 1; }
bin=$(swift build --package-path mac --show-bin-path)/desktop-host-tests
total=$(grep -c '^test("' mac/Sources/desktop-host-tests/main.swift)
pids=(); bad=0; sum=0
for i in $(seq 1 "$n"); do KITE_TEST_SHARD=$i/$n "$bin" >"$out/$i.log" 2>&1 & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || bad=1; done
for i in $(seq 1 "$n"); do
  grep '^FAIL ' "$out/$i.log" || true
  r=$(grep '^RESULT ' "$out/$i.log" | tail -1); echo "$i/$n ${r:-no result}"
  k=$(sed -nE 's/^RESULT PASS=([0-9]+).*/\1/p' <<<"$r"); sum=$((sum + ${k:-0})); [[ -n $k ]] || bad=1
done
echo "passed $sum (test lines in the source: $total)"
exit $bad
