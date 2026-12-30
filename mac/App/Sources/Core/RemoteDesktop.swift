import AppKit
import ApplicationServices
import CoreGraphics
import DesktopHostCore
import VibeHostCore
import Foundation

/// 远程查看与操作 (docs/DESKTOP.md §3, §6): DesktopService runs in this App, never in vibe-host,
/// and only while the user turned it on. Off (the default): no socket, the gate tells a phone so.
enum RemoteDesktopSettings {
    static let key = "KiteRemoteDesktopEnabled"
    static func enabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? false }
    static func set(_ on: Bool, _ defaults: UserDefaults = .standard) { defaults.set(on, forKey: key) }
}

/// The two System Settings panes the window opens (Privacy & Security).
enum PrivacyPane: String, CaseIterable {
    case screenRecording = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"
    var url: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")! }
}

/// Menu bar wording and icon while phones are watching.
struct RemoteDesktopIndicator: Equatable {
    let viewers: Int
    var watched: Bool { viewers > 0 }
    /// The menu bar symbol: an eye while watched, else the service's own symbol.
    func symbol(serverRunning: Bool, confirmed: Bool = true) -> String {
        if watched { return "eye.circle.fill" }
        if !confirmed { return "questionmark.circle" }
        return serverRunning ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted"
    }
    var menuTitle: String? { watched ? String(localized: "正在被远程查看（\(viewers)）") : nil }
}

/// The grants as the window shows them; read from the system each time (they change in System Settings).
struct RemoteDesktopGrants: Equatable {
    var screenRecording: Bool
    var accessibility: Bool
    /// Build 97: whether this process may post events (CGPreflightPostEventAccess). It can stay
    /// false after Accessibility was granted while the App runs, until the App starts again.
    var postEvents: Bool = true
    static func current() -> RemoteDesktopGrants {
        RemoteDesktopGrants(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
                            postEvents: CGPreflightPostEventAccess())
    }
}

/// Item 3 (build 97): Accessibility granted while the App runs turns AXIsProcessTrusted() true at
/// once, but CGPreflightPostEventAccess() stays false in this process, so a phone could only watch
/// and was not offered 远程解锁. The App then starts itself again, once: it never scripts or
/// touches the grant (that stays with System Settings). Only after Accessibility was seen off in
/// this run (a restart cannot help otherwise), with no phone input or unlock under way, and at
/// most once every 10 minutes (the time is kept in the App's defaults).
enum PostEventRelaunch {
    static let key = "KitePostEventRelaunchAt"
    static let minInterval: TimeInterval = 10 * 60
    /// The new instance waits for this process (its pid follows) to end before it starts the service.
    static let launchArgument = "--kite-relaunch-after"

    static func due(sawAccessibilityOff: Bool, grants: RemoteDesktopGrants, inputIdle: Bool, last: Double?, now: Date = Date()) -> Bool {
        guard sawAccessibilityOff, grants.accessibility, !grants.postEvents, inputIdle else { return false }
        if let last {
            let age = now.timeIntervalSince1970 - last
            if age >= 0, age < minInterval { return false }
        }
        return true
    }

    /// Build 109 (M5c): a watch could not capture although Screen Recording reads as granted
    /// (granted while the App ran, or the App changed since it was granted): a new process is what
    /// helps. Same guards as above: no phone input under way, at most once every 10 minutes
    /// (the same kept time, so the two paths never loop each other).
    static func dueForCapture(grants: RemoteDesktopGrants, inputIdle: Bool, last: Double?, now: Date = Date()) -> Bool {
        guard grants.screenRecording, inputIdle else { return false }
        if let last {
            let age = now.timeIntervalSince1970 - last
            if age >= 0, age < minInterval { return false }
        }
        return true
    }

    /// In the new instance, before anything starts: the old one has gone (at most `timeout`).
    static func waitForExit(_ pid: pid_t, timeout: TimeInterval = 10) {
        let end = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0, Date() < end { usleep(50_000) }
    }

    /// A new instance of this App (quiet: no setup assistant), then this one quits; `failed` when
    /// the new instance could not be opened (this one goes on).
    @MainActor static func relaunchSelf(failed: @escaping @MainActor () -> Void) {
        QuietRelaunch.mark()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = [launchArgument, String(getpid())]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, error in
            DispatchQueue.main.async { MainActor.assumeIsolated { if error == nil { NSApp.terminate(nil) } else { failed() } } }
        }
    }
}

/// The App's DesktopService: follows the setting, counts viewers, disconnects them.
@MainActor
final class RemoteDesktopModel: ObservableObject {
    static let shared = RemoteDesktopModel()

    @Published private(set) var enabled: Bool
    @Published private(set) var viewers = 0
    @Published private(set) var grants: RemoteDesktopGrants
    /// The last failure to start listening, worded for the window.
    @Published private(set) var error: String?
    /// Build 109 (M5c): a phone's watch could not capture while Screen Recording reads as granted
    /// in this run: the window says to quit and reopen (and the App does it once by itself).
    @Published private(set) var captureNeedsRelaunch = false

    let hosting: DesktopHosting
    private let defaults: UserDefaults
    private let readGrants: () -> RemoteDesktopGrants
    private let relaunch: @MainActor (_ failed: @escaping @MainActor () -> Void) -> Void
    /// Accessibility was off at some read in this run (item 3).
    private var accessibilityWasOff: Bool
    private var relaunching = false
    private var grantTimer: Timer?
    private var lastHealth: DesktopHealth?

    private func publishHealth() {
        guard enabled, hosting.isRunning, !relaunching else { return }
        let state = hosting.service.environment.macState()
        let console: DesktopHealth.Console = state.locked ? (.init(rawValue: state.reason ?? "") ?? .unknown) : .unlocked
        let recent = hosting.service.recentEvidence()
        let next = DesktopHealth(screen: grants.screenRecording, accessibility: grants.accessibility,
                                 posting: grants.postEvents, refused: captureNeedsRelaunch,
                                 console: console, frame: recent.frame, press: recent.press)
        guard next.shouldReplace(lastHealth) else { return }
        do { try next.publish(hosting.directory); lastHealth = next } catch { lastHealth = nil }
    }
    private func clearHealth() {
        lastHealth = nil
        DesktopHealth.clear(hosting.directory)
    }

    init(defaults: UserDefaults = .standard, hosting: DesktopHosting = DesktopHosting(),
         grants: @escaping () -> RemoteDesktopGrants = RemoteDesktopGrants.current,
         log: DesktopLogFile? = DesktopLogFile(),
         relaunch: @escaping @MainActor (_ failed: @escaping @MainActor () -> Void) -> Void = PostEventRelaunch.relaunchSelf) {
        self.defaults = defaults; self.hosting = hosting; self.readGrants = grants; self.relaunch = relaunch
        enabled = RemoteDesktopSettings.enabled(defaults)
        let first = grants()
        self.grants = first
        accessibilityWasOff = !first.accessibility
        // Counts, timings, outcomes and error codes only: no titles, screen content, typed text,
        // clipboard or password (docs/DESKTOP.md §6). Build 97: to ~/Library/Logs/Kitestring/desktop.log.
        if let log { hosting.service.log = { log.write($0) } } else { hosting.service.log = { _ in } }
        hosting.service.onViewersChanged = { [weak self] n in
            DispatchQueue.main.async { self?.viewers = n }
        }
        hosting.service.onCaptureRefused = { [weak self] code in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureRefused(code) } }
        }
    }

    var indicator: RemoteDesktopIndicator { RemoteDesktopIndicator(viewers: viewers) }

    /// At launch: listen only when the user turned it on. Off: a marker and a dead socket left
    /// behind by an earlier run or the dev host go, so the phone hears "off on this Mac" (and the
    /// helper never opens this App for it, docs/DESKTOP.md §6); a live socket is left alone.
    /// Returns whether the App keeps running: false only when the helper opened it for a phone
    /// (`openedForDesktop`) while the setting is off — a stale marker costs one invisible launch
    /// that removes it and quits.
    @discardableResult
    func launch(openedForDesktop: Bool = false) -> Bool {
        guard enabled else { hosting.reconcileOff(); return !openedForDesktop }
        start()
        watchGrants()
        return true
    }

    func setEnabled(_ on: Bool) {
        RemoteDesktopSettings.set(on, defaults)
        enabled = on
        if on { start(); watchGrants() } else { hosting.disable(); clearHealth(); error = nil; viewers = 0; grantTimer?.invalidate(); grantTimer = nil }
    }

    /// While the feature is on, the grants are read every 2 s even with no window open (item 3).
    private func watchGrants() {
        guard grantTimer == nil else { return }
        grantTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshGrants(); self?.pollRepair() }
        }
    }

    // The RPC never talks to TCC. Only the already-enabled, signed GUI app can
    // present its own grants. No repair toggles the owner's desktop opt-in.
    private static let privacyRequestTime = "KiteLastDesktopPrivacyRequest"
    private static let manualRestartTime = "KiteLastDesktopRepairRestart"

    func pollRepair() {
        guard enabled, !relaunching else { return }
        DesktopRepair.poll(hosting.directory, instance: DesktopHealth.currentInstance) { action in
            self.repair(action)
        }
    }

    static func showPrivacy(_ pane: PrivacyPane, prompt: Bool) -> Bool {
        guard NSWorkspace.shared.open(pane.url) else { return false }
        // The system prompt may be modal. First let the phone know the settings
        // pane opened. Never schedule a prompt to run after a later login.
        if prompt {
            DispatchQueue.main.async {
                switch pane {
                case .screenRecording: _ = CGRequestScreenCaptureAccess()
                case .accessibility:
                    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
                }
            }
        }
        return true
    }

    func repair(_ action: DesktopRepair.Action,
                present: @MainActor (PrivacyPane, Bool) -> Bool = RemoteDesktopModel.showPrivacy) -> DesktopRepair.Outcome {
        guard enabled, RemoteDesktopSettings.enabled(defaults) else { return .disabled }
        guard !relaunching else { return .busy }
        if action == .resume {
            if !hosting.isRunning { start() }
            guard hosting.isRunning else { return .failed }
            lastHealth = nil
            refreshGrants()
            return relaunching ? .restarting : .resumed
        }
        guard hosting.isRunning else { return .changed }
        let current = readGrants()
        if current != grants { grants = current }
        defer { publishHealth() }
        let now = Date().timeIntervalSince1970
        let state = hosting.service.environment.macState()
        guard state.reason != "login_window" else { return .changed }
        func cooling(_ key: String, seconds: Double) -> Bool {
            guard let last = defaults.object(forKey: key) as? Double else { return false }
            return (0..<seconds).contains(now - last)
        }
        switch action {
        case .screen, .accessibility:
            let screen = action == .screen
            guard !(screen ? current.screenRecording : current.accessibility) else { return .changed }
            guard hosting.service.inputIdle(for: 3) else { return .busy }
            let key = Self.privacyRequestTime + action.rawValue
            guard !cooling(key, seconds: 60) else { return .cooldown }
            guard present(screen ? .screenRecording : .accessibility, !state.locked) else { return .failed }
            defaults.set(now, forKey: key)
            return .settings
        case .restart:
            // Preflight can keep the old answer until the app restarts, even after
            // the user has granted access. A restart grants no permission by itself.
            guard hosting.service.viewerCount == 0, hosting.service.inputIdle(for: 3) else { return .busy }
            guard !cooling(Self.manualRestartTime, seconds: 60) else { return .cooldown }
            defaults.set(now, forKey: Self.manualRestartTime)
            defaults.set(now, forKey: PostEventRelaunch.key)
            performRelaunch("desktop: idle restart requested from a paired phone")
            return .restarting
        case .resume: return .changed
        }
    }

    private func start() {
        do { try hosting.enable(); error = nil; grants = readGrants(); publishHealth() }
        catch { self.error = String(localized: "没能开启远程查看：\(error.localizedDescription)") }
    }

    func disconnectAll() { hosting.disconnectAll() }

    /// The App quits: the socket goes, the setting (and the marker) stay.
    /// Build 107 (Astra r5 #7): the owner's clipboard is back before the App goes (a remote
    /// client's text could still be on it; at most about 2.5 s, only then).
    func quit() {
        if enabled { hosting.suspend(); clearHealth() }
        hosting.service.waitForClipboard()
    }

    func refreshGrants() {
        defer { publishHealth() }
        let now = readGrants()
        if !now.accessibility { accessibilityWasOff = true }
        if now != grants { grants = now }
        guard enabled, !relaunching,
              PostEventRelaunch.due(sawAccessibilityOff: accessibilityWasOff, grants: now, inputIdle: hosting.service.inputIdle(for: 3),
                                    last: defaults.object(forKey: PostEventRelaunch.key) as? Double) else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: PostEventRelaunch.key)
        performRelaunch("desktop: accessibility granted while running; event posting needs a restart: relaunching once")
    }

    /// Build 109 (M5c): a watch could not capture. With Screen Recording read as granted, a new
    /// process is what helps: the window offers it, and the App does it once by itself under the
    /// same guards as the Accessibility path.
    func captureRefused(_ code: String) {
        // Astra r1: only macOS's own refusal; never an ordinary stop (that would end other viewers).
        guard code == "screen_recording_denied" || code == DesktopCaptureDenial.code else { return }
        let now = readGrants()
        if now != grants { grants = now }
        guard enabled, now.screenRecording else { return }
        captureNeedsRelaunch = true
        defer { publishHealth() }
        guard !relaunching,
              PostEventRelaunch.dueForCapture(grants: now, inputIdle: hosting.service.inputIdle(for: 3),
                                              last: defaults.object(forKey: PostEventRelaunch.key) as? Double) else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: PostEventRelaunch.key)
        performRelaunch("desktop: \(code) while Screen Recording is granted: relaunching once")
    }

    /// 「退出并重新打开」 in the window: the same relaunch, asked for by the person at the Mac.
    func relaunchNow() {
        guard !relaunching else { return }
        performRelaunch("desktop: relaunch asked for in the window")
    }

    private func performRelaunch(_ reason: String) {
        relaunching = true
        hosting.service.log(reason)
        // Review r1: the listener and every phone's stream close first (a held button is released
        // when its stream ends, no new input or unlock can start, the socket is free before the
        // new instance binds it); if the new instance cannot be opened, this one listens again.
        if enabled { hosting.suspend(); clearHealth() }
        relaunch { [weak self] in
            guard let self else { return }
            self.relaunching = false
            self.hosting.service.log("desktop: relaunch failed; listening again")
            if self.enabled { self.start() }
        }
    }
}
