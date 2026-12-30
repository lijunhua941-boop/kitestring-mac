import Foundation

/// DesktopService (docs/DESKTOP.md §3): runs inside Kitestring for Mac (or the dev host), the
/// process that holds the Screen Recording and Accessibility grants. It serves protocol v1 on its
/// Unix socket, one DesktopSession per phone stream; `vibe-host desktop` (under sshd) only relays.
public final class DesktopService: @unchecked Sendable {
    public let socketPath: String
    public let environment: DesktopEnvironment
    /// Lines for a log: counts and states only, never titles, screen content or typed text.
    public var log: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    /// Called (on any thread) when a stream opens or closes, with the number now open.
    public var onViewersChanged: ((Int) -> Void)?
    /// Build 109 (M5c, Astra r1): macOS refused a watch's capture: `screen_recording_denied`, or
    /// `DesktopCaptureDenial.code` for a capture failure that was a privacy denial. Ordinary stream
    /// stops and other failures do not call it. The App relaunches itself when Screen Recording reads as granted: macOS
    /// may only honour a grant (or a grant after the App changed) in a new process. Any thread.
    // Only record the outcome, not the target, coordinates or event contents.
    private let evidenceLock = NSLock()
    private var lastAck = Date.distantPast, lastPress = Date.distantPast
    func noteAck() { evidenceLock.withLock { lastAck = Date() } }
    func notePress() { evidenceLock.withLock { lastPress = Date() } }
    public func recentEvidence(now: Date = Date()) -> (frame: Bool, press: Bool) {
        evidenceLock.withLock {
            ((0..<90).contains(now.timeIntervalSince(lastAck)), (0..<90).contains(now.timeIntervalSince(lastPress)))
        }
    }
    public var onCaptureRefused: ((String) -> Void)?
    /// How often the window list is checked for changes (§4.2: once a second).
    public var windowPollInterval: TimeInterval = 1
    private var listener: DesktopListener?
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: DesktopSession] = [:]
    /// Set by `stop()` under `lock`, with the snapshot of the sessions it ends: a stream adopted
    /// after that is refused at once (review H2).
    private var refusing = false
    /// Build 105: kept out of App Nap. Kitestring for Mac is a menu-bar app; once nothing of it is
    /// visible and it has been idle ~30 s, App Nap drops it to background priority (measured on the
    /// dev host: ps priority 46 → 4 after 30-40 s idle). A busy Mac then left its accept thread and
    /// the first stream unscheduled for 6-23 s: the phone's first look found no picture, gave up
    /// after 5-7 s and reconnected into the same wait. Allows idle system sleep (no display or
    /// sleep assertion).
    /// Build 108 (coordinator decision on round 3's open question a): held for the whole time the
    /// service listens, as in build 105. Round 3 had it only while a stream was open; but the
    /// accept itself is what App Nap starved (6-23 s before a stream exists), the guard is cheap
    /// (idle system sleep stays allowed), so it stays on while listening.
    private var napGuard: NSObjectProtocol?
    /// Whether the App Nap guard is held (checks).
    public var holdsNapGuard: Bool { lock.withLock { napGuard != nil } }

    /// Original frames of windows resized for 手机版式 (docs/DESKTOP.md §5), journaled next to the socket.
    public let frames: DesktopFrameBook
    // Overridden in the socketpair fixture before the first stream only.
    package var encoderPrimer = DesktopEncoderPrimer.shared
    package var encoderStarts = DesktopEncoderStarts.shared
    /// 远程解锁 (docs/DESKTOP.md §5「远程解锁」): one attempt at a time and the failure count, for
    /// this Mac (every stream shares it). Tests replace it (shorter timings, a fake clock) before
    /// the first stream. Its failure times are kept next to the socket (`unlock-failures.json`).
    public var unlocker: DesktopUnlocker

    public init(socketPath: String, environment: DesktopEnvironment = SystemDesktopEnvironment()) {
        self.socketPath = socketPath; self.environment = environment
        let directory = (socketPath as NSString).deletingLastPathComponent
        frames = DesktopFrameBook(journal: directory + "/frames.json")
        unlocker = DesktopUnlocker(store: directory + "/unlock-failures.json")
        terminalActivity = DesktopTerminalActivity(stateDirectory: (directory as NSString).deletingLastPathComponent)
        terminalActivity.onChange = { [weak self] busy, share in
            self?.log(String(format: "desktop: terminal_busy %@ cpu=%.1f%%", busy ? "on" : "off", share * 100))
        }
        terminalActivity.onBudget = { [weak self] over, share in
            self?.log(String(format: "desktop: cpu_budget %@ cpu=%.0f%%", over ? "over" : "within", share * 100))
        }
        // Astra r2 #8: a put-back refused for good (the save is kept and tried again later).
        clipboard.onStuck = { [weak self] in self?.log("desktop: clipboard_put_back refused; kept, tried again later") }
    }

    /// Build 104 (P0-B): the Mac's terminal sessions busy (any client): every stream backs off.
    public let terminalActivity: DesktopTerminalActivity
    /// Build 107 (R1-B): the owner's clipboard while remote-client text goes through it (all streams).
    public let clipboard = DesktopClipboardHold()

    /// Windows a previous run left resized (the App ended without putting them back), and ones a
    /// restore failed for earlier: back now. A record goes only when that is verified (or the
    /// window is gone); a failure is tried again at the next stop or start (review 2 B4).
    public func restoreLeftovers() {
        frames.loadJournal()
        restoreOrphans()
    }

    /// Every record no session holds (all of them once the sessions are revoked), tried once. Held
    /// by no session is checked inside the book's serialized section (review 3 #6): a fit that
    /// adopts the record meanwhile keeps it.
    private func restoreOrphans() {
        for entry in frames.entries(owner: nil) {
            _ = frames.restore(entry.windowID, in: environment, allow: { $0 == nil })
        }
    }

    // MARK: keep the display awake while a phone watches (docs/DESKTOP.md §6)

    private var watchers = Set<ObjectIdentifier>()
    /// Whether the display-awake hold is on (checks).
    public var holdsDisplayAwake: Bool { lock.withLock { !watchers.isEmpty } }

    /// Build 97 (item 3): when a phone's input (or an unlock) last reached the Mac (µs; 0: never),
    /// so the App does not restart itself in the middle of someone's input.
    private var lastInput: UInt64 = 0
    func noteInput() { lock.withLock { lastInput = desktopHostMicros() } }
    /// No input from any phone in the last `seconds`, and no unlock under way.
    public func inputIdle(for seconds: Double) -> Bool {
        let last = lock.withLock { lastInput }
        return !unlocker.isRunning && (last == 0 || Double(desktopHostMicros() &- last) / 1e6 >= seconds)
    }

    /// A session started (true) or stopped (false) watching. The display is kept awake while at
    /// least one is; released on every way out (unwatch, lock, revoke, the stream closing, stop).
    func setWatching(_ session: DesktopSession, _ on: Bool) {
        let key = ObjectIdentifier(session)
        lock.lock()
        let before = !watchers.isEmpty
        if on, !refusing { watchers.insert(key) } else { watchers.remove(key) }
        let after = !watchers.isEmpty
        if before != after { environment.holdDisplayAwake(after) }
        lock.unlock()
    }

    // MARK: the Mac's lock state (docs/DESKTOP.md §5「Mac 已锁定」)

    private var macObserver: AnyObject?
    /// Tells every open stream the lock state changed: to `state` (a notification's own meaning,
    /// review 4 #2). For a notification without an explicit state, sample
    /// once at receipt. A busy stream must not miss the lock entirely or
    /// read a different event from another phone on the same Mac.
    public func macStateChanged(_ state: DesktopMacState? = nil) {
        let observed = state ?? environment.macState()
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        for s in all { s.macStateChanged(observed) }
    }

    func otherWatches(_ one: DesktopSession) -> Bool {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        return all.contains { $0 !== one && $0.isWatching }
    }

    public var isListening: Bool { lock.lock(); defer { lock.unlock() }; return listener != nil }

    public func start() throws {
        lock.lock(); let running = listener != nil; lock.unlock()
        guard !running else { return }
        restoreLeftovers()
        let listener = DesktopListener(path: socketPath) { [weak self] connection in
            guard let self else { connection.close(); return }
            self.adopt(connection)
        }
        try listener.start()
        let guardToken = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Kitestring remote desktop is on")
        lock.lock(); self.listener = listener; refusing = false; let old = napGuard; napGuard = guardToken; lock.unlock()
        if let old { ProcessInfo.processInfo.endActivity(old) }
        // An event that implies no state (wake, session back) is read now, as it comes (review 4 #2).
        macObserver = environment.observeMacState { [weak self] state in
            guard let self else { return }
            self.macStateChanged(state)
        }
        log("desktop: listening")
    }

    /// Serves one stream (the listener's, or a test's socketpair end). The caller starts it.
    @discardableResult
    public func adopt(_ connection: DesktopConnection) -> DesktopSession {
        let session = DesktopSession(service: self, connection: connection)
        let key = ObjectIdentifier(session)
        lock.lock()
        if refusing {
            lock.unlock()
            session.revoke()
            connection.finish(with: Self.stoppedMessage)
            return session
        }
        sessions[key] = session; let n = sessions.count; lock.unlock()
        let closed: () -> Void = { [weak self] in
            session.end()
            guard let self else { return }
            self.lock.lock(); let was = self.sessions.removeValue(forKey: key) != nil; let n = self.sessions.count; self.lock.unlock()
            guard was else { return }
            self.log("desktop: stream closed (\(n) open)")
            self.onViewersChanged?(n)
        }
        log("desktop: stream opened (\(n) open)")
        onViewersChanged?(n)
        // A stream that ended before this point (stop's drain closed it meanwhile) is cleaned up
        // now: its one close notification is never missed (review 2, M9).
        if !connection.installOnClose(closed) { closed() }
        return session
    }

    /// Stops listening (removing the socket file) and ends every stream with `stopped_on_mac`.
    public func stop() {
        lock.lock(); let l = listener; listener = nil; refusing = true; let all = Array(sessions.values); let nap = napGuard; napGuard = nil; lock.unlock()
        l?.stop()
        if let nap { ProcessInfo.processInfo.endActivity(nap) }
        macObserver = nil
        end(all)
        // Astra r3 #8, r5 #7: a remote client's text still on the clipboard: the owner's goes back
        // off the caller's thread (the switch in the App's window, a relaunch: never a wait on the
        // main thread); an App that quits waits for it (`waitForClipboard`).
        // Astra r7 (P1): nothing here waits for the hold's lock (it may be held across board I/O);
        // the drain takes only the transaction held now (a service started again keeps its own).
        if let board = environment.pasteboard() {
            let clip = clipboard, token = clip.transactionToken
            clipboardDrain.enter()
            DispatchQueue.global(qos: DesktopQoS.control.qosClass).async { [clipboardDrain] in clip.finish(board, token: token); clipboardDrain.leave() }
        }
        // Revoked sessions no longer hold their records: anything still resized goes back now;
        // what fails stays journaled for the next start (review 2 B4).
        for s in all { frames.release(owner: ObjectIdentifier(s)) }
        restoreOrphans()
        lock.lock()
        let held = !watchers.isEmpty
        watchers.removeAll()
        if held { environment.holdDisplayAwake(false) }
        lock.unlock()
    }

    static let stoppedMessage: [String: Any] = ["t": "error", "code": "stopped_on_mac", "message": "Remote viewing was stopped on the Mac."]

    /// Astra r5 #7: the owner's clipboard put back after `stop` (at most about 2.5 s). The App calls
    /// it while quitting; true when nothing is left to put back.
    private let clipboardDrain = DispatchGroup()
    @discardableResult
    public func waitForClipboard(seconds: Double = 2.6) -> Bool {
        clipboardDrain.wait(timeout: .now() + seconds) == .success && !clipboard.holding
    }

    /// Ends every open stream with `error{stopped_on_mac}`; keeps listening. Input is revoked and
    /// capture stopped before this returns, whether or not the phone still reads (review H1); the
    /// last message then has a second to go out before the stream closes.
    public func disconnectAll() {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        end(all)
    }

    private func end(_ all: [DesktopSession]) {
        // Astra r10 (P1): all marked at once, then one shared deadline for their teardowns.
        for s in all { s.markRevoked() }
        let deadline = DispatchTime.now() + DesktopSession.revokeWait
        for s in all { s.finishRevoke(by: deadline) }
        for s in all { s.connection.finish(with: Self.stoppedMessage) }
    }

    public var viewerCount: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }
    /// Round 3 (checks): sessions whose focus timer is running.
    public var focusTimersRunning: Int {
        let all = lock.withLock { Array(sessions.values) }
        return all.filter(\.focusTimerRunning).count
    }
}

/// Turns DesktopService on and off for Kitestring for Mac and the dev host (docs/DESKTOP.md §6).
/// On: `<state>/desktop/` (0700), the marker `enabled`, the socket `desktop.sock` (0600). Off:
/// open streams get `stopped_on_mac`, socket and marker go. Quitting with the setting on removes
/// the socket and keeps the marker, so the gate tells a phone "not running" rather than "off".
public final class DesktopHosting: @unchecked Sendable {
    public let directory: String
    public var socketPath: String { directory + "/desktop.sock" }
    public var markerPath: String { directory + "/enabled" }
    /// Build 109: the setting is on but the listener could not start (the gate tells a phone
    /// `desktop_not_running` with reason `listener_failed`); gone once it listens or is turned off.
    public var listenFailedPath: String { directory + "/listen_failed" }
    public let service: DesktopService

    /// `stateDirectory`: the helper's (VibeHostCore `Paths.state`).
    public init(stateDirectory: String = DesktopHosting.defaultStateDirectory(), environment: DesktopEnvironment = SystemDesktopEnvironment()) {
        directory = stateDirectory + "/desktop"
        service = DesktopService(socketPath: stateDirectory + "/desktop/desktop.sock", environment: environment)
        // Build 104 (P0-B): a run that crashed or was killed may have left a Chromium app in
        // AXEnhancedUserInterface; it goes off now, before anything else.
        // Codex b104 r1 #8: only the instance that owns this directory's journal restores it.
        restoredStale = DesktopFocus.claimJournal(directory: directory) ? DesktopFocus.restoreStale() : 0
    }
    /// Processes a crashed or killed earlier run had left in AXEnhancedUserInterface, turned off
    /// at init (logged at the first `enable`, once the App has set the service's log).
    public private(set) var restoredStale = 0

    /// VIBETERM_STATE_DIR, else ~/.local/state/vibeterm (as VibeHostCore's Paths).
    public static func defaultStateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        environment["VIBETERM_STATE_DIR"] ?? (environment["HOME"] ?? NSHomeDirectory()) + "/.local/state/vibeterm"
    }

    public var isRunning: Bool { service.isListening }

    /// Build 109 (M5a): the marker is written only once the service listens, and removed when it
    /// cannot start, so a marker never promises the gate a service that is not coming (the gate
    /// would open the App for every phone request and still find nothing).
    public func enable() throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(directory, 0o700)
        do { try service.start() } catch {
            unlink(markerPath)
            FileManager.default.createFile(atPath: listenFailedPath, contents: Data(), attributes: [.posixPermissions: 0o600])
            throw error
        }
        unlink(listenFailedPath)
        if !FileManager.default.fileExists(atPath: markerPath) {
            FileManager.default.createFile(atPath: markerPath, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        if restoredStale > 0 { service.log("desktop: enhanced_ui restored_stale=\(restoredStale)"); restoredStale = 0 }
    }

    /// The marker goes first: from then on the gate never opens the App for this Mac, even while
    /// the service is still stopping.
    public func disable() {
        unlink(markerPath)
        unlink(listenFailedPath)
        service.stop()
        DesktopFocus.restoreAll()
        unlink(socketPath)
    }

    /// The App quits with the setting on. Idempotent: the socket path is removed only while this
    /// process listens on it (review r2: a second call after a relaunch never removes the new
    /// instance's socket).
    public func suspend() {
        // The listener removes its own path when it stops (once, while it owns it); nothing here
        // unlinks after that (review r3: a successor may have bound the path meanwhile).
        service.stop()
        DesktopFocus.restoreAll()
    }

    /// Something answers on the socket right now (a DesktopService of this user, in any process).
    public var socketAnswers: Bool {
        guard let fd = DesktopListener.connect(socketPath) else { return false }
        close(fd)
        return true
    }

    /// The App starts with its setting off (docs/DESKTOP.md §6): a marker and a dead socket left
    /// behind (an earlier run that crashed, or the dev host on the same state directory) would make
    /// the gate say "not running" instead of "off on this Mac", so they go. A socket that answers
    /// belongs to a live service of another process and is left alone, marker included. Never
    /// creates anything. Returns whether it removed something.
    @discardableResult
    public func reconcileOff() -> Bool {
        guard !service.isListening, !socketAnswers else { return false }
        let fm = FileManager.default
        let leftover = fm.fileExists(atPath: markerPath) || fm.fileExists(atPath: socketPath)
        unlink(socketPath)
        unlink(markerPath)
        unlink(listenFailedPath)
        return leftover
    }

    public func disconnectAll() { service.disconnectAll() }
}
