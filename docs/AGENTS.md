# Claude Code and Codex · 配置指南

The skill teaches a coding assistant the workflow. The optional MCP server supplies Mac Home operations. Each can be used without the other. Neither is required for the iPhone terminal.

本地技能告诉助手如何检查和操作。Mac Home 的 MCP 服务让助手调用你已经配对的 Mac。手机连自己的 Mac 时两者都可不装。

## 1. Choose the client · 选择客户端

Keep this checkout or unzipped folder in a stable location. You can run the commands yourself or open the directory with your assistant and ask it to follow this guide. Only install a skill from a revision you trust. A later edit to this checkout also changes the linked skill.

```sh
# Claude Code
python3 scripts/install.py --tools --client claude
# Or Codex
python3 scripts/install.py --tools --client codex
# Or both in one pass
python3 scripts/install.py --tools --client both
```

Choose one line. Add `--dry-run` to preview first. Omit `--tools` for the skill alone. Link locations are `~/.claude/skills/kitestring` for Claude Code and `~/.agents/skills/kitestring` for Codex. Command links go in `~/.local/bin`. No existing command, skill, account, sandbox or approval rule is overwritten. You can run the exact same command again.

```sh
export PATH="$HOME/.local/bin:$PATH"
kite doctor
```

Start a new Claude Code session and try `/kitestring`. In a new Codex session try `$kitestring`. If the skill is unavailable, verify the link and that the folder was not moved. A managed environment may restrict skill discovery. The [skill file](../skills/kitestring/SKILL.md) can also be read manually.

> 用 kitestring 做一次只读检查。只报告这台 Mac 缺哪些依赖。不要打印设备标识、地址、账号或配对码。不要修改系统权限。

> Use the Kitestring skill to check local prerequisites. Report missing items without printing account or device details. Leave permissions and services alone.

If an existing command name conflicts, keep your configuration. Install just the skill with `python3 scripts/install.py --client both` and run `python3 tools/toolbox/kite doctor` from the repository. Replacing or deleting an existing command is unnecessary.

若已有同名工具，安装脚本会在写入前停止。可单独执行 `python3 scripts/install.py --client claude` 或 `python3 scripts/install.py --client codex`，在仓库根目录用 `python3 tools/toolbox/kite doctor` 做检查。不要覆盖别的工具。

## 2. Optional Mac Home MCP · 可选多机工具

Build and enroll [Mac Home](MULTI_MAC.md) first. Move the app to its final location. **注册 MCP** in the app registers the clients it finds. For just one client, use the matching command below. If your app is in your own Applications folder, change the first line to `MH="$HOME/Applications/Mac Home.app/Contents/MacOS/HomeBridge"`.

```sh
MH="/Applications/Mac Home.app/Contents/MacOS/HomeBridge"
test -x "$MH" && "$MH" --help

# Claude Code
claude mcp add --scope user mac-home -- "$MH" mcp
claude mcp get mac-home

# Codex
codex mcp add mac-home -- "$MH" mcp
codex mcp get mac-home
```

Only register the client you intend to use. If a client already has a server named `mac-home`, check its executable locally before deciding whether to keep it. The folder containing spaces must be quoted. Restart the selected client.

> 用 mac-home 的 devices 核对我选择的 Mac 是否在线，再用 app_version 查 Kitestring.app 版本。只报告版本和线路类型，先不要运行其他命令。

The server runs on the Mac under the local user's permissions. It can inspect devices, run commands after SSH pairing, access shared folders and request signed app deployments. Keep normal approvals on. If the device list is empty, first check that Mac Home is open and enrolled. If file lookup fails, mount the chosen share and check its name. If a command fails, verify Remote Login and the directional SSH pairing.

## 3. Remove only what you installed · 只撤销本次配置

Remove a server only if you added it above. Unlink the same selection and use the same checkout you used when installing.

```sh
claude mcp remove --scope user mac-home
codex mcp remove mac-home
python3 scripts/install.py --tools --client both --remove
# If you also installed the Mac Home command
python3 scripts/install.py --machome "/Applications/Mac Home.app" --remove
```

Choose the matching client in each step. The installer unlinks only entries pointing to that checkout or the supplied app. It leaves project data, assistant transcripts and active terminals in place. Remove the links before moving the repository. To stop sharing between Macs, unmount the shares in Mac Home and turn sharing off. Review system grants separately.

[Claude Code skills](https://code.claude.com/docs/en/skills) · [Claude Code MCP](https://code.claude.com/docs/en/mcp) · [Codex skills](https://developers.openai.com/codex/skills/) · [Codex MCP](https://developers.openai.com/codex/mcp/)
