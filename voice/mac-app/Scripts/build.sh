#!/bin/bash
# Builds and signs build/DictationMenu.app using only the Command Line Tools.
#
#   Scripts/build.sh                      arm64, signed with the user's stable Apple Development identity
#   FV_SIGN_IDENTITY=- Scripts/build.sh   ad-hoc signature (privacy permissions will NOT survive rebuilds)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

ARCH="${ARCH:-arm64}"
TARGET="$ARCH-apple-macos14.0"
# Stable identity => stable designated requirement => TCC grants (mic, Accessibility) survive rebuilds.
IDENTITY="${FV_SIGN_IDENTITY:--}"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

OUT="$ROOT/build"
STAGE="$OUT/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/obj"
APP="$STAGE/DictationMenu.app"
FLAGS=(-O -swift-version 5 -target "$TARGET" -module-cache-path "$STAGE/obj/module-cache")

echo "==> compiling ($TARGET)"
swiftc "${FLAGS[@]}" -parse-as-library -module-name DictationMenuCore \
    -emit-module -emit-module-path "$STAGE/obj/DictationMenuCore.swiftmodule" \
    -emit-library -static -o "$STAGE/obj/libDictationMenuCore.a" Sources/DictationMenuCore/*.swift
# main.swift uses top-level code, so the app module is compiled without -parse-as-library.
swiftc "${FLAGS[@]}" -module-name DictationMenu -I "$STAGE/obj" -L "$STAGE/obj" -lDictationMenuCore \
    -o "$STAGE/obj/DictationMenu" Sources/DictationMenu/*.swift

echo "==> assembling bundle"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$STAGE/obj/DictationMenu" "$APP/Contents/MacOS/DictationMenu"
sed "s|\$(BUILD_NUMBER)|$BUILD_NUMBER|g" Resources/Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> signing"
codesign --force --sign "$IDENTITY" --identifier org.kitestring.dictationmenu "$APP"
codesign --verify --deep --strict "$APP"

rm -rf "$OUT/DictationMenu.app"
mv "$APP" "$OUT/DictationMenu.app"
rm -rf "$STAGE"
codesign -dv "$OUT/DictationMenu.app" 2>&1 | grep -E "^(Identifier|Authority=Apple Development|TeamIdentifier)"
echo "$OUT/DictationMenu.app"
