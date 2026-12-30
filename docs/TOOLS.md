# Optional Mac tools · 可选工具清单

Every tool here is opt-in. Start from the repository root, use your own accounts and test in a disposable project. Running the installer without options prints help. It never installs everything in one pass.

## Kite, MacRelay and AgentLink

```sh
python3 scripts/install.py --tools
export PATH="$HOME/.local/bin:$PATH"
kite doctor
kite versions
kite handoff
```

`kite-tools` is another entry point for the same commands. Local checks show installed applications and CLI availability. In a Git project, `kite handoff` shows the current commit and whether changes have been left behind. It does not push, merge, copy credentials or transfer a running process.

- **MacRelay** uses [Mac Home](MULTI_MAC.md). `macrelay list` checks routes, `macrelay versions --to "$TARGET"` reads the selected Kitestring build and `macrelay files --to "$TARGET" .` resolves a mounted folder. Use `macrelay run --to "$TARGET" -- /usr/bin/uname -m` only after enrolling that SSH direction. Prefer full device IDs or explicit local aliases. Never paste the raw device list into an issue.
- **AgentLink** can pass one intentionally chosen prompt to a locally installed CLI. For example, `agentlink claude "Suggest three test cases for an empty list"` or `agentlink codex "List the test targets in this sample project"`. Claude uses plan mode with tools disabled. Codex uses an ephemeral read-only session. This can use your subscription or incur charges. Assistant services can receive input and, depending on agent settings, project context. Use only content you intend to share.
- **agentlink-claude** is an optional interactive wrapper that rejects the permission-bypass switches. **claude-rc** starts the installed client's own remote-control feature on direct request. It depends on client and account support. Neither is started at login by this installer.

## Mac Home and staged updates

Read [the setup guide](MULTI_MAC.md) first. A user-installed Mac Home build includes a GUI, a CLI and an MCP server. The optional `tools/machome-sync/sync.py` rollout tool is for exactly three private, trusted Macs running an officially signed Kitestring app in each user's Applications folder. It is independent of phone pairing.

A rollout can quit and replace an app. Use a controlled test group. This installer does not install a timer or configure any target. Provide the absolute path to your installed HomeBridge in `MACHOME_BIN`, your verified signing Team ID in `KITE_TRUSTED_TEAM`, and a private file `~/.config/kitestring/machines.json` (mode 0600, owned by you). Its schema is `1`. Its `machines` object has exactly three local labels A, B and C, each containing `id` (a full device UUID) and `home` (that account's absolute home path). These labels have no built-in device identities.

A single invocation of `python3 tools/machome-sync/sync.py --source A` checks A → C → B. With `--source C` the order is C → B → A. Only use one manager. The source and each updated machine must stay healthy for 30 minutes of observations, with at most nine minutes between checks. If a peer is offline, busy or unverified the rollout pauses. The local state is in `~/.local/state/kitestring-rollout`. Start with `python3 -B tools/machome-sync/test_sync.py`, which uses fixtures. Do not use the deployment path for ad hoc builds.

## Dictation

The signed app offers a separate local dictation setup on Apple Silicon. The source includes the menu bar recorder and the loopback-only service. Model weights, personal vocabulary and recordings are separate. Read [model licenses](../voice/service/tools/bundle/MODELS-LICENSES.md) before using models.

```sh
bash voice/mac-app/Scripts/test.sh
bash voice/mac-app/Scripts/build.sh
(cd voice/service && npm ci --ignore-scripts && npm start)
```

The service uses Node with built-in SQLite (tested with Node 22.24), npm and `afconvert` on macOS. Its default local endpoint is `http://127.0.0.1:3005/dictate/health`. Choose a different `DICTATE_PORT` if needed. Stop the test process with Control-C. Recognition needs configured ASR engines. The service can be reachable while those engines are unavailable. For an optional Apple Silicon runtime build use `zsh scripts/build_dictation_runtime.sh` with CMake, Node, npm, Xcode and Python installed. The runtime output is under `build/dictation-runtime/Dictation`. Keep that build private until signed and tested on your own Mac.

By default the standalone service does not discover an AI account. Set `CLAUDE_BIN` or `CODEX_BIN` to the installed executable only if you want AI cleanup. Text and selected context may then leave the Mac. Keep `DICTATE_DATA_DIR` and `DICTATE_BRIEF_FILE` outside your repository. Grant microphone access only to an app you intentionally use.

### Build the optional runtime · 在社区版中加入本机听写

On an Apple Silicon Mac, install the [Mac build prerequisites](INSTALL.md), Git, CMake, Node.js with npm and the full Xcode toolchain. Use a checkout path without spaces. Run this from the top of the repository. The first build downloads the pinned runtimes, source archives and packages. It compiles the speech server locally. It does not download speech models or start a login service.

```sh
(cd voice/service && npm ci --ignore-scripts)
zsh scripts/build_dictation_runtime.sh
zsh scripts/check_dictation_seal.sh --runtime build/dictation-runtime/Dictation
zsh scripts/build-community.sh --with-dictation
zsh scripts/check_dictation_seal.sh --app build/community/Kitestring.app
```

If your macOS SDK requires the alternate tmux build, combine `--local-tmux` and `--with-dictation` on the fourth line. The seal checks use a temporary home and loopback ports. They verify that startup leaves the runtime unchanged. They do not measure speech recognition quality. The locally signed app is for your own Mac. Open the dictation settings only if you want to enable the feature and download [the models](../voice/service/tools/bundle/MODELS-LICENSES.md). Use one local service at a time.

使用 Apple 芯片的 Mac，先装好[编译工具](INSTALL.md)、Git、CMake、Node.js 和 npm。上面五条命令会编译听写服务、检查运行环境并生成带听写功能的本地签名应用。运行时构建与模型下载分开，模型在应用里选择启用后再下载。测试不会使用麦克风或真实录音。使用正式版时，在 Mac 菜单中配置听写即可，无需执行这些命令。

## Network guardian

This component can affect which Tailscale exit node your Mac uses. It is unrelated to normal pairing. Review `tools/guardian/config.example.json`, choose your own trusted probes and prepare `tools/guardian/exits.local.json` as an ordered array of `[name, Tailscale IPv4]` pairs for approved exit nodes. The sample node identifiers are placeholders. Test with `node --test tools/guardian/engine.test.mjs`.

If you intentionally want a background service, inspect `tools/guardian/install.sh` and run it from its directory. `--enable` also selects the first configured exit node when no exit is active. Check `node guardian.mjs status`. Run `node service.mjs uninstall` in the same directory to unload the service. Restore your preferred exit in Tailscale yourself. Keep the checkout in place while the service is installed.

## LocalPass, XRead and mirroring

```sh
bash tools/localpass/build.sh
python3 scripts/install.py --browser
"$HOME/.local/bin/localpass" https://example.org/
"$HOME/.local/bin/xread" https://x.com/
```

The public LocalPass window and the link commands open HTTPS pages in your default browser. Sign in within the browser. These tools do not read, export or replay browser sessions. XRead opens X pages and does not post on your behalf. Remove the command links with `python3 scripts/install.py --browser --remove`.

The optional [mirroring add-on](../tools/addons/mirror) uses macOS iPhone Mirroring and requires a compatible Mac and iPhone, a local user session and macOS permissions. Use Python 3.10+ in its own environment.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install ./tools/addons/mirror
.venv/bin/phone-harness --doctor
```

Use it only on your devices. Keep screenshots private. The app and the add-on are independent.

## Apple build utilities

```sh
python3 scripts/install.py --apple
"$HOME/.local/bin/apple-release" check
"$HOME/.local/bin/apple-release" --help
```

The CLI archives your Xcode project, exports with a local `destination=export` plist or checks an app signature. The source directory also contains separate release-state, error-handling, review, incident and submission modules for developers to integrate with their own authorized Apple clients. The command above has no remote worker or upload configuration. Never commit a signing certificate, API key, export plist or developer profile. Remove the link with `python3 scripts/install.py --apple --remove`.

## 中文速查

| 目标 | 从哪里开始 |
| --- | --- |
| 检查本机、查看版本 | 安装 `--tools`，执行 `kite doctor`、`kite versions` |
| 在另一台 Mac 跑测试 | [多机指南](MULTI_MAC.md)，核对目标和 Git 提交，再用 MacRelay |
| 让另一个助手给意见 | `agentlink claude "列出空列表的三个测试用例"`，或换成 `codex`。只发允许交给该服务的内容 |
| 让手机查看 Mac 的终端、文件和窗口 | 在 Kitestring 里扫码配对，远程桌面单独开启 |
| 本机听写 | 正式版走应用内设置。自行构建先确认 Apple Silicon、模型和麦克风权限 |
| 浏览器与镜像 | LocalPass 和 XRead 只打开网页，由你亲自登录。镜像工具仅用于本人的设备 |
| 发布与维护 | Apple 工具使用你自己的项目。分批更新和出口守护均需另行配置，首次安装不会启用 |
