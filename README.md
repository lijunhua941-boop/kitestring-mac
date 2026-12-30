# Kitestring for Mac

[简体中文](README.zh-CN.md) · [First connection](docs/INSTALL.md) · [Claude Code & Codex](docs/AGENTS.md) · [Multiple Macs](docs/MULTI_MAC.md) · [Tools](docs/TOOLS.md)

Start a coding task on a Mac and pick it up on your iPhone. Read the conversation, review an approval, see a changed file or switch to a terminal. The processes and project stay on the Mac. You can go back to that same session when your phone reconnects.

## Use the app

1. Install [Kitestring Remote for iPhone](https://apps.apple.com/app/id6832438353). Choose the sample session on the welcome screen to explore it free without a Mac.
2. Get the signed **Kitestring for Mac** installer from the website in this repository's **About** panel or the developer website on the App Store. Move Kitestring into Applications and open its setup assistant.
3. Sign in to the same Tailscale network on both devices, configure Remote Login for your account and scan the QR code on your Mac with Kitestring. Choose the Mac, create a shell session and try `pwd`.
4. For AI sessions, install and sign in to the assistant you use on the Mac. For another Mac, repeat pairing. The extra tools below are optional.

Live connections require Kitestring Pro on iPhone. The App Store shows local pricing, trial eligibility and renewal terms. The Mac companion is free. iOS 17+ and macOS 14+ are required. You do not need a compiler or an MCP server for the signed installer.

## Add a skill

In a checkout or unzipped release, from the folder containing this README, pick just the client you use. Python 3.9+ is enough for these links.

```sh
python3 scripts/install.py --tools --client claude --dry-run
python3 scripts/install.py --tools --client claude
"$HOME/.local/bin/kite" doctor
```

Use `--client codex` for Codex or `--client both` for both. Keep the folder in place. Start a new session and ask your agent to check the local setup. To undo, repeat the install command with `--remove`. Existing entries are never overwritten.

For an optional Mac Home MCP connection, follow [the registration and removal instructions](docs/AGENTS.md). Each Mac needs explicit enrollment. Check the target and route before sending work.

## Build the Mac companion

Install full Xcode with Swift 6, Command Line Tools and XcodeGen. This Apple Silicon and Intel app builds locally with an ad hoc signature. A local build is independent of the publisher's signing and update service.

```sh
zsh scripts/build-community.sh
# Output in build/community/Kitestring.app
```

Read [the build guide](docs/INSTALL.md) before running a local build on a machine with an existing helper. The two builds share session storage. The official installer includes additional signed components such as the optional Apple Silicon dictation runtime. Community builds leave remote push delivery unconfigured.

| Source | Purpose |
| --- | --- |
| [mac](mac) | Menu bar app, companion CLI, terminal sessions, files, desktop and project management |
| [tools/machome](tools/machome) | Pair personal Macs, share files and run explicitly selected tasks through the GUI, CLI or MCP |
| [tools/toolbox](tools/toolbox) | Kite, MacRelay, AgentLink, checks and handoffs |
| [voice](voice) | Local recognition service and optional menu bar recorder |
| [tools](docs/TOOLS.md) | Staged rollout, network guardian, Apple build helpers, browser launchers and mirroring add-on |
| [skills](skills/kitestring/SKILL.md) | Shared instructions for Claude Code and Codex |

## Privacy and licensing

Use your own settings. Keep pairing codes, prompts, machine inventory, identifiers, logs, signing material and recordings out of commits and issue reports. The [privacy guide](SECURITY.md) describes the trust boundaries. Report a problem with synthetic steps and a version number.

The project's original Mac sources in this repository use the [MIT License](LICENSE). [Bundled libraries](THIRD_PARTY_NOTICES.md), [Go dependencies](tools/machome/engine/vendor/golang.org/x/net/LICENSE), [voice dependencies](voice/service/tools/bundle/licenses) and the [mirroring add-on](tools/addons/mirror/LICENSE) retain their own licenses. The iOS app and publisher infrastructure are separate. Claude Code, Codex and Tailscale are third-party products.
