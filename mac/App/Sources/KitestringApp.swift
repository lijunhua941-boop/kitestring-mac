import AppKit
import SwiftUI
import VibeHostCore

/// Kitestring for Mac: a menu bar App that installs and updates the helper from its own bundle,
/// runs the session service (so tmux and every session have the App as their responsible process:
/// keychain and folder access, DECISIONS 5.11), pairs iPhones and uninstalls. docs/MAC_APP.md.
@main
struct KitestringApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var updater = UpdaterModel()
    @StateObject private var remote = RemoteDesktopModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model, updater: updater, remote: remote)
        } label: {
            // While a phone is watching (远程查看与操作) the icon says so (docs/DESKTOP.md §6).
            Image(systemName: remote.indicator.symbol(serverRunning: model.server.running, confirmed: model.sessionsConfirmed || model.server.knownStopped))
                .accessibilityLabel(remote.indicator.watched ? String(localized: "\(AppInfo.displayName)：正在被远程查看") : AppInfo.displayName)
                .modifier(MainWindowOpener())
        }
        .menuBarExtraStyle(.menu)

        Window(Text("设置向导"), id: WindowID.onboarding) {
            OnboardingView(model: model)
        }
        .windowResizability(.contentSize)

        Window(Text(verbatim: AppInfo.displayName), id: WindowID.main) {
            MainWindow(model: model, updater: updater, remote: remote)
        }
        .defaultSize(width: 1120, height: 720)

        Window(Text("配对 iPhone"), id: WindowID.pairing) {
            PairingView(model: model)
        }
        .windowResizability(.contentSize)

        Window(Text("诊断"), id: WindowID.diagnostics) {
            DiagnosticsView(model: model)
        }

        Window(Text("本机听写"), id: WindowID.dictation) {
            DictationView(dictation: DictationController.shared)
        }
        .windowResizability(.contentSize)

        Window(Text("远程查看与操作"), id: WindowID.remoteDesktop) {
            RemoteDesktopView(model: remote)
        }
        .windowResizability(.contentSize)

        Window(Text("卸载"), id: WindowID.uninstall) {
            UninstallView(model: model)
        }
        .windowResizability(.contentSize)

        Window(Text("关于"), id: WindowID.about) {
            AboutView()
        }
        .windowResizability(.contentSize)
    }
}

enum WindowID {
    static let main = "main", onboarding = "onboarding", pairing = "pairing", diagnostics = "diagnostics", uninstall = "uninstall", about = "about",
               dictation = "dictation", remoteDesktop = "remote-desktop"
}

enum AppInfo {
    static var displayName: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Kitestring" }
    static var version: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?" }
    static var build: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?" }
    static func info(_ key: String) -> String { (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? "" }
    #if KITE_PERSONAL
    static let personal = true
    #else
    static let personal = false
    #endif
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var atLogin = false
    private var openedForDesktop = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Astra r2: whether this account is new to Kitestring, before anything creates state.
        LoginItemDefault.recordFirstLaunch()
        // A peer that goes away while the App writes to it (a phone's stream, a helper's pipe) is an
        // EPIPE for that write, never a SIGPIPE that ends the App.
        signal(SIGPIPE, SIG_IGN)
        // `--kite-selftest <out.json>`: the scripted check of docs/MAC_APP.md (clean-account
        // proxy, keychain probe). Runs with the HOME it is given and exits; no UI.
        // `--kite-selftest-start <out.json>`: install and start the service, then exit (the
        // service must outlive the App: scripts/test_mac_app.sh checks it afterwards).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--kite-selftest"), i + 1 < args.count {
            exit(SelfTest.run(output: args[i + 1]))
        }
        if let i = args.firstIndex(of: "--kite-selftest-start"), i + 1 < args.count {
            exit(SelfTest.startOnly(output: args[i + 1]))
        }
        // `--kite-selftest-adopt <out.json>`: the launch step alone (take over / update), then exit.
        if let i = args.firstIndex(of: "--kite-selftest-adopt"), i + 1 < args.count {
            exit(SelfTest.adoptOnly(output: args[i + 1]))
        }
        // Build 80: relaunched by an update it installed itself, or started by the helper for a
        // phone's update check: no setup assistant (docs/MAC_APP.md §4b).
        // Remote windows (docs/DESKTOP.md §6): opened by the helper in the background for a phone,
        // only while the feature is on here (its marker): no setup assistant either.
        // Build 97 (item 3): started again by itself after Accessibility was granted: the old
        // instance goes first (its desktop socket with it).
        if let i = args.firstIndex(of: PostEventRelaunch.launchArgument), i + 1 < args.count, let pid = pid_t(args[i + 1]) {
            PostEventRelaunch.waitForExit(pid)
        }
        openedForDesktop = args.contains(DesktopWake.launchArgument)
        AppModel.shared.quietLaunch = QuietRelaunch.consume() || args.contains(AppUpdateSignal.launchArgument)
            || args.contains(ServiceStart.launchArgument) || openedForDesktop
        // Opened by the login item: the open-application event says so.
        let event = NSAppleEventManager.shared().currentAppleEvent
        atLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 远程查看与操作: listens only when the user turned it on (off by default). Opened by the
        // helper for a phone while it is off here (a stale marker): the leftovers go and the App
        // quits again at once, before anything else starts (docs/DESKTOP.md §6).
        let keep = MainActor.assumeIsolated { RemoteDesktopModel.shared.launch(openedForDesktop: openedForDesktop) }
        guard keep else { NSApp.terminate(nil); return }
        AppModel.shared.launch(atLogin: atLogin)
        // Build 109 (M1): bytecode an earlier 本机听写 wrote into this bundle goes, so the seal holds.
        let bundle = Bundle.main.bundlePath
        DispatchQueue.global(qos: .utility).async {
            let result = DictationBytecodeCleanup.run(bundlePath: bundle)
            guard !result.removed.isEmpty || !result.failed.isEmpty else { return }
            AppModel.writeLog(["dictation bytecode cleanup: removed \(result.removed.count) item(s) not in the App's seal"
                               + (result.failed.isEmpty ? "" : ", could not remove \(result.failed.count) (\(result.failed.prefix(3).joined(separator: ", ")))")])
        }
        DictationController.shared.launch()
        // Started by the helper for a phone: no alert in front of whoever sits at the Mac (the
        // next launch by hand asks to move the App, as before).
        if !openedForDesktop, !CommandLine.arguments.contains(ServiceStart.launchArgument) { checkLocation() }
    }
    /// Opened again from the Finder, Spotlight or the Dock while it runs: the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Another window (pairing, diagnostics) may be up: what counts is this one.
        if !MainActor.assumeIsolated({ MainWindowOpener.shown }) { MainWindowOpener.ask() }
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        // No pairing code outlives the App (SECURITY.md).
        MainActor.assumeIsolated { PairingModel.voidAll(); RemoteDesktopModel.shared.quit() }
    }

    /// D1 应修 5: from a disk image or a translocated copy, ask to move the App first.
    private func checkLocation() {
        let location = InstallLocation.of(Bundle.main.bundlePath)
        guard location != .applications else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "请先把 \(AppInfo.displayName) 拖进「应用程序」")
        // Build 109 (M5d): from a disk image or a translocated copy, the grants for remote viewing
        // and the login item belong to a copy that goes away: say exactly what to do.
        switch location {
        case .diskImage:
            alert.informativeText = String(localized: "它现在直接从下载的磁盘映像里运行。请退出，把 \(AppInfo.displayName) 从磁盘映像窗口拖进「应用程序」文件夹，推出磁盘映像，再从「应用程序」打开。否则登录时启动、自动更新和远程查看与操作的系统授权都不会保留。")
        case .translocated:
            alert.informativeText = String(localized: "macOS 把它放在一个临时位置运行（从「下载」里直接打开时会这样）。请退出，在访达里把 \(AppInfo.displayName) 拖进「应用程序」文件夹，再从「应用程序」打开。否则登录时启动、自动更新和远程查看与操作的系统授权都不会保留。")
        default:
            alert.informativeText = String(localized: "它现在不在「应用程序」里运行：登录时启动和自动更新都需要它在「应用程序」里。退出后把它拖进「应用程序」，再从那里打开。")
        }
        alert.addButton(withTitle: String(localized: "退出"))
        alert.addButton(withTitle: String(localized: "仍然继续"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Bundle.main.bundlePath)])
            NSApp.terminate(nil)
        }
    }
}

/// Lives in the menu bar label, the one view that is always there: opens the main window for code outside SwiftUI.
struct MainWindowOpener: ViewModifier {
    private static let name = Notification.Name("KiteOpenMainWindow")
    @MainActor static var shown = false
    static func ask() { NotificationCenter.default.post(name: name, object: nil) }
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View { content.onReceive(NotificationCenter.default.publisher(for: Self.name)) { _ in showWindow(openWindow, WindowID.main) } }
}

/// Brings an accessory (menu bar) App's window to the front.
func showWindow(_ open: OpenWindowAction, _ id: String) {
    open(id: id)
    NSApp.activate(ignoringOtherApps: true)
}
