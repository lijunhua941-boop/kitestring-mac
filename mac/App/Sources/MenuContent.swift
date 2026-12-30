import AppKit
import SwiftUI
import VibeHostCore

/// The menu bar menu. Wording matches the website (site/README.md) and the iPhone App, which
/// points users at these items: 配对 iPhone, 启动服务 / 停止服务, 诊断, 收件箱与反馈; also
/// 已配对设备, 卸载, 检查更新.
struct MenuContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: UpdaterModel
    @ObservedObject var remote: RemoteDesktopModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            // 远程查看与操作: who is watching, and one click to end it (docs/DESKTOP.md §6).
            if let watching = remote.indicator.menuTitle {
                Text(watching)
                Button("断开") { remote.disconnectAll() }
                Divider()
            }
            Button("打开 \(AppInfo.displayName)…") { showWindow(openWindow, WindowID.main) }
            Divider()
            if model.server.running {
                Text("会话服务：运行中")
                Button("停止服务") { model.stopServer() }
                    .disabled(!model.canStopServer)
            } else {
                if model.server.knownStopped { Text("会话服务：已停止") }
                else { Text("会话服务：尚未确认") }
                Button("启动服务") { model.startServer() }
                    .disabled(model.busy || model.install.state != .managed)
                if model.deferredToTerminal {
                    Text("登录时由「终端」的登录项启动服务")
                }
            }
            // Why the service and pairing items are greyed out (D4 应修 6).
            if let reason = helperReason {
                Text(reason)
                Button("设置向导…") { showWindow(openWindow, WindowID.onboarding) }
            }
            if let error = model.lastError {
                Text(error).lineLimit(2)
                Button("诊断…") { showWindow(openWindow, WindowID.diagnostics) }
            }
            if model.updateNotices > 0 {
                Button("助手更新有 \(model.updateNotices) 条提示…") { showWindow(openWindow, WindowID.diagnostics) }
            }
            Divider()
            Menu("会话") {
                if !model.sessionsConfirmed && !model.server.knownStopped { Text("暂时无法确认会话列表") }
                else if model.sessions.isEmpty {
                    Text("没有会话")
                } else {
                    ForEach(model.sessions) { s in
                        Button("\(String(format: "%02d", s.number)) \(s.agent) · \(s.title)") { model.show(s) }
                            .disabled(s.state != "running" && s.state != "exited")
                    }
                }
            }
            Menu("已配对设备") {
                if model.devices.isEmpty {
                    Text("没有已配对的设备")
                } else {
                    ForEach(model.devices) { d in
                        Menu(d.name ?? d.label) {
                            Text(d.fingerprint)
                            Button("撤销这台设备…") { confirmRevoke(d, model: model) }
                        }
                    }
                }
            }
            Button("配对 iPhone…") { showWindow(openWindow, WindowID.pairing) }
                .disabled(model.install.state != .managed)
            Button("本机听写…") { showWindow(openWindow, WindowID.dictation) }
            Button("远程查看与操作…") { showWindow(openWindow, WindowID.remoteDesktop) }
            Divider()
            Button("诊断…") { showWindow(openWindow, WindowID.diagnostics) }
            Menu("收件箱与反馈") {
                Button("打开收件箱") { model.openInFinder(KiteHelper.inboxPath) }
                Button(model.feedbackCount > 0 ? "打开反馈（\(model.feedbackCount)）" : "打开反馈") { model.openInFinder(KiteHelper.feedbackPath) }
            }
            Toggle("登录时启动", isOn: Binding(get: { model.loginItem != .off }, set: { model.setLoginItem($0) }))
            if model.hasSeparateLoginItem {
                Text("另有登录配置文件。请在「诊断」中核实状态。").font(.caption).foregroundStyle(.secondary)
            }
            if model.loginItem == .needsApproval {
                Button("在系统设置中允许登录时启动…") { model.openLoginItemSettings() }
            }
            if updater.configured {
                // Build 80: on by default; off = no automatic checks (docs/MAC_APP.md §4b).
                Toggle("自动更新", isOn: Binding(get: { updater.automatic }, set: { updater.setAutomatic($0) }))
                Button("检查更新…") { updater.check() }
                    .disabled(!updater.canCheck)
            } else {
                Button("检查更新（未配置）") {}.disabled(true)
            }
            Divider()
            Button("设置向导…") { showWindow(openWindow, WindowID.onboarding) }
            Button("关于 \(AppInfo.displayName)") { showWindow(openWindow, WindowID.about) }
            Button("卸载…") { showWindow(openWindow, WindowID.uninstall) }
            Divider()
            Button("退出 \(AppInfo.displayName)") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    private var helperReason: String? {
        switch model.install.state {
        case .managed: return model.install.versionUnknown ? String(localized: "助手没有及时回答：可以在设置向导里修复") : nil
        case .none: return String(localized: "助手还没有安装：在设置向导第 3 步安装")
        case .incomplete, .broken: return String(localized: "助手需要修复：在设置向导第 3 步修复")
        case .foreign: return String(localized: "已有的文件不是本 App 安装的：见设置向导第 3 步")
        }
    }
}

/// Menus cannot host a SwiftUI confirmation dialog: an alert, modal to the App.
@MainActor func confirmRevoke(_ device: PairedDevice, model: AppModel) {
    let name = device.name ?? device.label
    let alert = NSAlert()
    alert.messageText = String(localized: "撤销“\(name)”？")
    alert.informativeText = String(localized: "这台设备下次连接时会被拒绝；正在进行的连接会保持到它断开为止。以后可以重新配对。")
    alert.addButton(withTitle: String(localized: "撤销"))
    alert.addButton(withTitle: String(localized: "取消"))
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    model.revoke(device) {
        let done = NSAlert()
        done.messageText = String(localized: "已撤销“\(name)”")
        done.informativeText = String(localized: "它下次连接时会被拒绝。若它现在还连着，断开后就连不上了；要立刻断开，可在 iPhone 上退出 App。")
        done.addButton(withTitle: String(localized: "好"))
        NSApp.activate(ignoringOtherApps: true)
        done.runModal()
    }
}
