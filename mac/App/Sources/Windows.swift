import AppKit
import ServiceManagement
import SwiftUI
import VibeHostCore

/// 诊断: `vibeterm doctor` as text, copyable, plus the keychain check inside the session service
/// and what the last install or automatic update reported. The home folder is written as ~.
struct DiagnosticsView: View {
    @ObservedObject var model: AppModel
    @State private var text = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("诊断").font(.title3.bold())
                Spacer()
                Button("重新检查") { run() }.disabled(running)
                Button("拷贝") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }.disabled(text.isEmpty)
            }
            if running { ProgressView().controlSize(.small) }
            if !model.installLog.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("上次安装或自动更新").font(.headline)
                    ForEach(model.installLog, id: \.self) { Text($0).font(.caption) }
                    Button("打开安装日志") { NSWorkspace.shared.open(URL(fileURLWithPath: AppModel.logPath)) }
                        .disabled(!FileManager.default.fileExists(atPath: AppModel.logPath))
                }
            }
            ScrollView {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { model.updateNotices = 0; run() }
    }

    private func run() {
        running = true
        let app = "\(AppInfo.displayName) \(AppInfo.version) (\(AppInfo.build))"
        let location = Bundle.main.bundlePath
        DispatchQueue.global(qos: .userInitiated).async {
            var lines = [String(localized: "[info] app: \(app)，助手 \(KiteHelper.version)，位置 \(HelperText.home(location))")]
            // The doctor below verifies CLI sign-in once and checks it against fresh GUI evidence.
            let probe = KiteHelper.keychainProbe(includeAgent: false)
            func label(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? String(localized: "未知") }
            lines.append(String(localized: "[info] session_keychain: 会话服务内 login 钥匙串可读=\(label(probe.keychainOK))"))
            lines.append(String(localized: "[info] pair_scheme: 配对链接使用 \(PairScheme.current)://"))
            lines.append(KiteHelper.diagnostics(language: .app))
            let output = HelperText.scrubHome(lines.joined(separator: "\n"))
            DispatchQueue.main.async { text = output; running = false }
        }
    }
}

/// Every open uninstall window reflects the same inspection and receipt.
struct UninstallView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var dictation = DictationController.shared

    var body: some View {
        let state = model.removal
        VStack(alignment: .leading, spacing: 14) {
            Text("卸载 \(AppInfo.displayName)").font(.title3.bold())
            if state.done {
                Text("已卸载助手和配置，并撤销了全部手机的密钥；会话状态目录保留以便恢复。")
                if state.receipt?.helper.hadTerminalItem == true {
                    Text("以前通过命令行添加过登录项。请在「系统设置 › 通用 › 登录项」里确认是否还需移除 vibeterm-start.command。")
                        .foregroundStyle(.secondary)
                }
                Text("最后，把 \(AppInfo.displayName) 从「应用程序」拖进废纸篓。")
                HStack {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Spacer()
                    Button("退出") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                }
            } else {
                if let receipt = state.receipt {
                    partial(receipt)
                } else {
                    Text("将撤销所有已配对手机的密钥，移除登录项和安装在 ~/.local/share/vibeterm 的文件；会话状态目录保留。")
                        .fixedSize(horizontal: false, vertical: true)
                    if FileManager.default.fileExists(atPath: dictation.layout.home) {
                        Text("本机听写会一起关闭；下载的模型和听写记录在 ~/Library/Application Support/Kitestring/Dictation，不需要时可以删掉。")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let running = state.names, !running.isEmpty {
                    Text("这些会话还在运行：").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(running.enumerated()), id: \.offset) { item in
                                Text(item.element).font(.callout).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(CGFloat(running.count) * 26, 130))
                    Toggle("保留它们继续运行（会话服务不停止）", isOn: $model.removal.keepSessions)
                }
                if let error = state.error {
                    Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if dictation.working && !state.removing {
                    Text("本机听写正在处理任务，请等它结束再卸载。").foregroundStyle(.secondary)
                }
                HStack {
                    if state.checking || state.removing { ProgressView().controlSize(.small) }
                    Spacer()
                    if state.needsCheck && !state.removing {
                        Button("重新检查") { model.inspectForRemoval() }.disabled(state.checking || model.busy)
                    } else {
                        Group {
                            if state.receipt == nil {
                                Button("卸载", role: .destructive) { model.uninstall() }
                            } else {
                                Button("重试", role: .destructive) { model.uninstall() }
                            }
                        }.disabled(!state.canRemove || model.busy || dictation.working)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { model.inspectForRemoval() }
    }

    @ViewBuilder private func partial(_ receipt: HelperRemoval.Receipt) -> some View {
        Label("卸载未完成", systemImage: "exclamationmark.triangle").font(.headline).foregroundStyle(.orange)
        if receipt.helper.keysRemoved {
            Text("已撤销全部手机的密钥。")
        } else {
            Text("未能确认手机密钥已全部撤销。请重试，并检查 ~/.ssh/authorized_keys 里带 vibeterm: 标记的行。")
        }
        if !receipt.helper.remaining.isEmpty {
            ScrollView {
                Text("这些文件没能删除，可以稍后再卸载一次：\(HelperText.list(receipt.helper.remaining.map(HelperText.home)))")
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 78)
        }
        if let problem = receipt.dictationProblem {
            Text("未能确认本机听写已关闭。\(problem)").fixedSize(horizontal: false, vertical: true)
        }
        if !receipt.loginOff {
            Text("没能关闭「登录时启动」。请在「系统设置 › 通用 › 登录项」里关闭。")
            Button("打开系统设置") { model.openLoginItemSettings() }
        }
    }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
            Text("\(AppInfo.displayName) for Mac").font(.title3.bold())
            Text("版本 \(AppInfo.version)（\(AppInfo.build)）")
            Text("助手 \(KiteHelper.version)").foregroundStyle(.secondary)
            if AppInfo.personal { Text("自用版").font(.caption).foregroundStyle(.secondary) }
            let website = AppInfo.info("KiteWebsiteURL"), privacy = AppInfo.info("KitePrivacyURL"), support = AppInfo.info("KiteSupportEmail")
            HStack {
                if let url = AboutLinks.site(website) { Link("网站", destination: url) }
                if let url = AboutLinks.site(privacy) { Link("隐私政策", destination: url) }
                if !support.isEmpty, let url = URL(string: "mailto:" + support) {
                    Link("技术支持", destination: url)
                } else if let site = AboutLinks.site(website) {
                    Link("技术支持", destination: site.appendingPathComponent("support", isDirectory: true))
                }
            }
            Button("第三方软件许可") {
                if let url = AboutLinks.noticesFile() { NSWorkspace.shared.open(url) }
            }
        }
        .padding(28)
        .frame(width: 340)
    }
}
