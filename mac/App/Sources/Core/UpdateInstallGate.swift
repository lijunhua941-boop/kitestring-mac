import Foundation

/// When an update Sparkle downloaded in the background is installed (build 80, docs/MAC_APP.md
/// §4b). A menu bar App rarely quits, so waiting for a quit would leave the update waiting for
/// weeks; instead the App installs it (Sparkle quits, replaces and relaunches it) once it is idle:
/// no App window or alert on screen, the menu closed, no install, update or service start of its
/// own, no local-dictation download, and no install or uninstall holding `install.lock`. And it
/// has been so for a quiet period, so closing a window does not make the menu bar item vanish
/// under the pointer. Running sessions are not affected either way: the session service outlives
/// the App, and the new App's first launch replaces the helper by rename (§4).
/// Pure logic: the App passes what it sees and the time; tests pass both.
struct UpdateInstallGate {
    struct Activity: Equatable {
        /// An App window (setup assistant, pairing, diagnostics, dictation, uninstall, about) or a
        /// modal alert is on screen.
        var windowOpen = false
        var menuOpen = false
        /// The App's own install, automatic helper update or service start/stop (AppModel.busy).
        var appBusy = false
        /// Local dictation is downloading models or turning on or off.
        var dictationBusy = false
        /// Another install or uninstall (the App's or a terminal's) holds install.lock.
        var installLocked = false

        static let idle = Activity()
    }
    enum Blocker: String, Equatable { case window, menu, busy, dictation, install, quiet }
    enum Decision: Equatable {
        case nothing            // no update waiting
        case install
        case wait(Blocker)
    }

    /// Idle this long before installing.
    static let quietPeriod: TimeInterval = 60
    /// While an update waits, how often to look again (a timer only while one waits).
    static let retryInterval: TimeInterval = 60
    /// Sparkle 2.3+ allows calling the install handler again when the quit it started was
    /// cancelled; the App still running this long after calling it means that happened.
    static let reinstallAfter: TimeInterval = 120
    /// Requests from the phone (`app_update`) closer together than this are merged.
    static let requestInterval: TimeInterval = 30

    private(set) var waiting = false
    private(set) var lastActive: Date?
    private(set) var installedAt: Date?
    private(set) var lastRequest: Date?
    /// The last look saw a blocker: the quiet period starts at the first look that sees none.
    private(set) var blocked = false

    static func blocker(_ a: Activity) -> Blocker? {
        if a.windowOpen { return .window }
        if a.menuOpen { return .menu }
        if a.appBusy { return .busy }
        if a.dictationBusy { return .dictation }
        if a.installLocked { return .install }
        return nil
    }

    /// Sparkle has an update ready (`updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`).
    mutating func updateReady() { waiting = true; installedAt = nil }
    /// Sparkle ended that update's cycle with an error: nothing waits any more.
    mutating func updateAbandoned() { waiting = false; installedAt = nil; blocked = false }

    /// Something the user did or the App started (a window closed, the menu opened): the quiet
    /// period starts again.
    mutating func noteActivity(at now: Date) { lastActive = now }

    /// Whether to call Sparkle's install handler now. A blocked look counts as activity, and the
    /// quiet period starts again at the first look that finds the blocker gone (when it cleared
    /// between two looks is unknown, so the time before that look is not counted as quiet).
    mutating func decide(_ activity: Activity, at now: Date) -> Decision {
        guard waiting else { return .nothing }
        if let installedAt, now.timeIntervalSince(installedAt) < Self.reinstallAfter { return .wait(.quiet) }
        if let blocker = Self.blocker(activity) { lastActive = now; blocked = true; return .wait(blocker) }
        if blocked { blocked = false; lastActive = now; return .wait(.quiet) }
        if let lastActive, now.timeIntervalSince(lastActive) < Self.quietPeriod { return .wait(.quiet) }
        installedAt = now
        return .install
    }

    /// A request from the phone: false when one came in the last `requestInterval` seconds.
    mutating func acceptRequest(at now: Date) -> Bool {
        if let lastRequest, now.timeIntervalSince(lastRequest) >= 0, now.timeIntervalSince(lastRequest) < Self.requestInterval { return false }
        lastRequest = now
        return true
    }
}

/// The App was relaunched by an update it installed itself (or started by the helper only to
/// check for updates): that launch stays quiet, the setup assistant does not open. A mark older
/// than `maxAge` is ignored (the relaunch did not happen; the next launch is a normal one).
enum QuietRelaunch {
    static let key = "KiteQuietRelaunchAt"
    static let maxAge: TimeInterval = 15 * 60

    static func mark(_ defaults: QuietRelaunchStore = UserDefaults.standard, at now: Date = Date()) {
        defaults.set(now.timeIntervalSince1970, forKey: key)
    }
    /// Reads and clears the mark.
    static func consume(_ defaults: QuietRelaunchStore = UserDefaults.standard, at now: Date = Date()) -> Bool {
        guard let stamp = defaults.object(forKey: key) as? Double else { return false }
        defaults.removeObject(forKey: key)
        let age = now.timeIntervalSince1970 - stamp
        return age >= 0 && age < maxAge
    }
}

/// Where the mark lives: the App's defaults; tests pass a dictionary (nothing written to disk).
protocol QuietRelaunchStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}
extension UserDefaults: QuietRelaunchStore {}
