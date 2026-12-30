# Kitestring for Mac

[English](README.md) · [安装与编译](docs/INSTALL.md) · [配置 Claude Code 和 Codex](docs/AGENTS.md) · [多台 Mac 协作](docs/MULTI_MAC.md) · [工具清单](docs/TOOLS.md)

在 Mac 上开一个编程任务。出门后，用 iPhone 看进度、检查改动、审批命令、切换到终端。代码和进程留在原来的 Mac，手机断开之后还能接着做。

## 先跑通一次

1. 在 iPhone 安装 [Kitestring Remote](https://apps.apple.com/app/id6832438353)。点「先看看演示」，不用配对就能看示例会话、文件、终端和审批。
2. 从本仓库右侧 **About** 的官网链接，或 App Store 的开发者网站下载已签名、公证的 **Kitestring for Mac**。把它拖进「应用程序」，打开设置向导。
3. iPhone 和 Mac 登录同一 Tailscale 网络。在 Mac 上为自己的账户开启「远程登录」。用 iPhone 里的 Kitestring 扫描 Mac 显示的配对二维码。
4. 选中这台 Mac，新建终端，运行 `pwd`。要用 Claude Code 或 Codex，再在 Mac 上安装相应客户端，完成登录，回到手机新建对应会话。

手机需要 iOS 17 或更新版本，Mac 需要 macOS 14 或更新版本。演示免费，连接自己的 Mac 需要 Kitestring Pro。价格、试用资格和续订条款以 App Store 显示为准。Mac 配套应用免费。走这条路径不需要编译、不需要装插件。

## 按需加工具

下载仓库 ZIP 并解压，或用 Git 克隆。把文件夹放到长期保留的位置，在这个文件夹打开终端。安装工具和技能需要 Python 3.9 或更新版本。

```sh
# 先看会增加哪些链接
python3 scripts/install.py --tools --client claude --dry-run
# 只装 Claude Code 版技能和命令行工具
python3 scripts/install.py --tools --client claude
"$HOME/.local/bin/kite" doctor
```

使用 Codex 时把 `claude` 换成 `codex`，两者都用就换成 `both`。重开助手会话，输入「用 kitestring 检查本机是否已准备好。只做检查，不显示账号、机器地址或配对信息。」要撤销，用原来的安装命令加 `--remove`。安装器遇到同名文件会停止。

也可以直接在解压后的目录打开 Claude Code 或 Codex，发给它下面这段话。

> 请先读 README.zh-CN.md 和 docs/AGENTS.md。检查这台 Mac 的 Kitestring 配套应用和当前助手。预览安装计划，然后只为当前助手安装 kitestring 技能和本地命令。检查结果并告诉我如何撤销。不要开启共享，不要修改其他配置。登录和扫码由我完成。

## 想用多台 Mac

在手机里分别配对，就能切换到不同 Mac 的会话。要让一台 Mac 上的助手把测试交给另一台 Mac，可再选装 [Mac Home](docs/MULTI_MAC.md)。先用各自的设备 ID 确认目标，再用同一个 Git 提交跑测试。未提交的本地修改需要单独处理。

## 源码与边界

- [Mac 主程序和助手](mac)、[Mac Home](tools/machome)、[Kite、MacRelay 和 AgentLink](tools/toolbox)。
- [听写与菜单栏工具](voice)、[其他可选组件](docs/TOOLS.md)、[Claude Code 和 Codex 技能](skills/kitestring/SKILL.md)。
- [从源码构建](docs/INSTALL.md)使用本地临时签名。社区版默认没有推送中转和官方自动更新，[听写运行环境可以单独构建](docs/TOOLS.md#dictation)。正式版与本地构建共享会话目录，请勿同时启动。
- 本仓库的原创 Mac 源码采用 [MIT 许可](LICENSE)，第三方依赖沿用各自许可。iPhone 应用、开发者发布账号和私人环境独立于本仓库。提交问题前请读[隐私说明](SECURITY.md)。
