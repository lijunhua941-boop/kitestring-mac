# Sourced (zsh) by scripts/test_mac_app.sh and scripts/release_mac_app.sh: the inputs of a
# Kitestring for Mac build. Sets REPO, DEVELOPER_DIR (full Xcode even when xcode-select points at
# the command line tools), HELPER_BIN (universal vibe-host), TMUX_BIN (bundled tmux, hash-checked),
# and XCB_ENV / XCB_FLAGS for xcodebuild. Never signs, installs or touches the user's sessions.
#
# Single sources (nothing here repeats a version): the Sparkle version is mac/project.yml's
# `exactVersion:`, the bundled tmux version is KITE_TMUX_VERSION in mac/App/App.xcconfig (its hash
# pin is PRODUCT_SHA in scripts/build_bundled_tmux.sh), and MARKETING_VERSION in App.xcconfig must
# equal helperVersion in mac/Sources/VibeHostCore/State.swift.
#
# Identity: mac/App/Identity.xcconfig, then KITE_IDENTITY_OVERRIDE=<xcconfig> when set (same meaning
# as in scripts/check_public_build.sh: passed to xcodebuild as -xcconfig, so it wins).
# mac_app_setting KEY prints the effective value (references and the `https:/$()/` spelling resolved).
REPO=${REPO:-${0:A:h:h}}
DERIVED=${DERIVED:-$REPO/build/derived-c2}
[[ $DERIVED == /* ]] || DERIVED=$REPO/$DERIVED
SPARKLE_VERSION=$(sed -n 's/^ *exactVersion: *//p' "$REPO/mac/project.yml" | head -1 | tr -d '"')
# Checksum of upstream's Sparkle-for-Swift-Package-Manager.zip for SPARKLE_VERSION (a new version
# needs a new checksum: the download is refused until it is updated).
SPARKLE_SHA256=8d5fb41d960b43f4a68aa14126bf62b098544ec8d191cdcc73eb14e63a8e7606
# The local mirror's commit (build 104): made with fixed names and dates, so every worktree makes
# the same commit from the same zip. SwiftPM remembers the revision it first saw for a version
# (its fingerprint store) and refuses another; this pin is what it remembers for 2.9.6. A new
# Sparkle version: leave it empty for the first build, then pin the revision it prints.
SPARKLE_MIRROR_REVISION=1b981cd936481acc224b7b61e84807c6662f6084
SPARKLE_MIRROR_DATE="1792630309 +0800"

if [[ -n ${KITE_IDENTITY_OVERRIDE:-} ]]; then
  [[ -f $KITE_IDENTITY_OVERRIDE ]] || { print -u2 "找不到身份覆盖文件：$KITE_IDENTITY_OVERRIDE"; return 1 }
  export KITE_IDENTITY_OVERRIDE=${KITE_IDENTITY_OVERRIDE:A}
fi

# Effective build settings: Identity.xcconfig, App.xcconfig, then the override (later wins).
# Same reading rules as site/fill_placeholders.sh: `//` and `#` lines skipped, $(NAME) resolved
# against keys read earlier, $() dropped.
typeset -gA MAC_APP_SETTINGS
mac_app_read_settings() {
  local files=("$REPO/mac/App/Identity.xcconfig" "$REPO/mac/App/App.xcconfig")
  [[ -n ${KITE_IDENTITY_OVERRIDE:-} ]] && files+=("$KITE_IDENTITY_OVERRIDE")
  MAC_APP_SETTINGS=()
  local k v
  while IFS=$'\t' read -r k v; do MAC_APP_SETTINGS[$k]=$v; done < <(awk '
    function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    /^[ \t]*\/\// || /^[ \t]*#/ || /^[ \t]*$/ { next }
    {
      i = index($0, "="); if (!i) next
      k = trim(substr($0, 1, i - 1)); v = trim(substr($0, i + 1))
      if (k !~ /^[A-Za-z_][A-Za-z0-9_]*$/) next
      if (v ~ /^".*"$/) v = substr(v, 2, length(v) - 2)
      out = ""
      while (match(v, /\$[({][A-Za-z0-9_]*[)}]/)) {
        name = substr(v, RSTART + 2, RLENGTH - 3)
        out = out substr(v, 1, RSTART - 1) ((name in val) ? val[name] : "")
        v = substr(v, RSTART + RLENGTH)
      }
      val[k] = out v
    }
    END { for (k in val) printf "%s\t%s\n", k, val[k] }
  ' "${files[@]}")
}
mac_app_setting() { print -r -- "${MAC_APP_SETTINGS[$1]:-}"; }
mac_app_read_settings
MAC_APP_NAME=$(mac_app_setting KITE_MAC_APP_NAME)
TMUX_VERSION=$(mac_app_setting KITE_TMUX_VERSION)
HELPER_VERSION=$(sed -n 's/^public let helperVersion = "\(.*\)"$/\1/p' "$REPO/mac/Sources/VibeHostCore/State.swift")

# Full Xcode, xcodegen, and the version rule. Called before any build.
mac_app_toolchain() {
  if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version >/dev/null 2>&1 && [[ -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  xcodebuild -version >/dev/null 2>&1 || { print -u2 "需要完整 Xcode（/Applications/Xcode.app）。"; return 1 }
  command -v xcodegen >/dev/null || { print -u2 "未找到 xcodegen。"; return 1 }
  mac_app_versions || return 1
}

# MARKETING_VERSION (App.xcconfig) = helperVersion (State.swift): one number for App and helper.
mac_app_versions() {
  local marketing=$(mac_app_setting MARKETING_VERSION)
  [[ -n $marketing && $marketing == $HELPER_VERSION ]] || {
    print -u2 "版本不一致：App.xcconfig MARKETING_VERSION=$marketing，State.swift helperVersion=$HELPER_VERSION"; return 1 }
  [[ -n $SPARKLE_VERSION && -n $TMUX_VERSION ]] || { print -u2 "读不到 Sparkle 或 tmux 版本（project.yml / App.xcconfig）"; return 1 }
}

# The bundled tmux: built from pinned sources by scripts/build_bundled_tmux.sh (with the command line
# tools' compiler, as pinned there), product hash checked against the pin on every build.
mac_app_tmux() {
  TMUX_BIN=$REPO/build/bundled-tmux/out/tmux-$TMUX_VERSION
  local pin=$(sed -n "s/^PRODUCT_SHA\[tmux-$TMUX_VERSION\]=//p" "$REPO/scripts/build_bundled_tmux.sh")
  local pin27=$(sed -n "s/^PRODUCT_SHA_27\[tmux-$TMUX_VERSION\]=//p" "$REPO/scripts/build_bundled_tmux.sh")
  [[ -n $pin ]] || { print -u2 "build_bundled_tmux.sh 没有 tmux-$TMUX_VERSION 的固定哈希"; return 1 }
  if [[ ! -x $TMUX_BIN ]]; then
    # The script picks the command line tools itself (its own DEVELOPER_DIR), not this build's Xcode.
    env -u DEVELOPER_DIR zsh "$REPO/scripts/build_bundled_tmux.sh" --version "$TMUX_VERSION" || return 1
  fi
  local got=$(shasum -a 256 "$TMUX_BIN" | cut -d' ' -f1)
  [[ $got == $pin || ( -n $pin27 && $got == $pin27 ) ]] || { print -u2 "随包 tmux 哈希不符：$got（固定值 $pin）"; return 1 }
  print "tmux $TMUX_VERSION SHA-256 $got（与 build_bundled_tmux.sh 固定值一致）"
}

# The helper as a universal binary (arm64 + x86_64), SwiftPM's default build directory mac/.build.
mac_app_helper() {
  swift build -j "${KITE_BUILD_JOBS:-4}" -c release --arch arm64 --arch x86_64 --package-path "$REPO/mac" --product vibe-host >/dev/null || return 1
  HELPER_BIN=$(swift build -j "${KITE_BUILD_JOBS:-4}" -c release --arch arm64 --arch x86_64 --package-path "$REPO/mac" --product vibe-host --show-bin-path)/vibe-host
  [[ $("$HELPER_BIN" version) == $HELPER_VERSION ]] || { print -u2 "助手版本不符"; return 1 }
}

# Sparkle through SwiftPM. GitHub can be too slow for SwiftPM's full clone of the Sparkle repository
# (40k objects); when that is the case, a local mirror is made from the official release artifact
# (Sparkle-for-Swift-Package-Manager.zip, verified against the checksum upstream's Package.swift
# carries) and git's insteadOf points the package URL at it, for this xcodebuild only (environment
# variables, no git or Xcode settings are written). SPARKLE_DIRECT=1 uses GitHub as is.
# The mirror also holds Sparkle's command line tools (generate_keys, sign_update) in
# build/spm-mirrors/Sparkle/bin; SPARKLE_TOOLS points at them.
mac_app_sparkle() {
  XCB_ENV=()
  if [[ ${SPARKLE_DIRECT:-0} == 1 ]]; then
    SPARKLE_TOOLS=${SPARKLE_TOOLS:-$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin}
    return 0
  fi
  local dir=$REPO/build/spm-mirrors zip=$REPO/build/spm-mirrors/Sparkle-$SPARKLE_VERSION-spm.zip mirror=$REPO/build/spm-mirrors/Sparkle
  mkdir -p "$dir"
  if [[ ! -f $zip ]]; then
    python3 "$REPO/scripts/fetch-pinned.py" "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-for-Swift-Package-Manager.zip" "$zip" "$SPARKLE_SHA256" || return 1
  fi
  [[ $(shasum -a 256 "$zip" | cut -d' ' -f1) == $SPARKLE_SHA256 ]] || { print -u2 "Sparkle 发布包校验失败"; return 1 }
  local have=$(git -C "$mirror" rev-parse -q --verify "refs/tags/$SPARKLE_VERSION^{commit}" 2>/dev/null || true)
  # A mirror made before build 104 (its commit dated when it was made) is made again.
  if [[ -z $have || ( -n $SPARKLE_MIRROR_REVISION && $have != $SPARKLE_MIRROR_REVISION ) ]]; then
    rm -rf "$mirror"; mkdir -p "$mirror"
    (cd "$mirror" && unzip -q "$zip" 'Sparkle.xcframework/*' LICENSE 'bin/*') || return 1
    cat > "$mirror/Package.swift" <<EOF
// swift-tools-version:5.3
// Local mirror of Sparkle $SPARKLE_VERSION made by scripts/_mac_app_env.sh from the official
// Sparkle-for-Swift-Package-Manager.zip (SHA-256 $SPARKLE_SHA256): same product, same binary.
import PackageDescription
let package = Package(
    name: "Sparkle",
    platforms: [.macOS(.v10_13)],
    products: [.library(name: "Sparkle", targets: ["Sparkle"])],
    targets: [.binaryTarget(name: "Sparkle", path: "Sparkle.xcframework")]
)
EOF
    git -C "$mirror" init -q && git -C "$mirror" -c core.autocrlf=false add -A \
      && GIT_AUTHOR_DATE=$SPARKLE_MIRROR_DATE GIT_COMMITTER_DATE=$SPARKLE_MIRROR_DATE git -C "$mirror" -c user.name=mirror -c user.email=mirror@localhost \
           -c commit.gpgsign=false commit -q --no-verify -m "Sparkle $SPARKLE_VERSION (release artifact)" \
      && git -C "$mirror" -c tag.gpgsign=false tag "$SPARKLE_VERSION" || return 1
    have=$(git -C "$mirror" rev-parse HEAD)
  fi
  if [[ -n $SPARKLE_MIRROR_REVISION && $have != $SPARKLE_MIRROR_REVISION ]]; then
    print -u2 "Sparkle 镜像提交 $have 与固定值 $SPARKLE_MIRROR_REVISION 不符（SwiftPM 会拒绝）"; return 1
  fi
  [[ -n $SPARKLE_MIRROR_REVISION ]] || print "Sparkle $SPARKLE_VERSION 镜像提交：$have（请固定到 SPARKLE_MIRROR_REVISION）"
  SPARKLE_TOOLS=${SPARKLE_TOOLS:-$mirror/bin}
  XCB_ENV=(GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=url.file://$mirror.insteadOf" "GIT_CONFIG_VALUE_0=https://github.com/sparkle-project/Sparkle")
}

# Generate mac/KitestringMac.xcodeproj from mac/project.yml.
mac_app_project() {
  (cd "$REPO/mac" && xcodegen generate --spec project.yml >/dev/null) || return 1
  XCB_FLAGS=(-project "$REPO/mac/KitestringMac.xcodeproj" -scheme Kitestring -derivedDataPath "$DERIVED" -scmProvider system)
  [[ -n ${KITE_IDENTITY_OVERRIDE:-} ]] && XCB_FLAGS+=(-xcconfig "$KITE_IDENTITY_OVERRIDE")
  XCB_FLAGS+=(KITE_HELPER_BINARY="$HELPER_BIN" KITE_TMUX_BINARY="$TMUX_BIN" KITE_DICTATION_RUNTIME="${KITE_DICTATION_RUNTIME:-}" CODE_SIGNING_ALLOWED=NO)
}

# SwiftPM writes the mirror's revision into Package.resolved; it must not outlive the build.
mac_app_cleanup() {
  local resolved=$REPO/mac/KitestringMac.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
  [[ ${#XCB_ENV} -eq 0 || ! -f $resolved ]] || rm -f "$resolved"
}
