#!/bin/zsh
# Build only. Never install, modify a login item, start a service or load a publisher's configuration.
set -euo pipefail
REPO=${0:A:h:h}
cd "$REPO"
unset KITE_IDENTITY_OVERRIDE SPARKLE_TOOLS KITE_DICTATION_RUNTIME
local_tmux=0
with_dictation=0
for arg in "$@"; do
  case "$arg" in
    --local-tmux) local_tmux=1 ;;
    --with-dictation) with_dictation=1 ;;
    *) print -u2 'Usage: zsh scripts/build-community.sh [--local-tmux] [--with-dictation]'; exit 2 ;;
  esac
done
if (( with_dictation )); then
  export KITE_DICTATION_RUNTIME="$REPO/build/dictation-runtime/Dictation"
  [[ $(uname -m) == arm64 && -x "$KITE_DICTATION_RUNTIME/bin/kite-dictation" && -f "$KITE_DICTATION_RUNTIME/VERSION" ]] ||
    { print -u2 'Build the optional runtime on Apple Silicon first. See docs/TOOLS.md.'; exit 1; }
  python3 "$REPO/scripts/check-bundle.py" "$KITE_DICTATION_RUNTIME"
  actual=$(cd "$KITE_DICTATION_RUNTIME" && find . -type f ! -name VERSION -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-16)
  [[ $actual == $(cat "$KITE_DICTATION_RUNTIME/VERSION") ]] ||
    { print -u2 'The staged dictation runtime changed. Rebuild it before packaging.'; exit 1; }
fi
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
if (( with_dictation )); then
  runtime=$app/Contents/Resources/Dictation
  [[ -x "$runtime/bin/kite-dictation" ]] || { print -u2 "Runtime missing in app"; exit 1; }
  # Sign only the private build copy. Source runtime files keep their verified hashes.
  while IFS= read -r -d '' f; do
    extra=()
    [[ ${f:t} != node ]] || extra=(--entitlements "$REPO/mac/App/Dictation-node.entitlements")
    codesign --force --sign - "${extra[@]}" "$f"
  done < <(find "$runtime" -type f \( -name '*.so' -o -name '*.dylib' -o -perm -100 \) -print0 |
           while IFS= read -r -d '' f; do
             if [[ $(file -b "$f") == Mach-O* ]]; then printf '%s\0' "$f"; fi
           done)
else
  [[ ! -e "$app/Contents/Resources/Dictation" ]] || { print -u2 "Unexpected optional runtime"; exit 1; }
fi
codesign --force --sign - "$app/Contents/Helpers/tmux"
codesign --force --sign - "$app/Contents/Helpers/vibe-host"
# All nested code is built locally or taken from the pinned Sparkle release.
codesign --force --deep --sign - "$app"
codesign --verify --strict --deep "$app"
[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == org.kitestring.community.mac ]]
[[ $("$app/Contents/Helpers/vibe-host" version) == "$HELPER_VERSION" ]]
python3 "$REPO/scripts/check-bundle.py" "$app"
print "Built $app (ad hoc, for local development)"
