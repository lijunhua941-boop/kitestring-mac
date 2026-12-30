# Privacy and trust · 隐私与信任

## Before you pair

- Install the official signed app through the developer website or build the reviewed source yourself. Verify signatures on downloaded releases.
- Use your own Tailscale network and explicitly allow only the intended account in Remote Login. Pair by scanning directly between the devices. A changed host key needs a local check.
- Terminal commands, file writes, desktop actions and assistant approvals affect real projects. Read the proposed command, the working directory and target before approving.
- Remote desktop, microphone use, mirroring, Apple distribution, the guardian and extra file shares are separate decisions. A shell session does not need all these permissions.

## Mac Home

A household is a single trust group. Members can read, modify and delete shared files. Prefer the dedicated share and avoid sharing a whole home, a data volume or future external drives. Keep the family code private. The CLI and MCP server act as the logged-in user. Keep normal confirmation settings and restrict clients to trusted projects. SSH pairing and screen-sharing permission are separate from file sharing.

If a device is lost, revoke access on all affected services, forget the phone in the companion if applicable, rotate the household code on the remaining Macs and remove the lost device's SSH authorization. Quitting the application alone does not revoke existing SSH access.

## Before sharing anything

Never publish a pairing QR code, family code, private key, account session, signing identity, real inventory, microphone recording or customer content. Check screenshots, terminal prompts and paths for identifying details. A Git ignore file is a convenience and does not retroactively clean history. Inspect the staged files before committing.

Keep private reports private. Use the repository's private security reporting option when available. Otherwise follow the private contact route on the developer website. For public issues include only synthetic reproduction steps, macOS major version, the app version and the expected outcome.

## 中文

家庭成员对已共享文件都有读写和删除权限。建议先只开专用目录。不要把家庭码、配对链接、私钥、浏览器登录状态、设备名单、录音或真实业务内容放入仓库、聊天和公开工单。开启 AI 润色前确认允许向所选服务发送文字。安装技能不会替你登录或开启系统权限。丢失设备时应分别处理手机配对、Tailscale、家庭码和 SSH 授权。
