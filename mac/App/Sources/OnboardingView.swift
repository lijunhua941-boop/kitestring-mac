import AppKit
import SwiftUI
import VibeHostCore

/// The six steps of the first launch (docs/MAC_APP.md). Each one is checked automatically and
/// ticked when done; the window reopens from the menu (设置向导…) at any time. Only the window the
/// launch opened may close itself (everything already done); one opened by hand stays (D4 应修 4).
struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var checks = OnboardingChecks()
    /// Build 109 (M6): the optional remote step.
    @ObservedObject private var remote = RemoteDesktopModel.shared
    private let grantTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("欢迎使用 \(AppInfo.displayName)").font(.title2.bold())
                Text("按顺序完成下面六步，iPhone 就能连到这台 Mac 上的 Claude Code 与 Codex。每一步完成后会自动打勾。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                StepRow(number: 1, title: "Tailscale 已安装并登录", done: checks.tailscale == .ready,
                        detail: checks.tailscale == .installed ? Text("已安装，但还没有登录：打开 Tailscale 并登录。iPhone 上也要装 Tailscale，用同一个账号。")
                                                               : Text("iPhone 和这台 Mac 都要装 Tailscale，并登录同一个账号。")) {
                    if checks.tailscale == .missing {
                        Button("下载 Tailscale") { NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!) }
                    } else if checks.tailscale == .installed {
                        Button("打开 Tailscale") { OnboardingChecks.openTailscale() }
                    }
                }
                StepRow(number: 2, title: "远程登录已打开", done: checks.remoteLogin == .on,
                        detail: checks.remoteLogin == .on || checks.remoteLogin == .off
                            ? Text("在「系统设置 › 通用 › 共享」里打开“远程登录”，“允许访问”选“仅这些用户”并只留当前用户。")
                            : Text(HelperText.remoteLogin(checks.remoteLogin))) {
                    Button("打开共享设置") { OnboardingChecks.openSharing() }
                }
                StepRow(number: 3, title: "安装助手", done: model.helperCurrent, detail: Text(step3Detail)) {
                    if model.install.state == .foreign {
                        Button("在访达中显示") {
                            if let path = model.install.problemPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                        }.disabled(model.install.problemPath == nil)
                    } else {
                        Button(installButton) { model.installHelper() }.disabled(model.busy)
                    }
                }
                if !model.installLog.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.installLog, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                    }.padding(.leading, 36)
                }
                StepRow(number: 4, title: "Claude Code 或 Codex 至少装好一个", done: checks.claude || checks.codex,
                        detail: checks.claude || checks.codex
                            ? Text("已找到：\(HelperText.list([checks.claude ? "Claude Code" : nil, checks.codex ? "Codex" : nil].compactMap { $0 }))。登录可以之后在手机上完成。")
                            : Text("按官方说明安装其中一个；登录可以之后在手机上完成。")) {
                    if !(checks.claude || checks.codex) {
                        Button("Claude Code") { NSWorkspace.shared.open(URL(string: "https://docs.anthropic.com/en/docs/claude-code/setup")!) }
                        Button("Codex") { NSWorkspace.shared.open(URL(string: "https://github.com/openai/codex")!) }
                    }
                }
                StepRow(number: 5, title: "授权常用文件夹", done: checks.folders, detail: Text(step5Detail)) {
                    Button("授权文件夹") { checks.requestFolders() }
                }
                StepRow(number: 6, title: "配对 iPhone", done: !model.devices.isEmpty,
                        detail: model.devices.isEmpty ? Text("先在 iPhone 上从 App Store 安装 Kitestring，再回来点「配对 iPhone…」扫码。二维码 10 分钟内有效；连接自己的 Mac 需要 App 里的 Kitestring Pro。")
                                                      : Text("已配对：\(HelperText.list(model.devices.map { $0.name ?? $0.label }))")) {
                    Button("配对 iPhone…") { showWindow(openWindow, WindowID.pairing) }
                        .disabled(!model.helperCurrent || checks.tailscale != .ready || checks.remoteLogin != .on)
                }
                Divider().padding(.vertical, 2)
                Text("可选").font(.headline).foregroundStyle(.secondary)
                // Build 109 (M6a): after a restart the service and the phone's connection come back
                // only when the App starts at login; on by default for a new setup (AppModel).
                OptionalRow(symbol: "power", title: "登录时启动",
                            detail: model.hasSeparateLoginItem ? Text("另有登录配置文件。请在「诊断」中核实状态。")
                                : Text("登录 macOS 后自动打开 App。主动停止的会话服务会保持停止。")) {
                    Toggle("登录时启动", isOn: Binding(get: { model.loginItem != .off }, set: { model.setLoginItem($0) }))
                        .toggleStyle(.switch).labelsHidden()
                } more: {
                    if model.loginItem == .needsApproval {
                        Button("在系统设置中允许登录时启动…") { model.openLoginItemSettings() }
                    }
                }
                // M6b: remote viewing and control, skippable (off by default, as everywhere).
                OptionalRow(symbol: "rectangle.on.rectangle", title: "远程查看与操作",
                            detail: Text("让已配对的 iPhone 查看这台 Mac 的窗口，并点按、滚动和输入文字。需要下面两项系统授权；可以跳过，以后在菜单「远程查看与操作…」里打开。")) {
                    Toggle("允许远程查看与操作", isOn: Binding(get: { remote.enabled }, set: { remote.setEnabled($0) }))
                        .toggleStyle(.switch).labelsHidden()
                } more: {
                    if remote.enabled { RemoteDesktopGrantRows(model: remote).padding(.top, 4) }
                }
                // M6c: 本机听写 is offered, never downloaded from here (about 3.8 GB).
                OptionalRow(symbol: "waveform", title: "本机听写",
                            detail: Text("在这台 Mac 上识别 iPhone 的语音输入（Kite Voice 语音键盘也用它）。以后随时可以在菜单「本机听写…」里打开；打开时才下载约 3.8 GB 的模型。")) {
                    Button("本机听写…") { showWindow(openWindow, WindowID.dictation) }
                } more: { EmptyView() }
                if let error = model.lastError { Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Spacer()
                    Button("完成") { dismissWindow(id: WindowID.onboarding) }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
        // Fixed width; the height follows the content up to what the screen has room for (D4 应修 9).
        .frame(width: 600)
        .frame(maxHeight: OnboardingView.maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            let auto = model.wizardAutoOpenPending
            model.wizardAutoOpenPending = false
            // Build 80: a quiet launch (after an automatic update) shows no setup assistant; the
            // menu still offers 设置向导… and says what is missing.
            if auto && model.quietLaunch {
                DispatchQueue.main.async {
                    dismissWindow(id: WindowID.onboarding)
                    if NSApp.isActive { NSApp.hide(nil) }   // focus back to the App the user was in
                }
                return
            }
            checks.start()
            remote.refreshGrants()
            // The launch opened this window: close it again when everything is already done (a
            // login launch, an adopted install with paired phones). Checked off the main thread.
            // Build 109 (M6a): a genuinely new install gets 登录时启动 on, once; anyone else keeps theirs.
            if auto {
                model.applyLoginItemDefault()
                checks.allDone(source: model.installSource) { done in
                    guard done else { return }
                    dismissWindow(id: WindowID.onboarding)
                    // Opened by hand with everything set up: the main window. A login stays quiet.
                    if !model.launchedAtLogin { MainWindowOpener.ask() }
                }
            }
        }
        .onReceive(grantTimer) { _ in if remote.enabled { remote.refreshGrants() } }
        .onDisappear { checks.stop() }
    }

    static var maxHeight: CGFloat { max(420, (NSScreen.main?.visibleFrame.height ?? 800) - 120) }

    private var installButton: LocalizedStringKey {
        if model.install.repairable { return "修复" }
        return model.install.state == .managed ? "更新助手" : "安装助手"
    }
    private var step3Detail: String {
        if let problem = HelperText.status(model.install) { return problem }
        return String(localized: "把助手 \(model.bundledVersion) 与 tmux 装到 ~/.local/share/vibeterm，并启动会话服务。")
    }
    private var step5Detail: String {
        let base = String(localized: "Claude Code 一启动就会访问「文稿」。现在依次允许「文稿」「桌面」「下载」三个文件夹，之后会话里不会再卡在授权上。")
        // Taking over a command-line install: sessions the App's service starts need these grants
        // for the App (the Terminal's do not carry over, D1 应修 16).
        if model.install.state == .managed && !checks.folders {
            return base + " " + String(localized: "这台 Mac 原来用命令行版：在由本 App 启动会话服务之前，请先完成这一步。")
        }
        return base
    }
}

/// Build 109 (M6): a step that may be skipped (no number, never counted as missing).
struct OptionalRow<Control: View, More: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: Text
    @ViewBuilder var control: () -> Control
    @ViewBuilder var more: () -> More

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    control()
                }
                detail.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                more()
            }
        }
    }
}

struct StepRow<Actions: View>: View {
    let number: Int
    let title: LocalizedStringKey
    let done: Bool
    let detail: Text
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .font(.title2).foregroundStyle(done ? .green : .secondary)
                .accessibilityLabel(done ? Text("第 \(number) 步，已完成") : Text("第 \(number) 步，未完成"))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                detail.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !done { HStack { actions() }.padding(.top, 2) }
            }
            Spacer()
        }
    }
}

/// Steps 1, 2, 4 and 5 while the window is open: Tailscale and Remote Login every 5 s, the agents
/// every 30 s, never two rounds at once (D4 应修 9).
@MainActor
final class OnboardingChecks: ObservableObject {
    enum Tailscale { case missing, installed, ready }
    @Published var tailscale = Tailscale.missing
    @Published var remoteLogin = RemoteLoginStatus.unconfirmed
    @Published var claude = false
    @Published var codex = false
    @Published var folders = FolderAccess.storedDone()
    private var timer: Timer?
    private var agentsChecked = Date.distantPast
    private var inFlight = false
    private let work = DispatchQueue(label: "kitestring.onboarding", qos: .utility)

    func allDone(source: InstallSource?, _ completion: @escaping (Bool) -> Void) {
        let folders = self.folders
        work.async {
            let done = Installer().status(source: source).adoptable && !KiteHelper.devices().isEmpty && folders
            DispatchQueue.main.async { completion(done) }
        }
    }
    func start() {
        recheckFolders()
        check()
        let t = Timer(timeInterval: 5, repeats: true) { _ in Task { @MainActor in self.check() } }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func stop() { timer?.invalidate(); timer = nil }

    func check() {
        guard !inFlight else { return }
        inFlight = true
        let checkAgents = Date().timeIntervalSince(agentsChecked) > 30
        if checkAgents { agentsChecked = Date() }
        work.async {
            let address = PairingSession.tailscaleAddress()
            let installed = Self.tailscaleApp != nil || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/tailscale")
            let ssh = PairingSession.remoteLogin()
            let agents = checkAgents ? KiteHelper.agents() : nil
            DispatchQueue.main.async {
                self.tailscale = address != nil ? .ready : (installed ? .installed : .missing)
                self.remoteLogin = ssh
                if let agents { self.claude = agents.claude; self.codex = agents.codex }
                self.inFlight = false
            }
        }
    }

    /// Step 5 (M1's open item): the App itself reads the three folders, so the system asks now,
    /// with this App as the requester. Sessions run under the App's server, so the grants apply to
    /// them too and Claude Code no longer stops at its first look into Documents.
    func requestFolders() {
        work.async {
            let ok = FolderAccess.readAll()
            DispatchQueue.main.async { self.folders = ok; FolderAccess.store(ok) }
        }
    }
    /// Each time the window opens: a tick from an earlier run is tested again (D1 应修 7).
    func recheckFolders() {
        guard folders else { return }
        work.async {
            let ok = FolderAccess.readAll()
            DispatchQueue.main.async { self.folders = ok; if !ok { FolderAccess.store(false) } }
        }
    }

    nonisolated static var tailscaleApp: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.tailscale.ipn.macsys")
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.tailscale.ipn.macos")
            ?? (FileManager.default.fileExists(atPath: "/Applications/Tailscale.app") ? URL(fileURLWithPath: "/Applications/Tailscale.app") : nil)
    }
    static func openTailscale() {
        if let app = tailscaleApp { NSWorkspace.shared.open(app) }
        else { NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!) }
    }
    static func openSharing() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!)
    }
}
