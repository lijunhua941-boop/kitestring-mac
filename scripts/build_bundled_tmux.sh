#!/bin/zsh
# Builds the tmux that ships inside Kitestring for Mac (Contents/Helpers/tmux): a self-contained
# universal (arm64 + x86_64) binary from pinned sources. libevent and utf8proc are linked
# statically; ncurses, libresolv and libSystem come from macOS (macOS 14+ ships tmux-256color
# terminfo, so none is bundled). Decision and evidence: docs/DECISIONS.md 5.11,
# tests/evidence/m1-spike-2026-10-21/RESULTS.md. Promoted from mac/spikes/m1/build_tmux.sh (C2).
#
# Usage: zsh scripts/build_bundled_tmux.sh [--version 3.6b|3.8] [--work DIR] [--out FILE] [--no-verify]
#   --version   tmux release to build (default: the bundled one, 3.6b). Only versions listed in
#               SOURCE_SHA below can be built; others are refused.
#   --work      download and build directory (default: build/bundled-tmux)
#   --out       where the finished binary goes (default: <work>/out/tmux-<version>)
#   --no-verify skip the product hash check (for a new toolchain; prints the hash to pin)
# Sources are verified against the SHA-256 Homebrew's formulas carry (homebrew-core history:
# 3.6b efd484f7, 3.8 05a6a059). The product is verified against PRODUCT_SHA: the build is
# reproducible for one toolchain (no timestamps, build paths remapped), so a mismatch means a
# different compiler/SDK or modified sources. Then re-pin deliberately and rerun the full
# `VT_TEST_TMUX=<binary> scripts/test_mac.sh`.
set -euo pipefail
repo=${0:A:h:h}
ver=3.6b
work=$repo/build/bundled-tmux
out=""
verify=1
while (( $# )); do
  case $1 in
    --version) ver=${2:?}; shift 2 ;;
    --work) work=${2:?}; shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --no-verify) verify=0; shift ;;
    *) print -u2 "用法：zsh scripts/build_bundled_tmux.sh [--version V] [--work DIR] [--out FILE] [--no-verify]"; exit 2 ;;
  esac
done

typeset -A SOURCE_SHA PRODUCT_SHA PRODUCT_SHA_27
SOURCE_SHA[tmux-3.6b]=390759d25fdba016887ec982b808927e637070fd7d03a8021f8ef3102b9ae3c7
SOURCE_SHA[tmux-3.8]=e79c699c7e949dccd0a4a125e17b8d1261e311b16979dbc8eb34542f3966d82e
SOURCE_SHA[libevent]=f7e9383b8c0baa81b687e5b5eecc01beefaf1b19b64151d95ed61647fe7a315c
SOURCE_SHA[utf8proc]=f564011d38b2888d583d510b08e69ffa15aa117155db1b9b49ef1dfe1fa25111
# Product hashes (universal binary), pinned 2026-10-22 with Command Line Tools (Apple clang 21.0.0
# clang-2100.1.1.101, macOS SDK 26.5; selected below whatever xcode-select says);
# two builds in different work directories gave the same bytes. 3.8 is built only for VT_TEST_TMUX runs.
# Second reproducible universal build with Command Line Tools, macOS SDK 27.2.
PRODUCT_SHA_27[tmux-3.6b]=31ccca3980f79aa9be26ba4bac2eb990aef1e372ebc82e79c64866303e9d4c88
PRODUCT_SHA[tmux-3.6b]=3497f14009a5c027ec3d429f891fc1885713daf05a1e4d17e8dae72a39fb6f0b
PRODUCT_SHA[tmux-3.8]=bc1e6a513a7757b9e18c8f6dfc0c3ad5229cb796d2fd103a1ac81c401fc338c2

[[ -n ${SOURCE_SHA[tmux-$ver]:-} ]] || { print -u2 "不支持的 tmux 版本：$ver（只能构建 ${(k)SOURCE_SHA[(I)tmux-*]}）"; exit 2; }
mkdir -p "$work/src" "$work/out"
work=${work:A}
[[ -n $out ]] || out=$work/out/tmux-$ver

typeset -A url file
url[tmux]=https://github.com/tmux/tmux/releases/download/$ver/tmux-$ver.tar.gz
url[libevent]=https://github.com/libevent/libevent/releases/download/release-2.1.13-stable/libevent-2.1.13-stable.tar.gz
url[utf8proc]=https://github.com/JuliaStrings/utf8proc/archive/refs/tags/v2.12.0.tar.gz
file[tmux]=$work/src/tmux-$ver.tar.gz
file[libevent]=$work/src/libevent-2.1.13-stable.tar.gz
file[utf8proc]=$work/src/utf8proc-2.12.0.tar.gz
typeset -A want
want[tmux]=${SOURCE_SHA[tmux-$ver]}
want[libevent]=${SOURCE_SHA[libevent]}
want[utf8proc]=${SOURCE_SHA[utf8proc]}
for name in tmux libevent utf8proc; do
  if [[ ! -f ${file[$name]} ]]; then
    python3 "$repo/scripts/fetch-pinned.py" "${url[$name]}" "${file[$name]}" "${want[$name]}"
  fi
  got=$(/usr/bin/shasum -a 256 "${file[$name]}" | cut -d' ' -f1)
  [[ $got == ${want[$name]} ]] || { print -u2 "源码校验失败：$name $got（应为 ${want[$name]}）"; exit 1; }
  print "源码已校验：$name $got"
done

export MACOSX_DEPLOYMENT_TARGET=14.0 ZERO_AR_DATE=1 SOURCE_DATE_EPOCH=0
# The pins are for the Command Line Tools' compiler and SDK; Xcode's are newer and give other bytes.
# Use them whatever xcode-select points at (build 104: a fresh worktree built with Xcode's clang
# missed the pin). KITE_TMUX_DEVELOPER_DIR picks another toolchain (then expect to re-pin).
if [[ -n ${KITE_TMUX_DEVELOPER_DIR:-} ]]; then
  export DEVELOPER_DIR=$KITE_TMUX_DEVELOPER_DIR
elif [[ -d /Library/Developer/CommandLineTools/usr/bin ]]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
print "工具链：$(xcrun clang --version | head -1)；SDK $(xcrun --sdk macosx --show-sdk-version)（DEVELOPER_DIR=${DEVELOPER_DIR:-xcode-select}）"
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
  b=$work/build-$ver-$arch p=$work/prefix-$ver-$arch
  rm -rf "$b" "$p"; mkdir -p "$b" "$p/lib" "$p/include"
  for name in tmux libevent utf8proc; do mkdir -p "$b/$name"; tar -xzf "${file[$name]}" -C "$b/$name" --strip-components 1; done
  host=$([[ $arch == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  # Build paths never reach the binary (assert messages carry __FILE__): reproducible across work dirs.
  cflags="-arch $arch -isysroot $sdk -mmacosx-version-min=14.0 -O2 -ffile-prefix-map=$b=/kitestring-tmux -ffile-prefix-map=$p=/kitestring-prefix"
  (cd "$b/libevent" && ./configure --host=$host --prefix="$p" --disable-shared --enable-static \
      --disable-openssl --disable-samples --disable-libevent-regress --disable-debug-mode \
      CFLAGS="$cflags" >/dev/null && make -j"${KITE_BUILD_JOBS:-4}" >/dev/null && make install >/dev/null)
  (cd "$b/utf8proc" && make -j"${KITE_BUILD_JOBS:-4}" libutf8proc.a CFLAGS="$cflags" >/dev/null \
      && cp libutf8proc.a "$p/lib/" && cp utf8proc.h "$p/include/")
  (cd "$b/tmux" && ./configure --host=$host --prefix=/usr/local --enable-utf8proc --disable-jemalloc --disable-dependency-tracking \
      CFLAGS="$cflags -I$p/include" LDFLAGS="-arch $arch -L$p/lib" \
      LIBEVENT_CFLAGS="-I$p/include" LIBEVENT_LIBS="$p/lib/libevent_core.a" \
      LIBUTF8PROC_CFLAGS="-I$p/include" LIBUTF8PROC_LIBS="$p/lib/libutf8proc.a" >/dev/null \
      && make -j"${KITE_BUILD_JOBS:-4}" >/dev/null)
  cp "$b/tmux/tmux" "$work/out/tmux-$ver-$arch"
done
mkdir -p "${out:h}"
lipo -create -output "$out" "$work/out/tmux-$ver-arm64" "$work/out/tmux-$ver-x86_64"
rm -f "$work/out/tmux-$ver-arm64" "$work/out/tmux-$ver-x86_64"
chmod 755 "$out"
got=$(/usr/bin/shasum -a 256 "$out" | cut -d' ' -f1)
print "产物：$out"
print "版本：$("$out" -V)"
print "SHA-256：$got"
# Only system libraries: anything else would not exist on a clean Mac.
if otool -L "$out" | grep -E '^[[:space:]]' | awk '{print $1}' | grep -Ev '^/usr/lib/' | grep -q .; then
  print -u2 "产物链接了非系统库："; otool -L "$out" >&2; exit 1
fi
if (( verify )); then
  pin=${PRODUCT_SHA[tmux-$ver]:-}
  if [[ $got != $pin && $got != ${PRODUCT_SHA_27[tmux-$ver]:-} ]]; then
    # Moved aside: the App build must never pick up an unpinned binary left in place.
    mv -f "$out" "$out.unpinned"
    print -u2 "产物哈希与脚本内固定值不一致（固定值 $pin），已移到 $out.unpinned。换了编译器或 SDK 时用 --no-verify 构建，跑完整回归后再更新 PRODUCT_SHA。"
    exit 1
  fi
  print "产物哈希与固定值一致。"
fi
