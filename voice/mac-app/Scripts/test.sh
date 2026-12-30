#!/bin/bash
# Runs the unit tests (Swift Testing) with only the Command Line Tools installed.
set -euo pipefail
cd "$(dirname "$0")/.."

FLAGS=()
DEV="$(xcode-select -p)"
if [[ "$DEV" == *CommandLineTools* ]]; then
    # The CLT ship Testing.framework outside the default search paths.
    FW="$DEV/Library/Developer/Frameworks"
    LIB="$DEV/Library/Developer/usr/lib"
    FLAGS=(-Xswiftc -F"$FW" -Xlinker -F"$FW" -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$LIB")
fi

swift test "${FLAGS[@]}" "$@"
