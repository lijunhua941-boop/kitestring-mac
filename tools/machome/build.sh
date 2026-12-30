#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="Mac Home.app"
out="$app/Contents/MacOS"
res="$app/Contents/Resources"
mkdir -p "$out" "$res" Home.iconset
cp Info.plist "$app/Contents/"
cp engine/vendor/golang.org/x/net/LICENSE "$res/Go-Net-License.txt"
swift Icon.swift
for n in 16 32 128 256 512; do
 sips -Z "$n" Icon.png --out "Home.iconset/icon_${n}x${n}.png" >/dev/null
 sips -Z "$((n*2))" Icon.png --out "Home.iconset/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns Home.iconset -o "$res/Home.icns"
jobs=()
for arch in arm64 x86_64;do
 ga=$arch
 if [[ "$arch" = x86_64 ]];then ga=amd64;fi
 (cd engine;CGO_ENABLED=0 GOARCH=$ga go build -trimpath -ldflags="-s -w" -o "../bridge-$arch" .)&
 jobs+=($!)
 swiftc -O -target "$arch-apple-macos14.0" Home.swift View.swift Family.swift Developer.swift -o "ui-$arch" &
 jobs+=($!)
done
for job in "${jobs[@]}"; do wait "$job"; done
lipo -create bridge-arm64 bridge-x86_64 -output "$out/HomeBridge"
lipo -create ui-arm64 ui-x86_64 -output "$out/MacHome"
codesign --force --options runtime --sign "${SIGN:--}" "$out/HomeBridge"
codesign --force --options runtime --sign "${SIGN:--}" "$app"
codesign --verify --deep --strict "$app"
