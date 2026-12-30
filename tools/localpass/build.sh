#!/bin/bash
set -eu
cd "$(dirname "$0")"
dir=build/LocalPass.app/Contents
mkdir -p "$dir/MacOS"
cat >"$dir/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIdentifier</key><string>org.kitestring.community.LocalPass</string>
<key>CFBundleName</key><string>LocalPass</string>
<key>CFBundleExecutable</key><string>LocalPass</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos14.0" LocalPass.swift -o "$dir/MacOS/LocalPass"
xcrun strip -S "$dir/MacOS/LocalPass"
codesign --force --sign - build/LocalPass.app
codesign --verify --deep --strict build/LocalPass.app
printf '%s\n' 'LocalPass built in tools/localpass/build/'
