# Installation and builds · 安装与编译

## The signed Mac app · 直接安装

The simplest route uses [Kitestring Remote on the App Store](https://apps.apple.com/app/id6832438353) and the notarized Mac installer linked from the developer website or this repository's About panel. The site includes a SHA-256 checksum and an optional Homebrew cask. Use one installation method.

1. Install Tailscale on both devices and join the same private network. Leave the Mac powered and reachable. A sleeping Mac may be unreachable.
2. Open the downloaded disk image and move Kitestring into Applications. Open the app there. The menu bar assistant installs the helper for the current user, including tmux. You don't need a global tmux installation.
3. In macOS System Settings, select General → Sharing → Remote Login and allow only the intended account. Complete the setup assistant and scan the displayed QR code directly in Kitestring. Confirm the Mac you intended. Stop if a previously paired host key unexpectedly changes.
4. Test a plain shell before adding assistant integrations. Start a session on the phone, run `pwd`, disconnect and reopen it. To run Claude Code or Codex, install and sign in to that CLI on the Mac. A phone Pro entitlement does not include an assistant subscription.
5. Remote desktop is optional. Turn it on in Kitestring for Mac and grant Screen Recording and Accessibility only if you want that feature. The Mac Home companion uses separate permissions.

首次使用建议先试「演示」，再装官网的 Mac 应用，按向导配对。手机和 Mac 需要在同一 Tailscale 网络里。手机端演示免费，连接真实 Mac 需要 Pro。是否符合试用条件及实际价格以 App Store 为准。Mac 进入睡眠或断网时，手机暂时无法连接。终端任务在 Mac 上运行，重新连接时选原来的会话即可。

## Local builds · 从源码构建

The main target supports macOS 14 and newer on Apple Silicon and Intel. Install a full Xcode with Swift 6, its Command Line Tools, XcodeGen and Python 3.9+. The Swift helper can also be built on its own. Use a short checkout path without spaces for the C dependencies. If you use Homebrew, `brew install xcodegen` provides XcodeGen.

```sh
xcodebuild -version
xcodegen --version
python3 --version
zsh scripts/build-community.sh
codesign --verify --deep --strict build/community/Kitestring.app
build/community/Kitestring.app/Contents/Helpers/vibe-host version
```

The first build fetches tmux, libevent, utf8proc and the Sparkle binary distribution. SHA-256 pins are checked before use. The script creates a project and an ad hoc signed app inside the checkout. It does not install it or register a background service. Move your build to Applications only if you intend to use it instead of an existing installation. Quit the existing app normally after preserving work. The official and local builds share helper and session state.

A different SDK can produce different tmux binary bytes. If the script reports a product hash mismatch and the source hashes passed, build fresh with the local toolchain.

```sh
zsh scripts/build-community.sh --local-tmux
```

This rebuilds from the pinned source archives in a new directory. It checks the system library dependencies, both architectures and version. Never replace a source hash merely to make an error disappear. Local builds do not have the publisher's app identity or automatic update feed. The default push relay is empty. Do not distribute your local build as an official release.

若只需要终端助手，在源码根目录运行下面两条命令。使用已签名 Mac 版时无需另装命令行版。

```sh
swift build --package-path mac --product vibe-host
mac/.build/debug/vibe-host --help
```

For a helper-only install, review `scripts/install.sh` first. It requires a suitable local tmux and uses the same helper locations as the app. Run `sh scripts/install.sh --no-login-item` for a deliberate user-level installation. Use the original installation method for removal. The menu bar app offers its own uninstall flow. Preserve active sessions and work first.

The [optional dictation build](TOOLS.md#dictation) adds a local runtime on Apple Silicon. Use the standard build for terminal, files and desktop access. 为社区版添加本机听写时，按[听写编译说明](TOOLS.md#dictation)操作。

## Checks · 常用检查

```sh
python3 -B -m unittest discover -s tests
bash scripts/test_mac_shards.sh
bash scripts/test_desktop_host.sh
(cd tools/machome/engine && go test -mod=vendor ./... && go vet -mod=vendor ./...)
python3 -B tools/machome-sync/test_sync.py
node --test tools/guardian/engine.test.mjs
bash voice/mac-app/Scripts/test.sh
```

The helper test suite uses throwaway homes and requires tmux. Run tests from a clean checkout with a normal development umask (022). A real iPhone, a second Mac, a valid subscription, a microphone and Apple signing or notarization are separate checks. Only perform them in your own environment when needed.
