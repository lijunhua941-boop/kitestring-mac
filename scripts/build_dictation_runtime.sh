#!/bin/zsh
# Builds the dictation runtime Kitestring for Mac can carry: everything the
# dictation service needs except the models, which the App downloads when the user turns local
# dictation on (manifest.json lists them with their sha256).
#
#   Dictation/
#     VERSION              runtime version (content hash), compared by the App on every start
#     manifest.json        the models: URL, size, sha256, how to unpack, what must be there after
#     bin/node             Node.js (official build), runs the service
#     bin/whisper-server   whisper.cpp v1.9.4 + voice/service/patches/whisper-1.9.4-lid-once.patch,
#                          Metal and CoreML, static, Apple Silicon
#     python/              CPython 3.11 (python-build-standalone) with sherpa-onnx and numpy
#     service/dictate.mjs  voice/service/proxy.mjs and its modules as one minified file (esbuild);
#                          service/dict.html, the dictionary page
#     asr2/server.py       the second engine (Qwen3-ASR via sherpa-onnx)
#     bin/kite-dictation   the launcher the App's login agents run (voice/service/tools/bundle/kite-dictation.c)
#     LICENSES/            the components' licenses
#
# Not in it: web.mjs and the browser pages, the nightly optional local sources jobs, tests, eval data,
# the README. The result is scanned locally before packaging.
#
# Usage: zsh scripts/build_dictation_runtime.sh [--out DIR] [--cache DIR] [--skip-whisper]
#   --out    default build/dictation-runtime (the folder Dictation/ is made inside it)
#   --cache  default build/dictation-cache: verified downloads and the whisper.cpp build, reused
#   --skip-whisper  reuse the cached whisper-server without rebuilding (it is rebuilt when missing)
# Optional, separate Apple Silicon build. No publisher signing identity is used.
set -euo pipefail
REPO=${0:A:h:h}
out=$REPO/build/dictation-runtime cache=$REPO/build/dictation-cache skip_whisper=0
while (( $# )); do
  case $1 in
    --out) out=${2:?}; shift 2 ;;
    --cache) cache=${2:?}; shift 2 ;;
    --skip-whisper) skip_whisper=1; shift ;;
    *) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
  esac
done
[[ $(uname -m) == arm64 ]] || { print -u2 "只在 Apple Silicon 上构建（运行环境只支持 arm64）"; exit 1; }

# ---- pinned inputs (2026-11-07; the same versions as the service running on the user's Mac) ----
NODE_VERSION=25.6.1
NODE_URL=https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-darwin-arm64.tar.xz
NODE_SHA=d5c37f04d4006741574730871148839f254f3b3940f5afd70f7d1e70970c90e3
PY_URL=https://github.com/astral-sh/python-build-standalone/releases/download/20260414/cpython-3.11.15%2B20260414-aarch64-apple-darwin-install_only_stripped.tar.gz
PY_SHA=7089d127a9933d860b3e4ae704234c664d2713825f27c0c6b89dd399adabbdf6
# name url sha256
WHEELS=(
  "sherpa_onnx-1.13.8-cp311-cp311-macosx_11_0_arm64.whl https://files.pythonhosted.org/packages/a9/74/dafb3c1c1ff82fc00abd098ade44811e48f3af88b4e3c2f1628567d0e80b/sherpa_onnx-1.13.8-cp311-cp311-macosx_11_0_arm64.whl 8bb2b86ce44b5c5bb9949977177ddc36954c51097f81284d5ac48588e821ec07"
  "sherpa_onnx_core-1.13.8-py3-none-macosx_11_0_arm64.whl https://files.pythonhosted.org/packages/8c/2a/2a47b423fe009bbbcb6d7eed7bcba755d6f9ae923b5664c7208128c32d06/sherpa_onnx_core-1.13.8-py3-none-macosx_11_0_arm64.whl 9312bbd46c93e31cecd3abda9cc8e71881d86cc3da3c35c7445ab04025b9fc3e"
  "numpy-2.4.6-cp311-cp311-macosx_14_0_arm64.whl https://files.pythonhosted.org/packages/ad/40/40a40ee0ddf7ceb782c49af278894b686e586d65d8c1889c8b5da01a3d7d/numpy-2.4.6-cp311-cp311-macosx_14_0_arm64.whl 4cfe66903cc32a9921a6733d96b19bb6abf310397581bbad89c228f5abaf0ee8"
)
WHISPER_TAG=v1.9.4 WHISPER_COMMIT=927cfce34f31707e17f2bff35c349632fb9e2c3a

service=$REPO/voice/service
mkdir -p "$cache/dl"
step() { print -- "== $*"; }
sha_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
# A verified download, reused from the cache when its sha256 still matches.
fetch() {
  local url=$1 sha=$2 name=$3 file=$cache/dl/$3
  if [[ -f $file && $(sha_of "$file") == $sha ]]; then print -r -- "$file"; return; fi
  python3 "$REPO/scripts/fetch-pinned.py" "$url" "$file" "$sha" || return 1
  print -r -- "$file"
}

stage=$out/Dictation.new
rm -rf -- "$stage"; mkdir -p "$stage/bin" "$stage/service" "$stage/asr2" "$stage/LICENSES"

step "Node.js $NODE_VERSION"
node_tar=$(fetch "$NODE_URL" "$NODE_SHA" node-v$NODE_VERSION-darwin-arm64.tar.xz)
tar -xJf "$node_tar" -C "$stage" --strip-components 2 "node-v$NODE_VERSION-darwin-arm64/bin/node"
mv "$stage/node" "$stage/bin/node" 2>/dev/null || true
tar -xJOf "$node_tar" "node-v$NODE_VERSION-darwin-arm64/LICENSE" > "$stage/LICENSES/node.txt"
[[ $("$stage/bin/node" --version) == v$NODE_VERSION ]]

step "Python 3.11 与 sherpa-onnx"
py_tar=$(fetch "$PY_URL" "$PY_SHA" cpython-3.11.15-aarch64-apple-darwin-install_only_stripped.tar.gz)
tar -xzf "$py_tar" -C "$stage"   # → python/
cp "$stage/python/lib/python3.11/LICENSE.txt" "$stage/LICENSES/python.txt"
cp -R "$service/tools/bundle/licenses" "$stage/LICENSES/python-components"
# What a server needs no copy of: the GUI toolkit, the bundled test suite, IDLE, ensurepip.
rm -rf -- "$stage/python/lib/python3.11/"{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3} "$stage/python/lib/"{tcl,tk,itcl,thread}*(N) \
  "$stage/python/lib/"lib{tcl,tk}*(N) "$stage/python/lib/python3.11/lib-dynload/"{_tkinter,_test}*(N) "$stage/python/share" "$stage/python/include"
wheels=()
for spec in "${WHEELS[@]}"; do
  parts=(${=spec}); wheels+=("$(fetch "${parts[2]}" "${parts[3]}" "${parts[1]}")")
done
"$stage/python/bin/python3" -I -B -m pip install --quiet --no-index --no-deps --no-compile --disable-pip-version-check "${wheels[@]}"
"$stage/python/bin/python3" -I -B -m pip uninstall --quiet --yes pip setuptools 2>/dev/null || true
rm -rf -- "$stage/python/bin/"{pip,pip3,pip3.11,idle3,idle3.11,pydoc3,pydoc3.11,2to3,2to3-3.11} 2>/dev/null || true
site=$stage/python/lib/python3.11/site-packages
for d in sherpa_onnx sherpa_onnx_core numpy; do
  lic=( "$site"/${d}-*.dist-info/{LICENSE*,licenses/*}(N.) )
  # sherpa_onnx_core carries no license file: it is built from the same repository as sherpa_onnx
  # (its METADATA says Apache-2.0), so it gets sherpa_onnx's text.
  if (( ! ${#lic} )) && [[ $d == sherpa_onnx_core ]] && grep -qx "License: Apache-2.0" "$site"/${d}-*.dist-info/METADATA; then
    lic=( "$site"/sherpa_onnx-*.dist-info/licenses/LICENSE(N.) )
  fi
  (( ${#lic} )) || { print -u2 "$d 的许可证没找到"; exit 1; }
  cp "${lic[1]}" "$stage/LICENSES/python-$d.txt"
done
# sherpa_onnx_core ships ONNX Runtime; its license and notices are kept in tools/bundle/licenses.
# grep reads everything (no -m1): stopping early would end strings with SIGPIPE under pipefail.
ort=( ${(f)"$(strings -a "$site/sherpa_onnx/lib/libonnxruntime.dylib" | grep -xE '1\.[0-9]+\.[0-9]+')"} ); ort=${ort[1]}
[[ $ort == 1.28.2 ]] || { print -u2 "ONNX Runtime 是 ${ort:-?}，tools/bundle/licenses 里的许可证是 1.28.2 的"; exit 1; }
"$stage/python/bin/python3" -I -B -c 'import sherpa_onnx, numpy; assert hasattr(sherpa_onnx.OfflineRecognizer, "from_qwen3_asr")'

step "whisper.cpp $WHISPER_TAG（补丁、Metal、CoreML、静态链接）"
wsrc=$cache/whisper.cpp wbin=$cache/whisper-server
if (( ! skip_whisper )) || [[ ! -x $wbin ]]; then
  if [[ ! -d $wsrc/.git ]]; then git clone --quiet --depth 1 --branch "$WHISPER_TAG" https://github.com/ggml-org/whisper.cpp "$wsrc"; fi
  [[ $(git -C "$wsrc" rev-parse HEAD) == $WHISPER_COMMIT ]] || { print -u2 "whisper.cpp 不是 $WHISPER_TAG 的提交"; exit 1; }
  # Use only files from the pinned commit. Do not reset or clean a user's source cache.
  source_tree=$(mktemp -d "$cache/whisper-src.XXXXXXXX")
  trap 'rm -rf -- "$source_tree"' EXIT
  git -C "$wsrc" archive "$WHISPER_COMMIT" | tar -xf - -C "$source_tree"
  wsrc=$source_tree
  /usr/bin/patch -s -d "$wsrc" -p1 < "$service/patches/whisper-1.9.4-lid-once.patch"
  cmake -S "$wsrc" -B "$source_tree/out" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    "-DCMAKE_C_FLAGS=-ffile-prefix-map=\"$cache\"=/kitestring-runtime" \
    "-DCMAKE_CXX_FLAGS=-ffile-prefix-map=\"$cache\"=/kitestring-runtime" \
    "-DCMAKE_OBJC_FLAGS=-ffile-prefix-map=\"$cache\"=/kitestring-runtime" \
    "-DCMAKE_OBJCXX_FLAGS=-ffile-prefix-map=\"$cache\"=/kitestring-runtime" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DGGML_NATIVE=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DWHISPER_COREML=1 -DWHISPER_COREML_ALLOW_FALLBACK=1 \
    -DWHISPER_BUILD_EXAMPLES=ON -DWHISPER_BUILD_TESTS=OFF -DWHISPER_SDL2=OFF -DWHISPER_CURL=OFF > "$cache/whisper-cmake.log"
  cmake --build "$source_tree/out" --config Release -j "${KITE_BUILD_JOBS:-4}" --target whisper-server > "$cache/whisper-build.log"
  cp "$source_tree/out/bin/whisper-server" "$wbin"
fi
cp "$wbin" "$stage/bin/whisper-server"
git -C "$cache/whisper.cpp" show "${WHISPER_COMMIT}:LICENSE" > "$stage/LICENSES/whisper.cpp.txt"
# Static: nothing outside the system frameworks.
if otool -L "$stage/bin/whisper-server" | tail -n +2 | grep -v -E '^\s+/(System/Library|usr/lib)/' | grep -q .; then
  print -u2 "whisper-server 链接了系统以外的库："; otool -L "$stage/bin/whisper-server" >&2; exit 1
fi

step "启动器 kite-dictation"
clang -arch arm64 -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror -o "$stage/bin/kite-dictation" "$service/tools/bundle/kite-dictation.c"

step "听写服务（一个文件）"
tool=$cache/bundle-tool
mkdir -p "$tool"; cp "$service/tools/bundle/package.json" "$service/tools/bundle/package-lock.json" "$tool/"
(cd "$tool" && npm ci --silent --no-audit --no-fund --ignore-scripts=false) >/dev/null
[[ -e $service/node_modules ]] || { print -u2 "voice/service/node_modules 不在（npm ci 一次，请使用 npm ci --ignore-scripts）"; exit 1; }
"$tool/node_modules/.bin/esbuild" "$service/proxy.mjs" --bundle --platform=node --format=esm --target=node25 \
  --minify --legal-comments=none --log-level=warning \
  --banner:js="import { createRequire as __kiteRequire } from 'node:module'; const require = __kiteRequire(import.meta.url);" \
  --outfile="$stage/service/dictate.mjs"
cp "$service/dict.html" "$stage/service/"
cp "$service/asr2/server.py" "$stage/asr2/"
for m in opencc-js pinyin-pro; do
  lic=( "$service/node_modules/$m"/{LICEN[CS]E*,THIRD_PARTY_LICENSES*}(N.) )
  (( ${#lic} )) || { print -u2 "$m 的许可证没找到"; exit 1; }
  for f in "${lic[@]}"; do cp "$f" "$stage/LICENSES/npm-$m-${f:t}"; done
done
cp "$REPO/voice/service/tools/bundle/MODELS-LICENSES.md" "$stage/LICENSES/models.md"
cp "$REPO/voice/service/tools/bundle/manifest.json" "$stage/manifest.json"

step "检查"
python3 -I "$REPO/scripts/prepare_dictation_payload.py" "$stage"
python3 "$REPO/scripts/check-bundle.py" "$stage"
node --check "$stage/service/dictate.mjs"
# The version: a hash of every file, so any change makes the App reinstall.
(cd "$stage" && find . -type f ! -name VERSION -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-16) > "$stage/VERSION"
rm -rf -- "$out/Dictation"; mv "$stage" "$out/Dictation"
print "== 完成：$out/Dictation（$(du -sh "$out/Dictation" | cut -f1)，版本 $(cat "$out/Dictation/VERSION")）"
