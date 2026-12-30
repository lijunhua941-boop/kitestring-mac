#!/bin/zsh
# Build only. Never install, modify a login item, start a service or load a publisher's configuration.
set -euo pipefail
REPO=${0:A:h:h}
cd "$REPO"
unset KITE_IDENTITY_OVERRIDE SPARKLE_TOOLS KITE_DICTATION_RUNTIME
local_tmux=0
case "$#" in
  0) ;;
  1) [[ $1 == --local-tmux ]] || { print -u2 'Use --local-tmux to build tmux for a different SDK.'; exit 2; }; local_tmux=1 ;;
  *) exit 2 ;;
esac
export DERIVED=$REPO/build/community-derived
source "$REPO/scripts/_mac_app_env.sh"
local_build=''
cleanup_community() {
  mac_app_cleanup
  if [[ -n $local_build && $local_build == /private/tmp/ks-tmux.* ]]; then rm -rf -- "$local_build"; fi
}
trap cleanup_community EXIT
mac_app_toolchain
if (( local_tmux )); then
  # Only the product pin is SDK-specific. This build always uses new output and verifies
  # all source checksums, architectures, dynamic dependencies and the tmux version.
  local_build=$(mktemp -d /private/tmp/ks-tmux.XXXXXXXX)
  TMUX_BIN=$local_build/out/tmux-$TMUX_VERSION
  env -u DEVELOPER_DIR zsh "$REPO/scripts/build_bundled_tmux.sh" --work "$local_build" --version "$TMUX_VERSION" --no-verify
  case "$(xcrun lipo -archs "$TMUX_BIN")" in
    "arm64 x86_64"|"x86_64 arm64") ;;
    *) print -u2 "Expected universal tmux for arm64 and x86_64"; exit 1 ;;
  esac
  [[ $("$TMUX_BIN" -V) == "tmux $TMUX_VERSION" ]]
else
  mac_app_tmux
fi
mac_app_helper
mac_app_sparkle
mac_app_project
out=$REPO/build/community
app=$out/Kitestring.app
mkdir -p "$out"
if [[ -L $app || -L $out ]]; then echo "Refusing symlinked build destination" >&2; exit 1; fi
env $XCB_ENV xcodebuild $XCB_FLAGS -configuration Release -destination generic/platform=macOS KITE_PERSONAL=NO CONFIGURATION_BUILD_DIR="$out" build
for file in "$app/Contents/MacOS/Kitestring" "$app/Contents/Helpers/vibe-host"; do
  xcrun strip -S "$file"
done
codesign --force --sign - "$app/Contents/Helpers/tmux"
codesign --force --sign - "$app/Contents/Helpers/vibe-host"
# All nested code is built locally or taken from the pinned Sparkle release.
codesign --force --deep --sign - "$app"
codesign --verify --strict --deep "$app"
[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == org.kitestring.community.mac ]]
[[ $("$app/Contents/Helpers/vibe-host" version) == "$HELPER_VERSION" ]]
python3 "$REPO/scripts/check-bundle.py" "$app"
print "Built $app (ad hoc, for local development)"
