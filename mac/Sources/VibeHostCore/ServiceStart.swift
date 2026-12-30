import Darwin
import Foundation
import notify

/// Starting the session service from the phone (helper 0.28.0, feature `service_start`). A server
/// started by the phone's own SSH process cannot read Claude Code's login in the keychain, so the
/// helper only asks Kitestring for Mac to start it: a request file in the private state directory
/// plus a Darwin notification without content. No App running: the recorded, checked bundle is
/// opened in the background, as for remote windows. No path, command or option from the phone.
public enum ServiceStart {
    public static let launchArgument = "--kite-service-start"
    static let requestName = "/service-start-v1", stoppedName = "/service-stopped"
    static let maxWait: TimeInterval = 14

    /// One name per state directory, so a test never wakes the user's App.
    public static func signal(state: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in state.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "dev.vibeterm.service-start." + String(hash, radix: 16)
    }
    public static var stateDirectory: String { Paths().state }

    private static func mine(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { return nil }
        return info
    }
    /// The App took a request: true once per request, only a fresh one.
    public static func take(state: String, now: Date = Date()) -> Bool { taken(state: state, now: now) != nil }
    /// When it was asked for: a stop by the owner after that still holds (`serverStart`).
    public static func taken(state: String, now: Date = Date()) -> Date? {
        let path = state + requestName
        guard mine(path) != nil else { return nil }
        // A second notification or process must not consume the same request twice.
        // Keep the main thread out of a file-lock wait: rename is the claim.
        let claimed = path + "." + uuid()
        guard rename(path, claimed) == 0 else { return nil }
        defer { unlink(claimed) }
        guard let info = mine(claimed), (-2..<maxWait + 1).contains(now.timeIntervalSince(date(info))) else { return nil }
        return date(info)
    }
    private static func date(_ info: stat) -> Date { Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9) }
    public static func stopDate(state: String) -> Date? { mine(state + stoppedName).map(date) }
    public static func stopped(since asked: Date, state: String) -> Bool {
        var info = stat()
        guard lstat(state + stoppedName, &info) == 0 else { return errno != ENOENT }
        return date(info) >= asked
    }
    /// The owner stopped the service (the menu, `vibeterm stop-server`): it stays stopped, across
    /// App launches, updates and logins, until someone asks for it (the menu, the phone,
    /// `vibeterm start`, a new session).
    public static func stoppedByOwner(state: String) -> Bool {
        var info = stat()
        return lstat(state + stoppedName, &info) == 0 || errno != ENOENT   // not known: as stopped
    }
    // Both kinds of stops block automatic starts, including from an older app.
    // Only an interrupted uninstall may be cleared by a subsequent repair.
    private static let removalStop = Data("uninstall\n".utf8)
    static func stoppedForRemoval(state: String) -> Bool {
        let path = state + stoppedName
        guard let info = mine(path), info.st_size == removalStop.count else { return false }
        return BriefStore.readFile(path, limit: 32) == removalStop
    }
    static func finishRemoval(state: String) throws {
        guard stoppedForRemoval(state: state) else { return }
        try withFileLock(state + "/server-start.lock", timeout: 15) {
            if stoppedForRemoval(state: state) { try markStopped(false, state: state) }
        }
    }
    static func markStopped(_ stopped: Bool, state: String, forRemoval: Bool = false) throws {
        if stopped { try makeDir(state); try atomicWrite(forRemoval ? removalStop : Data("1\n".utf8), to: state + stoppedName) }
        else if unlink(state + stoppedName) != 0, errno != ENOENT { throw HostError("internal", "写入状态文件失败") }
    }

    enum Outcome: String { case running, started, no_app, unconfirmed }

    static func request(_ host: HostService, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Outcome {
        try? host.reconnectServer()
        if try host.checkedServerRunning() { return .running }
        let state = host.paths.state
        let wait = environment["VIBETERM_TEST_SERVICE_WAIT_MS"].flatMap(Int.init).map { min(Double($0) / 1000, maxWait) } ?? maxWait
        try makeDir(state)
        let ticket = Data(uuid().utf8), request = state + requestName
        // Multiple phones may ask together. An earlier timeout must not withdraw a later request.
        try withFileLock(request + ".lock") { try atomicWrite(ticket, to: request) }
        defer {
            try? withFileLock(request + ".lock") {
                if BriefStore.readFile(request, limit: 64) == ticket { _ = unlink(request) }
            }
        }
        _ = notify_post(signal(state: state))
        let installer = Installer(home: host.paths.home)
        if installer.appRecord.flatMap(AppUpdateRequest.runningBundle) == nil {
            guard let bundle = DesktopWake.locatedApp(installer, environment: environment) else { return .no_app }
            let open = environment["VIBETERM_TEST_OPEN_BIN"] ?? "/usr/bin/open"
            guard let opened = try? command(open, ["-g", bundle, "--args", launchArgument], timeout: 6), opened.code == 0 else { return .no_app }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + wait
        while ProcessInfo.processInfo.systemUptime < deadline {
            usleep(150_000)
            if host.probeServer().running { return .started }
        }
        return .unconfirmed
    }
}

/// When Kitestring for Mac starts a stopped service again by itself. Pure, for the tests.
public struct ServiceKeeper {
    public static let window: TimeInterval = 600, limit = 3
    private var seenRunning = false
    private var retryAfter: TimeInterval?
    /// Only an actual launch attempt or a handoff to Terminal arms cold-start recovery.
    /// Give Terminal the first chance so its folder grants remain in effect.
    public mutating func awaitingStartup(deferred: Bool, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        retryAfter = uptime + (deferred ? 90 : 15)
    }
    private var starts: [TimeInterval] = []
    public init() {}
    /// A missing socket with a verified live tmux can be repaired. A timeout cannot
    /// be treated as a stop. A deliberate stop always wins, even after a later login.
    public mutating func shouldStart(status: String, installed: Bool, stoppedByOwner: Bool,
                                     socketMissing: Bool = false, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if status == "running" { seenRunning = true; retryAfter = nil; return false }
        if stoppedByOwner { retryAfter = nil; return false }
        let due = seenRunning || retryAfter.map { uptime >= $0 } == true
        guard installed, (status == "stopped" && due) || (status == "failed" && socketMissing) else { return false }
        starts.removeAll { uptime - $0 >= Self.window }
        guard starts.count < Self.limit, starts.last.map({ uptime - $0 >= 10 }) ?? true else { return false }
        starts.append(uptime)
        return true
    }
}
