# From one Mac to several · 多台 Mac

| What you want | What you need |
| --- | --- |
| Choose another Mac on your iPhone | Install the signed companion on it and pair it separately in Kitestring. |
| Keep an existing job running | Reopen the session on the Mac that started it. Disconnecting the phone leaves the job there. |
| Run a second check on a peer | A Git commit both machines can fetch, Mac Home and explicit SSH pairing for that direction. |
| Copy one result | Enable and mount a dedicated share. Compare the file size or SHA-256 at both ends. |
| Ask an assistant to coordinate | Add the Kitestring skill and optionally register the Mac Home MCP server. |

## Connect the Macs

Build Mac Home on each Mac with Xcode and Go 1.27.5 or a compatible version.

```sh
bash tools/machome/build.sh
```

Move `tools/machome/Mac Home.app` to Applications and open it. On the first Mac create a household (创建家庭并开启共享). On the other choose an existing household (已有家庭) and enter the code directly. All members share one trust level. Keep the code out of conversations and version control.

Allow Local Network when needed. Check **我的家庭** for the intended route. The service uses TCP 49371, Bonjour and optional Tailscale routing. Keep it on trusted networks. No public router port is needed. On a fresh setup deployment and file sharing are off. Select **本机共享** and choose the dedicated **Kitestring Shared** folder on the Mac providing files. Click the share on the other Mac to mount it.

For commands, enable Remote Login for your account on the receiving Mac. From **开发与部署** on the sending Mac, copy its SSH pairing command. Run it yourself in Terminal, verify the receiving Mac's fingerprint and complete the prompts there. A reverse connection is separately authorized.

## Same commit, second test

Install the CLI links and choose the exact device returned locally by `kite check`. Substitute your own target and absolute project path. Keep identifiers and paths private.

```sh
python3 scripts/install.py --tools --machome "/Applications/Mac Home.app"
export PATH="$HOME/.local/bin:$PATH"
kite check
TARGET="REPLACE_WITH_DEVICE_ID"
kite versions --to "$TARGET"
macrelay run --to "$TARGET" -- /usr/bin/uname -m
```

In the project where you made the change, run `kite handoff`. If there are uncommitted edits, decide what belongs in the commit. Publish the intended branch to your own remote through your usual Git workflow. Bring the second checkout to the chosen commit without discarding anyone's changes. Then compare.

```sh
PROJECT="/absolute/path/on/the/other/mac"
macrelay run --to "$TARGET" -- /usr/bin/git -C "$PROJECT" status --short
macrelay run --to "$TARGET" -- /usr/bin/git -C "$PROJECT" rev-parse HEAD
# For a Swift package with tests, only after both checks match
macrelay run --to "$TARGET" -- /usr/bin/xcrun swift test --package-path "$PROJECT"
macrelay files --to "$TARGET" --volume "Kitestring Shared" .
```

The last command returns a local mount path. Put only the intended result there. Compare `shasum -a 256` on the two copies before deleting a source. For a long-running test, start it in a Kitestring terminal on that Mac so it can be revisited. A one-off Mac Home command is bounded to 30 minutes.

## 在手机上怎样接力

1. 在手机分别扫码配对两台 Mac。第一台继续改代码，第二台有自己的终端。进程、未保存的编辑和未提交文件不会随设备切换而移动。
2. 想让两台同时验证同一改动，先在工作目录运行 `kite handoff`。让助手核对工作区、分支、提交号。确认分支已经按你的项目流程推送，再让另一台取同一提交。不要重置其他人的工作目录。
3. 按[Mac Home 中文说明](../tools/machome/使用说明.md)完成必要的配对。第一次只做版本检查。确认目标和路径后再运行测试。每台分别报告结果，不把“命令已发出”当作结果。
4. 要回传报告时选用专用共享目录。需要屏幕时先检查连接关系。连接被拒绝就先关闭多余的查看窗口。

可以对助手说「只读核对我选的两台 Mac 是否在线。对比两个项目目录的提交号。如果相同且工作区干净，在第二台运行我指定的测试，把失败用例和复现步骤带回来。不要自动合并、部署或改动未提交的文件。」

[Claude Code and Codex setup](AGENTS.md) · [Privacy](../SECURITY.md)
