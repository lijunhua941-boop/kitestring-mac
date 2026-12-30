import AppKit
import Foundation
import notify
import ServiceManagement
import VibeHostCore

/// The App's state, read from the helper's own code (VibeHostCore). Refreshes every 5 s while the
/// menu is open and every 45 s otherwise, one at a time (RefreshScheduler); the helper's version
/// is read again only when its file changed. Slow work runs off the main thread, installs and
/// service starts on their own queue so a two-minute post-install hook never holds up a refresh.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var install = InstallStatus(state: .none, version: nil, hasBundledTmux: false)
    @Published var server = ServerSummary(running: false, status: "unknown", tmuxVersion: nil, startedByApp: false)
    @Published var sessions: [SessionSummary] = []
    @Published var devices: [PairedDevice] = []
    @Published private var actionsInFlight = 0
    @Published var removal = HelperRemoval()
    private var removalGeneration = 0
    var busy: Bool { actionsInFlight != 0 || removal.removing }
    @Published private(set) var sessionsConfirmed = false
    var canStopServer: Bool { !busy && server.canStop(sessions: sessionsConfirmed ? sessions : nil) }
    /// The last failed action, worded by HelperText (never the helper's own message).
    @Published private var notices = ServiceNotices()
    var lastError: String? { notices.message }
    /// Lines of the last install (step 3, and the menu's notice after an automatic update).
    @Published var installLog: [String] = []
    /// The automatic update at launch left notices (warnings, hook output): the menu says so.
    @Published var updateNotices = 0
    /// The service was left to the Terminal login item at this login (D1 应修 16).
    @Published var deferredToTerminal = false
    @Published var loginItem = LoginItemState.off
    @Published private(set) var hasSeparateLoginItem = false
    @Published var feedbackCount = 0
    /// Set from the menu's tracking notifications.
    @Published private(set) var menuOpen = false
    /// The launch opened the setup assistant itself (it may close itself; a manual open never does).
    var wizardAutoOpenPending = true
    /// Nothing of an earlier install was there when this launch began (LoginItemDefault).
    private(set) var freshInstallAtLaunch = false
    /// Build 80: relaunched by an automatic update, or started by the helper only to check for one
    /// (`app_update`): the setup assistant the launch opens closes again at once (QuietRelaunch).
    var quietLaunch = false
    private(set) var launchedAtLogin = false

    private var timer: Timer?
    private var scheduler = RefreshScheduler()
    /// 0.28.0: a service that stopped by itself is started again; the phone can ask for it too.
    private var keeper = ServiceKeeper()
    private var serviceToken: Int32 = 0
    private let work = DispatchQueue(label: "kitestring.refresh", qos: .utility)
    private let actions = DispatchQueue(label: "kitestring.actions", qos: .userInitiated)
    var loginItems = LoginItemController(service: SystemLoginItem(), marker: Installer().appLoginItemMarker, bundlePath: Bundle.main.bundlePath)

    var bundledVersion: String { KiteHelper.version }
    var helperCurrent: Bool { install.state == .managed && install.version.map { !Installer.isOlder($0, than: bundledVersion) } == true }
    var bundlePath: String { Bundle.main.bundlePath }
    nonisolated var urlScheme: String {
        let scheme = (Bundle.main.object(forInfoDictionaryKey: "KiteURLScheme") as? String ?? "").trimmingCharacters(in: .whitespaces)
        return PairScheme.valid(scheme) ? scheme : PairScheme.fallback
    }
    var installSource: InstallSource? { try? InstallSource.bundle(bundlePath) }

    /// At launch: take over an existing install as it is (never re-pair, never restart the
    /// service), update an older helper from this bundle, start the service when installed
    /// (unless left to the Terminal login item at a login launch, D1 应修 16).
    func launch(atLogin: Bool) {
        launchedAtLogin = atLogin
        // Taken first thing at launch (AppDelegate) and kept (Astra r2); here only read back.
        freshInstallAtLaunch = LoginItemDefault.recordFirstLaunch()
        refresh()
        actionsInFlight += 1
        let options = HelperLaunch.Options(bundlePath: bundlePath, urlScheme: urlScheme, atLogin: atLogin,
                                           deferToTerminalLoginItem: AppSettings.deferToTerminalLoginItem)
        actions.async {
            let report = HelperLaunch(options: options).run()
            var lines: [String] = []
            if let update = report.update { lines = update.steps.map(Self.describe) + update.notices.map(HelperText.notice) }
            let notices = report.update?.notices.count ?? 0
            let error = report.updateError.map(HelperText.error), startup = report.startError.map(HelperText.error)
            if report.update != nil || report.updateError != nil {
                Self.writeLog(["automatic update \(report.statusBefore.version ?? "?") → \(KiteHelper.version)"] + lines + (error.map { [$0] } ?? []))
            }
            DispatchQueue.main.async {
                self.actionsInFlight -= 1
                if !lines.isEmpty { self.installLog = lines }
                self.updateNotices = notices + (report.updateError != nil ? 1 : 0)
                self.deferredToTerminal = report.deferred
                if report.deferred || report.startError != nil {
                    self.keeper.awaitingStartup(deferred: report.deferred)
                }
                self.notices.finish(.other, error: error)
                self.notices.finish(.start, error: startup)
                self.refresh()
            }
        }
        observeMenu()
        observeServiceRequests()
        schedule()
    }

    /// `service_start` (docs/ARCHITECTURE.md): the phone found the service stopped. The Darwin
    /// notification says nothing by itself: only a fresh request file of this user counts. The
    /// phone may have asked while this App was still opening: looked at once here as well.
    private func observeServiceRequests() {
        notify_register_dispatch(ServiceStart.signal(state: ServiceStart.stateDirectory), &serviceToken, DispatchQueue.main) { _ in
            Task { @MainActor in AppModel.shared.serviceRequested() }
        }
        serviceRequested()
    }
    private func serviceRequested() {
        guard let asked = HelperLaunch.takeServiceRequest() else { return }
        Self.writeLog(["session service: start requested from a paired phone"])
        startServer(asked: asked)
    }

    private func schedule() {
        timer?.invalidate()
        let t = Timer(timeInterval: RefreshScheduler.interval(menuOpen: menuOpen), repeats: true) { _ in
            Task { @MainActor in AppModel.shared.refresh(); AppModel.shared.tidyDisk() }
        }
        t.tolerance = RefreshScheduler.tolerance(menuOpen: menuOpen)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Once an hour it is asked whether the weekly cleaning is due (Disk.tidy).
    private func tidyDisk() {
        guard Date().timeIntervalSince(diskAsked) > 3600 else { return }
        diskAsked = Date(); DispatchQueue.global(qos: .utility).async { KiteHelper.tidyDisk() }
    }
    private var diskAsked: Date { get { Self.asked } set { Self.asked = newValue } }
    private static var asked = Date.distantPast

    private func observeMenu() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AppModel.shared.setMenuOpen(true) }
        }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AppModel.shared.setMenuOpen(false) }
        }
    }
    func setMenuOpen(_ open: Bool) {
        guard open != menuOpen else { return }
        menuOpen = open
        if open { refresh() }
        schedule()
    }

    /// One refresh at a time; requests during one are merged into a single follow-up.
    func refresh() {
        guard scheduler.request() else { return }
        runRefresh()
    }
    private func runRefresh() {
        let source = installSource, beforeRemoval = removalGeneration
        work.async {
            let installer = Installer()
            let install = installer.status(source: source), stamp = installer.installationStamp
            let separate = LoginHealth.hasSeparateItem(home: installer.home)
            let sampledAt = Date(), server = KiteHelper.server()
            let sessions = server.running ? try? KiteHelper.sessions() : nil
            let stopped = ServiceStart.stoppedByOwner(state: ServiceStart.stateDirectory)
            let stoppedAt = stopped ? ServiceStart.stopDate(state: ServiceStart.stateDirectory) : nil
            let devices = KiteHelper.devices()
            let feedback = KiteHelper.feedbackCount
            ToolAlerts.refresh()
            DispatchQueue.main.async {
                guard beforeRemoval == self.removalGeneration, !self.removal.removing else {
                    if self.scheduler.finished() { self.runRefresh() }
                    return
                }
                self.install = install; self.server = server; self.sessions = sessions ?? []; self.devices = devices
                self.sessionsConfirmed = sessions != nil
                if server.running || stopped { self.deferredToTerminal = false }
                self.feedbackCount = feedback
                // A completed removal is a receipt for that installation only.
                self.loginItem = self.loginItems.sync(updateMarker: self.removal.receipt == nil)
                if self.removal.receipt != nil {
                    self.removal.observe(installed: install.state == .managed, stamp: stamp, login: self.loginItem)
                }
                self.hasSeparateLoginItem = separate
                if self.notices.message != nil { self.notices.observe(server, sampledAt: sampledAt, stoppedAt: stoppedAt) }
                if !self.busy, self.removal.receipt == nil, self.keeper.shouldStart(status: server.status, installed: install.state == .managed,
                                                       stoppedByOwner: stopped, socketMissing: server.socketMissing) {
                    self.deferredToTerminal = false
                    Self.writeLog(["session service: requesting automatic recovery"])
                    self.startServer(automatic: true)
                }
                if self.scheduler.finished() { self.runRefresh() }
            }
        }
    }

    private func perform(_ body: @escaping () throws -> Void, kind: ServiceNotices.Action = .other, done: (() -> Void)? = nil) {
        guard !removal.removing else { return }
        actionsInFlight += 1
        actions.async {
            let failure: (ServiceNotices.Action, String)?
            do { try body(); failure = nil } catch {
                failure = ServiceNotices.describe(error, kind: kind,
                    stopRetained: kind == .stop && ServiceStart.stoppedByOwner(state: ServiceStart.stateDirectory))
            }
            DispatchQueue.main.async {
                self.actionsInFlight -= 1
                self.notices.finish(failure?.0 ?? kind, error: failure?.1)
                if failure == nil { done?() }
                self.refresh()
            }
        }
    }

    /// Step 3: install, update or repair from this bundle, then the service.
    func installHelper() {
        guard !removal.removing else { return }
        removalGeneration &+= 1
        removal = HelperRemoval()
        actionsInFlight += 1
        let app = bundlePath, scheme = urlScheme
        actions.async {
            let (report, error) = HelperLaunch.installNow(bundlePath: app, urlScheme: scheme)
            let lines = report.map { $0.steps.map(Self.describe) + $0.notices.map(HelperText.notice) } ?? []
            let message = error.map(HelperText.error)
            Self.writeLog(["install from bundle"] + lines + (message.map { [$0] } ?? []))
            DispatchQueue.main.async {
                self.actionsInFlight -= 1; self.installLog = lines; self.updateNotices = 0
                if report != nil {
                    self.notices.finish(.other, error: nil)
                    self.notices.finish(.start, error: message)
                    if message != nil { self.keeper.awaitingStartup(deferred: false) }
                } else { self.notices.finish(.other, error: message) }
                self.refresh()
            }
        }
    }
    nonisolated static func describe(_ step: InstallStep) -> String {
        switch step {
        case .removedLaunchAgent: return String(localized: "已移除旧的 LaunchAgent")
        case .helper(let changed): return changed ? String(localized: "已写入助手：~/.local/share/vibeterm/bin/vibe-host") : String(localized: "助手已是最新")
        case .tmux(let changed): return changed ? String(localized: "已写入 tmux：~/.local/share/vibeterm/bin/tmux") : String(localized: "tmux 已是最新")
        case .config(let changed): return changed ? String(localized: "已写入 tmux 配置") : String(localized: "tmux 配置无变化")
        case .hooks: return String(localized: "已写入 Claude Code 状态钩子")
        case .startCommand: return String(localized: "已写入命令行启动脚本")
        case .zsh: return String(localized: "已写入 zsh 会话启动文件")
        case .link: return String(localized: "已创建命令 ~/.local/bin/vibeterm")
        case .marker: return String(localized: "已写入安装标记")
        case .reloadedServer(let ok): return ok ? String(localized: "运行中的会话服务已重新读取配置") : String(localized: "运行中的会话服务未能重新读取配置")
        case .sizeSync(let ok): return ok ? String(localized: "已恢复手机尺寸管理") : String(localized: "手机尺寸管理尚未恢复")
        case .postInstallHook(let path, let ok):
            let name = (path as NSString).lastPathComponent
            return ok ? String(localized: "已运行安装后钩子：\(name)") : String(localized: "安装后钩子未成功：\(name)")
        }
    }

    /// ~/Library/Logs/<App>/helper-install.log: what installs and automatic updates did.
    nonisolated static func writeLog(_ lines: [String]) {
        let dir = NSHomeDirectory() + "/Library/Logs/" + AppName.value
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/helper-install.log"
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = lines.map { "\(stamp) \($0)" }.joined(separator: "\n") + "\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
    nonisolated static var logPath: String { NSHomeDirectory() + "/Library/Logs/" + AppName.value + "/helper-install.log" }

    /// `automatic`: a stop by the owner that came in between still holds.
    func startServer(automatic: Bool = false, asked: Date? = nil) {
        perform({
            let started = try KiteHelper.startServer(automatic: automatic, asked: asked)
            if automatic { Self.writeLog([started ? "session service: running" : "session service: kept stopped"]) }
        }, kind: .start)
    }
    func stopServer() { perform({ try KiteHelper.stopServer() }, kind: .stop) }
    func show(_ session: SessionSummary) { perform { try KiteHelper.show(sessionID: session.id) } }
    /// Revoked keys stop working at the device's next connection (KiteHelper.revoke).
    func revoke(_ device: PairedDevice, done: @escaping () -> Void) { perform({ try KiteHelper.revoke(fingerprint: device.fingerprint) }, done: done) }

    func setLoginItem(_ on: Bool, byUser: Bool = true) {
        guard !removal.removing else { return }
        if byUser { UserDefaults.standard.set(true, forKey: LoginItemDefault.userSetKey) }
        let (state, message) = loginItems.set(on)
        loginItem = state
        removal.observe(installed: false, login: state)
        notices.finish(.other, error: message)
    }
    func openLoginItemSettings() { loginItems.service.openSettings() }

    func inspectForRemoval() {
        guard removal.check() else { return }
        let token = removalGeneration
        work.async {
            let names: [String]?
            do {
                names = try Installer().runningSessions().map { String(format: "%02d", $0.number) + " \($0.agent) \($0.title)" }
            } catch { names = nil }
            DispatchQueue.main.async {
                guard token == self.removalGeneration else { return }
                self.removal.checked(names, error: names == nil
                    ? String(localized: "读不到会话列表。请检查会话服务后重试。") : nil)
            }
        }
    }

    func uninstall() {
        let controller = DictationController.shared
        let occupied = busy || controller.working
        guard let request = removal.begin(busy: occupied) else { return }
        guard PairingModel.reserveRemoval() else {
            removal.finish(nil, error: String(localized: "请先关闭配对窗口再重试卸载。"))
            return
        }
        removalGeneration &+= 1
        let login = loginItems
        controller.performRemoval { service in
            let result: HelperRemoval.Receipt?, failure: String?
            do {
                result = try request.execute(uninstall: { keep in
                    let installer = Installer()
                    let path = installer.home + "/.local/share/vibeterm/.login-item-installed"
                    let hadItem = FileManager.default.fileExists(atPath: path)
                    let report = try installer.uninstall(.init(keepKeys: false, forceKeepSessions: keep))
                    return .init(keysRemoved: report.keysRemoved, remaining: report.remaining, hadTerminalItem: hadItem,
                                 installation: report.previousInstallation)
                }, retryAfterRemoval: { revoke in
                    try Installer().retryAfterFileRemoval(revokeKeys: revoke)
                }, stopDictation: {
                    do {
                        try service.disable()
                        guard KiteHelper.localDictationDisconnected else {
                            let path = HelperText.home(Installer().stateDir + "/dictation.json")
                            return String(localized: "请检查听写设置文件 \(path) 后重试。")
                        }
                        return nil
                    } catch { return DictationController.describe(error) }
                }, stopLogin: login.removeForUninstall)
                failure = nil
            } catch { result = nil; failure = HelperText.error(error) }
            DispatchQueue.main.async {
                self.removalGeneration &+= 1
                self.removal.finish(result, error: failure)
                PairingModel.endRemoval()
                controller.endRemoval()
                self.refresh()
            }
        }
    }

    /// Build 109 (M6a, Astra r1): 登录时启动 defaults to on only for a genuinely new install
    /// (`LoginItemDefault`), decided once, the first time the setup assistant opens by itself.
    func applyLoginItemDefault() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: LoginItemDefault.key) else { return }
        defaults.set(true, forKey: LoginItemDefault.key)
        guard LoginItemDefault.shouldTurnOn(freshInstall: freshInstallAtLaunch, userSet: defaults.bool(forKey: LoginItemDefault.userSetKey),
                                            status: loginItems.service.status, location: InstallLocation.of(bundlePath)) else { return }
        setLoginItem(true, byUser: false)
    }

    func openInFinder(_ path: String) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}

/// Settings without UI (`defaults write <bundle id> <key> …`), documented in docs/MAC_APP.md §4.
enum AppSettings {
    static let deferKey = "KiteDeferServerToTerminalLoginItem"
    /// D1 应修 16: default YES.
    static var deferToTerminalLoginItem: Bool {
        UserDefaults.standard.object(forKey: deferKey) as? Bool ?? true
    }
}
