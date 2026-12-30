import AppKit
import SwiftUI
import VibeHostCore

/// The one window (0.31.0, docs/MAC_APP.md): every part of the App on the left, the chosen one on the right.
/// The menu bar keeps its items; the service and the phone's connection do not depend on this window.
enum MainModule: String, CaseIterable, Identifiable {
    case projects, sessions, machines, disk, phones, dictation, remote, tools, diagnostics, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .projects: return String(localized: "项目")
        case .sessions: return String(localized: "会话")
        case .machines: return "Mac"
        case .disk: return String(localized: "硬盘")
        case .phones: return String(localized: "手机")
        case .dictation: return String(localized: "本机听写")
        case .remote: return String(localized: "远程查看与操作")
        case .tools: return String(localized: "我的工具")
        case .diagnostics: return String(localized: "诊断")
        case .settings: return String(localized: "设置")
        }
    }
    var symbol: String {
        switch self {
        case .projects: return "square.stack.3d.up"
        case .sessions: return "terminal"
        case .machines: return "desktopcomputer"
        case .disk: return "internaldrive"
        case .phones: return "iphone"
        case .dictation: return "mic"
        case .remote: return "rectangle.on.rectangle"
        case .tools: return "wrench.and.screwdriver"
        case .diagnostics: return "stethoscope"
        case .settings: return "gearshape"
        }
    }
    static let work: [MainModule] = [.projects, .sessions, .machines, .disk], services: [MainModule] = [.phones, .dictation, .remote], other: [MainModule] = [.tools, .diagnostics, .settings]
}

struct MainWindow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: UpdaterModel
    @ObservedObject var remote: RemoteDesktopModel
    @StateObject private var board = ProjectBoardModel()
    @AppStorage("KiteMainModule") private var chosen = MainModule.projects.rawValue
    @Environment(\.openWindow) private var openWindow
    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<String?>(get: { chosen }, set: { if let v = $0 { chosen = v } })) {
                Section { ForEach(MainModule.work) { item($0) } }
                Section("服务") { ForEach(MainModule.services) { item($0) } }
                Section("其他") { ForEach(MainModule.other) { item($0) } }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: { detail.navigationTitle((MainModule(rawValue: chosen) ?? .projects).title) }
        .frame(minWidth: 900, minHeight: 560)
        .onAppear { NSApp.setActivationPolicy(.regular); MainWindowOpener.shown = true; model.refresh(); read() }
        // Back to a menu bar App; the service goes on.
        .onDisappear { MainWindowOpener.shown = false; NSApp.setActivationPolicy(.accessory) }
        .onReceive(timer) { _ in if NSApp.isActive { model.refresh(); readIfShown() } }
        // The sessions come a moment after they were asked for: what one is at right now is not left over.
        .onChange(of: working) { _, _ in read() }
        .onChange(of: chosen) { _, _ in readIfShown() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh(); readIfShown() }
        .toolbar { Button { model.refresh(); read(fresh: true) } label: { Label("刷新", systemImage: "arrow.clockwise") } }
    }
    private func read(fresh: Bool = false) { board.refresh(fresh: fresh, working: working) }
    private var working: Set<String> { Set(model.sessions.filter { $0.activity == "working" }.map(\.id)) }
    /// Git is asked only for a page that shows it.
    private func readIfShown() { if [MainModule.projects.rawValue, MainModule.machines.rawValue].contains(chosen) { read() } }
    private func item(_ m: MainModule) -> some View {
        let waiting = model.sessions.filter { $0.activity == "waiting" }.count
        return Label(m.title, systemImage: m.symbol).badge(m == .sessions ? waiting : m == .projects ? board.overview.items.filter(\.loose).count : m == .diagnostics ? model.updateNotices : 0).tag(m.rawValue as String?)
    }
    @ViewBuilder private var detail: some View {
        switch MainModule(rawValue: chosen) ?? .projects {
        case .projects: ProjectBoardView(model: board, sessions: model.sessions) { model.show($0) }
        case .sessions: page { sessions }
        case .machines: page { MachinesView(model: board) }
        case .disk: page { DiskView() }
        case .phones: page { phones }
        case .dictation: page { DictationView(dictation: DictationController.shared) }
        case .remote: page { RemoteDesktopView(model: remote) }
        case .tools: page { MyToolsView(file: KiteHelper.toolsFile) }
        case .diagnostics: DiagnosticsView(model: model)
        case .settings: page { settings }
        }
    }
    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView { content().padding(20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading) }
    }
    private var sessions: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("会话").font(.title2.bold())
                Spacer()
                Text(model.server.running ? "会话服务：运行中" : model.server.knownStopped ? "会话服务：已停止" : "会话服务：尚未确认").foregroundStyle(.secondary)
                if model.server.running { Button("停止服务") { model.stopServer() }.disabled(!model.canStopServer) }
                else { Button("启动服务") { model.startServer() }.disabled(model.busy || model.install.state != .managed) }
            }
            if let error = model.lastError { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if !model.sessionsConfirmed && !model.server.knownStopped { Text("暂时无法确认会话列表").foregroundStyle(.secondary) }
            else if model.sessions.isEmpty { Text("没有会话").foregroundStyle(.secondary) }
            ForEach(model.sessions) { SessionLine(session: $0) { model.show($0) } }
        }
    }
    private var phones: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("手机").font(.title2.bold()); Spacer(); Button("配对 iPhone…") { showWindow(openWindow, WindowID.pairing) }.disabled(model.install.state != .managed) }
            if model.devices.isEmpty { Text("没有已配对的设备").foregroundStyle(.secondary) }
            ForEach(model.devices) { d in
                HStack {
                    VStack(alignment: .leading, spacing: 2) { Text(verbatim: d.name ?? d.label); Text(verbatim: d.fingerprint).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    Spacer()
                    Button("撤销这台设备…") { confirmRevoke(d, model: model) }
                }.padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("打开收件箱") { model.openInFinder(KiteHelper.inboxPath) }
                Button(model.feedbackCount > 0 ? "打开反馈（\(model.feedbackCount)）" : "打开反馈") { model.openInFinder(KiteHelper.feedbackPath) }
            }
        }
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("设置").font(.title2.bold())
            Toggle("登录时启动", isOn: Binding(get: { model.loginItem != .off }, set: { model.setLoginItem($0) }))
            if model.hasSeparateLoginItem {
                Text("另有登录配置文件。请在「诊断」中核实状态。").font(.caption).foregroundStyle(.secondary)
            }
            if model.loginItem == .needsApproval { Button("在系统设置中允许登录时启动…") { model.openLoginItemSettings() } }
            if updater.configured {
                Toggle("自动更新", isOn: Binding(get: { updater.automatic }, set: { updater.setAutomatic($0) }))
                Button("检查更新…") { updater.check() }.disabled(!updater.canCheck)
            }
            Divider()
            HStack {
                Button("设置向导…") { showWindow(openWindow, WindowID.onboarding) }
                Button("关于 \(AppInfo.displayName)") { showWindow(openWindow, WindowID.about) }
                Button("卸载…") { showWindow(openWindow, WindowID.uninstall) }
            }
            Text(verbatim: "\(AppInfo.displayName) \(AppInfo.version) (\(AppInfo.build))").font(.caption).foregroundStyle(.secondary)
        }
    }
}
