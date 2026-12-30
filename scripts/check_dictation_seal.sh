#!/bin/zsh
# Build 109 (M1): the dictation runtime never writes inside the signed App. Starts each of the
# three processes the way the App's login agents do (bin/kite-dictation <role>), briefly, with a
# temporary HOME and data folder, loopback ports of its own and no Claude Code / Codex, then checks
# that not one file appeared or changed under the runtime.
#
#   --runtime DIR  a runtime made by scripts/build_dictation_runtime.sh: checked on an APFS clone
#                  (never the original), with the launcher compiled from this checkout's
#                  voice/service/tools/bundle/kite-dictation.c. Afterwards a control run starts the
#                  second engine the old way (python3 -I, no -B) on the same clone and must see new
#                  files, so the check is known to notice them.
#   --app APP      a built Kitestring for Mac (scripts/release_mac_app.sh after signing): its own
#                  launcher, then `codesign --verify --deep --strict` of the App must still pass.
#   --seconds N    how long the Node service may run (default 6); Python and whisper-server end by
#                  themselves without models (python after its imports, which is where it used to
#                  write __pycache__).
# Exit 0: nothing written (and, --app, the signature holds); 1: something was; 2: usage. Nothing is
# registered with launchd, no port outside 127.0.0.1, no file outside the temporary folder.
set -euo pipefail
REPO=${0:A:h:h}
runtime="" app="" seconds=6
while (( $# )); do
  case $1 in
    --runtime) runtime=${2:?}; shift 2 ;;
    --app) app=${2:?}; shift 2 ;;
    --seconds) seconds=${2:?}; shift 2 ;;
    *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
  esac
done
[[ -n $runtime || -n $app ]] && [[ -z $runtime || -z $app ]] || { print -u2 "给 --runtime DIR 或 --app APP 其中一个"; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/kite-seal.XXXXXX")
pids=()
cleanup() {
  local p; for p in "${pids[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  rm -rf -- "$work"
}
trap cleanup EXIT INT TERM

if [[ -n $runtime ]]; then
  [[ -x $runtime/python/bin/python3.11 && -f $runtime/asr2/server.py ]] || { print -u2 "不是本机听写的运行环境：$runtime"; exit 2; }
  dir=$work/Dictation
  cp -cR "$runtime" "$dir" 2>/dev/null || ditto "$runtime" "$dir"
  clang -arch arm64 -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror -o "$dir/bin/kite-dictation" \
    "$REPO/voice/service/tools/bundle/kite-dictation.c"
  root=$dir
else
  dir=$app/Contents/Resources/Dictation
  [[ -x $dir/bin/kite-dictation ]] || { print -u2 "这个 App 不带本机听写：$app"; exit 2; }
  codesign --verify --deep --strict "$app" || { print -u2 "启动前 App 的签名就不完整：$app"; exit 1; }
  root=$app
fi

# Every file and folder with size and modification time: any write shows.
snapshot() { (cd "$1" && find . \( -type f -o -type d -o -type l \) -print0 | xargs -0 stat -f '%N %z %m' | LC_ALL=C sort) }
before=$work/before.txt after=$work/after.txt
snapshot "$root" > "$before"

home=$work/home
mkdir -p "$home"
base=$(( 40000 + RANDOM % 20000 ))
run_role() {   # role, seconds at most
  local role=$1 limit=$2 pid i
  env -i HOME="$home" USER="${USER:-nobody}" LOGNAME="${USER:-nobody}" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$work/tmp/" \
    KITE_DICTATION_HOME="$work/data" DICTATE_PORT=$base WHISPER_PORT=$(( base + 1 )) ASR2_PORT=$(( base + 2 )) \
    CLAUDE_BIN=/nonexistent/claude CODEX_BIN=/nonexistent/codex \
    "$dir/bin/kite-dictation" "$role" &
  pid=$!; pids+=($pid)
  for (( i = 0; i < limit * 10; i++ )); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill "$pid" 2>/dev/null || true
  for (( i = 0; i < 30; i++ )); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}
mkdir -p "$work/tmp"
run_role asr2 30
run_role whisper 10
run_role service "$seconds"
snapshot "$root" > "$after"

rc=0
if ! cmp -s "$before" "$after"; then
  print -u2 "FAIL 本机听写的进程在运行环境里写了文件："
  { diff "$before" "$after" | grep '^[<>]' | head -20 >&2; } || true
  rc=1
else
  print "PASS 三个进程（asr2、whisper、service）都没有在运行环境里写任何文件（$(wc -l < "$before" | tr -d ' ') 项不变）"
fi
logs=$home/Library/Logs/Kitestring
[[ -s $logs/dictation-asr2.log ]] && grep -q -E "IndexError|Traceback|sherpa" "$logs/dictation-asr2.log" \
  && print "  第二引擎跑完了导入（没有模型时在加载模型处停下，日志：$(tail -1 "$logs/dictation-asr2.log" | cut -c1-80)）" \
  || print "  提示：第二引擎的日志里看不出它跑到了模型加载（$logs/dictation-asr2.log）"

if [[ -n $app ]]; then
  if codesign --verify --deep --strict "$app" 2>"$work/codesign.txt"; then
    print "PASS 启动过本机听写后 codesign --verify --deep --strict 仍通过"
  else
    print -u2 "FAIL 启动过本机听写后 App 的签名坏了："; cat "$work/codesign.txt" >&2
    rc=1
  fi
elif (( rc == 0 )); then
  # Control: the old launch (python3 -I without -B) on the same clone must write, or this check
  # could not have seen it.
  env -i HOME="$home" PATH=/usr/bin:/bin ASR2_PORT=$(( base + 2 )) ASR2_MODEL_DIR="$work/data/models" \
    "$dir/python/bin/python3.11" -I "$dir/asr2/server.py" >/dev/null 2>&1 || true
  snapshot "$root" > "$work/control.txt"
  written=$(diff "$after" "$work/control.txt" | grep -c '^>' || true)
  if (( written > 0 )); then print "PASS 对照：旧的启动方式（python3 -I，没有 -B）写进了 $written 项，检查看得见这种写入"
  else print -u2 "FAIL 对照：旧的启动方式也没写任何东西，检查证明不了什么"; rc=1; fi
fi
exit $rc
