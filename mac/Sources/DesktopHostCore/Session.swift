import CoreGraphics
import CoreVideo
import Foundation

/// One phone's stream (docs/DESKTOP.md §4): its messages in order on a queue of its own, the
/// window list it is kept up to date with, and its one watch, which a later `watch` retargets.
public final class DesktopSession: @unchecked Sendable {
    public static let features = ["windows_push", "icons", "thumbs", "switch", "pointer", "cursor",
                                  // P2 (docs/DESKTOP.md §4.3)
                                  "apps", "launch", "fit", "focus", "clipboard", "settings", "system_dialogs", "quality", "raise",
                                  // review 2 additions (docs/DESKTOP.md §4.3)
                                  "mac_state", "copy_id",
                                  // build 99 (P0-5): `click_focus` after a phone's click (docs/DESKTOP.md §4.4)
                                  "click_focus",
                                  // build 101 (P0-B, P0-C): the phone's `diag` (counts, codes, addresses) into desktop.log
                                  "phone_diag",
                                  // build 103 (P0-4): `close_window` and `quit_app` (docs/DESKTOP.md §4.3)
                                  "close_window", "quit_app",
                                  // build 107 (R1-A…E, docs/DESKTOP.md §4.3, §4.4): `text{id}` answered by `text_done`;
                                  // `click{click_state}`; `click_focus{state, seq, secure}`; `stream{remote_client}`
                                  "text_ack", "click_state", "focus_state", "remote_client",
                                  // build 108 (R2-A, docs/DESKTOP.md §4.3, §4.4): `input{tid}` answered by
                                  // `input_timing{tid}` and, once a new picture is captured after it, `input_frame{tid, ts}`
                                  "input_timing",
                                  // 0.28.0 (docs/DESKTOP.md §4.3, §4.4): the Mac's sound, the desktop's own
                                  // gestures, the cursor's picture
                                  "audio", "system_actions", "cursor_image"]
    /// The longest clipboard text either way, in UTF-8 bytes (review 2 B8); longer is cut (to the
    /// phone, at a character boundary, and marked) or refused (from the phone).
    static let maxClipboard = 256 * 1024
    /// How long the copy's pasteboard change is waited for (20 × 50 ms).
    static let copyChecks = 20
    static let refusedWhileLocked: Set<String> = ["watch", "input", "text", "paste", "copy", "fit", "key_frame", "thumbs", "close_window", "quit_app", "audio", "system"]

    /// Weak: a session may outlive its service by a moment (a stream closing after the service went).
    weak var service: DesktopService?
    let connection: DesktopConnection
    private let env: DesktopEnvironment
    private let frames: DesktopFrameBook
    private let pollInterval: TimeInterval
    // Build 104: the session's own queue handles the phone's requests (watch,
    // close, input, list, thumbs) and stays at the interactive QoS: its work is small and the phone
    // waits on it. The heavy parts (capture, encode, window list, focus queries) run on their own
    // utility queues; pacing the video is what protects the terminal.
    /// Round 3 (R3-B): never above the helper's terminal work (tmux, the relays: default QoS).
    private let queue = DispatchQueue(label: "desktop.session", qos: DesktopQoS.control)
    /// Window listing and icons (AX and NSWorkspace may be slow): never on the input queue.
    private let listQueue = DispatchQueue(label: "desktop.windows", qos: .utility)
    /// Build 105 (J7 gate, tailscale): the owner's close / quit, one at a time. On the list queue
    /// it waited behind the polls at utility QoS and answered 1.7 s late on a busy Mac. A press is
    /// rare and small; the list that follows it stays on the list queue.
    private let actionQueue = DispatchQueue(label: "desktop.action", qos: DesktopQoS.control)

    // Session queue.
    private var phoneCodecs: [String] = ["hevc", "h264"]
    private var source: DesktopFrameSource?
    private var encoder: DesktopEncoder?
    private var target: DesktopTarget? { didSet { let on = target != nil; stateLock.withLock { watching = on } } }
    /// Something is watched on this stream (under `stateLock`, for the other streams).
    private var watching = false
    var isWatching: Bool { stateLock.withLock { watching && !closed && !revoked } }
    private var watchFPS = 30
    /// Bumped by every watch, unwatch and teardown (session queue); mirrored in `latest` for the
    /// capture chain, which runs elsewhere.
    private var generation = 0 {
        didSet {
            opening = nil
            encodersStarting = 0
            stateLock.withLock { latest = generation }
        }
    }
    /// Astra r2 (capture adjustments): bumped only when the watch moves to another target or
    /// stops, never by a re-applied watch of the same one (an automatic resize, a quality step):
    /// the identity typed text is checked against (`stillFor`).
    private var inputEpoch = 0
    private var ended = false
    /// How events reach the watched window (`watch.raise`, docs/DESKTOP.md §5).
    private var delivery: DesktopInput.Delivery = .hid
    /// A press under way (review 2 B6): its recipient, whether its `down` was validated and
    /// posted, and its modifiers (every dragged event carries them, review M12); only drags and
    /// the release of that button, to that window, follow it (review 3 #5). Review 4 (#4): one per
    /// button, so a second button's `down` never drops the first one's release; what is still
    /// held when the watch moves to another target, stops, the Mac locks or the stream ends is
    /// released on the Mac (`releaseHeld`).
    private struct Gesture {
        let window: CGWindowID?; let posted: Bool; let modifiers: [String]
        let point: CGPoint; let info: DesktopWindows.Info?; let delivery: DesktopInput.Delivery
    }
    private var gestures: [DesktopInputEvent.Button: Gesture] = [:]
    /// Astra r11 (P1): the posted presses, also under `stateLock`, so a revoke whose session queue is
    /// still busy (a slow preparation) releases them itself, exactly once (`releasedByRevoke`).
    private var heldPosted: [DesktopInputEvent.Button: Gesture] = [:]
    private var releasedByRevoke: Set<DesktopInputEvent.Button> = []
    /// Astra r12 (P1 #2): called with `stateLock` held, right after a successful post.
    private func notePostedLocked(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) {
        switch event {
        case .down(let b, let mods):
            heldPosted[b] = Gesture(window: window?.id, posted: true, modifiers: mods, point: point, info: window, delivery: delivery)
            releasedByRevoke.remove(b)
        case .drag(let b, _):
            if let g = heldPosted[b] { heldPosted[b] = Gesture(window: g.window, posted: true, modifiers: g.modifiers, point: point, info: g.info, delivery: g.delivery) }
        default: break
        }
    }
    /// Whether the release of `b` is still this queue's to post (false: a revoke already did).
    private func takeRelease(_ b: DesktopInputEvent.Button) -> Bool {
        stateLock.withLock { heldPosted[b] = nil; return releasedByRevoke.remove(b) == nil }
    }
    /// The Mac's lock state as last told to the phone (docs/DESKTOP.md §5「Mac 已锁定」); changed
    /// only by `transition(to:announce:)` (review 3 #1).
    private var macState = DesktopMacState.unlocked
    private var helloSeen = false
    /// Thumbnail batches under way, until each ends (cancelled when the Mac locks; review 4 #1:
    /// none is forgotten while it still runs).
    private var thumbTasks: [Int: Task<Void, Never>] = [:]
    private var thumbTaskSerial = 0
    /// Review 4 (#5): a `paste` waiting for the clipboard snapshot (taken off this queue, bounded
    /// in time); the stream's later messages wait in `deferred`, in order, until it is done.
    private struct PendingPaste {
        let id: Int; let string: String; let rect: CGRect; let window: DesktopWindows.Info?; let delivery: DesktopInput.Delivery
        /// The input epoch it is for (Astra r6 #2: a re-applied capture of the same target keeps it).
        let generation: Int
        /// Astra r6 #2: the intent of its `paste` (or remote `text`).
        var intent: Int? = nil
        /// Build 107 (R1-B): a run of a remote client's text (`remoteJob` goes on after its ⌘V).
        var remote = false
        /// Astra r12: written over a save another run holds (no snapshot of its own).
        var borrowed: Int? = nil   // Astra r14: the number of the save it wrote over
        /// Astra r13: its snapshot must be of the board at this count (the hold's own put-back).
        var expectCount: Int? = nil
        /// The run is on the board and its ⌘V is due: the snapshot's timeout no longer applies.
        var written = false
        /// Astra r5 #2: snapshots taken so far (a stale one is taken again, at most twice more).
        var snapshots = 0
    }
    /// Build 107 (R1-B, Astra r1 #4/#10/#11): a remote client's `text`, typed one key per turn of
    /// the session queue (the recipient, the lock, the stream and the watch checked before each
    /// key), runs without a key going by the clipboard. Later messages wait behind it (in order)
    /// as behind a paste; a `watch` or `unwatch` among them stops it at the next step.
    private struct RemoteJob {
        let serial: Int; let textID: Int?
        /// Astra r6 #2: the intent of its `text` (a failure invalidates what came after it).
        let intent: Int?
        var rest: Substring
        let rect: CGRect; let window: DesktopWindows.Info; let watch: Int; let delivery: DesktopInput.Delivery
        let layout: DesktopKeyLayout?
        var cancelled: String?
        /// Astra r12 #3: the input source its `layout` was read under.
        var layoutGen = 0
        /// Astra r11: secure keyboard entry was on at one of its keys (the phone shows dots then).
        var secureSeen = false
        /// Astra r19 (P0): the client's own focused field read before each step (its login window's
        /// password box is `secure`); past the budget the run is `unknown` (dots).
        var fieldSpent: UInt64 = 0
        var fieldUnknown = false
        /// Since when the run waits for the focus lock (another stream raising a window): set at
        /// the request (the window is made the recipient first), cleared when it is taken.
        var waitingSince: UInt64?
        /// The window was made the recipient (the run's first step).
        var prepared = false
        /// Astra r5 #10: that step is under way off the session queue.
        var preparing = false
    }
    private var remoteJob: RemoteJob?
    private var remoteSerial = 0
    /// The owner's clipboard while remote text goes through it (shared by the service's streams).
    private let clip: DesktopClipboardHold
    /// The change count of this session's last write through `clip` (its put-back is this
    /// session's to ask for when its watch moves or ends).
    private var clipWritten: Int?
    /// Astra r9 (P1): the hold's transaction of that write (a late teardown never puts back a later one's).
    private var clipToken: Int?
    /// Between writing the board and ⌘V (a remote client sends the new clipboard to the other computer first).
    public static var remotePasteSettle: Double = 0.25
    /// The owner's clipboard back this long after the last ⌘V (the client has synced and pasted).
    public static var remoteClipboardRestore: Double = 1.5
    /// After a ⌘V, the board is not written again for this long (Astra r1 #16: a slow client reads
    /// the board after the ⌘V reached it).
    public static var remoteRewriteGap: Double = 0.3
    /// Between two keys of a remote client's text (a client that samples the keyboard, as VNC
    /// does, sees each press on its own).
    public static var remoteKeyGap: Double = 0.002
    private var pendingPaste: PendingPaste?
    private var pasteSerial = 0
    /// Astra r4 #1/#2: a `copy` or an ordinary ⌘C / ⌘X / ⌘V waiting out the clipboard's quiet
    /// period (any stream's ⌘V read, or the phone's paste under way): it keeps its place (later
    /// messages wait behind it, as behind a paste), runs again after the wait for the same watch
    /// (a watch that moves on cancels it), and gives up after `clipGateLimit`.
    private var clipGate: (serial: Int, message: [String: Any], since: UInt64)?
    private var clipGateSerial = 0
    static let clipGateLimit: UInt64 = 2_000_000
    /// Astra r4 #10: when the message being dispatched reached the Mac (host µs; nil: unknown).
    private var dispatchReceivedAt: UInt64?
    private var deferred: [(message: [String: Any], receivedAt: UInt64?)] = []
    /// Review 5 (#2): more waiting than this is overload: the stream is ended (cleanly), never a
    /// message silently dropped (it could be a release or an `unwatch`).
    public static let maxDeferred = 1024
    /// Review 5 (#1): the backlog is replayed one message per turn of the session queue, so a
    /// lock, unlock or teardown that came meanwhile is applied before the next one.
    private var drainScheduled = false
    /// Review 5 (#3): a snapshot read still running on `clipQueue` (it outlived its timeout:
    /// a hung provider). Later pastes skip the snapshot instead of queueing behind it.
    private var snapshotOutstanding = false
    /// Clipboard snapshots: a slow provider holds up only this queue, never the session's.
    private let clipQueue = DispatchQueue(label: "desktop.clipboard", qos: DesktopQoS.control)
    private var lastLockedError: UInt64 = 0
    /// The last `watch` as asked (a fit, a restore or a quality step re-applies it).
    private var request: [String: Any] = [:]
    /// 画质自适应: only for phones that name a quality mode (P1 phones keep the fixed bitrate).
    private var adaptive: DesktopAdaptive?
    /// Build 104 (P0-B): a terminal session on this Mac is busy (any client, `DesktopTerminalActivity`):
    /// this stream runs under `effective` (a third of the bitrate, at most 15 fps, no refinement key
    /// frame) until it is not.
    private var terminalBusy = false
    private var activityHeld = false
    static let busyBitrateShare = 3, busyFPS = 15
    /// Round 3 (R3-C): the phone's `hello.accept` entry for `0x04` video parts (DesktopWire).
    public static let videoPartsAccept = "video_parts"
    private func effective(_ s: DesktopAdaptive.Step) -> DesktopAdaptive.Step {
        let stage = terminalBusy ? 0 : rampStage(desktopHostMicros())
        return Self.effective(s, stage: stage)
    }
    /// Round 3 (R3-C): the step under the terminal's priority. Stage 0: busy (a third of the
    /// bitrate, at most 15 fps); stages 1…`rampShares.count`: the way back once the terminal went
    /// quiet, one stage per `busyRampStepMicros` (half, then three quarters of the bitrate; 24,
    /// then 40 fps at most), so the stream does not jump back to full rate the moment a burst of
    /// output pauses; past the last stage, the step itself.
    public static func effective(_ s: DesktopAdaptive.Step, stage: Int?) -> DesktopAdaptive.Step {
        guard let stage else { return s }
        let busy = DesktopAdaptive.Step(bitrate: max(min(250_000, s.bitrate), s.bitrate / Self.busyBitrateShare), fps: min(s.fps, Self.busyFPS), scale: s.scale)
        guard stage > 0 else { return busy }
        guard stage <= rampShares.count else { return s }
        let (share, fps) = rampShares[stage - 1]
        // Never below the busy step, never above the step itself.
        return .init(bitrate: min(s.bitrate, max(busy.bitrate, Int(Double(s.bitrate) * share))), fps: min(s.fps, max(busy.fps, fps)), scale: s.scale)
    }
    static let rampShares: [(Double, Int)] = [(0.5, 24), (0.75, 40)]
    public static var busyRampStepMicros: UInt64 = 1_000_000
    /// When the terminal last went quiet (session queue); nil: no way back under way.
    private var busyEndedAt: UInt64?
    /// The ramp stage last applied (nil: none).
    private var rampApplied: Int?
    /// The stage of the way back at `now` (nil: none, or over).
    private func rampStage(_ now: UInt64) -> Int? {
        guard let ended = busyEndedAt else { return nil }
        let stage = Int((now &- ended) / max(1, Self.busyRampStepMicros)) + 1
        if stage > Self.rampShares.count { busyEndedAt = nil; return nil }
        return stage
    }
    /// Every place that reads the terminal's state records it here, so that the way back starts
    /// whoever sees it go quiet first (0.28.0: a re-applied watch did, and the stream jumped straight
    /// back to its full rate).
    private func noteBusy(_ busy: Bool) {
        if busy { busyEndedAt = nil } else if terminalBusy { busyEndedAt = desktopHostMicros() }
        terminalBusy = busy
    }
    /// Set by `began`: the next terminal check applies the effective step even without a change.
    private var reconcileBusy = false
    /// A fixed-rate watch's own step (no adaptive controller): what the busy cap is lifted back to.
    private var fixedStep: DesktopAdaptive.Step?
    /// That watch's asked frame rate before any busy cap.
    private var fixedFPS: Int?
    /// Video is written at 1.5 × the stream's bitrate (a key frame spreads over a few frame times);
    /// while the terminal is busy, at the bitrate itself.
    private func pace(_ bitrate: Int) {
        connection.paceBitsPerSecond = max(600_000, terminalBusy ? bitrate : bitrate * 3 / 2)
    }
    private var adaptiveTarget: DesktopTarget?
    private var applied: (fps: Int, scale: Double) = (30, 1)
    private var adaptTimer: DispatchSourceTimer?
    private var refined = false
    /// The pause a refinement waits for (µs), and when the last one was made.
    private var refineAfter: UInt64 = 400_000
    private var refinedAt: UInt64 = 0
    private var cursorTimer: DispatchSourceTimer?
    private var lastCursor: (Double, Double, Bool)?
    private var targetRect: (rect: CGRect, at: UInt64)?
    private var lastDenied: UInt64 = 0
    // Build 97 (docs/DESKTOP.md §4.5, §5, §6).
    /// Pointer motion (A2/B1): one activation of the watched window at a time, off this queue; the
    /// moves and scrolls that come meanwhile wait here, merged (latest move, summed scroll).
    private let activationQueue = DispatchQueue(label: "desktop.activation", qos: DesktopQoS.control)
    /// Every focus change and every check-then-post of input runs under this one lock, shared by
    /// all sessions of the process (review r1/r2 B1): no phone's activation or raise can come
    /// between another's check and its post.
    public static let focusLock = NSLock()
    private var focusLock: NSLock { Self.focusLock }
    /// Inside the focus lock, right before any delivery (review r3): the Mac is not locked now and
    /// the stream not revoked — input that waited for the lock while the Mac locked is not posted
    /// (a required button-up goes through `release`, which is not gated).
    private func deliverable() -> Bool { !isRevoked && !env.macState().locked && !Self.activationPending }
    /// Astra r4 #4: the post itself, under the lock that closing the stream takes: an event goes
    /// out only while the stream is open (closed or revoked meanwhile: nothing, false). `body`
    /// must not read `isClosed` (the lock is held). Releases do not come here.
    /// Astra r7 #4: with `intent`, also only while it is still the target the phone last asked
    /// for (a watch of another one, or an unwatch, received meanwhile — even still queued — stops it).
    private func postIfOpen(_ intent: Int? = nil, _ body: () -> Bool) -> Bool {
        stateLock.withLock { (revoked || closed || (intent != nil && intent != intentCounter)) ? false : body() }
    }

    // Host-initiated activations that change the front app asynchronously (an activating `launch`,
    // `open_settings`): from the request until the system's callback (settings: a settle window,
    // there is none), no session posts input (review r5). Releases are not gated.
    private static let pendingLock = NSLock()
    private static var pending: [Int: UInt64] = [:]   // serial → expiry (host micros)
    private static var pendingSerial = 0
    /// How long an activating launch holds the focus lock waiting for its callback (tests shorten it).
    public static var activationWaitSeconds: Double = 5
    /// The flag outlives that wait until the callback; this cap only guards a callback that never comes.
    public static var activationPendingCap: Double = 30
    /// `open_settings` has no completion: its activation counts as pending this long after the open.
    public static var settingsSettleSeconds: Double = 1.5
    /// Build 108 (R2-B): after Settings came to the front, this much more before input goes again.
    public static var settingsReadyGrace: Double = 0.1
    /// `gesture`: only the moment after a desktop gesture (`system`), which another gesture may follow.
    private static var gestures_: Set<Int> = []
    static var launchPending: Bool {
        let now = desktopHostMicros()
        return pendingLock.withLock { pending.contains { $0.value > now && !gestures_.contains($0.key) } }
    }
    static func beginActivation(for seconds: Double, gesture: Bool = false) -> Int {
        pendingLock.withLock {
            let now = desktopHostMicros()
            pending = pending.filter { $0.value > now }
            gestures_ = gestures_.filter { pending[$0] != nil }
            pendingSerial += 1
            if gesture { gestures_.insert(pendingSerial) }
            pending[pendingSerial] = desktopHostMicros() + UInt64(max(0, seconds) * 1_000_000)
            return pendingSerial
        }
    }
    static func endActivation(_ serial: Int) { _ = pendingLock.withLock { pending.removeValue(forKey: serial) } }
    static var activationPending: Bool {
        let now = desktopHostMicros()
        return pendingLock.withLock { pending = pending.filter { $0.value > now }; return !pending.isEmpty }
    }
    private var activating: Int?
    /// Build 99 (P0-2): the input diagnostics (session queue).
    private var inputLog = DesktopInputLog()
    private func noteInput(_ kind: String, posted: Bool, reason: String? = nil, force: Bool = false) {
        if posted { inputLog.post(kind) } else { inputLog.refuse(kind, reason ?? "unknown"); timingReason = reason ?? "unknown" }
        flushInputLog(force: force)
    }
    private func flushInputLog(force: Bool = false) {
        let mode = target == nil ? "none" : delivery == .pid ? "pid" : "hid"
        if let line = inputLog.line(delivery: mode, force: force) { service?.log(line) }
    }
    /// Why a delivery just failed (inside or right after the focus lock): the gate first.
    private func refusalReason(_ window: DesktopWindows.Info?, keyboard: Bool, at point: CGPoint?, way: DesktopInput.Delivery? = nil) -> String {
        if isRevoked { return "revoked" }
        if env.macState().locked { return "locked" }
        if Self.activationPending { return "activation_pending" }
        return env.inputRefusal(window, keyboard: keyboard, at: point, delivery: way ?? delivery)
    }
    private var pendingMove: (x: Double, y: Double)?
    private var pendingScroll: (dx: Int32, dy: Int32, x: Double, y: Double)?
    /// The watched rect for motion (re-read at most every 50 ms) and the generation it is of.
    private var motionRect: (rect: CGRect, info: DesktopWindows.Info?, generation: Int, at: UInt64)?
    /// `input_target_lost` once per press (click, down, key, text) and at most every 2 s for motion.
    private var pressSerial = 0 {
        didSet { stateLock.withLock { lateField = nil } }
    }
    /// Only the most recent numbered click can still acquire a delayed
    /// field. Cleared by a new press (including text) or a watch change.
    /// Protected by stateLock, shared with the focus queue.
    private var lateField: (window: CGWindowID, point: CGPoint, seq: Int, until: UInt64)?
    private var lostNotice: (serial: Int, at: UInt64) = (-1, 0)
    /// A5: the Mac was unlocked at (µs); the watch the lock stopped; the display-awake hold kept
    /// from the unlock until the phone watches again (at most `bridgeSeconds`).
    private var unlockedAt: UInt64?
    private var stoppedByLock = false
    private var bridgeSerial = 0
    /// Settable for tests.
    public static var bridgeSeconds = 10
    /// A3: the epoch-checked screenshots after a watch starts and while no frame comes.
    private var settleTimer: DispatchSourceTimer?
    private var lastSnapshotAt: UInt64 = 0
    private var staticRefreshes = 0

    // List queue.
    private var windowsTimer: DispatchSourceTimer?
    private var lastWindows: Data?
    private var iconsSent = Set<String>()
    private var dialogs: [CGWindowID: DesktopDialog] = [:]
    // Focus queue (AX may be slow).
    private let focusQueue = DispatchQueue(label: "desktop.focus", qos: .utility)
    private var focusTimer: DispatchSourceTimer?
    /// Round 3 (checks): the focus timer exists (it goes with the watch). Not on `focusQueue`.
    public var focusTimerRunning: Bool { focusQueue.sync { focusTimer != nil } }
    private var lastFocus: (CGWindowID, [Double]?)?

    // Any thread.
    private let stateLock = NSLock()
    private var latest = 0
    /// The watched window, for the list and focus queues.
    private var watchedID: CGWindowID?
    /// The time of the capture's last frame (µs), for the refinement once motion stops.
    private var lastFrameAt: UInt64 = 0
    /// Frames arrived from the stream (a settle screenshot older than the newest frame is discarded).
    private var frameSeq: UInt64 = 0
    /// The CPU-budget pressure (+1 a second over the budget; read as drops, whole connection).
    private var pressure = 0
    /// Build 112: captures replaced unencoded while the connection could not take video, and the
    /// captures of the watched target (whole connection; 画质自适应 reads skips as a share of them).
    private var starveSkips = 0
    private var captures = 0
    /// The settle screenshot under way (one at a time; cancelled with the capture and on every
    /// new watch), and its serial.
    private var snapshotTask: Task<Void, Never>?
    private var snapshotSerial = 0
    /// `revoke()` was called: nothing more is handled (review H1).
    private var revoked = false
    private var closed = false
    /// Messages received from the phone so far (`stateLock`).
    private var received = 0
    /// Astra r6 #1 (stateLock): the target the phone last asked for (`.none`: none yet), and the
    /// number of the intent that names it.
    private var requestedTarget: DesktopTarget?? = .none
    private var intentCounter = 0
    /// Session queue: the intent of the target being watched (set when its watch or unwatch was
    /// carried out; -1 when the phone's last watch could not be: nothing is acted on until another);
    /// the intent of the last message handled; the failure that invalidates earlier input.
    private var inputIntent = 0
    private var handledIntent = 0
    /// Astra r7 #1: one boundary per intent (a later failure of another intent never erases it).
    private var failures: [Int: Int] = [:]
    static let numberKey = "_kite_n", intentKey = "_kite_i"
    static let intentKinds: Set<String> = ["watch", "unwatch", "text", "paste", "input", "copy", "system"]
    static func intent(_ m: [String: Any]) -> Int? { m[intentKey] as? Int }
    /// Build 101 (P0-C): the message being handled on the session queue (its type only) and since
    /// when; the busy watchdog logs one that takes too long, a handler that took `slowMillis` is
    /// logged when it ends.
    private var busy: (kind: String, since: UInt64)?
    static let slowMillis: UInt64 = 1000
    /// Review 3 (#1): a thumbnail is queued only under this lock, while the Mac is not locked and
    /// its batch's epoch is current; locking bumps the epoch and discards queued thumbnails.
    private let pixelLock = NSLock()
    private var thumbEpoch = 0
    private var pixelsBlocked = false
    /// 0.28.0 (Codex r1): `pixelsBlocked` as the capture sees it (`frameLock`, taken inside
    /// `pixelLock`, never the other way round): while set no picture is kept and no video epoch opens.
    private var frameSealed = false
    /// Revoked: the same, for good. And the capture whose pictures are taken (a callback of an
    /// earlier one, still running, is not), and when the last accepted picture was taken.
    private var frameClosed = false
    private var frameSource: ObjectIdentifier?
    private var takenAt: UInt64 = 0
    /// The phone's last word on the sound, at receipt (`stateLock`).
    private var audioWanted = false
    private var latchedState: DesktopMacState?   // Astra r18/r19: `latchLock`, until applied by `checkMacState`
    private var latchSeq = 0   // Astra r19 check: each latch numbered (an older lock's transition never clears a newer one)
    /// Every start, retarget and stop of a capture runs on its source's lane, one after the other
    /// (review H3, M5): two watches in a row can never leave the capture on the older one, and a
    /// stop never overtakes a start still under way. Build 102 (P0-2): one lane per source, so the
    /// next watch's new capture never waits for the previous one's stop (a stop that hangs holds
    /// only its own lane); a live capture whose lane is stuck is replaced, not retargeted.
    /// Session queue only.
    private var lanes: [ObjectIdentifier: DesktopCaptureLane] = [:]
    /// A change on the live capture's lane running this long: the next watch starts a new capture.
    public static var laneStuckMicros: UInt64 = 1_500_000
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    // Frames (capture and encoder threads).
    private let frameLock = NSLock()
    /// The target the current watch takes pictures of: a picture labelled otherwise (still of the
    /// previous target) is neither kept nor encoded (review 2 B1).
    private var acceptTarget: DesktopTarget?
    /// The video epoch (the watch's generation) pictures are encoded with now; nil: none. A unit the
    /// encoder hands back with another one is never sent (review 2 B1).
    private var videoEpoch: Int?
    private var lastPixels: CVPixelBuffer?
    /// `lastPixels`' capture time (µs) and whether it still waits to be encoded (B5: a picture
    /// that comes while the connection or the encoder is busy is kept, not encoded; the latest one
    /// goes out as soon as both can take it).
    private var lastMicros: UInt64 = 0
    /// Item 4 (build 100): when the unsent picture reached the session (its `wait` starts there).
    private var unsentAt: UInt64 = 0
    /// Item 3 (build 100): re-encodes of the still picture since the last capture.
    private var stillReencodes = 0
    /// Item 4: when a key frame was asked for and none sent since (0: none owed), for `key`.
    private var keyAskedAt: UInt64 = 0
    private var unsent = false
    private var liveEncoder: DesktopEncoder?
    private var lastEncodedAt: UInt64 = 0
    private var stats = (units: 0, keys: 0, bytes: 0, since: desktopHostMicros())
    private var counters = (skipped: 0, snapshots: 0, used: 0, failures: 0, dropped: 0, stalls: 0)
    /// Diagnostics: one watch's milestones (µs), logged once at its first acknowledged frame.
    private struct Timeline { var epoch: Int?; let asked: UInt64; let sinceUnlock: UInt64?; var began: UInt64?; var capture: UInt64?; var key: UInt64? }
    private var timeline: Timeline?
    /// The adaptive controller's round trip (µs) and step, copied each second for the stats line.
    private var adaptiveStatus: (rtt: Double?, level: Int)?

    /// Build 104 (P0-B, switching phones): a phone that has pinged (every 2 s while its screen is
    /// up, build 102 on) and then is heard from no more for `silentPhoneSeconds` is gone (killed with
    /// no FIN reaching the Mac, airplane mode, out of range): its stream ends, which stops its watch
    /// (capture, encoder, AXEnhancedUserInterface). A phone that never pinged is never timed out.
    /// Build 105: 6 s while it watches (was 20): its capture is released within ~7 s. A live phone
    /// is never that quiet: it pings every 2 s and acks every frame, and the bad link's worst gap
    /// (a 2 s stall plus a 600 ms retransmit after a ping) is under 5 s; the phone gives up on a
    /// quiet Mac after 7 s itself, so a longer outage ends in its own reconnect either way.
    /// Not watching (the deck, or the App in the background: it sends `unwatch` first, build 104)
    /// nothing is captured, so the stream keeps the old 20 s (`silentIdlePhoneSeconds`): a short
    /// visit elsewhere (iOS suspends the App, no pings) does not cost a reconnect (Codex b105 r1).
    public static var silentPhoneSeconds: Double = 6
    public static var silentIdlePhoneSeconds: Double = 20
    private var pingsSeen = 0
    private var silenceTimer: DispatchSourceTimer?
    private func watchForSilence() {
        guard silenceTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self, !self.ended else { return }
            // The read time first, then now (a read in between must not wrap the difference).
            let last = self.connection.lastReadMicros, now = desktopHostMicros()
            let idle = now > last ? Double(now - last) / 1e6 : 0
            guard idle > (self.target != nil ? Self.silentPhoneSeconds : Self.silentIdlePhoneSeconds) else { return }
            self.silenceTimer?.cancel(); self.silenceTimer = nil
            self.service?.log(String(format: "desktop: phone silent %.0f s; stream closed", idle))
            self.connection.finish(with: ["t": "error", "code": "phone_silent", "message": "Nothing came from the phone; the stream was closed."], drain: 0.2)
        }
        silenceTimer = timer
        timer.resume()
    }

    init(service: DesktopService, connection: DesktopConnection) {
        self.service = service; self.connection = connection
        env = service.environment; frames = service.frames; pollInterval = service.windowPollInterval
        clip = service.clipboard
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))
        connection.onControl = { [weak self] message in
            guard let self else { return }
            let at = desktopHostMicros()
            // Astra r5 #4, r6 #1/#2: numbered at receipt, and bound to the target the phone had
            // asked for by then (its intent: a new one at each watch or unwatch that names another
            // target than the last one asked for). Input is acted on only for the intent the session
            // is watching now; a failure invalidates what came before it for the same intent.
            // 0.28.0: the sound off, or the watch over: not heard any longer, whatever is still queued.
            let kind = message["t"] as? String
            if kind == "unwatch" || (kind == "audio" && message["on"] as? Bool != true) {
                self.stateLock.withLock { self.audioWanted = false }
                self.connection.closeAudio()
            } else if kind == "audio" { self.stateLock.withLock { self.audioWanted = true } }
            let tagged = self.stateLock.withLock { () -> [String: Any] in
                self.received += 1
                guard let t = message["t"] as? String, Self.intentKinds.contains(t) else { return message }
                if let next = Self.watchTarget(message), self.requestedTarget != .some(next) {
                    self.intentCounter += 1; self.requestedTarget = .some(next)
                }
                var m = message
                m[Self.numberKey] = self.received; m[Self.intentKey] = self.intentCounter
                return m
            }
            self.queue.async { [weak self] in self?.handle(tagged, receivedAt: at) }
        }
        connection.onNeedKeyFrame = { [weak self] in self?.queue.async { self?.needKeyFrame() } }
        connection.onVideoReady = { [weak self] in self?.pump() }
        connection.onFirstAck = { [weak self] epoch in self?.firstAck(epoch) }
        startBusyWatch()
    }

    func end() {
        let b = stateLock.withLock { () -> (kind: String, since: UInt64)? in closed = true; return busy }
        if let b { service?.log("desktop: stream ended while the session handles \(b.kind) (\((desktopHostMicros() &- b.since) / 1000) ms)") }
        stateLock.withLock { busyTimer }?.cancel()
        queue.async {
            self.ended = true
            self.silenceTimer?.cancel(); self.silenceTimer = nil
            self.stopWatch()
            // What could not be put back stays recorded, for the service to retry (review 2 B4).
            self.frames.release(owner: self.owner)
        }
        listQueue.async { self.windowsTimer?.cancel(); self.windowsTimer = nil }
        focusQueue.async { self.focusTimer?.cancel(); self.focusTimer = nil }
    }

    /// Synchronous: once this returns, no input from this stream is posted and its capture is
    /// stopping (Disconnect, or the switch turned off on the Mac), whether the phone reads or not.
    func revoke() { markRevoked(); finishRevoke(by: .now() + Self.revokeWait) }

    /// Astra r10 (P1): every session of a service is marked first (input refused, no pictures),
    /// then each teardown waits within one shared deadline.
    func markRevoked() {
        stateLock.withLock { revoked = true }
        // 0.28.0 (Codex r2): no picture either, not even one already with the encoder.
        frameLock.withLock {
            frameClosed = true
            liveEncoder = nil; slot = nil; videoEpoch = nil; unsent = false; lastPixels = nil; refining = false; refiner = nil
            connection.beginVideoEpoch(nil)
        }
        connection.closeAudio()   // 0.28.0: heard no longer than this, whatever the session queue does
        stateLock.withLock { busyTimer }?.cancel()
    }

    func finishRevoke(by deadline: DispatchTime) {
        let work = { self.ended = true; self.silenceTimer?.cancel(); self.silenceTimer = nil; self.stopWatch(); self.frames.release(owner: self.owner) }
        if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(self) { work() } else {
            // Astra r8 (P1): input is already refused (the flag, under the lock every post takes);
            // the rest waits for the session queue at most until `deadline` (focus-lock waits on
            // that queue give up once revoked, Astra r10), then goes on there by itself.
            let done = DispatchGroup()
            done.enter()
            queue.async { work(); done.leave() }
            if done.wait(timeout: deadline) == .timedOut {
                // Astra r11 (P1): the queue is still busy (a slow preparation): every press it posted
                // is released from here now; the queue's own release later sees it done.
                let held: [(DesktopInputEvent.Button, Gesture)] = stateLock.withLock {
                    let h = heldPosted.sorted { $0.key.rawValue < $1.key.rawValue }
                    for (b, _) in h { releasedByRevoke.insert(b) }
                    heldPosted = [:]
                    return h
                }
                for (b, g) in held { env.post(.up(b, modifiers: []), at: g.point, window: g.info, delivery: g.delivery) }
            }
        }
        listQueue.async { self.windowsTimer?.cancel(); self.windowsTimer = nil }
        focusQueue.async { self.focusTimer?.cancel(); self.focusTimer = nil }
    }
    public static var revokeWait: Double = 2.5

    private var isRevoked: Bool { stateLock.withLock { revoked } }
    /// Astra r7 #4: `intent` is still the target the phone last asked for (nil: not bound).
    private func stillRequested(_ intent: Int?) -> Bool { intent == nil || stateLock.withLock { intentCounter == intent } }
    /// Astra r9 (P1): the stream open, not revoked, and (bound) still the phone's latest target.
    private func eligible(_ intent: Int?) -> Bool { stateLock.withLock { !revoked && !closed && (intent == nil || intentCounter == intent) } }
    /// Astra r8 (P2): why `postIfOpen` did not post: the stream closed, or the phone moved on.
    private func notPosted(_ intent: Int?) -> String { isClosed || stillRequested(intent) ? "closed" : "superseded" }
    /// Readable from any thread (no session-queue hop, which may wait for the focus lock): revoked,
    /// or the stream ended (disconnect, overload).
    private var isClosed: Bool { stateLock.withLock { revoked || closed } }
    private func isCurrent(_ token: Int) -> Bool { stateLock.withLock { latest == token && !revoked } }
    /// Astra r13 (P1 #2): right before a capture starts or switches (after any settling): still this
    /// watch, the stream open and the Mac unlocked as it is now. Not: nothing starts (the lock's own
    /// notice, queued behind, stops the watch and brings it back after the unlock).
    /// Astra r14: the watch checked again after the live query (an unwatch processed during it).
    private func liveCurrent(_ token: Int) -> Bool {
        let current = { self.stateLock.withLock { self.latest == token && !self.revoked && !self.closed } }
        guard current() else { return false }
        // Astra r16: a lock seen here is acted on at once (the session reconciles: the watch stops).
        if env.macState().locked { latchLock(); return false }
        return current()
    }

    /// Astra r18 (P1 #1): a lock seen directly (any thread): pixels blocked and thumbnail batches
    /// invalidated at once, under the pixel lock, before the ordered transition runs (queued);
    /// that transition (or, the Mac found unlocked, `checkMacState`) lifts it.
    @discardableResult
    private func latchLock(_ state: DesktopMacState = DesktopMacState(locked: true, reason: nil), check: Bool = true) -> Int {
        let observed = pixelLock.withLock { () -> Int in
            latchedState = state; latchSeq += 1; pixelsBlocked = true; thumbEpoch += 1
            frameLock.withLock { frameSealed = true }
            discardLockedPictures()
            return latchSeq
        }
        // Astra r19 (P1 #2): video admission closes at once too (as the transition does first).
        connection.beginVideoEpoch(nil)
        connection.closeAudio()
        frameLock.withLock { liveEncoder = nil; slot = nil; videoEpoch = nil; unsent = false; lastPixels = nil; refining = false; refiner = nil }
        // A notification's own transition follows in order (`check` false): nothing else is queued.
        if check { queue.async { [weak self] in self?.checkMacState() } }
        return observed
    }

    /// Runs `op` after every change of `source`'s capture queued before it.
    private func chain(_ source: DesktopFrameSource, _ op: @escaping @Sendable () async -> Void) {
        lane(source).add(op)
    }
    private func lane(_ source: DesktopFrameSource) -> DesktopCaptureLane {
        let id = ObjectIdentifier(source)
        if let lane = lanes[id] { return lane }
        let lane = DesktopCaptureLane()
        lanes[id] = lane
        return lane
    }

    @discardableResult
    private func send(_ object: [String: Any], replacing key: String? = nil, droppable: Bool = false) -> Bool {
        connection.send(object, replacing: key, droppable: droppable)
    }
    /// `refused`: macOS itself said no to capturing (Astra r1: only then may the App relaunch; an
    /// ordinary stop or failure never does).
    private func error(_ code: String, _ message: String, refused: Bool = false) {
        send(["t": "error", "code": code, "message": message])
        if refused { service?.onCaptureRefused?(code == "screen_recording_denied" ? code : DesktopCaptureDenial.code) }
    }

    /// A message from the phone. While a paste waits for its snapshot, or the messages that waited
    /// behind one are still being replayed, it goes to the back of that backlog (review 4 #5, review 5 #1).
    private func handle(_ m: [String: Any], receivedAt: UInt64? = nil) {
        timed(m, receivedAt: receivedAt) { handleMessage(m, receivedAt: receivedAt) }
    }
    private func handleMessage(_ m: [String: Any], receivedAt: UInt64?) {
        guard !ended, !isRevoked else { return }
        // Build 101 (P0-C): the stream already closed: nothing of it is acted on any more (the
        // queue may have been busy; its teardown is queued behind this).
        guard !isClosed else { return }
        let kind = Self.label(m)
        let intent = Self.intent(m)
        // A watch or unwatch for another target than the messages before it (Astra r6 #1).
        let moving = intent != nil && Self.watchTarget(m) != nil && intent != handledIntent
        if let intent { handledIntent = intent }
        // Astra r5 #4, r6 #2: text, a paste or input received before a text or paste failed, for
        // the same intent, is not acted on: a Return typed after half a command never submits it.
        if Self.dependsOnPrevious(m), let intent, let upTo = failures[intent], let n = m[Self.numberKey] as? Int, n <= upTo {
            noteInput(kind.hasPrefix("input:") ? String(kind.dropFirst(6)) : kind, posted: false, reason: "after_failure")
            if (m["t"] as? String) == "text" { textDone(Self.textID(m), ok: false, reason: "after_failure") }
            systemRefused(m)
            return
        }
        if let receivedAt, Self.isStale(m, waited: desktopHostMicros() &- receivedAt) {
            noteInput(kind.hasPrefix("input:") ? String(kind.dropFirst(6)) : kind, posted: false, reason: "stale")
            staleText(m)
            return
        }
        let began = desktopHostMicros()
        stateLock.withLock { busy = (kind, began) }
        defer {
            stateLock.withLock { busy = nil }
            let ms = (desktopHostMicros() &- began) / 1000
            if ms >= Self.slowMillis { service?.log("desktop: slow \(kind) \(ms) ms") }
        }
        // Astra r2 #11: a heartbeat is answered at once, never behind a long run.
        if pendingPaste != nil || remoteJob != nil || clipGate != nil || !deferred.isEmpty, (m["t"] as? String) != "ping" {
            guard deferred.count < Self.maxDeferred else { overloaded(); return }
            // Build 107 (Astra r1 #11, r2 #11): the phone moved on to another target: a remote text
            // still typing stops now, and text queued for the previous target is not typed either.
            var ungated = false
            if moving {
                if remoteJob != nil, remoteJob?.cancelled == nil {
                    remoteJob?.cancelled = "superseded"
                    // Astra r6 (P1): a run still being made the recipient stops now, not after that step.
                    if remoteJob?.preparing == true { stopPreparingRemote(); ungated = true }
                }
                // Astra r4 #1: a copy or key waiting out the clipboard is for that target too.
                if let g = clipGate { clipGate = nil; gateGivenUp(g.message, reason: "superseded"); ungated = true }
                // Astra r3 #11, r6 #3: and every input and copy queued for that target except
                // releases (a Return after a stopped text never submits half of it; a copy is
                // answered once, superseded); a held button is still let go.
                dropQueued(reason: "superseded", copies: true)
            }
            deferred.append((m, receivedAt))
            timingHeld = true
            if ungated { drainDeferred() }
            return
        }
        dispatchReceivedAt = receivedAt
        dispatch(m)
        dispatchReceivedAt = nil
    }

    /// Astra r3 #11, r4 #5, r6 #3: queued text, pastes and input (except releases: a held button
    /// is still let go), and copies when `copies`, not acted on — all of them, or only those of
    /// `intent`. Each text and copy is answered; watches and the rest stay.
    private func dropQueued(reason: String, intent: Int? = nil, copies: Bool) {
        deferred.removeAll { d in
            let isCopy = (d.message["t"] as? String) == "copy"
            guard Self.dependsOnPrevious(d.message) || (copies && isCopy) else { return false }
            if let intent, Self.intent(d.message) != intent { return false }
            if isCopy { gateGivenUp(d.message, reason: reason); return true }
            let kind = Self.label(d.message)
            // Astra r4 (new P1): the log names only known kinds (never what the phone sent).
            noteInput(kind.hasPrefix("input:") ? String(kind.dropFirst(6)) : kind == "input" ? "other" : kind, posted: false, reason: reason)
            if (d.message["t"] as? String) == "text" { textDone(Self.textID(d.message), ok: false, reason: reason) }
            systemRefused(d.message)
            timingRefused(d.message, reason: reason, receivedAt: d.receivedAt)
            return true
        }
    }

    /// Astra r8 #1: a keyboard key (`input{kind:key}`): one not posted, for whatever reason,
    /// invalidates what follows it for the same target, like a failed text.
    private static func isKeyPress(_ m: [String: Any]) -> Bool { (m["t"] as? String) == "input" && (m["kind"] as? String) == "key" }
    /// Set while `input` handles a key: whether it was posted, or is waiting its turn again.
    private var keyPosted = false, keyRequeued = false

    /// Text, a paste or input other than a release: what a failed text or paste invalidates.
    private static func dependsOnPrevious(_ m: [String: Any]) -> Bool {
        switch m["t"] as? String {
        case "text", "paste", "system": return true
        case "input": return (m["kind"] as? String) != "up"
        default: return false
        }
    }

    /// Astra r4 #5, r5 #4, r6 #2: a text or paste of `intent` did not arrive whole: the text,
    /// pastes and input of that intent received up to now are not acted on — queued here, and
    /// still on the way to this queue (by their receipt numbers). What is received later, or is
    /// for another target, is.
    private func markFailure(_ intent: Int?) {
        guard let intent else { return }
        failures[intent] = stateLock.withLock { received }
        // Only recent intents can still have messages on the way.
        if failures.count > 16 { failures = failures.filter { $0.key >= handledIntent - 8 } }
        dropQueued(reason: "after_failure", intent: intent, copies: false)
    }

    /// Astra r4 #1/#2: `m` (a copy or an ordinary ⌘C / ⌘X / ⌘V) waits `seconds` for the clipboard,
    /// keeping its place; then runs again, unless the stream closed or its watch changed.
    private func waitForClipboard(_ m: [String: Any], seconds: Double) {
        let since = clipGate?.since ?? dispatchReceivedAt ?? desktopHostMicros()
        if desktopHostMicros() &- since > Self.clipGateLimit { gateGivenUp(m, reason: "busy"); return }
        clipGateSerial += 1
        let serial = clipGateSerial, epoch = inputEpoch
        clipGate = (serial, m, since)
        keyRequeued = true
        timingHeld = true
        queue.asyncAfter(deadline: .now() + max(0.005, seconds) + 0.005) { [weak self] in
            guard let self, let g = self.clipGate, g.serial == serial else { return }
            guard !self.ended, !self.isRevoked, !self.isClosed else {
                self.clipGate = nil; self.timingRefused(g.message, reason: self.endReason); self.abandonDeferred(); return
            }
            guard epoch == self.inputEpoch else { self.clipGate = nil; self.gateGivenUp(g.message, reason: "superseded"); self.drainDeferred(); return }
            // Astra r5 #10: the 2 s limit holds for the run itself too, not only for a further wait.
            guard desktopHostMicros() &- g.since <= Self.clipGateLimit else { self.clipGate = nil; self.gateGivenUp(g.message, reason: "busy"); self.drainDeferred(); return }
            // Run again (a further wait keeps the gate, and its start); done: the backlog goes on.
            self.timed(g.message, receivedAt: g.since) { self.dispatch(g.message) }
            if self.clipGate?.serial == serial { self.clipGate = nil }
            self.drainDeferred()
        }
    }

    /// A gated (or queued) copy or key not acted on: a copy is answered (unsuccessful), a key logged.
    private func gateGivenUp(_ m: [String: Any], reason: String) {
        if (m["t"] as? String) == "copy" {
            noteInput("copy", posted: false, reason: reason)
            copyReply(m, ["t": "clipboard", "changed": false, "reason": reason])
        } else {
            noteInput("key", posted: false, reason: reason)
            markFailure(Self.intent(m))   // Astra r7 #1, r9 #1: every abandoned key, for its own target
            timingRefused(m, reason: reason)
        }
    }

    /// The target a `watch` names (`.some(nil)`: an `unwatch`, or a watch naming none); nil for other messages.
    private static func watchTarget(_ m: [String: Any]) -> DesktopTarget?? {
        switch m["t"] as? String {
        case "unwatch": return .some(nil)
        case "watch":
            if let id = (m["window_id"] as? NSNumber)?.uint32Value { return .some(.window(id)) }
            if let id = (m["display_id"] as? NSNumber)?.uint32Value { return .some(.display(id)) }
            return .some(nil)
        default: return nil
        }
    }

    /// Astra b108 r2 #4: the backlog dropped at the end of the stream: its numbered presses are
    /// answered (`revoked` / `closed`) while the connection may still carry them.
    private func abandonDeferred() {
        let reason = endReason
        for d in deferred { timingRefused(d.message, reason: reason, receivedAt: d.receivedAt) }
        deferred = []
    }
    private var endReason: String { isRevoked ? "revoked" : "closed" }

    /// Every `system` is answered: the phone takes no input until then.
    private func systemRefused(_ m: [String: Any], _ reason: String? = nil) {
        guard (m["t"] as? String) == "system" else { return }
        var o: [String: Any] = ["t": "system_done", "action": (m["action"] as? String).map { String($0.prefix(24)) } ?? "", "ok": false]
        if let reason { o["reason"] = reason }
        send(o)
    }

    /// Build 107 (Astra r1 #12): a `text{id}` dropped as stale is answered too.
    private func staleText(_ m: [String: Any]) {
        if (m["t"] as? String) == "text" { textDone(Self.textID(m), ok: false, reason: "stale") }
        systemRefused(m)
        // Astra r5 #4: what came after a text or paste dropped as stale is not acted on either.
        if Self.dependsOnPrevious(m), (m["t"] as? String) != "input" || Self.isKeyPress(m) { markFailure(Self.intent(m)) }
    }

    /// Review 5 (#2): the backlog is full: the stream ends through the usual teardown (held
    /// buttons released, the watch stopped, the display-awake hold let go, fitted windows put
    /// back), with `error{overloaded}` as its last message.
    private func overloaded() {
        abandonDeferred(); pendingPaste = nil; remoteJob = nil; clipGate = nil
        ended = true; stateLock.withLock { closed = true }
        stopWatch()
        frames.release(owner: owner)
        connection.finish(with: ["t": "error", "code": "overloaded", "message": "Too many messages waited on the Mac; the stream was closed."])
    }

    /// Build 101 (P0-B, P0-C): the phone's diagnostics as one log line: what it is (`media`,
    /// `crash`, `hang`) and its fields, each a number, or a short code of letters, digits and
    /// `_.:-` (exception types, image UUIDs, hex addresses), at most 40 fields of 64 characters
    /// and 1600 characters in all. Anything else (free text, nested values) is left out.
    public static func diagLine(_ m: [String: Any]) -> String? {
        guard let kind = m["kind"] as? String, let k = code(kind, 16), ["media", "crash", "hang", "launch", "teardown", "breaker", "tap"].contains(k) else { return nil }
        func value(_ v: Any) -> String? {
            if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                let d = n.doubleValue
                guard d.isFinite else { return nil }
                return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(format: "%.1f", d)
            }
            if let b = v as? Bool { return b ? "1" : "0" }
            if let s = v as? String { return code(s, 64) }
            if let a = v as? [Any] {
                let items = a.prefix(48).compactMap { $0 is [Any] || $0 is [String: Any] ? nil : value($0) }
                return items.isEmpty ? nil : items.joined(separator: ",")
            }
            return nil
        }
        // Codex b101 r1: only the fields each kind has, nothing named freely.
        let allowed: Set<String> = switch k {
        case "launch": ["connects", "age_s", "build", "os", "device"]
        case "media": ["not_displayed", "stalls", "decode_failures", "shown_ms", "renderers", "shown"]
        // Build 103 (P0-2): a stream the phone ended or replaced itself: why, and how long since the
        // last frame and the last ack it had.
        // Build 104: `cause`, how the stream ended (eof, mac_<code>, posix_<errno>, an error's kind).
        case "teardown": ["reason", "watching", "since_frame_ms", "since_ack_ms", "since_pong_ms", "attempt", "shown", "age_s", "received", "cause"]
        // Build 104 (P0-B): the phone's circuit breaker stepped remote down, paused or resumed it
        // because the terminal's round trip grew while remote ran (`stage` 1 / 2 / 0).
        case "breaker": ["stage", "excess_ms", "base_ms", "rtt_ms", "action"]
        // Build 108 (R2-A): the phone's taps of the last 5 s, p50/p90/p99 ms of each leg: touch-up and
        // the tap callback to the click handed to the writer, the Mac's own part, the round trip, the
        // touch-up to a changed picture handed to the display layer (`enqueued_ms`, Astra b108 r1 #8: not
        // proof it was displayed); how many taps, how many saw a new picture (`changed`).
        case "tap": ["n", "changed", "touch_sent_ms", "tap_sent_ms", "host_ms", "rtt_ms", "enqueued_ms"]
        default: ["report", "source", "build", "os", "exception", "signal", "exc_type", "exc_code", "termination", "hang",
                  "image_uuid", "image_load", "image_slide", "frames", "crumbs"]
        }
        // Codex b101 r2: counters are numbers (or lists of numbers), never a string.
        let numeric: Set<String> = ["connects", "age_s", "not_displayed", "stalls", "decode_failures", "shown_ms", "renderers", "shown",
                                    "since_frame_ms", "since_ack_ms", "since_pong_ms", "attempt", "received", "stage", "excess_ms", "base_ms", "rtt_ms",
                                    "n", "changed", "touch_sent_ms", "tap_sent_ms", "host_ms", "enqueued_ms"]
        func isNumber(_ v: Any) -> Bool { v is NSNumber || ((v as? [Any])?.allSatisfy { $0 is NSNumber } ?? false) }
        var fields: [String] = []
        for key in m.keys.sorted() where allowed.contains(key) {
            guard fields.count < 40, let raw = m[key], !numeric.contains(key) || isNumber(raw), let v = value(raw) else { continue }
            // Codex b104 r1: the build 104 names only, nothing that could carry a host name or path.
            if key == "action", !["step_down", "pause", "restore", "resume"].contains(v) { continue }
            // Codex b104 r2 #5: a fixed list (the Mac's own error codes, the transport's kinds); a
            // POSIX number; anything else is logged as `other`.
            if key == "cause" {
                fields.append("cause=" + (Self.teardownCauses.contains(v) || v.range(of: #"^posix_[0-9]{1,4}$"#, options: .regularExpression) != nil ? v : "other"))
                continue
            }
            fields.append(key + "=" + v)
        }
        let line = "diag \(k) " + fields.joined(separator: " ")
        return String(line.prefix(2400))
    }
    /// The teardown causes a phone names (DesktopModel.teardownCause, `mac_` + this host's codes).
    static let teardownCauses: Set<String> = Set<String>(["eof", "cancelled", "protocol", "ssh_host_key_unknown", "ssh_host_key_mismatch",
        "ssh_auth_failed", "ssh_protocol", "error_SSHFailure", "error_DesktopProtocolError", "error_URLError", "error_NWError",
        "error_ConnectionError", "error_ChannelError", "error_NIOConnectionError", "error_IOError",
        "mac_phone_silent"]).union(["desktop_unavailable", "desktop_not_running", "screen_recording_denied", "accessibility_denied",
        "window_not_found", "display_not_found", "capture_failed", "encoder_failed", "not_watching", "bad_request", "stopped_on_mac",
        "input_not_allowed", "input_target_lost", "app_not_found", "launch_failed", "fit_failed", "restore_failed", "mac_locked"].map { "mac_" + $0 })
    /// Build 103: a crash or hang report the phone sent before (older phones send theirs on every
    /// connect) is logged once per host process.
    private static let seenLock = NSLock()
    nonisolated(unsafe) private static var seenReports = Set<Int>()
    public static func firstTime(_ line: String) -> Bool {
        guard line.hasPrefix("diag crash") || line.hasPrefix("diag hang") else { return true }
        return seenLock.withLock {
            if seenReports.count > 512 { seenReports.removeAll() }
            return seenReports.insert(line.hashValue).inserted
        }
    }
    private static func code(_ s: String, _ limit: Int) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-")
        let c = String(s.prefix(limit).filter { allowed.contains($0) })
        return c.isEmpty ? nil : c
    }

    /// The message's type for the logs (`input:click`, `watch`): never a value from it.
    static func label(_ m: [String: Any]) -> String {
        let t = (m["t"] as? String).map { String($0.prefix(24).filter { $0.isLetter || $0 == "_" }) } ?? "?"
        guard t == "input", let k = m["kind"] as? String, ["click", "move", "down", "drag", "up", "scroll", "key"].contains(k) else { return t }
        return "input:" + k
    }

    /// Build 101 (P0-C): phone input that waited this long on the session queue is stale: it is
    /// dropped (and counted), never posted long after the finger did it. A release is never stale
    /// (a button is never left down); nor is anything that is not input.
    public static var staleInputMicros: UInt64 = 3_000_000
    static func isStale(_ m: [String: Any], waited: UInt64) -> Bool {
        guard waited > staleInputMicros else { return false }
        switch m["t"] as? String {
        case "input": return (m["kind"] as? String) != "up"
        case "text", "paste", "system": return true
        default: return false
        }
    }

    /// Build 101 (P0-C): a handler on the session queue for more than 5 s is logged once (its type
    /// and how long). Build 102 (P0-2): a heartbeat from another queue (every second a no-op goes
    /// through the session queue) catches any stall, not only a message's: the 12-08 03:01 hang was
    /// in other work (a VideoToolbox call), which build 101 did not see. The line names what the
    /// queue was doing: the message type, or the work's label (`began`, `refine`, `adapt`, …), or
    /// `unknown`.
    private var busyTimer: DispatchSourceTimer?
    private var busyReported: UInt64 = 0
    /// When the outstanding heartbeat was queued; nil once it ran.
    private var beatQueuedAt: UInt64?
    /// Non-message work on the session queue, for the stall line (the outermost label wins).
    private var doing: (kind: String, since: UInt64)?
    public static var stallSeconds: UInt64 = 5
    private func track(_ label: String) -> Bool {
        stateLock.withLock { () -> Bool in
            guard doing == nil else { return false }
            doing = (label, desktopHostMicros()); return true
        }
    }
    private func untrack(_ mine: Bool) { if mine { stateLock.withLock { doing = nil } } }

    private func startBusyWatch() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = desktopHostMicros()
            let (queued, b, d, reported) = self.stateLock.withLock { (self.beatQueuedAt, self.busy, self.doing, self.busyReported) }
            if let queued {
                let seconds = (now &- queued) / 1_000_000
                guard seconds >= Self.stallSeconds, reported != queued else { return }
                self.stateLock.withLock { self.busyReported = queued }
                let label = b?.kind ?? d?.kind ?? "unknown"
                self.service?.log("desktop: session busy \(label) \(seconds) s")
                return
            }
            self.stateLock.withLock { self.beatQueuedAt = now }
            self.queue.async { [weak self] in self?.stateLock.withLock { self?.beatQueuedAt = nil } }
        }
        timer.resume()
        stateLock.withLock { busyTimer = timer }
    }

    private func dispatch(_ m: [String: Any]) {
        guard !ended, !isRevoked else { return }
        if let t = m["t"] as? String, ["input", "text", "paste", "unlock"].contains(t) { service?.noteInput() }
        // Astra r6 #1/#3: input and copies are for the target the phone had asked for when it sent
        // them; another one is watched now (or that watch could not be carried out): not acted on.
        if let i = Self.intent(m), i != inputIntent, Self.dependsOnPrevious(m) || (m["t"] as? String) == "copy" {
            if (m["t"] as? String) == "copy" { gateGivenUp(m, reason: "superseded"); return }
            let kind = Self.label(m)
            noteInput(kind.hasPrefix("input:") ? String(kind.dropFirst(6)) : kind == "input" ? "other" : kind, posted: false, reason: "superseded")
            if (m["t"] as? String) == "text" { textDone(Self.textID(m), ok: false, reason: "superseded") }
            systemRefused(m)
            // Astra r7 #1: what came after it for the same target is not acted on either (a watch
            // of that target carried out later does not make an earlier Return valid).
            if (m["t"] as? String) == "text" || (m["t"] as? String) == "paste" || Self.isKeyPress(m) { markFailure(i) }
            return
        }
        switch m["t"] as? String {
        case "hello":
            if let codecs = m["codecs"] as? [String], !codecs.isEmpty { phoneCodecs = codecs }
            // Round 3 (R3-C, optional `accept`): a phone that reassembles video parts.
            if (m["accept"] as? [String])?.contains(Self.videoPartsAccept) == true { connection.acceptVideoParts() }
            // The same transition as a notification's (review 3 #1): a lock seen here stops the
            // watch too. A first hello's `ready` carries the state; a repeated one is told as usual.
            transition(to: env.macState(), announce: helloSeen)
            helloSeen = true
            let permissions = env.permissions()
            var features = Self.features
            var ready: [String: Any] = ["t": "ready", "v": DesktopWire.version, "permissions": permissions.json, "displays": displays(),
                                        "codecs": ["hevc", "h264"], "locked": macState.locked]
            // 远程解锁: advertised only with both grants; a host that could but lacks them says
            // which (`unlock_needs`), so the phone can tell the owner what to allow on the Mac.
            if env.lockScreen() != nil {
                let needs = (permissions.accessibility ? [] : ["accessibility"]) + (permissions.postEvents ? [] : ["post_events"])
                if needs.isEmpty { features.append("unlock") } else { ready["unlock_needs"] = needs }
            }
            if !env.offersAudio { features.removeAll { $0 == "audio" } }
            ready["features"] = features
            if let reason = macState.reason { ready["lock_reason"] = reason }
            send(ready)
            startWindowPush()
        case "list": publishWindows(force: true)
        case let t? where macState.locked && Self.refusedWhileLocked.contains(t):
            // Locked, at the login window, or the display asleep: nothing is captured, no input
            // taken (docs/DESKTOP.md §5); said at most once a second.
            lockedRefusal()
            timingReason = "locked"
            if t == "text" { textDone(Self.textID(m), ok: false, reason: "locked") }
            systemRefused(m)
            if t == "text" || t == "paste" || Self.isKeyPress(m) { markFailure(Self.intent(m)) }
            if t == "copy" { copyReply(m, ["t": "clipboard", "changed": false, "reason": "locked"]) }   // Astra r7 (P1): answered once
        case "thumbs": thumbs(m)
        case "watch": watch(m)
        case "unwatch": stopWatch(); if let i = Self.intent(m) { inputIntent = i }
        case "key_frame": needKeyFrame()
        case "input":
            // Astra r8 #1: every way a key is not posted is one place.
            keyPosted = false; keyRequeued = false
            input(m)
            if Self.isKeyPress(m), !keyPosted, !keyRequeued { markFailure(Self.intent(m)) }
        case "text": text(m)
        case "ping":
            send(["t": "pong", "n": m["n"] ?? 0, "host_us": desktopHostMicros()])
            // Astra b108 r1 #5: the press timings of a quiet period are logged on the heartbeat too.
            if let line = inputTimings.line(now: desktopHostMicros()) { service?.log(line) }
            pingsSeen += 1
            if pingsSeen == 1 { watchForSilence() }   // Codex b104 r1 #5: from the first ping
        case "diag": if let line = Self.diagLine(m), Self.firstTime(line) { service?.log("desktop: phone " + line) }
        case "apps": listQueue.async { self.apps() }
        case "icons": icons(m)
        case "launch": launch(m)
        case "close_window": closeWindow(m)
        case "quit_app": quitApp(m)
        case "fit": fit(m)
        case "restore": restore(m)
        case "paste": paste(m)
        case "copy": copy(m)
        case "open_settings": openSettings(m)
        case "quality": changeQuality(m)
        case "audio": audio(on: m["on"] as? Bool ?? false, asked: m["n"] as? Int)
        case "system": systemAction(m)
        case "unlock": unlock(m)
        default: break   // unknown `t`: ignored (§4)
        }
    }

    /// Astra r12 (P1 #3): a watch still to be carried out after its slow checks (the Mac unlocked as
    /// it is now, the stream open, still the phone's latest target); locked: the refusal is said.
    private func watchStillWanted(_ askedIntent: Int?) -> Bool {
        // Astra r17 (P1 #2): a lock seen here is applied at once (pixels blocked, thumbnails
        // cancelled, the watch stopped), not only refused.
        let state = env.macState()
        if state.locked { latchLock(); transition(to: state, announce: true); lockedRefusal(); return false }
        return eligible(askedIntent)
    }
    private func lockedRefusal() {
        let now = desktopHostMicros()
        if now - lastLockedError >= 1_000_000 { lastLockedError = now; error("mac_locked", "The Mac is locked.") }
    }

    private func displays() -> [[String: Any]] {
        env.displays().map { ["id": $0.id, "width": Int($0.frame.width), "height": Int($0.frame.height), "scale": $0.scale, "main": $0.main] }
    }

    // MARK: windows, icons, thumbnails

    private func startWindowPush() {
        listQueue.async {
            guard self.windowsTimer == nil else { return }
            self.publishWindowsNow(force: true)
            let timer = DispatchSource.makeTimerSource(queue: self.listQueue)
            let interval = self.pollInterval
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.publishWindowsNow(force: false) }
            timer.resume()
            self.windowsTimer = timer
        }
    }

    private func publishWindows(force: Bool) { listQueue.async { self.publishWindowsNow(force: force) } }

    /// Build 105 (J7 gate, tailscale, load ~70): the lists that follow a phone's close, quit or launch
    /// ran at the list queue's utility QoS and came 2.3 s after `closed` on a busy Mac (the card stays
    /// until the list drops it). They answer the owner's own action: userInitiated, the queue's
    /// once-a-second polls stay utility.
    private func publishWindowsSoon(after delay: Double) {
        listQueue.asyncAfter(deadline: .now() + delay, qos: DesktopQoS.control, flags: .enforceQoS) { self.publishWindowsNow(force: false) }
    }

    /// `windows` when the list changed (or asked for), then `icon` for apps not sent yet.
    private func publishWindowsNow(force: Bool) {
        guard !connection.isClosed else { windowsTimer?.cancel(); windowsTimer = nil; return }
        queue.async { self.checkMacState() }
        let list = env.windows()
        // Codex b105 r4 #1: each entry keeps its process's launch (the kernel's start time), so a pid
        // reused by another process is never the offered one. Read once when a pid first appears and
        // dropped when it leaves the list (not once a second per app); a launch that could not be read
        // is not kept (read again with the next list), and an entry without one is never acted on. The
        // action still checks the launch right before it acts; a mismatch drops the entry.
        let pids = Set(list.map(\.pid))
        launchOf = launchOf.filter { pids.contains($0.key) }
        for pid in pids where launchOf[pid] == nil { if let t = env.processStart(pid) { launchOf[pid] = t } }
        let launches = launchOf
        offeredLock.withLock {
            offered = Dictionary(list.map { ($0.id, Offer(info: $0, started: launches[$0.pid])) }, uniquingKeysWith: { a, _ in a })
        }
        let entries: [[String: Any]] = list.map { w in
            var o: [String: Any] = ["id": w.id, "app": w.app, "width": Int(w.frame.width), "height": Int(w.frame.height), "on_screen": w.onScreen]
            if let b = w.bundleID { o["bundle_id"] = b }
            if let t = w.title { o["title"] = t }
            if let m = w.minimized { o["minimized"] = m }
            return o
        }
        publishDialogs()
        let digest = (try? JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys])) ?? Data()
        guard force || digest != lastWindows else { return }
        lastWindows = digest
        send(["t": "windows", "windows": entries], replacing: "windows")
        sendIcons(list.compactMap(\.bundleID))
    }

    /// `icon` for each app not sent yet (list queue).
    private func sendIcons(_ bundles: [String]) {
        for bundle in bundles where !iconsSent.contains(bundle) {
            if let png = env.icon(bundleID: bundle),
               send(["t": "icon", "bundle_id": bundle, "png": png.base64EncodedString()], replacing: "icon:" + bundle, droppable: true) {
                iconsSent.insert(bundle)
            }
        }
    }

    private func thumbs(_ m: [String: Any]) {
        let ids = (m["ids"] as? [NSNumber] ?? []).prefix(64).map(\.uint32Value)
        let width = Self.int(m, "width", 16...640, default: 320)
        guard !ids.isEmpty else { return }
        let epoch = pixelLock.withLock { thumbEpoch }
        thumbTaskSerial += 1
        let serial = thumbTaskSerial
        // Review 4 (#1): asked by the environment right before each screenshot starts, after its
        // own awaits (the window enumeration): this batch not cancelled, the Mac not locked.
        let mayCapture: @Sendable () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled else { return false }
            guard self.pixelLock.withLock({ !self.pixelsBlocked && self.thumbEpoch == epoch }) else { return false }
            // Astra r17/r18 (P1): the live lock state right before a capture (seen locked: latched at once).
            if self.env.macState().locked { self.latchLock(); return false }
            return self.pixelLock.withLock { !self.pixelsBlocked && self.thumbEpoch == epoch }
        }
        let task = Task { [weak self] in
            defer { if let self { self.queue.async { self.thumbTasks[serial] = nil } } }
            var first = true
            for id in ids {
                guard let self, !self.connection.isClosed, mayCapture() else { return }
                guard let thumb = await self.env.thumbnail(window: id, width: width, mayCapture: mayCapture) else { continue }
                // Review 3 (#1): a picture that comes back after the Mac locked (taken before or
                // not) is dropped; checked and queued under the lock the lock transition takes.
                let queued = self.pixelLock.withLock { () -> Bool in
                    guard !self.pixelsBlocked, self.thumbEpoch == epoch, !Task.isCancelled else { return false }
                    self.send(["t": "thumb", "window_id": id, "jpeg": thumb.jpeg.base64EncodedString(), "width": thumb.width, "height": thumb.height],
                              replacing: "thumb:\(id)", droppable: true)
                    return true
                }
                if !queued { return }
                if first {
                    first = false
                    self.queue.async { [weak self] in
                        guard let self, !self.ended, self.helloSeen, self.target == nil, !self.macState.locked,
                              let service = self.service else { return }
                        DesktopEncoder.prepareForFirstWatch(service.encoderPrimer, preferHEVC: Self.prefersHEVC(self.phoneCodecs)) { [weak service] outcome in
                            service?.log("desktop: encoder warmup " + outcome)
                        }
                    }
                }
            }
        }
        thumbTasks[serial] = task
        // At most 16 batches at once: the oldest is cancelled, never just forgotten.
        while thumbTasks.count > 16, let oldest = thumbTasks.keys.min() { thumbTasks.removeValue(forKey: oldest)?.cancel() }
    }

    /// Review 3 (#10): a number from the phone, bounded before any arithmetic (non-numbers,
    /// booleans, infinities and NaN give the default).
    public static func int(_ m: [String: Any], _ key: String, _ range: ClosedRange<Int>, default d: Int) -> Int {
        guard let v = number(m, key) else { return d }
        return Int(max(Double(range.lowerBound), min(Double(range.upperBound), v.rounded(.towardZero))))
    }
    /// A finite JSON number, nil otherwise. Review 4 (#3): a JSON `true` / `false` is a CFBoolean;
    /// `is Bool` would also match a bridged numeric 0 or 1, so the type is what tells them apart.
    public static func number(_ m: [String: Any], _ key: String) -> Double? {
        guard let n = m[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let v = n.doubleValue
        return v.isFinite ? v : nil
    }
    /// The largest box a phone may ask for, per side (pixels).
    static let maxBox = 16384

    // MARK: watch

    /// `reapply`: the same watch again (a fit, a restore, a quality step): the window is not
    /// raised or activated again (B6, build 97).
    private func watch(_ m: [String: Any], reapply: Bool = false) {
        // Build 102 (e2e switch-hang): the hang count is per watch the phone asked for; a re-apply
        // (a new encoder, a resize, the unlock) keeps it.
        if !reapply { encoderHangs = 0 }
        // Astra r6 #1: the phone's watch of another target that cannot be carried out leaves no
        // target for its input: what it sends next for that target is never acted on in the
        // previous one (a held button there is let go).
        let askedIntent = reapply ? nil : Self.intent(m)
        var carriedOut = false
        defer {
            if let i = askedIntent, !carriedOut, i != inputIntent {
                inputIntent = -1; releaseHeld()
                // Astra r7 (P1): nor does motion merged for the previous target go out after it.
                pendingMove = nil; pendingScroll = nil; activating = nil; motionRect = nil
                stateLock.withLock { remoteLive = nil }
            }
        }
        // Bounded before any arithmetic (review 3 #10).
        var askedBox = (Self.int(m, "width", 16...Self.maxBox, default: 1179), Self.int(m, "height", 16...Self.maxBox, default: 2556))
        var askedFPS = Self.int(m, "fps", 1...60, default: 30)
        let bitrate = m["bitrate"] == nil ? nil : Self.int(m, "bitrate", 100_000...100_000_000, default: 4_000_000)
        let next: DesktopTarget
        // `raise` (P2): absent or true = the P1 policy (un-minimize, activate, raise; events
        // through the system stream). false = 不抢前台: only un-minimized, events to the window's
        // process, except apps that take events in front only (activated when input comes).
        let raise = m["raise"] as? Bool
        if let id = (m["window_id"] as? NSNumber)?.uint32Value {
            guard let info = env.window(id) else { error("window_not_found", "No such window."); return }
            // Asked on every watch, a switch on the live capture included (review 2 B2).
            guard env.allowsWatch(.window(id), window: info) else { error("window_not_found", "This window may not be watched here."); return }
            guard watchStillWanted(askedIntent) else { return }
            next = .window(id)
            // P0-1 (build 99): a window coming back from the Dock (or another Space) animates; its
            // frame read mid-animation made a 42 × 30 capture. The capture waits for it to settle.
            // The Mac's window list does not say minimized (only AX does): every off-screen window
            // (minimized, or on another Space) is waited for, briefly when it stays off screen.
            settleNext = info.minimized == true || !info.onScreen
            if raise == false {
                if info.minimized == true || !info.onScreen { env.unminimize(info); guard watchStillWanted(askedIntent) else { return } }
                delivery = env.needsFront(info) ? .hid : .pid
            } else {
                // The watch's generation first (an activation still queued for the old one is
                // cancelled by it), then the raise, under the focus lock (review r2 B1).
                // Astra r10 (P1): still wanted once the lock is ours (a disconnect or a newer target meanwhile).
                if !reapply { generation += 1; let env = self.env; _ = lockedUnlessRevoked { if self.deliverable(), self.eligible(askedIntent) { env.bringForward(info) } } }
                // Astra r12 (P1 #3): no capture for a watch that stopped being wanted (locked meanwhile).
                guard watchStillWanted(askedIntent) else { return }
                delivery = .hid
            }
            // Reapply / same-window watch keeps its layout. After a real stop
            // (e.g. lock), retry our failed restore even for the next target.
            restoreFitted(except: reapply || target == next ? id : nil)
        } else if let id = (m["display_id"] as? NSNumber)?.uint32Value {
            guard env.displays().contains(where: { $0.id == id }) else { error("display_not_found", "No such display."); return }
            guard env.allowsWatch(.display(id), window: nil) else { error("display_not_found", "This display may not be watched here."); return }
            guard watchStillWanted(askedIntent) else { return }
            next = .display(id)
            settleNext = false
            delivery = .hid
            restoreFitted(except: nil)
        } else { error("bad_request", "watch needs window_id or display_id"); return }
        // A fresh FPS ceiling (including a switch back to the default)
        // must also reset the controller for an unchanged window and mode.
        if adaptiveTarget != next || (m["quality"] as? String) != (request["quality"] as? String)
            || adaptive?.maxFPS != askedFPS { adaptive = nil }
        request = m
        // A capture without in-place FPS changes is restarted for every
        // step. Start it at that same ramp step, or publishStream will
        // immediately request the same restart in a loop.
        noteBusy(service?.terminalActivity.isBusy ?? false)
        func pacedFPS(_ fps: Int) -> Int { effective(.init(bitrate: 0, fps: fps, scale: 1)).fps }
        // 画质自适应 from the first picture (review 2 B11): the capture starts at the current step's
        // scale and frame rate (the mode's first step for a new watch), not the phone's full box.
        if bitrate == nil, let mode = (m["quality"] as? String).flatMap(DesktopQualityMode.init(rawValue:)) {
            let step = adaptive.map { ($0.step.fps, $0.step.scale) } ?? DesktopAdaptive.first(mode)
            askedBox = (max(16, Int(Double(askedBox.0) * step.1)), max(16, Int(Double(askedBox.1) * step.1)))
            askedFPS = min(askedFPS, step.0)
            fixedFPS = nil
            // Build 104 (P0-B): a terminal already busy caps the capture from the start (the
            // adaptive timer only acts on a change; it lifts the cap when the terminal calms).
            askedFPS = pacedFPS(askedFPS)
            applied = (askedFPS, step.1)
        } else {
            // Codex b104 r1 #3: a fixed-rate watch (its own bitrate, or no quality: an older phone)
            // is held back for the terminal too; its own frame rate comes back when it calms.
            adaptive = nil
            fixedFPS = askedFPS
            askedFPS = pacedFPS(askedFPS)
            applied = (askedFPS, 1)
        }
        if case .window(let id) = next { stateLock.withLock { watchedID = id } } else { stateLock.withLock { watchedID = nil } }
        // Astra r5 #6, r6 #7: a new watch (the same window reopened included) is told afresh; its
        // `stream` and `focus` observations carry the phone's own number for it (`req`), so a
        // phone never takes an earlier watch's for its latest.
        let newWatch = !reapply || next != target
        let req = Self.wholeNumber(m["req"])
        focusWatch(next, reset: newWatch, req: req)

        // A press held on the previous target is released there (review 4 #4); a re-applied watch of
        // the same target (a fit, a quality step) keeps a drag under way.
        if next != target { inputEpoch += 1; releaseHeld(); restoreMine() }
        generation += 1
        let token = generation
        streamEpoch = (token, req)
        snapshotTask?.cancel(); snapshotTask = nil
        if next != target { refined = false; refinedAt = 0; refineAfter = 400_000 }   // 0.28.0: another picture's pauses
        target = next
        service?.encoderPrimer.beganWatch()
        carriedOut = true
        if let askedIntent { inputIntent = askedIntent }
        targetRect = nil; lastCursor = nil; motionRect = nil
        cursorAsking = nil
        if newWatch { cursorPicture = nil }
        connection.discardQueued { $0 == "cursor" }
        pendingMove = nil; pendingScroll = nil; activating = nil
        settleTimer?.cancel(); settleTimer = nil
        // Nothing of the previous target goes out from here on (review M6), nor is a picture of it
        // kept or encoded for this one (review 2 B1).
        let now = desktopHostMicros()
        let sinceUnlock = unlockedAt.flatMap { now - $0 < 30_000_000 ? now - $0 : nil }
        frameLock.lock()
        liveEncoder = nil; lastPixels = nil; unsent = false; videoEpoch = nil; acceptTarget = next; takenAt = 0
        pendingMarks = []   // Astra b108 r1 #7: another watch's first picture never answers a press on this one
        if !reapply { timeline = Timeline(epoch: nil, asked: now, sinceUnlock: sinceUnlock) }
        frameLock.unlock()
        connection.beginVideoEpoch(nil)
        // A2 (build 97): the first watch after an unlock activates the window once, off this
        // queue and bounded; the pointer moves that come meanwhile wait for it.
        if !reapply, sinceUnlock != nil, delivery == .hid, case .window(let id) = next, let info = env.window(id) {
            unlockedAt = nil
            if let askedIntent { motionIntent = askedIntent }   // this watch's own activation
            startActivation(info, at: CGPoint(x: info.frame.midX, y: info.frame.midY))
        }

        let (box, fps) = (askedBox, askedFPS)
        if let current = source, case let stuck = lane(current).stuckMicros, stuck >= Self.laneStuckMicros {
            // Build 102 (P0-2): the live capture is stuck in an earlier change: a new one.
            service?.log("desktop: capture change stuck \(stuck / 1000) ms; the watch starts a new capture")
            stopSource()
            startSource(next, box: box, fps: fps, bitrate: bitrate, token: token, deadline: true)
        } else if let current = source {
            // Switch on the live stream: the same capture, another filter (§4.2), after every
            // change queued before it; skipped when a newer watch came meanwhile.
            let settle = settleNext, env = self.env
            chain(current) { [weak self] in
                guard let self, self.isCurrent(token) else { return }
                if settle, case .window(let id) = next { await Self.settle(env, id) { self.isCurrent(token) } }
                guard self.liveCurrent(token) else { return }
                do {
                    let switched = try await current.retarget(next, boxWidth: box.0, boxHeight: box.1, fps: fps,
                                                              proceed: { [weak self] in self?.liveCurrent(token) ?? false })
                    self.queue.async {
                        guard token == self.generation, self.source === current else { return }
                        if switched { self.began(current, next, fps: fps, bitrate: bitrate, token: token) }
                        else { self.stopSource(); self.startSource(next, box: box, fps: fps, bitrate: bitrate, token: token) }
                    }
                } catch DesktopCaptureError.cancelled {
                    return   // no longer wanted when ready: the lock / unwatch that cancelled it stops the watch
                } catch {
                    // (Not of a capture replaced meanwhile under the same watch.)
                    self.queue.async { guard token == self.generation, self.source === current else { return }; self.failed(error) }
                }
            }
            armCaptureDeadline(token, current, next, box: box, fps: fps, bitrate: bitrate)
        } else {
            startSource(next, box: box, fps: fps, bitrate: bitrate, token: token)
        }
    }

    /// Codex b102 r2 #1: a retarget queued on an idle lane that then hangs would leave the picture
    /// frozen (the phone already shows one, the encoder watchdog has no encoder): if this watch has
    /// not begun once the change ran `laneStuckMicros`, the same watch gets a new capture (once).
    private var begunToken = -1
    /// The watch the current capture was made for (a later one took it over by a switch).
    private var startedFor = -1
    private var startRetried = -1
    private func armCaptureDeadline(_ token: Int, _ current: DesktopFrameSource, _ next: DesktopTarget, box: (Int, Int), fps: Int, bitrate: Int?) {
        let after = Int(Self.laneStuckMicros / 1000) + 100
        queue.asyncAfter(deadline: .now() + .milliseconds(after)) { [weak self] in
            guard let self, token == self.generation, !self.ended, self.begunToken != token, self.source === current else { return }
            let stuck = self.lane(current).stuckMicros
            guard stuck >= Self.laneStuckMicros else {
                // Still queued behind or just started: look again once it had its time.
                if stuck > 0 { self.armCaptureDeadline(token, current, next, box: box, fps: fps, bitrate: bitrate) }
                return
            }
            self.service?.log("desktop: capture change stuck \(stuck / 1000) ms; the watch starts a new capture")
            self.stopSource()
            self.startSource(next, box: box, fps: fps, bitrate: bitrate, token: token, deadline: true)
        }
    }

    /// Codex b103 r1 #6: a replacement capture whose start hangs too (the capture service stalled)
    /// never throws, so nothing else would end the frozen picture: once its start ran the settle
    /// time plus `laneStuckMicros`, the watch ends with `capture_failed` (the phone says so; a tap
    /// watches again).
    private func armStartDeadline(_ token: Int, _ source: DesktopFrameSource) {
        let limit = Self.laneStuckMicros &+ UInt64(Self.settleSeconds * 1_000_000)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(limit / 1000) + 100)) { [weak self] in
            guard let self, token == self.generation, !self.ended, self.begunToken != token, self.source === source else { return }
            let stuck = self.lane(source).stuckMicros
            guard stuck >= limit else {
                if stuck > 0 { self.armStartDeadline(token, source) }
                return
            }
            self.service?.log("desktop: capture start stuck \(stuck / 1000) ms; the watch ends")
            self.failed(NSError(domain: "kitestring.desktop.capture", code: -2))
        }
    }

    private func startSource(_ next: DesktopTarget, box: (Int, Int), fps: Int, bitrate: Int?, token: Int, deadline: Bool = false) {
        guard let source = env.makeSource(target: next, boxWidth: box.0, boxHeight: box.1, fps: fps) else {
            // The one teardown of a watch (review 3 #7): a replacement source that cannot start
            // also releases the display-awake hold, the encoder and the timers of the old one.
            stopWatch()
            error("screen_recording_denied", "Screen Recording is not allowed for Kitestring on this Mac.", refused: true); return
        }
        self.source = source
        startedFor = token
        // Frames that come before the encoder exists are kept (the last one), not lost: a static
        // window may send no other for a long time.
        let mine = ObjectIdentifier(source)
        frameLock.withLock { frameSource = mine }
        source.onFrame = { [weak self] pixels, micros, label in
            guard let self else { return }
            // Astra r9 (P1): a revoked session takes no more pictures (its teardown may still wait
            // for the session queue).
            guard !self.isRevoked else { return }
            self.frameLock.lock()
            // Only pictures of the target being watched now (review 2 B1).
            guard label == self.acceptTarget, !self.frameSealed, !self.frameClosed, self.frameSource == mine, micros >= self.takenAt else { self.frameLock.unlock(); return }
            self.lastPixels = pixels
            self.takenAt = micros
            self.lastMicros = micros
            self.lastFrameAt = desktopHostMicros()
            self.unsentAt = self.lastFrameAt
            self.stillReencodes = 0
            if micros <= self.lastFrameAt { self.connection.timings.add(.capture, self.lastFrameAt &- micros) }
            self.frameSeq &+= 1
            self.captures += 1
            if self.unsent, self.liveEncoder != nil {
                self.counters.skipped += 1
                // Skipped because the phone has not taken the earlier ones: evidence for 画质自适应
                // only as a sustained share of the captures (build 112; review r1 B6 read each one
                // as a drop); a skip behind the encoder alone is not.
                if !self.connection.videoReady { self.starveSkips += 1 }
            }
            self.unsent = true
            if self.timeline != nil, self.timeline?.capture == nil { self.timeline?.capture = self.lastFrameAt }
            // Build 108 (R2-A): the first new picture captured after a numbered press was posted.
            let marked = self.takeMarksLocked(micros)
            let front = self.frontLocked(taken: micros, ts: micros)
            self.frameLock.unlock()
            if let front { self.send(front) }
            for tid in marked { self.send(["t": "input_frame", "tid": tid, "ts": micros]) }
            self.pump()
        }
        // Whatever watch the source serves by then (a live retarget keeps the source): its stop
        // ends that watch (review 2, M10).
        source.onStopped = { [weak self, weak source] error in
            guard let self else { return }
            self.queue.async {
                guard let source, self.source === source, self.target != nil else { return }
                // The start of an earlier target failed while the switch to this one waits for its
                // turn: the switch finds no stream and makes a capture of its own.
                if let late = error as? DesktopLateStart {
                    if self.startedFor != self.generation, self.begunToken != self.generation { return }
                    self.failed(late.error); return
                }
                self.failed(error)
            }
        }
        let settle = settleNext, env = self.env
        chain(source) { [weak self] in
            // A watch that is no longer current never starts (its stop, queued behind, is a no-op).
            guard let self, self.isCurrent(token) else { return }
            if settle, case .window(let id) = next { await Self.settle(env, id) { self.isCurrent(token) } }
            guard self.liveCurrent(token) else { return }
            do { try await source.start(proceed: { [weak self] in self?.liveCurrent(token) ?? false }) }
            catch DesktopCaptureError.cancelled { return }   // Astra r14: no retry for a watch no longer wanted
            catch {
                self.queue.async {
                    guard token == self.generation else { return }
                    // Build 102 (journeys J4): a capture that fails to start (not a missing window)
                    // is tried once more with a new capture after 300 ms before the watch fails.
                    var missing = false
                    if case DesktopCaptureError.notFound = error { missing = true }
                    if !missing, self.startRetried != token, self.source === source {
                        self.startRetried = token
                        self.service?.log("desktop: capture start failed (\((error as NSError).code)); one more try")
                        self.stopSource()
                        self.queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                            guard let self, token == self.generation, !self.ended, self.source == nil else { return }
                            self.startSource(next, box: box, fps: fps, bitrate: bitrate, token: token, deadline: true)
                        }
                        return
                    }
                    self.failed(error)
                }
                return
            }
            self.queue.async {
                guard token == self.generation, self.source === source else { return }
                self.began(source, next, fps: fps, bitrate: bitrate, token: token)
            }
        }
        if deadline { armStartDeadline(token, source) }
        // Codex b103 r2 #5: every new capture (a fresh watch, a retarget that could not switch, a
        // replacement) that has not begun `startDeadlineSeconds` after it was made ends the watch,
        // whether its start is running or still queued.
        let limit = Self.startDeadlineSeconds
        queue.asyncAfter(deadline: .now() + limit) { [weak self, weak source] in
            guard let self, let source, token == self.generation, !self.ended, self.begunToken != token, self.source === source else { return }
            self.service?.log("desktop: capture start took over \(Int(limit * 1000)) ms; the watch ends")
            self.failed(NSError(domain: "kitestring.desktop.capture", code: -3))
        }
    }
    /// Generous: a fresh capture's settle (≤ 1 s) and a slow first ScreenCaptureKit start fit.
    public static var startDeadlineSeconds: Double = 6

    /// P0-1 (build 99): the watch's window was off screen (minimized: it comes back from the Dock,
    /// animated); the capture waits until it is back and its frame holds still (two reads 60 ms
    /// apart agree, on screen, not minimized), at most `settleSeconds`. One that stays off screen
    /// (another Space, with `raise: false`) is waited for `offScreenSeconds` only.
    private var settleNext = false
    public static var settleSeconds: Double = 1
    public static var offScreenSeconds: Double = 0.3
    static func settle(_ env: DesktopEnvironment, _ id: CGWindowID, current: () -> Bool) async {
        let start = desktopHostMicros()
        let deadline = start &+ UInt64(settleSeconds * 1_000_000)
        var last: CGRect?
        while desktopHostMicros() < deadline, current() {
            let info = env.window(id)
            if let info, info.onScreen, info.minimized != true, info.frame.width > 0, info.frame == last { return }
            if let info, !info.onScreen, desktopHostMicros() &- start >= UInt64(offScreenSeconds * 1_000_000) { return }
            last = info?.frame
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    /// P0-1 (build 99): while a window is watched, the capture follows its size. A size that differs
    /// from the capture's by more than a few pixels and holds for two checks (~0.3 s apart) re-applies
    /// the watch: the capture's new size, a new encoder, a new `stream`, a key frame. A size the
    /// capture could not take (it came back the same) is not asked again until the window changes.
    private var followTick = 0
    /// The watch whose capture has begun (only its source's size is compared, never the previous
    /// target's source during a switch).
    private var followBegun: Int?
    private var followSeen: (Int, Int)?
    private var followAsked: (Int, Int)?
    public static var followEveryTicks = 10
    private func followSize() {
        followTick += 1
        guard followTick % Self.followEveryTicks == 0 else { return }
        guard followBegun == generation, case .window(let id)? = target, let source, encoder != nil, let info = env.window(id), info.onScreen,
              info.frame.width >= 1, info.frame.height >= 1 else { followSeen = nil; return }
        let box = (max(16, Int(Double(Self.int(request, "width", 16...Self.maxBox, default: 1179)) * applied.scale)),
                   max(16, Int(Double(Self.int(request, "height", 16...Self.maxBox, default: 2556)) * applied.scale)))
        let scale = source.scale > 0 ? source.scale : 1
        let want = desktopFit(width: info.frame.width * scale, height: info.frame.height * scale, boxWidth: box.0, boxHeight: box.1)
        let have = source.pixelSize
        guard abs(want.0 - have.width) > 8 || abs(want.1 - have.height) > 8 else { followSeen = nil; followAsked = nil; return }
        guard let seen = followSeen, seen == want else { followSeen = want; return }
        guard followAsked.map({ $0 != want }) ?? true else { return }
        followAsked = want; followSeen = nil
        service?.log("desktop: window size changed, capture \(have.width)x\(have.height) -> \(want.0)x\(want.1)")
        watch(request, reapply: true)
    }

    private func failed(_ error: Error) {
        let code: String
        if case DesktopCaptureError.notFound(let c) = error { code = c } else { code = "capture_failed" }
        stopWatch()
        self.error(code, "Capture could not start (\((error as NSError).domain) \((error as NSError).code)).",
                   refused: code == "capture_failed" && DesktopCaptureDenial.isDenial(error))
    }

    /// The source delivers frames for `next`: an encoder of its size (the old one when the size is
    /// the same), `stream`, then a key frame.
    private func began(_ source: DesktopFrameSource, _ next: DesktopTarget, fps: Int, bitrate requested: Int?, token: Int) {
        guard token == generation, begunToken != token, self.source === source,
              !ended, !isClosed, !macState.locked, !frameLock.withLock({ frameSealed || frameClosed }) else { return }
        begunToken = token
        let tracked = track("began"); defer { untrack(tracked) }
        followBegun = token
        let (w, h) = source.pixelSize
        guard (1...65535).contains(w), (1...65535).contains(h) else {
            stopWatch(); error("encoder_failed", "Invalid capture size."); return
        }
        var bitrate = requested ?? max(1_500_000, min(12_000_000, w * h * fps / 10))
        let mode = (request["quality"] as? String).flatMap(DesktopQualityMode.init(rawValue:))
        if requested == nil, let mode {
            if adaptive == nil || adaptiveTarget != next {
                adaptive = DesktopAdaptive(mode: mode, pixels: fullPixels(source, next, scaled: w * h), maxFPS: max(fps, Self.int(request, "fps", 1...60, default: 30)),
                                           now: desktopHostMicros(), dropped: connection.videoDropped + frameLock.withLock { pressure },
                                           skipped: frameLock.withLock { starveSkips }, captured: frameLock.withLock { captures })
                adaptiveTarget = next
            }
            noteBusy(service?.terminalActivity.isBusy ?? false)
            bitrate = effective(adaptive!.step).bitrate
            fixedStep = nil
        } else {
            let wanted = fixedFPS ?? fps
            let step = DesktopAdaptive.Step(bitrate: requested ?? max(1_500_000, min(12_000_000, w * h * wanted / 10)), fps: wanted, scale: 1)
            fixedStep = step
            noteBusy(service?.terminalActivity.isBusy ?? false)
            bitrate = effective(step).bitrate
        }
        reconcileBusy = true
        pace(bitrate)
        let plan = VideoPlan(token: token, source: ObjectIdentifier(source), next: next, width: w, height: h,
                             fps: fps, bitrate: bitrate, mode: mode)
        if let old = encoder, Int(old.width) == w, Int(old.height) == h, watchFPS == fps {
            publishStream(old, source: source, plan: plan)
            return
        }
        encoder?.invalidate()
        encoder = nil
        frameLock.withLock { refining = false; refiner = nil }
        // The phone gives a responsive host 8 s for its first picture.
        // Reserve time for delivery. Alternating queue and driver waits
        // must not multiply the normal 4 × 1.2 s retry budget.
        queue.asyncAfter(deadline: .now() + 4.8) { [weak self] in
            guard let self, self.pending(plan) else { return }
            self.stopWatch()
            self.error("encoder_failed", "The Mac's video encoder stopped answering.")
        }
        startEncoder(plan)
    }

    private struct VideoPlan: Sendable {
        let token: Int
        let source: ObjectIdentifier
        let next: DesktopTarget
        let width, height, fps, bitrate: Int
        let mode: DesktopQualityMode?
    }

    /// There is just one requested stream. When an attempt is slow, its
    /// replacement races it. Only the first usable encoder for the current
    /// capture may publish a stream. All other answers are disposed.
    private final class Opening: @unchecked Sendable {
        let plan: VideoPlan
        let timeout: Double
        let preferFallback: Bool
        var submitted = false   // session queue only
        init(_ plan: VideoPlan, timeout: Double, preferFallback: Bool) {
            self.plan = plan; self.timeout = timeout; self.preferFallback = preferFallback
        }
    }
    private var opening: Opening?
    private var encodersStarting = 0

    private func pending(_ plan: VideoPlan) -> Bool {
        opening?.plan.token == plan.token && generation == plan.token && source.map(ObjectIdentifier.init) == plan.source &&
            target == plan.next && !ended && !isClosed && !macState.locked && !frameLock.withLock { frameSealed || frameClosed }
    }

    private func startEncoder(_ plan: VideoPlan, preferFallback: Bool = false) {
        let job = Opening(plan, timeout: Double(Self.encoderHangMicros) / 1_000_000, preferFallback: preferFallback)
        opening = job
        armEncoderDeadline(job, submitted: false)
        submitEncoder(job)
    }

    private func armEncoderDeadline(_ job: Opening, submitted: Bool) {
        // Slot contention and driver latency have separate budgets. Neither
        // waiting in the pool nor a session timeout changes codec preference.
        queue.asyncAfter(deadline: .now() + job.timeout) { [weak self, weak job] in
            guard let self, let job, self.opening === job, job.submitted == submitted, self.pending(job.plan) else { return }
            self.encoderHangs += 1
            self.service?.log("desktop: encoder start timed out, attempt \(self.encoderHangs), submitted=\(submitted)")
            guard self.encoderHangs <= Self.maxEncoderHangs else {
                self.stopWatch()
                self.error("encoder_failed", "The Mac's video encoder stopped answering.")
                return
            }
            self.startEncoder(job.plan, preferFallback: submitted || job.preferFallback)
        }
    }

    private func submitEncoder(_ job: Opening) {
        let p = job.plan
        guard opening === job, pending(p), !job.submitted else { return }
        let pool = service?.encoderStarts ?? DesktopEncoderStarts.shared
        let acceptsAVC = phoneCodecs.contains("h264")
        let hevc = !(job.preferFallback && acceptsAVC) && Self.prefersHEVC(phoneCodecs)
        job.submitted = pool.begin(hevc: hevc, acceptsAVC: acceptsAVC, timeout: job.timeout) { [weak self] preferHEVC in
            guard self?.isCurrent(p.token) == true, self?.isClosed == false else { return nil }
            // A stalled call holds only the plan, never a capture, a
            // connection or the session itself.
            return try? DesktopEncoder(width: Int32(p.width), height: Int32(p.height), fps: p.fps,
                                       bitrate: p.bitrate, preferHEVC: preferHEVC)
        } finish: { [weak self] made in
            guard self?.liveCurrent(p.token) == true else { made?.invalidate(); return }
            self?.queue.async { [weak self] in
                guard let self, self.pending(p), let source = self.source else { made?.invalidate(); return }
                self.encodersStarting -= 1
                guard let made else {
                    // An older, slow creation may still produce the first
                    // usable encoder. Its deadline is already bounded.
                    if self.encodersStarting == 0 && self.opening?.submitted == true {
                        self.stopWatch(); self.error("encoder_failed", "No video encoder.")
                    }
                    return
                }
                self.opening = nil
                self.encodersStarting = 0
                self.configure(made, plan: p)
                self.publishStream(made, source: source, plan: p)
            }
        }
        if job.submitted {
            encodersStarting += 1
            armEncoderDeadline(job, submitted: true)
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self, weak job] in
                if let job { self?.submitEncoder(job) }
            }
        }
    }

    private func configure(_ made: DesktopEncoder, plan: VideoPlan) {
        let (w, h, fps) = (plan.width, plan.height, plan.fps)
        made.onUnit = { [weak self] unit, key, _, epoch in
            guard let self else { return }
            // A unit of an earlier watch (in flight in VideoToolbox across a switch) is refused.
            if self.connection.offerVideo(unit, key: key, epoch: epoch) {
                self.frameLock.lock()
                self.stats.units += 1; self.stats.bytes += unit.count; if key { self.stats.keys += 1 }
                if key, self.timeline?.epoch == epoch, self.timeline?.key == nil { self.timeline?.key = desktopHostMicros() }
                if key, self.keyAskedAt != 0 { self.connection.timings.add(.key, desktopHostMicros() &- self.keyAskedAt); self.keyAskedAt = 0 }
                self.frameLock.unlock()
            }
            self.logStats()
        }
        // A4 (build 97): a failed encode re-arms the key frame (in the encoder) and is counted.
        made.onFailure = { [weak self] status in
            guard let self else { return }
            let first = self.frameLock.withLock { () -> Bool in self.counters.failures += 1; return self.counters.failures == 1 }
            if first { self.service?.log("desktop: encode failed (OSStatus \(status)); key frame asked again") }
        }
        made.onSettled = { [weak self, weak made] in
            guard let self else { return }
            // A refinement keeps its slot until it restored the bitrate (it gives it back itself).
            let refining = self.frameLock.withLock { () -> Bool in
                if self.refining { return true }
                if let made, self.slot === made { self.slot = nil }
                return false
            }
            if !refining { self.pump() }
        }
        made.onRefused = { [weak self] entry in self?.service?.log("desktop: encoder property not taken: \(entry)") }
        let timings = connection.timings
        made.onEncoded = { micros, _ in timings.add(.encode, micros) }
        service?.log("desktop: encoder \(made.codec.name) \(w)x\(h) \(fps) fps; properties not taken: \(made.refusedProperties.isEmpty ? "none" : made.refusedProperties.joined(separator: ","))")
    }

    private func publishStream(_ enc: DesktopEncoder, source: DesktopFrameSource, plan: VideoPlan) {
        let (w, h) = (plan.width, plan.height)
        let (next, token, mode) = (plan.next, plan.token, plan.mode)
        // A busy-terminal transition may have arrived during creation.
        // Reconcile before announcing the stream or admitting the first unit.
        noteBusy(service?.terminalActivity.isBusy ?? false)
        let tuned = (adaptive?.step ?? fixedStep).map(effective)
        let fps = min(plan.fps, tuned?.fps ?? plan.fps), bitrate = tuned?.bitrate ?? plan.bitrate
        reconcileBusy = true
        encoder = enc
        if fps != applied.fps { apply(.init(bitrate: bitrate, fps: fps, scale: applied.scale)) }
        pace(bitrate)
        if enc.bitrate != bitrate { enc.setBitrate(bitrate) }
        watchFPS = fps
        connection.videoFPS = fps
        var stream: [String: Any] = ["t": "stream", "width": w, "height": h, "codec": enc.codec.name, "fps": fps, "bitrate": bitrate,
                                     "scale": source.scale]
        switch next {
        case .window(let id): stream["window_id"] = id
        case .display(let id): stream["display_id"] = id
        }
        if !(source is SCKFrameSource) { stream["source"] = "dev_render" }
        if case .window = next { stream["delivery"] = delivery == .pid ? "pid" : "front" }
        // Build 107 (R1-B): a remote-desktop client's window (keys as real key presses, focus unknown).
        if case .window(let id) = next, let info = env.window(id) {
            if env.isRemoteClient(info) { stream["remote_client"] = true }
            stream["layout_original"] = frames.restorable(id, pid: info.pid, by: owner)
        }
        if let mode { stream["quality"] = mode.rawValue }
        if let e = streamEpoch, e.token == token, let req = e.req { stream["req"] = req }
        // `stream` first, then this watch's video only (review M6, review 2 B1).
        send(stream)
        frameLock.lock()
        // Locked since this capture came up: nothing opens; the lock's own turn on this queue ends the watch.
        guard !frameSealed, !frameClosed else { frameLock.unlock(); return }
        connection.beginVideoEpoch(token)
        liveEncoder = enc
        videoEpoch = token
        // Kept only when labelled with this target (`acceptTarget`): never the previous one's.
        let early = acceptTarget == next ? lastPixels : nil
        if let early, CVPixelBufferGetWidth(early) == w, CVPixelBufferGetHeight(early) == h { unsent = true } else { unsent = false }
        let hasEarly = unsent
        if timeline != nil, timeline?.epoch == nil { timeline?.epoch = token; timeline?.began = desktopHostMicros() }
        frameLock.unlock()
        enc.requestKeyFrame()
        if hasEarly { pump() } else { needKeyFrame() }
        bridgeSerial += 1   // the watch holds the display awake from here (A5)
        if !activityHeld { activityHeld = true; service?.terminalActivity.retain() }
        service?.setWatching(self, true)
        startCursor()
        startAdaptive()
        startFocus()
        startSettle(token)
        startHangWatch(token)
    }

    /// Build 102 (P0-2): a picture handed to the encoder that has not come back in this long means
    /// the encoder hung (the hardware HEVC encoder held one for 120 s on the owner's Mac). The
    /// encoder is dropped (it finishes on its own queue, whenever) and the watch re-applied with a
    /// new one, H.264 from then on; after `maxEncoderHangs` in one watch (counted from the phone's
    /// `watch`) the watch ends with `error{encoder_failed}`.
    /// The phone's first choice, unless HEVC hung on this Mac and the phone also takes H.264.
    static func prefersHEVC(_ codecs: [String]) -> Bool {
        guard codecs.first(where: { $0 == "hevc" || $0 == "h264" }) == "hevc" else { return false }
        return !(DesktopEncoder.avoidHEVC && codecs.contains("h264"))
    }
    /// 1.2 s (build 102 journeys: 2 s made the recovery 3.2 s on the bad link, over its 3 s bar).
    /// A normal encode takes milliseconds; the only cost of a false alarm is a new key frame (and
    /// H.264 from then on if it was HEVC).
    public static var encoderHangMicros: UInt64 = 1_200_000
    public static var maxEncoderHangs = 3
    private var encoderHangs = 0
    private var hangTimer: DispatchSourceTimer?
    private func startHangWatch(_ token: Int) {
        hangTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.checkEncoderHang(token) }
        timer.resume()
        hangTimer = timer
    }

    private func checkEncoderHang(_ token: Int) {
        let tracked = track("encoder_check"); defer { untrack(tracked) }
        guard token == generation, let enc = encoder, !ended else { return }
        let stuck = enc.stuckMicros()
        guard stuck >= Self.encoderHangMicros else { return }
        encoderHangs += 1
        if enc.codec == .hevc { DesktopEncoder.avoidHEVC = true }
        service?.log("desktop: encoder hung (\(enc.codec.name) \(enc.width)x\(enc.height), a picture waited \(stuck / 1000) ms); "
                     + (encoderHangs > Self.maxEncoderHangs ? "the watch ends" : "a new encoder (\(Self.prefersHEVC(phoneCodecs) ? "hevc" : "h264"))"))
        frameLock.withLock {
            if liveEncoder === enc { liveEncoder = nil }
            if slot === enc { slot = nil }
            if refiner == ObjectIdentifier(enc) { refining = false; refiner = nil }
        }
        enc.invalidate(); encoder = nil
        guard encoderHangs <= Self.maxEncoderHangs else {
            stopWatch()
            error("encoder_failed", "The Mac's video encoder stopped answering.")
            return
        }
        refreshCapture()
    }

    /// B5 (build 97): the latest picture not encoded yet goes to the encoder when the connection can
    /// take a unit now and the encoder has none in flight; otherwise it waits (a newer capture
    /// replaces it), so no encoded delta is ever dropped behind a slow phone. Any thread.
    private func pump() {
        frameLock.lock()
        guard unsent, let enc = liveEncoder, let epoch = videoEpoch, let pixels = lastPixels,
              CVPixelBufferGetWidth(pixels) == Int(enc.width), CVPixelBufferGetHeight(pixels) == Int(enc.height),
              slot !== enc, enc.inFlight == 0, connection.videoReady else { frameLock.unlock(); return }
        // The slot is taken here, under the lock, and given back when the encoder settles (review
        // r1: a capture and an ack never both submit).
        slot = enc
        unsent = false
        lastEncodedAt = desktopHostMicros()
        connection.timings.add(.wait, lastEncodedAt &- min(unsentAt, lastEncodedAt))
        let micros = lastMicros
        frameLock.unlock()
        if !enc.encode(pixels, timestampMicros: micros, tag: epoch) { frameLock.withLock { if slot === enc { slot = nil } } }
    }

    /// The encoder whose one picture in flight was submitted by `pump` (or a refinement); nil: free.
    private var slot: DesktopEncoder?
    private var refining = false
    /// The encoder whose refinement `refining` is (build 102).
    private var refiner: ObjectIdentifier?

    // MARK: A3 — the settle screenshots (build 97)

    /// About 300 ms and 1 s after a watch starts (an unlock's included), a screenshot of the
    /// target with the capture's own filter, even when frames came: after an unlock the stream's
    /// first frames can be the fade of the lock screen (black), and a static window sends no other.
    /// While no frame comes for 3 s (10 s after a while), the same again. Each is checked against
    /// the watch it was taken for and the lock state, and sent only when it differs.
    private func startSettle(_ token: Int) {
        settleTimer?.cancel()
        staticRefreshes = 0
        lastSnapshotAt = desktopHostMicros()
        queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in self?.settle(token) }
        queue.asyncAfter(deadline: .now() + .milliseconds(1000)) { [weak self] in self?.settle(token) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(1500), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, token == self.generation else { return }
            let now = desktopHostMicros()
            let lastFrame = self.frameLock.withLock { self.lastFrameAt }
            let every: UInt64 = self.staticRefreshes < 10 ? 3_000_000 : 10_000_000
            if now &- lastFrame < every { self.staticRefreshes = 0; return }
            guard now &- self.lastSnapshotAt >= every else { return }
            self.staticRefreshes += 1
            self.settle(token)
        }
        timer.resume()
        settleTimer = timer
    }

    private func settle(_ token: Int) {
        let tracked = track("settle"); defer { untrack(tracked) }
        guard token == generation, let source, snapshotTask == nil, !macState.locked, !pixelLock.withLock({ pixelsBlocked }) else { return }
        lastSnapshotAt = desktopHostMicros()
        let seq = frameLock.withLock { frameSeq }
        let blocked = { [weak self] () -> Bool in self?.pixelLock.withLock { self?.pixelsBlocked ?? true } ?? true }
        snapshotSerial += 1
        let serial = snapshotSerial
        snapshotTask = Task { [weak self] in
            // Checked last before the capture: this watch, not cancelled (capture teardown), not locked.
            let shot: (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget)?
            // Astra r16 (P1): with the live lock state and the stream as they are now (`liveCurrent`).
            if !Task.isCancelled, self?.liveCurrent(token) == true, !blocked() { shot = await source.snapshot() } else { shot = nil }
            self?.queue.async {
                guard let self else { return }
                // Retired by identity (review r2): a later watch's screenshot is never blocked by it.
                if self.snapshotSerial == serial { self.snapshotTask = nil }
                if let shot { self.settled(shot, token: token, source: source, seq: seq) }
            }
        }
    }

    private func settled(_ shot: (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget), token: Int, source: DesktopFrameSource, seq: UInt64) {
        let tracked = track("settled"); defer { untrack(tracked) }
        // Still this watch, this capture, and the Mac not locked meanwhile (lock gating).
        guard token == generation, self.source === source, !macState.locked, !pixelLock.withLock({ pixelsBlocked }) else { return }
        frameLock.lock()
        counters.snapshots += 1
        // A frame that came after the screenshot was asked for is newer: the screenshot is not used.
        guard frameSeq == seq, !frameSealed, !frameClosed, shot.micros >= takenAt, shot.target == acceptTarget, videoEpoch == token, let enc = liveEncoder,
              CVPixelBufferGetWidth(shot.pixels) == Int(enc.width), CVPixelBufferGetHeight(shot.pixels) == Int(enc.height) else { frameLock.unlock(); return }
        let same = lastPixels.map { Self.samePicture($0, shot.pixels) } ?? false
        takenAt = shot.micros   // nothing captured before it replaces it, the same picture or not
        if !same {
            counters.used += 1
            lastPixels = shot.pixels; lastMicros = shot.micros; unsent = true; unsentAt = desktopHostMicros()
            if timeline != nil, timeline?.capture == nil { timeline?.capture = desktopHostMicros() }
        }
        // Astra b108 r1 #7: a changed screenshot is a new picture for the press markers too.
        let marked = same ? [] : takeMarksLocked(shot.micros)
        let front = frontLocked(taken: shot.micros, ts: lastMicros)   // the same picture: as it was sent
        frameLock.unlock()
        if let front { send(front) }
        for tid in marked { send(["t": "input_frame", "tid": tid, "ts": shot.micros]) }
        guard !same else { return }
        // A key frame: the phone's picture is replaced whole, whatever it had.
        enc.requestKeyFrame()
        pump()
    }

    /// The same picture, byte for byte (rows compared up to the shorter stride).
    static func samePicture(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        if a === b { return true }
        guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b),
              CVPixelBufferGetPixelFormatType(a) == CVPixelBufferGetPixelFormatType(b),
              CVPixelBufferGetPlaneCount(a) == CVPixelBufferGetPlaneCount(b) else { return false }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let planes = CVPixelBufferGetPlaneCount(a)
        for plane in 0..<max(1, planes) {
            let pa = planes == 0 ? CVPixelBufferGetBaseAddress(a) : CVPixelBufferGetBaseAddressOfPlane(a, plane)
            let pb = planes == 0 ? CVPixelBufferGetBaseAddress(b) : CVPixelBufferGetBaseAddressOfPlane(b, plane)
            let ra = planes == 0 ? CVPixelBufferGetBytesPerRow(a) : CVPixelBufferGetBytesPerRowOfPlane(a, plane)
            let rb = planes == 0 ? CVPixelBufferGetBytesPerRow(b) : CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            let rows = planes == 0 ? CVPixelBufferGetHeight(a) : CVPixelBufferGetHeightOfPlane(a, plane)
            guard let pa, let pb else { return false }
            let n = min(ra, rb)
            for r in 0..<rows where memcmp(pa + r * ra, pb + r * rb, n) != 0 { return false }
        }
        return true
    }

    /// Diagnostics (content-free): a watch's timeline, once, when its first frame was acknowledged.
    private func firstAck(_ epoch: Int) {
        let now = desktopHostMicros()
        guard let t = frameLock.withLock({ () -> Timeline? in
            guard let t = timeline, t.epoch == epoch else { return nil }
            timeline = nil; return t
        }) else { return }
        func ms(_ at: UInt64?) -> String { at.map { String(format: "%.0f", Double($0 &- t.asked) / 1000) } ?? "-" }
        var line = "desktop: watch \(epoch) began \(ms(t.began)) ms, first capture \(ms(t.capture)) ms, first key \(ms(t.key)) ms, first ack \(ms(now)) ms"
        if let u = t.sinceUnlock { line += String(format: "; unlocked %.0f ms before the watch", Double(u) / 1000) }
        service?.log(line)
    }

    /// A key frame now: the encoder's next one is forced; a static picture is re-encoded after
    /// 60 ms when no new one came, so a viewer or a drop never waits for the content to change.
    private func needKeyFrame() {
        let tracked = track("key_frame"); defer { untrack(tracked) }
        guard let encoder else { return }
        encoder.requestKeyFrame()
        let asked = desktopHostMicros()
        frameLock.withLock { if keyAskedAt == 0 { keyAskedAt = asked } }
        queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            guard let self, let encoder = self.encoder else { return }
            // The last picture again, through the one submission path (`pump`).
            self.frameLock.lock()
            let again = self.lastPixels != nil && self.liveEncoder === encoder && self.videoEpoch != nil && self.lastEncodedAt < asked
            // While a gesture's picture is waited for, the one from before keeps a time from before.
            if again { self.unsent = true; self.unsentAt = desktopHostMicros(); self.lastMicros = self.frontFrom == nil ? self.unsentAt : self.lastMicros + 1 }
            self.frameLock.unlock()
            guard again else { return }
            encoder.requestKeyFrame()
            self.pump()
        }
    }

    private func logStats() {
        frameLock.lock()
        let now = desktopHostMicros()
        guard now - stats.since >= 5_000_000 else { frameLock.unlock(); return }
        let s = stats
        stats = (0, 0, 0, now)
        frameLock.unlock()
        let secs = Double(now - s.since) / 1e6
        // Counts and timings only (§6): never a title, text or picture.
        let dropped = connection.videoDropped, stalls = connection.windowStalls
        let c = frameLock.withLock { () -> (skipped: Int, snapshots: Int, used: Int, failures: Int, dropped: Int, stalls: Int) in
            let c = counters
            counters.skipped = 0; counters.dropped = dropped; counters.stalls = stalls
            return c
        }
        let status = frameLock.withLock { adaptiveStatus }
        let rtt = status?.rtt.map { String(format: "%.0f ms", $0 / 1000) } ?? "-"
        let level = status.map { "\($0.level)" } ?? "-"
        service?.log(String(format: "desktop: %.1f fps, %.0f kB/s, %d key, %d dropped (%d total), %d skipped, %d stalls, rtt %@, level %@, screenshots %d/%d, encode failures %d, window %d",
                            Double(s.units) / secs, Double(s.bytes) / secs / 1000, s.keys, dropped - c.dropped, dropped, c.skipped,
                            stalls - c.stalls, rtt as NSString, level as NSString, c.used, c.snapshots, c.failures, connection.effectiveWindow))
        // Item 4 (build 100): where the time goes, per stage (p50/p90 ms), codec named.
        if let line = DesktopTimings.summary(connection.timings.take()) {
            let codec = frameLock.withLock { liveEncoder?.codec.name } ?? "-"
            service?.log("desktop: latency ms p50/p90 (\(codec)): \(line)")
        }
    }

    private func stopSource() {
        opening = nil
        encodersStarting = 0
        snapshotTask?.cancel(); snapshotTask = nil
        guard let s = source else { return }
        source = nil
        settleTimer?.cancel(); settleTimer = nil
        frameLock.withLock { frameSource = nil }
        s.onFrame = nil; s.onStopped = nil
        s.abandon()
        chain(s) { await s.stop() }
        // The lane goes with its last change (the task keeps it until the stop is done).
        lanes[ObjectIdentifier(s)] = nil
    }

    private func stopWatch() {
        let tracked = track("stop_watch"); defer { untrack(tracked) }
        flushInputLog(force: true)
        if let line = inputTimings.line(now: desktopHostMicros(), force: true) { service?.log(line) }
        generation += 1
        inputEpoch += 1
        // The epoch closes and the producer forgets its encoder and pixels first, so a unit the
        // encoder still completes while it is invalidated is refused (review r1 B2: lock teardown).
        connection.beginVideoEpoch(nil)
        frameLock.lock(); lastPixels = nil; unsent = false; liveEncoder = nil; slot = nil; videoEpoch = nil; acceptTarget = nil; timeline = nil
        pendingMarks = []
        refining = false; refiner = nil   // build 102: a refinement still on the old encoder's queue releases nothing
        frameLock.unlock()
        stopSource()
        encoder?.invalidate(); encoder = nil
        releaseHeld()
        restoreMine()
        target = nil; targetRect = nil
        cursorTimer?.cancel(); cursorTimer = nil; lastCursor = nil; cursorPicture = nil; cursorAsking = nil
        connection.discardQueued { $0 == "cursor" }
        audio(on: false)
        refined = false; refinedAt = 0; refineAfter = 400_000
        adaptTimer?.cancel(); adaptTimer = nil
        hangTimer?.cancel(); hangTimer = nil
        stateLock.withLock { watchedID = nil }
        focusWatch(nil)
        // Round 3 (R3-B, Astra C.3): the focus checks stop with the watch (they ran 4 times a second
        // until the stream ended); the next watch's `began` starts them again, queued after this.
        focusQueue.async { self.focusTimer?.cancel(); self.focusTimer = nil; self.focusAnswers = 0; self.focusClick = nil }
        settleTimer?.cancel(); settleTimer = nil
        pendingMove = nil; pendingScroll = nil; activating = nil; motionRect = nil
        stateLock.withLock { remoteLive = nil }   // Astra r7 (P1): a run's first step stands down
        bridgeSerial += 1
        if activityHeld { activityHeld = false; service?.terminalActivity.release() }
        terminalBusy = false; busyEndedAt = nil; rampApplied = nil
        service?.setWatching(self, false)
        restoreFitted(except: nil)
    }

    /// The full-scale picture's pixels for 画质自适应 (its bitrate is per full-scale megapixel):
    /// the target's points at the source's scale, fitted in the phone's box as asked.
    private func fullPixels(_ source: DesktopFrameSource, _ next: DesktopTarget, scaled: Int) -> Int {
        let points: CGSize?
        switch next {
        case .window(let id): points = env.window(id)?.frame.size
        case .display(let id): points = env.displays().first { $0.id == id }?.frame.size
        }
        guard let points, points.width > 0 else { return scaled }
        let bw = Self.int(request, "width", 16...Self.maxBox, default: 1179), bh = Self.int(request, "height", 16...Self.maxBox, default: 2556)
        let (w, h) = desktopFit(width: points.width * source.scale, height: points.height * source.scale, boxWidth: bw, boxHeight: bh)
        return max(scaled, w * h)
    }

    // MARK: input and cursor

    /// The watched target's frame (global, top-left points), re-read at most every 0.5 s.
    private func currentRect(fresh: Bool = false) -> (CGRect, DesktopWindows.Info?)? {
        switch target {
        case .window(let id)?:
            guard let info = env.window(id) else { return nil }
            targetRect = (info.frame, desktopHostMicros())
            return (info.frame, info)
        case .display(let id)?:
            if !fresh, let cached = targetRect, desktopHostMicros() - cached.at < 500_000 { return (cached.rect, nil) }
            guard let d = env.displays().first(where: { $0.id == id }) else { return nil }
            targetRect = (d.frame, desktopHostMicros())
            return (d.frame, nil)
        case nil: return nil
        }
    }

    /// Input needs a target that exists, the dev host's say-so, and Accessibility.
    private var targetRefusal = ""
    private func inputTarget() -> (CGRect, DesktopWindows.Info?)? {
        guard target != nil else { targetRefusal = "not_watching"; error("not_watching", "Watch a window first."); return nil }
        guard let (rect, window) = currentRect(fresh: true) else {
            targetRefusal = "target_gone"
            if case .window = target { error("window_not_found", "The watched window is gone.") } else { error("display_not_found", "The watched display is gone.") }
            return nil
        }
        guard env.allowsInput(window) else { targetRefusal = "not_allowed"; error("input_not_allowed", "Input to this window is not allowed."); return nil }
        // Build 108 (R2-B): Accessibility asked first (no TCC round trip when it is granted).
        guard env.canPostInput() else {
            targetRefusal = "accessibility_denied"
            let now = desktopHostMicros()
            if now - lastDenied >= 1_000_000 {
                lastDenied = now
                error("accessibility_denied", "Accessibility is not allowed for Kitestring on this Mac.")
            }
            return nil
        }
        return (rect, window)
    }

    private func input(_ m: [String: Any]) {
        let intent = Self.intent(m)
        // Build 108 (R2-A): when the press reached the Mac and when this queue took it up.
        let began = desktopHostMicros(), receivedAt = dispatchReceivedAt ?? began
        guard let parsed = DesktopInputEvent.parse(m) else {
            guard inputTarget() != nil else { return }
            error("bad_request", "Unknown input."); return
        }
        var event = parsed.event
        switch event {
        case .move, .scroll:
            // A field under the same screen point after scrolling may be
            // a different field. Retire the extra, late confirmation.
            if case .scroll = event { stateLock.withLock { lateField = nil } }
            motionIntent = intent
            motion(event, x: parsed.x, y: parsed.y); return
        case .click, .clickPair, .down, .key:
            // A press: what motion still waits for an activation is superseded (a press puts the
            // pointer where it is itself), and its own refusal is told once (A2).
            pendingMove = nil; pendingScroll = nil
            pressSerial += 1
        default: break
        }
        // One validated recipient per press (review 2 B6): the drags and the release of a press
        // whose `down` was dropped (or never came) are dropped too, never posted to whatever is
        // under the pointer now. Review 3 (#5): by button and window: a drag or release of another
        // button (or for another window) is dropped and leaves the press as it is.
        let watchedWindow: CGWindowID? = { if case .window(let id)? = target { return id }; return nil }()
        switch event {
        case .drag(let b, _):
            guard let g = gestures[b], g.posted, g.window == watchedWindow else { return }
        case .up(let b, _):
            guard let g = gestures[b], g.window == watchedWindow else { return }
            // B9 (build 97): the record stays until the release is posted (here, or unchecked by
            // `release` when the checks below fail): a button is never left down on the Mac.
            guard g.posted else { gestures[b] = nil; return }
        case .down(let b, _):
            // The same button pressed again without its release: the earlier press is let go first.
            if gestures[b] != nil { release(b) }
        default: break
        }
        guard let (rect, window) = inputTarget() else {
            noteInput(DesktopInputLog.kind(event), posted: false, reason: targetRefusal)
            if case .down(let b, let mods) = event {
                gestures[b] = Gesture(window: watchedWindow, posted: false, modifiers: mods, point: .zero, info: nil, delivery: delivery)
            }
            if case .up(let b, _) = event { release(b) }
            return
        }
        let (x, y) = (parsed.x, parsed.y)
        if case .drag(let b, let mods) = event, mods.isEmpty, let g = gestures[b] { event = .drag(b, modifiers: g.modifiers) }
        let point = DesktopInput.point(in: rect, x: x, y: y)
        let retry = recentlyUnlocked && window != nil && { switch event { case .click, .clickPair, .down, .key: return true; default: return false } }()
        let env = self.env, event0 = event
        // Checked and posted in one critical section (no raise by anyone in between). Just after an
        // unlock the window's app can take longer to come forward: a press gets one more bounded
        // try (A2), never a post without the check.
        var reason: String?
        let keyboard: Bool = { if case .key = event0 { return true }; return false }()
        let delivery = keyboard ? keyDelivery(window) : self.delivery
        let isUp: Bool = { if case .up = event0 { return true }; return false }()
        // Astra r4 #2: the phone's ⌘C / ⌘X / ⌘V go through the clipboard hold (after any ⌘V's read;
        // an ordinary ⌘V only once the owner's own clipboard is back).
        // Astra r12 #3: a ⌘ key is classified (and a clipboard key resolved) under one input source;
        // posted only while it is still the current one.
        let commandKey: Bool = { if case .key(_, let mods) = event0 { return mods.contains("cmd") }; return false }()
        // Astra r13 #2: the generation it was first classified under, kept across its waits.
        let layoutGen = commandKey ? ((m["_kite_lg"] as? Int) ?? env.keyLayoutGeneration()) : 0
        let m: [String: Any] = commandKey && m["_kite_lg"] == nil ? m.merging(["_kite_lg": layoutGen]) { a, _ in a } : m
        let shortcut = clipboardShortcut(event0)
        let clip = self.clip
        var layoutMoved = false
        var waitSeconds: Double?
        // Build 108 (R2-A/B): the press's milestones (host µs) and how its window was found ready.
        let isPress: Bool = { switch event0 { case .click, .clickPair, .down: return true; default: return false } }()
        var movedAway = false
        var lockedAt: UInt64 = 0, checkedAt: UInt64 = 0, postedAt: UInt64 = 0
        var prepared: DesktopWindows.Prepare?
        var authorized: CGWindowID?
        // Astra r6 (P1): a key run again after waiting out the clipboard keeps the gate's 2 s, the
        // focus lock included (never waited for past it), and is checked against it before the key.
        // Astra r8 (P1): from the first try (not only when run again): the focus lock is only tried.
        let gateDeadline: UInt64? = shortcut != nil ? (clipGate?.since ?? dispatchReceivedAt ?? desktopHostMicros()) &+ Self.clipGateLimit : nil
        guard let ok = withFocusLock(until: gateDeadline, { () -> Bool in
            guard self.deliverable() else { reason = self.refusalReason(window, keyboard: keyboard, at: point, way: delivery); return false }
            // Astra r9 (P1): nothing is brought forward for a target the phone already left.
            guard isUp || self.eligible(intent) else { reason = self.notPosted(intent); return false }
            lockedAt = desktopHostMicros()
            DesktopWindows.notePrepare(nil); _ = DesktopWindows.takeAuthorized()
            var ok = env.prepareInput(window, event: event0, at: point, delivery: delivery)
            if !ok, retry, self.deliverable(), isUp || self.eligible(intent) { ok = env.prepareInput(window, event: event0, at: point, delivery: delivery) }
            prepared = DesktopWindows.takePrepare()
            authorized = DesktopWindows.takeAuthorized()
            checkedAt = desktopHostMicros()
            // Astra r18: a clipboard key's exact-check time (its `prepare`), kept to the post. Ordinary
            // keys, clicks and presses keep the plain check-then-post (2026-12-13 threat model:
            // the bounded check-to-post interval is a documented limit, not retried).
            var authorizedAt: UInt64?
            // Build 101 (Codex r1): a press whose check outlasted the stream is not posted (a release is).
            let gone = !isUp && self.isClosed
            guard ok, !gone, self.deliverable() else {
                reason = gone ? "closed" : self.refusalReason(window, keyboard: keyboard, at: point, way: delivery); return false
            }
            if isUp {
                if case .up(let b, _) = event0, !self.takeRelease(b) { return true }   // released by a revoke already
                env.post(event0, at: point, window: window, delivery: delivery); return true
            }
            // Astra r4 #4, #9: posted only while the stream is open, and only an event actually made
            // (and taken) counts as posted (a press not posted has no release sent for it).
            var made = true
            // Astra r17/r18: the exact recipient evidence (`prepareInput`, a clipboard key's `prepare`)
            // no older than `recipientFresh` inside the post's critical section; stale: checked again
            // (a clipboard key waits its turn again). The app in front (`check`) only vetoes.
            var stale = false
            let post = { () -> Bool in self.postIfOpen(intent) {
                if let a = authorizedAt, desktopHostMicros() &- a > Self.recipientFresh { stale = true; made = false; return false }
                if commandKey, env.keyLayoutGeneration() != layoutGen { layoutMoved = true; made = false; return false }
                // Build 108 (R2-B): a press checked once more right before it goes, in the post's own
                // critical section (another app came forward, or covers the point now: not posted).
                if isPress, let window, !env.pressStillReceives(window, at: point, authorized: authorized) { movedAway = true; made = false; return false }
                made = env.postChecked(event0, at: point, window: window, delivery: delivery)
                if made { postedAt = desktopHostMicros() }
                // Astra r12 (P1 #2): a press is on record for a revoke in the same critical section.
                if made { self.notePostedLocked(event0, at: point, window: window, delivery: delivery) }
                return made
            } }
            if let paste = shortcut, let board = env.pasteboard() {
                // Astra r6 #6: the exact recipient once more after the clipboard work; r5 #1: the
                // app in front and the Mac's state last, right before the key.
                let prepare = { () -> String? in
                    guard env.isRecipient(window, delivery: delivery) else { return self.refusalReason(window, keyboard: true, at: point, way: delivery) }
                    authorizedAt = desktopHostMicros()
                    return nil
                }
                let check = { () -> String? in
                    guard env.stillFront(window, delivery: delivery), self.deliverable() else { return self.refusalReason(window, keyboard: true, at: point, way: delivery) }
                    // Astra r7 (P1): the gate's 2 s checked last, right before the key.
                    if let d = gateDeadline, desktopHostMicros() > d { return "busy" }
                    return nil
                }
                switch clip.clipboardKey(board, paste: paste, prepare: prepare, check: check, send: post) {
                case .posted: return true
                case .wait(let seconds): waitSeconds = seconds; return false
                case .refused where stale: waitSeconds = 0; return false
                case .refused(let why): reason = layoutMoved ? "layout_changed" : why == "post_failed" && made ? self.notPosted(intent) : why; return false
                }
            }
            guard post() else { reason = movedAway ? "moved_away" : layoutMoved ? "layout_changed" : made ? self.notPosted(intent) : "post_failed"; return false }
            return true
        }) else { focusBusy(m, deadline: gateDeadline); return }
        if let waitSeconds { waitForClipboard(m, seconds: waitSeconds); return }
        keyPosted = ok
        noteInput(DesktopInputLog.kind(event0), posted: ok, reason: reason)
        if isPress || isUp {
            noteTiming(m, ok: ok, reason: reason, receivedAt: receivedAt, began: began, lockedAt: lockedAt, checkedAt: checkedAt,
                       postedAt: postedAt, prepared: prepared)
        }
        // Build 129: on a whole display too (its answer says `display_id`).
        if ok, { switch event0 { case .click(.left, _, _), .clickPair(.left, _, _), .up(.left, _): return true; default: return false } }() {
            clickedForFocus(at: point, seq: Self.clickSeq(m))
        }
        if case .down(let b, let mods) = event {
            gestures[b] = Gesture(window: watchedWindow, posted: ok, modifiers: mods, point: point, info: window, delivery: delivery)
        } else if case .drag(let b, _) = event, ok, let g = gestures[b] {
            gestures[b] = Gesture(window: g.window, posted: g.posted, modifiers: g.modifiers, point: point, info: g.info, delivery: g.delivery)
        }
        if case .up(let b, _) = event {
            if ok { gestures[b] = nil } else { release(b); dropped(); return }
        }
        // Astra r7 #1: a key that could not be posted (an ordinary ⌘V refused at the recipient
        // check included) invalidates the keys and text received after it for the same target.
        guard ok else {
            guard reason != "superseded" else { return }   // Astra r11 (P2)
            // Build 110: a press refused because another window of the same app covers the point
            // (a sign-in popup, a dialog, a bubble: not in the single-window picture) names that
            // window, so the phone can show it; the reason goes too (both optional, add-only).
            var cover: CGWindowID?, other: (cover: CGWindowID, over: CGWindowID, display: UInt32?)?
            if isPress, let window, let r = reason, ["hit_test_other_window", "hit_test_no_ax", "covered_by_other_app"].contains(r) {
                cover = env.coveringWindow(window, at: point)
                if cover == nil, let id = env.coveringOtherApp(window, at: point) { other = (id, window.id, env.displays().first { $0.frame.contains(point) }?.id) }
            }
            dropped(reason: reason, cover: cover, other: other); return
        }
    }

    /// Build 108 (R2-A): a press or release handled: its stages into the 5 s line, and for a phone
    /// that numbered it (`tid`, feature `input_timing`) the answer `input_timing{tid, ok, …}` with
    /// the stages in µs and the host time it was posted at; a posted one is also watched for the
    /// first new picture captured after it (`input_frame`). Times and codes only, never content.
    private func noteTiming(_ m: [String: Any], ok: Bool, reason: String?, receivedAt: UInt64, began: UInt64, lockedAt: UInt64,
                            checkedAt: UInt64, postedAt: UInt64, prepared: DesktopWindows.Prepare?) {
        let done = desktopHostMicros()
        let checked = checkedAt > 0 ? checkedAt : done
        if ok, postedAt > 0 {
            service?.notePress()
            inputTimings.add(DesktopInputTimings.Sample(queue: began &- receivedAt, lock: lockedAt > 0 ? lockedAt &- began : 0,
                                                        check: lockedAt > 0 ? checked &- lockedAt : 0, post: postedAt &- checked,
                                                        total: postedAt &- receivedAt, activated: prepared == .activated), at: done)
        }
        if let line = inputTimings.line(now: done) { service?.log(line) }
        guard let tid = Self.timedPress(m) else { return }
        timingDone = true
        var o: [String: Any] = ["t": "input_timing", "tid": tid, "ok": ok, "queue_us": Int(began &- receivedAt),
                                "check_us": Int(checked &- began), "total_us": Int((postedAt > 0 ? postedAt : done) &- receivedAt)]
        if let prepared { o["ready"] = prepared.rawValue }
        if ok, postedAt > 0 {
            o["posted_us"] = postedAt
            frameLock.withLock {
                pendingMarks = pendingMarks.filter { done &- $0.posted < Self.markLifetime }
                if pendingMarks.count < 16 { pendingMarks.append((tid, postedAt)) }
            }
        } else {
            o["reason"] = reason ?? "unknown"
        }
        send(o)
    }
    /// Astra b108 r1 #6: a numbered press (`tid`) is answered exactly once, whichever way it ends:
    /// `noteTiming` when `input` handled it; otherwise, after the message's handling (`timed`),
    /// a refusal with the reason last noted, unless it waits its turn again (deferred, or behind
    /// the clipboard: answered when it runs). Nested handling keeps each message's own state.
    private var timingDone = false, timingHeld = false
    private var timingReason: String?
    private func timed(_ m: [String: Any], receivedAt: UInt64?, _ body: () -> Void) {
        guard Self.timedPress(m) != nil else { body(); return }
        let saved = (timingDone, timingHeld, timingReason)
        timingDone = false; timingHeld = false; timingReason = nil
        defer { (timingDone, timingHeld, timingReason) = saved }
        body()
        if !timingDone, !timingHeld, !ended {
            timingRefused(m, reason: timingReason ?? (isRevoked ? "revoked" : isClosed ? "closed" : "refused"), receivedAt: receivedAt)
        }
    }
    /// The `tid` of a numbered press or release (`input` click, down, up); nil otherwise.
    static func timedPress(_ m: [String: Any]) -> Int? {
        guard (m["t"] as? String) == "input", ["click", "down", "up"].contains(m["kind"] as? String ?? "") else { return nil }
        return wholeNumber(m["tid"])
    }
    private func timingRefused(_ m: [String: Any], reason: String, receivedAt: UInt64? = nil) {
        guard let tid = Self.timedPress(m) else { return }
        timingDone = true
        let total = receivedAt.map { Int(desktopHostMicros() &- $0) } ?? 0
        send(["t": "input_timing", "tid": tid, "ok": false, "queue_us": total, "check_us": 0, "total_us": total, "reason": reason])
    }
    /// Presses waiting for the first picture captured after them (frame lock), at most 3 s.
    private var pendingMarks: [(tid: Int, posted: UInt64)] = []
    /// The presses a new picture captured at `micros` answers (frame lock held): expired marks
    /// (Astra b108 r1 #7: before matching) and the answered ones leave the list.
    private func takeMarksLocked(_ micros: UInt64) -> [Int] {
        guard !pendingMarks.isEmpty else { return [] }
        let now = desktopHostMicros()
        pendingMarks.removeAll { now &- $0.posted >= Self.markLifetime }
        let marked = pendingMarks.filter { micros >= $0.posted }.map(\.tid)
        pendingMarks.removeAll { micros >= $0.posted }
        return marked
    }
    static let markLifetime: UInt64 = 3_000_000
    private let inputTimings = DesktopInputTimings()

    /// Astra r4 #2: whether a key is the phone's ⌘V (true) or ⌘C / ⌘X (false) — the ANSI positions,
    /// and the layout's own Command-layer V; nil for any other key.
    private func clipboardShortcut(_ event: DesktopInputEvent) -> Bool? {
        // Astra r11 #5: every ⌘ variant (⌥⇧⌘V Paste and Match Style, ⌃⌘V …) reads or writes the
        // clipboard just the same: all of them go through the hold.
        guard case .key(let code, let modifiers) = event, modifiers.contains("cmd") else { return nil }
        // Astra r5: the layout's own V first (a layout may put it where ANSI has C).
        let layout = env.keyLayout()
        // Astra r13 #2: the layout not known now (an input source changing, the main thread busy):
        // any ⌘ key may be the clipboard's, so it waits for the clipboard like a ⌘V.
        guard let layout else { return true }
        if code == 9 || (layout.commandLayer && layout.pasteKey == code) { return true }
        if code == 7 || code == 8 || (layout.commandLayer && (layout.copyKey == code || layout.cutKey == code)) { return false }
        return nil
    }

    /// Astra r6/r7 (P1): `body` under the focus lock; with a deadline (a key or copy run again
    /// after waiting out the clipboard) the lock is only tried, never waited for on this queue
    /// (nil: not free now; the caller waits its turn again, within the gate's 2 s).
    /// Astra r10 (P1): the focus lock waited for on the session queue, given up once the session is
    /// revoked or closed (a launch can hold it for seconds; the teardown must not wait behind it).
    private func lockedUnlessRevoked<T>(_ body: () -> T) -> T? {
        while !focusLock.lock(before: Date().addingTimeInterval(0.02)) {
            if isRevoked || isClosed { return nil }
        }
        defer { focusLock.unlock() }
        return body()
    }
    private func withFocusLock<T>(until deadline: UInt64?, _ body: () -> T) -> T? {
        guard deadline != nil else { return lockedUnlessRevoked(body) }
        guard focusLock.try() else { return nil }
        defer { focusLock.unlock() }
        return body()
    }
    /// A gated key or copy whose focus lock was not free: again shortly, or given up past 2 s.
    private func focusBusy(_ m: [String: Any], deadline: UInt64?) {
        if let deadline, desktopHostMicros() + 5_000 < deadline { waitForClipboard(m, seconds: Self.remoteLockRetry) } else { gateGivenUp(m, reason: "busy") }
    }

    /// The Mac was unlocked in the last 10 s (A2).
    private var lastUnlock: UInt64 = 0
    private var recentlyUnlocked: Bool { lastUnlock > 0 && desktopHostMicros() &- lastUnlock < 10_000_000 }

    /// A2/B1 (build 97): a pointer move or scroll. When the watched window receives it already (one
    /// check, no waiting) it is posted at once; otherwise one activation of the window runs off
    /// this queue (bounded, like a click's) and the motion meanwhile is merged (the latest move,
    /// the scroll summed) and posted when the window is in front, or dropped with one notice.
    /// Never posted to another window.
    private func motion(_ event: DesktopInputEvent, x: Double, y: Double) {
        let now = desktopHostMicros()
        let rect: CGRect, window: DesktopWindows.Info?
        if let c = motionRect, c.generation == generation, now &- c.at < 50_000 {
            (rect, window) = (c.rect, c.info)
        } else {
            guard let (r, w) = inputTarget() else { noteInput(DesktopInputLog.kind(event), posted: false, reason: targetRefusal); pendingMove = nil; pendingScroll = nil; return }
            (rect, window) = (r, w)
            motionRect = (r, w, generation, now)
        }
        if activating == generation {
            merge(event, x: x, y: y); return
        }
        let point = DesktopInput.point(in: rect, x: x, y: y)
        // Checked and posted under the focus lock; when someone else holds it (an activation or a
        // press being prepared), this queue does not wait: the motion is merged and goes with the
        // activation below, which waits for the lock off this queue.
        let env = self.env, delivery = self.delivery
        if focusLock.try() {
            // The lock state is read again after the check, right before the post (review r4).
            let ready = deliverable() && env.motionReady(window, at: point, delivery: delivery) && deliverable()
            let posted = ready && postIfOpen(motionIntent) { env.post(event, at: point, window: window, delivery: delivery); return true }
            focusLock.unlock()
            if posted { noteInput(DesktopInputLog.kind(event), posted: true); return }
            if ready { return }   // Astra r4 #4: the stream closed meanwhile: nothing more for it
        }
        merge(event, x: x, y: y)
        // A display (no window to bring forward) that lost the lock race: the merged motion goes
        // as soon as the lock is free, off this queue (review r3: never silently lost).
        startActivation(window, at: point)
    }

    /// Astra r8 (P1): the intent of the motion being handled or merged (its activation and posts
    /// stop once the phone asked for another target).
    private var motionIntent: Int?
    private func merge(_ event: DesktopInputEvent, x: Double, y: Double) {
        switch event {
        case .move: pendingMove = (x, y)
        case .scroll(let dx, let dy):
            let (sx, sy) = (pendingScroll?.dx ?? 0, pendingScroll?.dy ?? 0)
            pendingScroll = (sx.addingReportingOverflow(dx).overflow ? sx : sx + dx, sy.addingReportingOverflow(dy).overflow ? sy : sy + dy, x, y)
        default: break
        }
    }

    /// One activation per watch at a time (A2): the window brought forward and checked, off the
    /// session queue (input that needs no activation keeps flowing meanwhile).
    /// `window` nil (a display): nothing to bring forward, only the wait for the focus lock.
    private func startActivation(_ window: DesktopWindows.Info?, at point: CGPoint) {
        guard activating != generation else { return }
        let token = generation
        activating = token
        inputLog.activation(nil)
        let env = self.env, delivery = self.delivery, lock = focusLock, intent = motionIntent
        activationQueue.async { [weak self] in
            // Cancelled with its watch: an obsolete target is never brought forward (review r1 B1).
            // Astra r8 (P1): nor once the phone asked for another target (even if that failed).
            var reason = "activation_failed"
            let ok = lock.withLock { () -> Bool in
                guard self?.isCurrent(token) == true, self?.stillRequested(intent) == true else { reason = "superseded"; return false }
                guard !env.macState().locked else { reason = "locked"; return false }
                // Astra r9 (P1): once more after the live query, right before the step.
                guard self?.isCurrent(token) == true, self?.eligible(intent) == true else { reason = "superseded"; return false }
                guard let window else { return true }
                let ok = env.prepareInput(window, event: .move, at: point, delivery: delivery)
                if !ok { reason = "activation_" + env.inputRefusal(window, keyboard: false, at: point, delivery: delivery) }
                return ok
            }
            self?.queue.async { self?.activated(ok, token: token, reason: reason) }
        }
    }

    private func activated(_ ok: Bool, token: Int, reason: String = "activation_failed") {
        guard activating == token else { return }
        activating = nil
        let (move, scroll) = (pendingMove, pendingScroll)
        pendingMove = nil; pendingScroll = nil
        guard token == generation, !ended, !isRevoked, !macState.locked else { return }
        // Nothing left (a press cleared it meanwhile): no retry, no raise (review r4).
        guard move != nil || scroll != nil else { return }
        inputLog.activation(ok)
        guard ok else {
            if move != nil { noteInput("move", posted: false, reason: reason) }
            if scroll != nil { noteInput("scroll", posted: false, reason: reason) }
            if reason != "superseded" { dropped() }; return
        }
        motionRect = nil
        guard let (rect, window) = inputTarget() else { return }
        // This queue never waits for the focus lock (review r3): taken by someone again meanwhile,
        // the merged motion is kept and goes after the next wait, off this queue.
        guard focusLock.try() else {
            pendingMove = move; pendingScroll = scroll
            let at = move.map { DesktopInput.point(in: rect, x: $0.x, y: $0.y) } ?? scroll.map { DesktopInput.point(in: rect, x: $0.x, y: $0.y) } ?? CGPoint(x: rect.midX, y: rect.midY)
            startActivation(window, at: at)
            return
        }
        // Each merged event is checked once more where it lands (never posted to another window),
        // check and post together under the focus lock, the Mac not locked meanwhile.
        func checkedPost(_ e: DesktopInputEvent, _ at: CGPoint) -> Bool {
            guard deliverable(), env.motionReady(window, at: at, delivery: delivery), deliverable() else {
                noteInput(DesktopInputLog.kind(e), posted: false, reason: refusalReason(window, keyboard: false, at: at)); return false
            }
            guard postIfOpen(motionIntent, { env.post(e, at: at, window: window, delivery: delivery); return true }) else {
                noteInput(DesktopInputLog.kind(e), posted: false, reason: self.notPosted(motionIntent)); return false
            }
            noteInput(DesktopInputLog.kind(e), posted: true); return true
        }
        let movedOK = move.map { checkedPost(.move, DesktopInput.point(in: rect, x: $0.x, y: $0.y)) } ?? true
        var scrolledOK = true
        if let scroll, scroll.dx != 0 || scroll.dy != 0 {
            scrolledOK = checkedPost(.scroll(dx: scroll.dx, dy: scroll.dy), DesktopInput.point(in: rect, x: scroll.x, y: scroll.y))
        }
        focusLock.unlock()
        if !movedOK || !scrolledOK, stillRequested(motionIntent) { dropped() }   // Astra r12 (P2): not when superseded
    }

    /// Lets go of a press of `b` posted on the Mac and not released yet (review 4 #4): its `up`
    /// where it was last, to the window it went to. Not checked against the front app: a release
    /// reaching the wrong place is harmless, a button left pressed is not.
    private func release(_ b: DesktopInputEvent.Button) {
        guard let g = gestures.removeValue(forKey: b), g.posted else { return }
        guard takeRelease(b) else { return }
        env.post(.up(b, modifiers: []), at: g.point, window: g.info, delivery: g.delivery)
    }

    /// Every press still held, released (the watch moves to another target or stops, the Mac
    /// locks, the stream ends).
    private func releaseHeld() {
        for b in gestures.keys.sorted(by: { $0.rawValue < $1.rawValue }) { release(b) }
    }

    /// Build 107 (R1-A): `text{id}` (feature `text_ack`) is answered once, `text_done{id, ok, reason?}`:
    /// ok when every piece was posted (`posted` is all the Mac can know; never whether the app took it).
    private func textDone(_ id: Int?, ok: Bool, reason: String? = nil, field: String? = nil) {
        guard let id else { return }
        var o: [String: Any] = ["t": "text_done", "id": id, "ok": ok]
        if !ok { o["reason"] = reason ?? "unknown" }
        // Astra r11: optional; what the text went into (the phone shows typed text only for
        // "plain", "remote" and "unverified").
        if ok, let field { o["field"] = field }
        send(o)
    }
    /// A whole number 0…2³¹−1 from the phone (never a Boolean), else nil.
    static func wholeNumber(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d >= 0, d <= Double(Int32.max), d == d.rounded() else { return nil }
        return Int(d)
    }
    static func textID(_ m: [String: Any]) -> Int? { wholeNumber(m["id"]) }
    /// Build 107 (R1-C): the click's number (`seq`), echoed by its `click_focus` answers.
    static func clickSeq(_ m: [String: Any]) -> Int? { wholeNumber(m["seq"]) }

    /// Build 107 (R1-E): the stream is open, and the watch and its window are still the ones the
    /// input was for (checked before every piece; a text that outlives its stream stops there).
    private func stillFor(_ watch: Int, _ window: DesktopWindows.Info?) -> Bool {
        !isClosed && watch == inputEpoch && stateLock.withLock({ watchedID }) == window?.id
    }
    private func whyNot(_ watch: Int, _ window: DesktopWindows.Info?, way: DesktopInput.Delivery? = nil) -> String {
        if isClosed { return "closed" }
        if watch != inputEpoch || stateLock.withLock({ watchedID }) != window?.id { return "superseded" }
        return refusalReason(window, keyboard: true, at: nil, way: way)
    }

    private func text(_ m: [String: Any]) {
        let id = Self.textID(m), intent = Self.intent(m)
        // Astra r6 #2: every way a text fails invalidates what came after it (`textFailed`).
        guard let string = m["text"] as? String, !string.isEmpty else { textFailed(id, "bad_request", intent: intent, dropped: false); return }
        // Astra r17 (P1 #1): one character of more than `maxCharacterScalars` code points (no real
        // character comes close) would take long to make into events after the last check: refused.
        guard !string.contains(where: { $0.unicodeScalars.count > Self.maxCharacterScalars }) else {
            // Astra r18 (P2): a `text` without `id` gets no `text_done`: the stream's `bad_request` error.
            if id == nil { error("bad_request", "A character of the text is too long.") }
            textFailed(id, "bad_request", intent: intent, dropped: false); return
        }
        pendingMove = nil; pendingScroll = nil
        pressSerial += 1
        guard let (rect, window) = inputTarget() else { textFailed(id, targetRefusal, intent: intent, dropped: false); return }
        var reason: String?
        let watch = inputEpoch
        // Astra r3 #10: a remote client's text never waits for the focus lock on this queue: the
        // window is made the recipient in the run's first step, under a tried lock, within 2 s
        // of this request.
        if let window, env.isRemoteClient(window) {
            remoteSerial += 1
            let gen = env.keyLayoutGeneration()
            remoteJob = RemoteJob(serial: remoteSerial, textID: id, intent: intent, rest: Substring(string), rect: rect, window: window, watch: watch,
                                  delivery: delivery, layout: env.keyLayout(), waitingSince: dispatchReceivedAt ?? desktopHostMicros())
            remoteJob?.layoutGen = gen
            remoteStep()
            return
        }
        let delivery = keyDelivery(window)
        guard lockedUnlessRevoked({ () -> Bool in
            guard self.deliverable() else { reason = refusalReason(window, keyboard: true, at: nil, way: delivery); return false }   // Astra r10 (P1): live, after the lock
            guard self.eligible(intent) else { reason = self.notPosted(intent); return false }   // Astra r9 (P1)
            let ok = env.prepareInput(window, keyboard: true, delivery: delivery)
            if !ok { reason = refusalReason(window, keyboard: true, at: nil, way: delivery) }
            return ok
        }) == true else { textFailed(id, reason, intent: intent); return }
        // The recipient is checked again before each piece (review 2 B3): when the focus moves
        // away mid-text (someone at the Mac), the rest is not posted. Build 107 (R1-E): nor when
        // the stream closed or the watch moved on meanwhile.
        let env = self.env
        // Astra r11: what the text goes into, read right before each piece (the phone shows it only
        // for "plain"; a whole display has no field to read: "unverified", or "secure").
        // Astra r12/r13: only for text the phone will hear about (`id`). Every piece: what it goes
        // into is read first (before the recipient and the Mac's state, which are checked after this
        // slow work, right before the post), and secure keyboard entry once more inside the post's own
        // critical section. Bounded per request (`fieldBudget`): past it, the rest is "unknown" (dots).
        var field = "plain"
        var spent: UInt64 = 0, reads = 0
        /// One read of what the next piece goes into, within what is left of the budget (Astra r14:
        /// the deadline is passed to every AX read; an answer after it counts as "unknown"). Astra
        /// r15: "plain" only for the element still focused at the end of the read. Returns when the
        /// read began (nil: no read, the piece is "unknown").
        func readField() -> UInt64? {
            guard reads < Self.fieldReads, spent < Self.fieldBudget else { field = Self.weaker(field, "unknown"); return nil }
            let t = desktopHostMicros(), deadline = t &+ (Self.fieldBudget - spent)
            var kind = window.map { env.typedField($0, deadline: deadline) } ?? env.frontTypedField(deadline: deadline)
            let end = desktopHostMicros()
            if end > deadline { kind = Self.weaker(kind, "unknown") }
            field = Self.weaker(field, kind)
            spent &+= end &- t; reads += 1
            return t
        }
        for chunk in Self.chunks(string) {
            guard lockedUnlessRevoked({ () -> Bool in
                // Astra r16 (P0 #3): the whole authorization is retried (at most three times) when it
                // went stale before the post.
                for attempt in 0..<3 {
                    var fieldAt: UInt64?
                    if id != nil {
                        guard self.stillFor(watch, window), self.deliverable() else { reason = self.whyNot(watch, window, way: delivery); return false }
                        fieldAt = readField()
                    }
                    // Astra r15: all field work before the recipient check, which comes last.
                    guard self.stillFor(watch, window), self.deliverable(), env.isRecipient(window, delivery: delivery) else {
                        reason = self.whyNot(watch, window, way: delivery); return false
                    }
                    let authorized = desktopHostMicros()
                    guard self.deliverable(), self.stillFor(watch, window) else { reason = self.whyNot(watch, window, way: delivery); return false }
                    // Astra r3 #13: an event that could not be made is a failure, never "posted".
                    // Astra r4 #4: and nothing after the stream closed, however late in the checks.
                    // Astra r16 (P0 #3/#4): inside the post's critical section, after its own secure-input
                    // sample: the recipient check no older than `recipientFresh` (else all again), and the
                    // field evidence no older than `fieldFresh` from the start of its read (else "unknown").
                    var made = true, stale = false
                    guard self.postIfOpen(intent, {
                        let secure = id != nil && env.secureInputOn()
                        let now = desktopHostMicros()
                        guard now &- authorized <= Self.recipientFresh else { stale = true; return false }
                        if secure { field = "secure" }
                        if id != nil, fieldAt.map({ now &- $0 > Self.fieldFresh }) ?? true { field = Self.weaker(field, "unknown") }
                        made = env.text(chunk, window: window, delivery: delivery); return made
                    }) else {
                        if stale, attempt < 2 { continue }
                        reason = stale ? "not_ready" : made ? self.notPosted(intent) : "post_failed"; return false
                    }
                    return true
                }
                reason = "not_ready"; return false
            }) == true else { textFailed(id, reason, intent: intent); return }
        }
        noteInput("text", posted: true)
        textDone(id, ok: true, field: field)
    }

    /// The less revealing of two `text_done.field` values (secure < unknown < unverified < remote < plain).
    /// Astra r13: at most this many field reads, and this much time in them, per `text`.
    public static var fieldReads = 8
    /// Astra r19: the most one remote step's field read may take (µs).
    public static var remoteFieldRead: UInt64 = 50_000
    /// Astra r17: the most code points one character of a `text` may have.
    public static var maxCharacterScalars = 64
    /// Astra r16: field evidence older than this (µs, from the start of its read to the post) is "unknown".
    public static var fieldFresh: UInt64 = 30_000
    /// Astra r16: a recipient check older than this (µs) at the post: the authorization is done again.
    public static var recipientFresh: UInt64 = 30_000
    public static var fieldBudget: UInt64 = 250_000
    public static func weaker(_ a: String, _ b: String) -> String {
        let order = ["secure", "unknown", "unverified", "remote", "plain"]
        return (order.firstIndex(of: a) ?? 0) <= (order.firstIndex(of: b) ?? 0) ? a : b
    }

    private func textFailed(_ id: Int?, _ reason: String?, intent: Int?, dropped wasDropped: Bool = true) {
        noteInput("text", posted: false, reason: reason)
        textDone(id, ok: false, reason: reason)
        guard reason != "closed" else { return }
        // Astra r9/r10 (P2): the phone moving on is no lost target.
        if wasDropped, reason != "superseded" { dropped() }
        markFailure(intent)
    }

    /// Build 107 (R1-B): the next step of `remoteJob`: one key (Shift / Option as the layout
    /// needs, `DesktopKeyLayout`) after the recipient check, then the next turn; or a run of
    /// characters without a key, by the clipboard (`remotePaste`). Done (or stopped): answered,
    /// the clipboard put back on a failure, the waiting messages replayed.
    private func remoteStep() {
        guard var job = remoteJob else { return }
        func finish(_ ok: Bool, _ reason: String?) {
            remoteJob = nil
            if ok { noteInput("text", posted: true); textDone(job.textID, ok: true, field: job.secureSeen ? "secure" : job.fieldUnknown ? "unknown" : "remote") }
            else {
                restoreMine(); textFailed(job.textID, reason, intent: job.intent)
            }
            drainDeferred()
        }
        if let why = job.cancelled { finish(false, why); return }
        guard !ended, !isRevoked, !isClosed else { finish(false, "closed"); return }
        if macState.locked { finish(false, "locked"); return }
        guard let first = job.rest.first else { finish(true, nil); return }
        // Astra r2/r3 #10: the focus lock is never waited for on this queue (another stream may
        // hold it through a slow activation): tried, else the next turn, for up to 2 s.
        func lockOrWait() -> Bool {
            if focusLock.try() { job.waitingSince = nil; remoteJob = job; return true }
            let since = job.waitingSince ?? desktopHostMicros()
            job.waitingSince = since
            remoteJob = job
            if desktopHostMicros() &- since > Self.remoteLockWait { finish(false, "busy") } else { nextRemoteStep(job.serial, after: Self.remoteLockRetry) }
            return false
        }
        if !job.prepared {
            // Astra r5 #10: made the recipient off the session queue (raising a window and the AX
            // checks can take a while; ping, revocation and teardown are not held up meanwhile),
            // the focus lock tried until 2 s after the request; the run goes on here afterwards.
            guard !job.preparing else { return }
            job.preparing = true
            remoteJob = job
            let env = self.env, lock = focusLock, serial = job.serial, window = job.window, way = job.delivery, intent = job.intent
            let deadline = (job.waitingSince ?? desktopHostMicros()) &+ Self.remoteLockWait
            stateLock.withLock { remoteLive = serial }
            // Astra r6 (P1): the 2 s hold here even when that queue is held up (another activation):
            // not made the recipient by then, the run is answered `busy` and the step, when it
            // comes, does nothing.
            let left = Double(deadline &- min(deadline, desktopHostMicros())) / 1_000_000
            queue.asyncAfter(deadline: .now() + left + 0.02) { [weak self] in
                guard let self, let j = self.remoteJob, j.serial == serial, j.preparing else { return }
                self.remoteJob?.cancelled = j.cancelled ?? "busy"
                self.stopPreparingRemote()
                self.drainDeferred()
            }
            activationQueue.async { [weak self] in
                var outcome: (ok: Bool, why: String) = (false, "busy")
                while let self, !self.isClosed {
                    // Still wanted (not stopped, superseded or out of time), and the Mac unlocked.
                    guard self.stateLock.withLock({ self.remoteLive == serial }), desktopHostMicros() <= deadline else { break }
                    if lock.try() {
                        // Astra r8 (P1): the run, the stream and the phone's target read together.
                        let live = { self.stateLock.withLock { self.remoteLive == serial && !self.revoked && !self.closed && (intent == nil || self.intentCounter == intent) }
                            && desktopHostMicros() <= deadline }
                        // Astra r7 (P1): still wanted after the live-state queries, right before the step.
                        let ok = live() && !self.isClosed && self.deliverable() && live() && env.prepareInput(window, keyboard: true, delivery: way)
                        outcome = (ok, ok ? "" : self.isClosed ? "closed" : !live() ? "busy" : !self.deliverable() ? "locked"
                                   : env.inputRefusal(window, keyboard: true, at: nil, delivery: way))
                        lock.unlock()
                        break
                    }
                    if desktopHostMicros() > deadline { break }
                    usleep(UInt32(Self.remoteLockRetry * 1_000_000))
                }
                self?.queue.async { self?.remotePrepared(serial, ok: outcome.ok, why: outcome.why) }
            }
            return
        }
        // Astra r19 (P0): a password box of the client app itself (its login or authentication
        // window), recognisable through AX, makes the run `secure`; read before the step's checks.
        if !job.secureSeen {
            if job.fieldSpent >= Self.fieldBudget { job.fieldUnknown = true } else {
                let started = desktopHostMicros()
                let kind = env.typedField(job.window, deadline: started &+ min(Self.remoteFieldRead, Self.fieldBudget &- job.fieldSpent))
                job.fieldSpent &+= desktopHostMicros() &- started
                if kind == "secure" { job.secureSeen = true }
            }
            remoteJob = job
        }
        if let stroke = job.layout?.stroke(for: first) {
            guard lockOrWait() else { return }
            defer { focusLock.unlock() }
            let env = self.env
            var reason: String?
            let ok: Bool = {
                // Astra r17 (P0 #4): the recipient evidence no older than `recipientFresh` inside the
                // post's critical section (after the secure-input sample); stale: checked again, at
                // most three times. A key not posted is never counted (nothing duplicated).
                for attempt in 0..<3 {
                    guard self.stillFor(job.watch, job.window), self.deliverable(), env.isRecipient(job.window, delivery: job.delivery) else {
                        reason = self.whyNot(job.watch, job.window); return false
                    }
                    // Astra r18 (P0 #1): the exact check's time; the app in front only vetoes.
                    let authorized = desktopHostMicros()
                    // Astra r2 #4: the app in front once more, right before the key.
                    guard self.deliverable(), self.stillFor(job.watch, job.window), env.stillFront(job.window, delivery: job.delivery) else {
                        reason = self.whyNot(job.watch, job.window); return false
                    }
                    var made = true, moved = false, stale = false, secure = false
                    guard self.postIfOpen(job.intent, {
                        secure = env.secureInputOn()
                        guard desktopHostMicros() &- authorized <= Self.recipientFresh else { stale = true; return false }
                        // Astra r12 #3: the key codes are the layout's it was read under.
                        guard env.keyLayoutGeneration() == job.layoutGen else { moved = true; return false }
                        made = env.keys([stroke], window: job.window, delivery: job.delivery); return made
                    }) else {
                        if secure { job.secureSeen = true }
                        if stale, attempt < 2 { continue }
                        reason = stale ? "not_ready" : moved ? "layout_changed" : made ? self.notPosted(job.intent) : "post_failed"; return false
                    }
                    if secure { job.secureSeen = true }
                    return true
                }
                reason = "not_ready"; return false
            }()
            guard ok else { finish(false, reason); return }
            job.rest = job.rest.dropFirst()
            remoteJob = job
            // Astra r3 #13: the last key posted is the run done (a watch arriving now finds nothing to stop).
            if job.rest.isEmpty { finish(true, nil); return }
            nextRemoteStep(job.serial, after: Self.remoteKeyGap)
            return
        }
        var j = job.rest.startIndex
        while j < job.rest.endIndex, job.layout?.stroke(for: job.rest[j]) == nil { j = job.rest.index(after: j) }
        let run = String(job.rest[..<j])
        // Astra r14 (P1 #3), r15 (P2): the layout it was resolved under no longer current: nothing written.
        guard env.keyLayoutGeneration() == job.layoutGen else { finish(false, "layout_changed"); return }
        guard job.layout?.pasteKey != nil else { finish(false, "no_paste_key"); return }
        guard run.utf8.count <= Self.maxClipboard, let board = env.pasteboard() else { finish(false, "no_clipboard"); return }
        job.rest = job.rest[j...]
        remoteJob = job
        pasteSerial += 1
        let pending = PendingPaste(id: pasteSerial, string: run, rect: job.rect, window: job.window, delivery: job.delivery, generation: job.watch,
                                   intent: job.intent, remote: true)
        pendingPaste = pending
        // A save still held (the board holds the last run): reused, never a save of that run.
        if let save = clip.heldSave(board) { var b = pending; b.borrowed = save; pendingPaste = b; finishRemotePaste(b, board: board, snapshot: nil); return }
        takeSnapshot(pending, board: board)
    }
    /// The run's first step came back (Astra r5 #10): on to its keys, or answered.
    private func remotePrepared(_ serial: Int, ok: Bool, why: String) {
        guard var job = remoteJob, job.serial == serial, job.preparing else { return }
        stateLock.withLock { if remoteLive == serial { remoteLive = nil } }
        job.preparing = false
        guard ok, job.cancelled == nil, !ended, !isRevoked, !isClosed else {
            remoteJob = nil
            textFailed(job.textID, job.cancelled ?? (isClosed ? "closed" : isRevoked ? "revoked" : macState.locked ? "locked" : why), intent: job.intent)
            drainDeferred()
            return
        }
        job.prepared = true
        job.waitingSince = nil
        remoteJob = job
        remoteStep()
    }

    /// Astra r6 (P1): a run still being made the recipient stops now (superseded, or out of time):
    /// answered, its step (when it comes back) does nothing.
    private func stopPreparingRemote() {
        guard let job = remoteJob, job.preparing else { return }
        stateLock.withLock { remoteLive = nil }
        remoteJob = nil
        textFailed(job.textID, job.cancelled ?? "busy", intent: job.intent)
    }
    /// The run whose first step is under way off this queue (stateLock): cleared, the step stands down.
    private var remoteLive: Int?

    /// Astra r2/r3 #10: how long (host µs) and how often a run tries for the focus lock before giving up.
    static let remoteLockWait: UInt64 = 2_000_000
    static let remoteLockRetry = 0.005

    private func nextRemoteStep(_ serial: Int, after seconds: Double) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.remoteJob?.serial == serial, self.pendingPaste == nil else { return }
            self.remoteStep()
        }
    }

    /// The rest of a remote client's run once the owner's clipboard is saved (or a save is held):
    /// written, then after `remotePasteSettle` the recipient and the board checked (it must still
    /// hold exactly this write: Astra r1 #5) and ⌘V (the layout's Command-layer V). The save is put
    /// back `remoteClipboardRestore` after the last ⌘V (`DesktopClipboardHold`).
    private func finishRemotePaste(_ p: PendingPaste, board: DesktopPasteboard, snapshot: (items: [[String: Data]], count: Int)?) {
        func fail(_ reason: String) {
            pendingPaste = nil
            if remoteJob?.cancelled == nil { remoteJob?.cancelled = reason }
            remoteStep()
        }
        // The snapshot's timeout no longer applies (a wait below comes back here itself).
        pendingPaste?.written = true
        guard !ended, !isRevoked, !isClosed else { fail("closed"); return }
        if let why = remoteJob?.cancelled { fail(why); return }
        if macState.locked { fail("locked"); return }
        guard p.generation == inputEpoch else { fail("superseded"); return }
        // Astra r13 (P1 #3): a retaken snapshot of anything but the hold's own put-back: the owner's change.
        if let e = p.expectCount, let snapshot, snapshot.count != e { fail("clipboard_changed"); return }
        let layoutGen = remoteJob?.layoutGen
        guard env.keyLayoutGeneration() == layoutGen else { fail("layout_changed"); return }
        guard let pasteKey = remoteJob?.layout?.pasteKey else { fail("no_paste_key"); return }
        // Astra r2 #5/#6/#16: the write's identity is its own clearing of the board; the snapshot
        // is checked against the board right before; the hold waits out any stream's last ⌘V.
        let written: Int
        // Astra r7 #3: the stream, the Mac's state as it is now and the target, right before the board.
        var token: Int?
        var layoutMoved = false
        switch clip.write(p.string, to: board, snapshot: snapshot, save: p.borrowed, fresh: p.expectCount != nil, check: {
            // Astra r14/r15: and its ⌘V key still the layout's, compared last (after the live query).
            guard self.deliverable() && !self.isClosed && self.stillRequested(p.intent) else { return false }
            guard env.keyLayoutGeneration() == layoutGen else { layoutMoved = true; return false }
            return true
        }, quick: {
            // Astra r17: no system query: the stream, the request and the layout once more.
            guard !self.isClosed && self.stillRequested(p.intent) else { return false }
            guard env.keyLayoutGeneration() == layoutGen else { layoutMoved = true; return false }
            return true
        }, onToken: { token = $0 }) {
        case .written(let c): written = c
        case .wait(let seconds):
            queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, self.pendingPaste?.id == p.id else { return }
                self.finishRemotePaste(p, board: board, snapshot: snapshot)
            }
            return
        case .unsaved where snapshot == nil && p.borrowed != nil:
            // Astra r11 (P1 #4): it borrowed a save that was put back meanwhile (another run cancelled):
            // a snapshot of its own now, never "unsaved" without one being tried. Astra r13/r14 (P1):
            // only of that very save's put-back, read once, and the snapshot must be of exactly that
            // count; anything else (the owner copied, another save's put-back) is the owner's change.
            guard p.snapshots < 2, let save = p.borrowed, let count = clip.ownRestoreCount(board, save: save) else { fail("clipboard_changed"); return }
            pendingPaste?.written = false
            pendingPaste?.borrowed = nil
            pendingPaste?.expectCount = count
            pendingPaste?.snapshots += 1
            takeSnapshot(pendingPaste ?? p, board: board); return
        case .unsaved: fail("clipboard_unsaved"); return
        case .changed: fail("clipboard_changed"); return
        case .refused, .lost: fail(layoutMoved ? "layout_changed" : stillRequested(p.intent) ? "clipboard_write_failed" : "superseded"); return
        }
        clipWritten = written; clipToken = token
        let paste = DesktopKeyStroke(code: pasteKey, command: true, character: "")
        queue.asyncAfter(deadline: .now() + Self.remotePasteSettle) { [weak self] in
            guard let self, self.pendingPaste?.id == p.id else { return }
            if let why = self.remoteJob?.cancelled { fail(why); return }
            if self.macState.locked { fail("locked"); return }
            // Astra r19 check: the client's own field once more after the settle (a password box
            // focused meanwhile makes the run secure), before the ⌘V's checks.
            if let job = self.remoteJob, !job.secureSeen,
               self.env.typedField(job.window, deadline: desktopHostMicros() &+ Self.remoteFieldRead) == "secure" { self.remoteJob?.secureSeen = true }
            self.pastePosted(p, board: board, written: written, key: paste)
        }
    }

    /// The remote run's ⌘V after its settle: the recipient checked (AX), then under the hold the
    /// board (exactly this write), the stream and the app in front once more and the key posted,
    /// with no other write or put-back in between (`DesktopClipboardHold.paste`).
    private func pastePosted(_ p: PendingPaste, board: DesktopPasteboard, written: Int, key: DesktopKeyStroke) {
        func fail(_ reason: String) {
            pendingPaste = nil
            if remoteJob?.cancelled == nil { remoteJob?.cancelled = reason }
            remoteStep()
        }
        guard pendingPaste?.id == p.id else { return }
        if let why = remoteJob?.cancelled { fail(why); return }
        guard focusLock.try() else {
            let since = remoteJob?.waitingSince ?? desktopHostMicros()
            remoteJob?.waitingSince = since
            if desktopHostMicros() &- since > Self.remoteLockWait { fail("busy"); return }
            queue.asyncAfter(deadline: .now() + Self.remoteLockRetry) { [weak self] in self?.pastePosted(p, board: board, written: written, key: key) }
            return
        }
        remoteJob?.waitingSince = nil
        let env = self.env, clip = self.clip
        if env.secureInputOn() { remoteJob?.secureSeen = true }   // Astra r11
        var reason: String?
        var remoteLayoutMoved = false   // Astra r13 (P2)
        var staleInPost = false, secureAtPaste = false
        let ok: Bool = {
            defer { self.focusLock.unlock() }
            guard clip.owns(board, written: written) else { reason = "clipboard_changed"; return false }
            // Astra r7 #5: the exact check fresh for the key (again when the lock or board was slow).
            for _ in 0..<3 {
                guard self.stillFor(p.generation, p.window), self.deliverable(), env.isRecipient(p.window, delivery: p.delivery) else {
                    reason = self.whyNot(p.generation, p.window); return false
                }
                let checkedAt = desktopHostMicros()   // Astra r8 #4: timed from the exact check itself
                guard self.deliverable(), self.stillFor(p.generation, p.window) else { reason = self.whyNot(p.generation, p.window); return false }
                reason = clip.paste(board, written: written, restoreAfter: Self.remoteClipboardRestore, checkedAt: checkedAt, check: {
                    // Astra r5 #1: the Mac's state last, right before the key.
                    guard self.stillFor(p.generation, p.window), env.stillFront(p.window, delivery: p.delivery), self.deliverable() else {
                        return self.whyNot(p.generation, p.window)
                    }
                    return nil
                }, send: {
                    let gen = self.remoteJob?.layoutGen
                    return self.postIfOpen(p.intent) {
                        // Astra r12 #2: secure keyboard entry read right before the ⌘V (kept once seen).
                        if env.secureInputOn() { secureAtPaste = true }
                        // Astra r17 (P0 #4): the exact check no older than `recipientFresh` here.
                        guard desktopHostMicros() &- checkedAt <= Self.recipientFresh else { staleInPost = true; return false }
                        guard env.keyLayoutGeneration() == gen else { remoteLayoutMoved = true; return false }
                        return env.keys([key], window: p.window, delivery: p.delivery)
                    }
                })
                if secureAtPaste { remoteJob?.secureSeen = true }
                if staleInPost { reason = DesktopClipboardHold.staleCheck; staleInPost = false; continue }
                if reason != DesktopClipboardHold.staleCheck { break }
            }
            if reason == DesktopClipboardHold.staleCheck { reason = "busy" }
            if remoteLayoutMoved { reason = "layout_changed" }
            if reason == "post_failed" { reason = self.notPosted(p.intent) == "superseded" ? "superseded" : reason }   // Astra r9 (P2)
            return reason == nil
        }()
        guard ok else { fail(reason ?? "unknown"); return }
        pendingPaste = nil
        remoteStep()
    }

    /// The owner's clipboard back now, if this session wrote the board last (session queue).
    private func restoreMine() {
        guard let written = clipWritten else { return }
        clipWritten = nil
        let token = clipToken; clipToken = nil
        guard let board = env.pasteboard() else { return }
        // Astra r6 (P1): while revoking (the switch on the Mac, the App quitting) the put-back is
        // the hold's, off the caller's thread; the service's drain then waits it out.
        if stateLock.withLock({ revoked }) { if let token { clip.scheduleRestore(board, after: 0, token: token) }; return }
        // Changed since by someone else: the save is dropped (`holds`), the change stays.
        if board.changeCount == written { clip.restoreNow(board, token: token) } else { _ = clip.holds(board) }
    }

    /// Text in pieces of at most 16 UTF-16 units (one Unicode key event each), never splitting a
    /// character; a single longer character is a piece of its own, posted whole after one
    /// recipient check (review 3 #3; `DesktopInput.eventPieces` never cuts it inside a scalar).
    public static func chunks(_ string: String, units: Int = 16) -> [String] {
        var out: [String] = [], current = "", n = 0
        for ch in string {
            let c = ch.utf16.count
            if n > 0, n + c > units { out.append(current); current = ""; n = 0 }
            current.append(ch); n += c
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// The watched window could not be made the one that receives the event: it is dropped,
    /// never sent to whatever app is in front (review H4); the phone says so.
    /// Build 97 (A2): told once per press (click, down, key, text), and for motion at most every
    /// 2 s: a gesture whose events are all refused shows one notice, not one per event.
    /// Astra r14 (P2): `reason` (optional, new): `layout_changed` when the keyboard layout changed
    /// under a paste (older phones ignore it).
    /// 0.28.0: `other`: a window of another app covers the point (`cover_app_window_id`, with the
    /// window it covers and the display it is on; phones that know the field decide what to show).
    private func dropped(reason: String? = nil, cover: CGWindowID? = nil, other: (cover: CGWindowID, over: CGWindowID, display: UInt32?)? = nil) {
        let now = desktopHostMicros()
        // Build 110: a covering window is always told (the phone switches to it once).
        if cover == nil, other == nil, lostNotice.serial == pressSerial, now &- lostNotice.at < 2_000_000 { return }
        lostNotice = (pressSerial, now)
        var o: [String: Any] = ["t": "error", "code": "input_target_lost", "message": "The watched window could not be made to receive the input."]
        if let reason { o["reason"] = reason }
        if let other {
            o["cover_app_window_id"] = Int(other.cover); o["window_id"] = Int(other.over)
            if let d = other.display { o["cover_display_id"] = Int(d) }
            if let req = request["req"] { o["req"] = req }
            service?.log("desktop: press covered by a window of another app; told the phone")
        }
        if let cover { o["cover_window_id"] = Int(cover); service?.log("desktop: press covered by another window; told the phone") }
        send(o)
    }

    private func startCursor() {
        guard cursorTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.cursorTick() }
        timer.resume()
        cursorTimer = timer
    }

    /// `cursor` when the pointer moved (or entered / left the target), at most ~30 a second.
    private func cursorTick() {
        let tracked = track("cursor"); defer { untrack(tracked) }
        followSize()
        guard cursorLive, let location = env.cursorLocation() else { return }
        let rect: CGRect
        if let cached = targetRect, desktopHostMicros() - cached.at < 500_000 { rect = cached.rect }
        else if let (fresh, _) = currentRect(fresh: true) { rect = fresh } else { return }
        guard rect.width > 0, rect.height > 0 else { return }
        cursorTicks &+= 1
        if cursorTicks % 4 == 0, rect.contains(location), cursorAsking == nil { lookAtCursor() }
        let x = ((location.x - rect.minX) / rect.width * 10_000).rounded() / 10_000
        let y = ((location.y - rect.minY) / rect.height * 10_000).rounded() / 10_000
        let visible = rect.contains(location)
        if let last = lastCursor, last.0 == x, last.1 == y, last.2 == visible { return }
        lastCursor = (x, y, visible)
        sendCursor()
    }
    private var cursorLive: Bool {
        target != nil && !ended && !isClosed && !macState.locked &&
            frameLock.withLock { !frameClosed && !frameSealed && videoEpoch == generation }
    }
    private func sendCursor() {
        guard let c = lastCursor else { return }
        var m: [String: Any] = ["t": "cursor", "x": c.0, "y": c.1, "visible": c.2]
        if let cursorPicture { m["image"] = cursorPicture }
        pixelLock.withLock {
            guard !pixelsBlocked, cursorLive else { return }
            send(m, replacing: "cursor")
        }
    }

    // MARK: 0.28.0 — the cursor's picture, the Mac's sound, the desktop's gestures

    private var cursorTicks = 0
    private var cursorAsking: Int?
    /// The picture the Mac's cursor has now, and those this phone was sent already.
    private var cursorPicture: String?
    private var cursorSent: Set<String> = []   // pixelLock; one limit per phone connection

    /// Under pixelLock. Forget strictly those shapes removed from the
    /// writer's queue. Shapes sent before a lock are still in the phone's
    /// cache, so a sequence of locks must not reset the 64-image budget.
    private func discardLockedPictures() {
        connection.discardQueued { key in
            if key.hasPrefix("cursor_image:") {
                cursorSent.remove(String(key.dropFirst("cursor_image:".count)))
                return true
            }
            return key == "cursor" || key.hasPrefix("thumb:")
        }
    }

    /// About eight times a second while the pointer is over what is watched.
    private func lookAtCursor() {
        let token = generation
        cursorAsking = token
        env.cursorImage { [weak self] image in
            self?.queue.async {
                guard let self, self.generation == token, self.cursorAsking == token else { return }
                self.cursorAsking = nil
                guard self.cursorLive, self.lastCursor?.2 == true, image?.id != self.cursorPicture else { return }
                if let image {
                    let available = self.pixelLock.withLock {
                        guard !self.pixelsBlocked, self.cursorLive else { return false }
                        if self.cursorSent.contains(image.id) { return true }
                        guard self.cursorSent.count < 64,
                              self.send(["t": "cursor_image", "id": image.id, "png": image.png.base64EncodedString(),
                                         "width": image.width, "height": image.height, "hot_x": image.hotX, "hot_y": image.hotY],
                                        replacing: "cursor_image:" + image.id) else { return false }
                        self.cursorSent.insert(image.id)
                        return true
                    }
                    if !available {
                        if self.cursorPicture != nil { self.cursorPicture = nil; self.sendCursor() }
                        return
                    }
                }
                self.cursorPicture = image?.id
                self.sendCursor()
            }
        }
    }

    private var sound: DesktopAudioSource?
    private var soundUp = false
    /// The Mac's sound on or off (off with the watch). Its capture is apart from the picture's.
    /// `asked`: the phone's number for the request, told back with every `audio_state` about it (an
    /// answer to an earlier one never turns a later one off).
    private var soundAsked: Int?
    private func soundState(_ on: Bool, _ reason: String? = nil) {
        var o: [String: Any] = ["t": "audio_state", "on": on]
        if let reason { o["reason"] = reason }
        if let soundAsked { o["n"] = soundAsked }
        send(o)
    }
    private func audio(on: Bool, asked: Int? = nil) {
        guard on else {
            connection.closeAudio()
            guard let old = sound else { return }
            sound = nil
            old.onPacket = nil; old.onStopped = nil
            Task { await old.stop() }
            return
        }
        guard target != nil, stateLock.withLock({ audioWanted && !revoked && !closed }) else { return }
        soundAsked = asked
        guard sound == nil else { if soundUp { soundState(true) }; return }
        guard let source = env.makeAudio() else { soundState(false, "unavailable"); return }
        soundUp = false
        sound = source
        let epoch = connection.openAudio()
        // Locked, revoked or turned off in between: nothing starts (each is marked before it closes the sound).
        if stateLock.withLock({ revoked || closed || !audioWanted }) || frameLock.withLock({ frameSealed }) { connection.closeAudio(); sound = nil; return }
        source.onPacket = { [weak connection] packet, at in connection?.sendAudio(packet, timestampMicros: at, epoch: epoch) }
        source.onStopped = { [weak self, weak source] _ in
            self?.queue.async { if let self, self.sound === source { self.soundFailed() } }
        }
        Task { [weak self] in
            do {
                try await source.start()
                self?.queue.async { if let self, self.sound === source { self.soundUp = true; self.soundState(true) } }
            } catch {
                self?.queue.async { if let self, self.sound === source { self.soundFailed() } }
            }
        }
    }
    public static var systemSettleSeconds: Double = 0.25
    private func soundFailed() {
        audio(on: false)
        service?.log("desktop: sound stopped by itself or could not start")
        soundState(false, "failed")
    }

    /// `system{action}`: only while a whole display is watched.
    private func systemAction(_ m: [String: Any]) {
        guard case .display? = target, gestures.isEmpty else { systemRefused(m); return }
        // Another phone looks at this Mac too: what it is about to tap or type is for what is in front now.
        guard service?.otherWatches(self) != true else {
            noteInput("system", posted: false, reason: "other_watching"); systemRefused(m, "other_watching"); return
        }
        let receivedAt = dispatchReceivedAt ?? desktopHostMicros()
        guard let action = (m["action"] as? String).flatMap(DesktopSystemAction.init(rawValue:)) else { error("bad_request", "Unknown system action."); systemRefused(m); return }
        // Codex r1: as a press: unlocked as the Mac is now, no other session making a window front,
        // still the target the phone last asked for, and nothing of an earlier motion after it.
        let intent = Self.intent(m)
        pendingMove = nil; pendingScroll = nil
        pressSerial += 1
        var reason = "revoked"
        let done = lockedUnlessRevoked { () -> Bool in
            // (One right after another is fine: it goes to the desktop, not to the app coming forward.)
            // The wait for the lock counts: not long after the finger, nor while another app is being
            // brought forward (an activating launch that has not come back).
            guard desktopHostMicros() &- receivedAt <= Self.staleInputMicros else { reason = "stale"; return false }
            guard !Self.launchPending else { reason = "activation_pending"; return false }
            guard self.inputTarget() != nil else { reason = self.targetRefusal; return false }
            guard !self.isRevoked, !env.macState().locked, !self.frameLock.withLock({ self.frameSealed }) else { reason = "not_ready"; return false }
            guard self.postIfOpen(intent, { env.perform(action) }) else { reason = self.eligible(intent) ? "failed" : self.notPosted(intent); return false }
            // What is in front changes over the next moments: no session's input lands in between.
            _ = Self.beginActivation(for: Self.systemSettleSeconds, gesture: true)
            return true
        } ?? false
        noteInput("system", posted: done, reason: done ? nil : reason)
        // `ts`: input is taken again from then on. The phone takes none until it shows a picture
        // really taken after that (`front_shown`).
        var o: [String: Any] = ["t": "system_done", "action": action.rawValue, "ok": done]
        if done {
            let from = desktopHostMicros() + UInt64(Self.systemSettleSeconds * 1_000_000)
            o["ts"] = from
            frameLock.withLock { frontFrom = from }
            queue.asyncAfter(deadline: .now() + Self.systemSettleSeconds) { [weak self] in self?.confirmFront(from) }
        }
        send(o)
    }
    /// A desktop gesture whose first picture taken at or after this is still to come (frame lock).
    private var frontFrom: UInt64?
    /// `front_shown` for a picture taken at `taken` and stamped `ts`, if one is waited for (frame lock held).
    private func frontLocked(taken: UInt64, ts: UInt64) -> [String: Any]? {
        guard let from = frontFrom, taken >= from else { return nil }
        frontFrom = nil
        return ["t": "front_shown", "for": from, "ts": ts]
    }
    /// A Mac standing still sends no picture: a screenshot says whether the last one still holds.
    private func confirmFront(_ from: UInt64) {
        guard !ended, !isRevoked, !isClosed, frameLock.withLock({ frontFrom == from }) else { return }
        guard case .display? = target, desktopHostMicros() < from + 20_000_000 else { frameLock.withLock { frontFrom = nil }; return }
        settle(generation)
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.confirmFront(from) }
    }

    // MARK: P2 — apps and launch (docs/DESKTOP.md §4.3)

    /// `apps`: the installed regular apps, `running` when one of their windows is listed (list queue).
    private func apps() {
        let running = Set(env.windows().compactMap(\.bundleID))
        let list = env.installedApps().prefix(DesktopApps.maxListed).map { app -> [String: Any] in
            ["bundle_id": app.bundleID, "name": app.name, "running": running.contains(app.bundleID)]
        }
        send(["t": "apps", "apps": Array(list)], replacing: "apps")
    }

    /// `icons{bundle_ids}`: icons of apps that may have no window (the favourites).
    private func icons(_ m: [String: Any]) {
        let ids = (m["bundle_ids"] as? [String] ?? []).prefix(64).filter(DesktopApps.isValidBundleID)
        listQueue.async { self.sendIcons(Array(ids)) }
    }

    private func launch(_ m: [String: Any]) {
        guard let bundle = m["bundle_id"] as? String, DesktopApps.isValidBundleID(bundle) else { error("bad_request", "launch needs a bundle_id"); return }
        let activate = m["activate"] as? Bool ?? false
        // An activating launch changes the front app: it runs under the focus lock (off this queue),
        // waiting up to `activationWaitSeconds` for the callback, and counts as pending until the
        // callback itself, so no session's check-then-post spans it (review r4, r5).
        let env = self.env, lock = focusLock
        let start: (@escaping (Result<pid_t, DesktopLaunchError>) -> Void) -> Void = { done in
            guard activate else { env.launch(bundleID: bundle, activate: false, completion: done); return }
            self.activationQueue.async {
                let finished = DispatchSemaphore(value: 0)
                lock.withLock {
                    // Queued behind the lock: a stream that ended meanwhile launches nothing (review r5).
                    guard !self.isClosed else { return }
                    let serial = Self.beginActivation(for: Self.activationPendingCap)
                    env.launch(bundleID: bundle, activate: true) { result in
                        Self.endActivation(serial); done(result); finished.signal()
                    }
                    _ = finished.wait(timeout: .now() + Self.activationWaitSeconds)
                }
            }
        }
        start { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.ended else { return }
                switch result {
                case .success(let pid): self.send(["t": "launched", "bundle_id": bundle, "pid": Int(pid)])
                case .failure(.notFound): self.send(["t": "error", "code": "app_not_found", "bundle_id": bundle, "message": "No installed app with this bundle id."])
                case .failure(.failed): self.send(["t": "error", "code": "launch_failed", "bundle_id": bundle, "message": "The app could not be launched."])
                }
                // Its first window comes sooner than the next poll.
                for delay in [0.4, 1.2, 2.5] { self.publishWindowsSoon(after: delay) }
            }
        }
    }

    /// Build 103 (P0-4): `close_window{window_id}` presses the window's close button; the app's own
    /// save sheet, if any, shows (and is offered to the phone as a dialog). `closed{window_id, result}`.
    private func closeWindow(_ m: [String: Any]) {
        guard let id = (m["window_id"] as? NSNumber)?.uint32Value else { error("bad_request", "close_window needs a window_id"); return }
        let env = self.env
        let asked = DispatchTime.now().uptimeNanoseconds
        // Build 105 (J7 gate): the window as the phone was last offered it (the list is at most about
        // a second old), not a fresh inventory: on a busy Mac the window lookup and the inventory took
        // 1.4 s and 6 s (WindowServer / LaunchServices, not Accessibility). The press still checks the
        // window is that one (its app's AX window with this id; the dev host: its own window with this
        // id), and the protected apps are checked from the same entry.
        let offer = offeredWindow(id)
        actionQueue.async {
            func ms(_ from: UInt64) -> Int { Int((DispatchTime.now().uptimeNanoseconds - from) / 1_000_000) }
            let wait = ms(asked)
            // Only a window the phone is offered (the list it was sent), of the same launch of its
            // app (Codex b105 r4 #1: checked at action time; a pid reused since is not that app).
            guard let offer, offer.isSameLaunch(env) else {
                if let offer { self.forgetLaunch(offer.info.pid) }
                self.queue.async { self.service?.log("desktop: close_window timing wait=\(wait) close=0 ms"); self.send(["t": "closed", "window_id": Int(id), "result": "window_not_found"]) }; return
            }
            // Codex b103 r1: the Mac may have locked, or the phone gone, meanwhile.
            guard !self.isClosed else { return }
            guard !env.macState().locked else { self.queue.async { if !self.ended { self.lockedRefusal() } }; return }
            // Codex b103 r2 #1: asked again right before the press (the AX lookup of the button may be slow).
            let pressed = DispatchTime.now().uptimeNanoseconds
            _ = DesktopWindows.takeCloseStats()
            let result = env.closeWindow(offer.info) { !self.isClosed && !env.macState().locked }
            let ax = DesktopWindows.takeCloseStats()
            // Durations only (desktop.log): the wait for this queue, the close, its AX reads and press.
            let line = "wait=\(wait) close=\(ms(pressed)) ms" + (ax.map { " (ax reads \($0.readsMs), press \($0.pressMs))" } ?? "")
            self.queue.async {
                guard !self.ended else { return }
                if result == .blocked { self.lockedRefusal(); return }
                self.service?.log("desktop: close_window timing \(line)")
                self.service?.log("desktop: close_window \(result.rawValue)")
                self.send(["t": "closed", "window_id": Int(id), "result": result.rawValue])
            }
            for delay in [0.1, 0.3, 0.6, 1.0, 2.5] { self.publishWindowsSoon(after: delay) }
        }
    }

    /// Build 105: each listed pid's launch (process start time), read when the pid first appears in the
    /// list (kept only when readable), dropped when it leaves (list queue only).
    private var launchOf: [pid_t: Double] = [:]
    /// A pid whose launch no longer matches: read again with the next list (any queue).
    private func forgetLaunch(_ pid: pid_t) { listQueue.async { self.launchOf.removeValue(forKey: pid) } }
    /// Build 105: the windows in the list last sent to the phone, by id (list queue writes, any reads).
    private let offeredLock = NSLock()
    private var offered: [UInt32: Offer] = [:]
    private func offeredWindow(_ id: UInt32) -> Offer? { offeredLock.withLock { offered[id] } }
    struct Offer {
        let info: DesktopWindows.Info
        /// The process's start time when offered (nil: not readable then).
        let started: Double?
        /// The pid still belongs to the launch that was offered (a cheap sysctl; no LaunchServices).
        /// Codex b105 cache review (P0): both launches must be known and equal (an unreadable one is
        /// never "the same", so an unknown launch is never acted on).
        func isSameLaunch(_ env: DesktopEnvironment) -> Bool {
            guard let started, let now = env.processStart(info.pid) else { return false }
            return now == started
        }
    }

    /// Build 103 (P0-4): `quit_app{window_id}` asks the app owning that window to quit, as ⌘Q
    /// (never a force quit; never Kitestring, Finder, the login window or system UI).
    /// `quit{window_id, result}`; the list follows as its windows go.
    private func quitApp(_ m: [String: Any]) {
        guard let id = (m["window_id"] as? NSNumber)?.uint32Value else { error("bad_request", "quit_app needs a window_id"); return }
        let env = self.env
        // Build 105: as close_window, the window as last offered (no fresh inventory); its app is
        // asked by pid, which `quit` checks again (running, not protected) right before asking.
        let offer = offeredWindow(id)
        actionQueue.async {
            guard let offer else {
                self.queue.async { self.send(["t": "quit", "window_id": Int(id), "result": "window_not_found"]) }; return
            }
            guard !self.isClosed else { return }
            guard !env.macState().locked else { self.queue.async { if !self.ended { self.lockedRefusal() } }; return }
            // Codex b105 r4 #1: the offered launch only; a pid another process took since is never
            // asked to quit (as an app already gone).
            guard offer.isSameLaunch(env) else {
                self.forgetLaunch(offer.info.pid)
                self.queue.async { if !self.ended { self.send(["t": "quit", "window_id": Int(id), "result": DesktopQuitResult.notRunning.rawValue]) } }; return
            }
            let result = env.quitApp(pid: offer.info.pid) { !self.isClosed && !env.macState().locked }
            self.queue.async {
                guard !self.ended else { return }
                if result == .blocked { self.lockedRefusal(); return }
                self.service?.log("desktop: quit_app \(result.rawValue)")
                self.send(["t": "quit", "window_id": Int(id), "result": result.rawValue])
            }
            for delay in [0.5, 1.5, 3.0, 6.0] { self.publishWindowsSoon(after: delay) }
        }
    }

    private func openSettings(_ m: [String: Any]) {
        guard let name = m["pane"] as? String, let pane = DesktopSettingsPane(rawValue: name) else {
            error("bad_request", "Unknown settings pane."); return
        }
        // Settings comes to the front: under the focus lock, off this queue, then pending for a settle
        // window (no callback) so no session's check-then-post spans it (review r5).
        let env = self.env, lock = focusLock
        activationQueue.async { [weak self] in
            guard let self else { return }
            var serial: Int?
            let opened: Bool? = lock.withLock {
                guard !self.isClosed else { return nil }
                let ok = env.open(settings: pane)
                // The settle window starts once the open returned, before the lock is let go (review r6).
                if ok { serial = Self.beginActivation(for: Self.settingsSettleSeconds) }
                return ok
            }
            guard let opened else { return }
            self.queue.async {
                guard !self.ended else { return }
                guard opened else { self.error("launch_failed", "System Settings could not be opened."); return }
                self.send(["t": "settings_opened", "pane": pane.rawValue, "bundle_id": DesktopSettingsPane.settingsBundleID])
                for delay in [0.4, 1.2, 2.5] { self.publishWindowsSoon(after: delay) }
            }
            // Build 108 (R2-B): the settle window ends as soon as Settings is the app in front (and
            // `settingsReadyGrace` more for its window), not after the whole 1.5 s: a first tap on it
            // is no longer refused (`activation_pending`). The 1.5 s stays the cap.
            // Watched on a queue of its own (the activation queue serves the motion of this stream).
            if let serial {
                DispatchQueue.global(qos: .userInitiated).async {
                    let start = desktopHostMicros()
                    while desktopHostMicros() &- start < UInt64(Self.settingsSettleSeconds * 1_000_000) {
                        if env.frontBundleID() == DesktopSettingsPane.settingsBundleID {
                            usleep(UInt32(Self.settingsReadyGrace * 1_000_000))
                            break
                        }
                        usleep(10_000)
                    }
                    Self.endActivation(serial)
                }
            }
        }
    }

    // MARK: P2 — phone layout (手机版式)

    private var owner: ObjectIdentifier { ObjectIdentifier(self) }

    /// `fit{window_id, w, h}`: the watched window resized to the phone's aspect; its original frame
    /// is recorded first (write-ahead) and put back on `restore`, when the watch moves on or ends,
    /// or the stream closes (docs/DESKTOP.md §4.3; review 2 B4, B7).
    private func fit(_ m: [String: Any]) {
        guard let id = (m["window_id"] as? NSNumber)?.uint32Value, case .window(id)? = target,
              var w = Self.number(m, "w"), var h = Self.number(m, "h"), w > 0, h > 0 else { error("bad_request", "fit needs the watched window_id, w and h"); return }
        // Bounded (review 3 #10): only the aspect and a phone-sized height matter.
        w = min(max(w, 1), 100_000); h = min(max(h, 1), 100_000)
        guard env.permissions().accessibility else { error("accessibility_denied", "Accessibility is not allowed for Kitestring on this Mac."); return }
        guard let info = env.window(id) else { error("window_not_found", "The watched window is gone."); return }
        let book = frames, env = self.env, me = owner
        var unsaved = false
        let result: (frame: CGRect, actual: CGRect?)? = book.serialized {
            let original: CGRect
            switch book.claim(windowID: id, pid: info.pid, current: info.frame, owner: me, requiresWrite: true) {
            case .inUse: return nil
            // Review 3 (#2): the original could not be journaled: the window is not touched.
            case .unsaved: unsaved = true; return nil
            case .fresh(let o), .existing(let o): original = o
            }
            let visible = env.visibleFrame(containing: original) ?? original
            let frame = DesktopPhoneLayout.frame(requested: CGSize(width: w, height: h), original: original, visible: visible)
            // AX may accept an unsupported size or time out and still return
            // the unchanged frame. A move alone is not a successful resize.
            func sameSize(_ a: CGRect, _ b: CGRect) -> Bool {
                abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
            }
            guard let actual = env.setFrame(info, to: frame), actual.width.isFinite, actual.height.isFinite,
                  actual.width > 0, actual.height > 0, sameSize(actual, frame) || !sameSize(actual, original) else {
                // It may have moved part way: back to the original; the record stays unless that
                // is verified.
                _ = book.restore(id, in: env)
                return (frame, nil)
            }
            return (frame, actual)
        }
        if unsaved { error("fit_failed", "The window's frame could not be recorded; it was not resized."); return }
        guard let result else { error("fit_failed", "Another viewer has resized this window."); return }
        guard let actual = result.actual else {
            // Older phones repeat a remembered fit on a stream following
            // fit_failed. Report the outstanding original on this error,
            // without triggering a new capture.
            send(["t": "error", "code": "fit_failed", "message": "The window could not be resized.",
                  "window_id": id, "layout_original": frames.restorable(id, pid: info.pid, by: me)])
            return
        }
        send(["t": "fitted", "window_id": id, "width": Int(actual.width.rounded()), "height": Int(actual.height.rounded()),
              "requested_width": Int(result.frame.width), "requested_height": Int(result.frame.height)])
        refreshCapture()
    }

    /// `restore{window_id}`: `restored` only when the window is verifiably back (or was never
    /// resized); `error{restore_failed}` otherwise, the record kept to be tried again.
    private func restore(_ m: [String: Any]) {
        guard let id = (m["window_id"] as? NSNumber)?.uint32Value else { error("bad_request", "restore needs a window_id"); return }
        // Checked inside the book's serialized section (review 3 #6): this stream's own record, or
        // an orphan of the window it watches; never another viewer's.
        let me = owner
        let watching = target == .window(id)
        switch frames.restore(id, in: env, allow: { holder in holder == me || (holder == nil && watching) }) {
        case .refused:
            error("restore_failed", "Another viewer has resized this window.")
        case .missing:
            error("window_not_found", "The window is gone.")
        case .restored(let frame):
            send(["t": "restored", "window_id": id, "width": Int(frame.width.rounded()), "height": Int(frame.height.rounded())])
        case .none:
            send(["t": "restored", "window_id": id])   // nothing was resized: it is as it was
        case .gone:
            error("window_not_found", "The window is gone.")
        case .failed:
            error("restore_failed", "The window could not be put back; it is tried again when the stream ends.")
        }
        if case .window(id)? = target { refreshCapture() }
    }

    /// Every window this stream resized, other than `except`, back to its frame; a record whose
    /// restore fails stays for the next chance.
    private func restoreFitted(except: CGWindowID?) {
        let me = owner
        for entry in frames.entries(owner: owner) where entry.windowID != except {
            _ = frames.restore(entry.windowID, in: env, allow: { $0 == me })
        }
    }

    /// The watch again as last asked (the window changed size, or a quality step): the capture
    /// re-reads the size; `stream` and a key frame follow.
    private func refreshCapture() {
        guard target != nil, !request.isEmpty else { return }
        // `watch` applies the current quality step to the asked box and frame rate.
        watch(request, reapply: true)
    }

    // MARK: P2 — adaptive quality and the refinement frame

    private var lastEvidenceMicros: UInt64 = 0

    /// Every watch (Codex b104 r1 #3): the terminal check runs for fixed-rate ones too.
    private func startAdaptive() {
        guard adaptTimer == nil else { return }
        connection.onRoundTrip = { [weak self] rtt in
            self?.queue.async { [weak self] in
                guard let self else { return }
                let now = desktopHostMicros()
                if now &- self.lastEvidenceMicros >= 1_000_000 {
                    self.lastEvidenceMicros = now
                    self.service?.noteAck()
                }
                self.adaptive?.roundTrip(rtt, now: now)
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        var ticks = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            ticks += 1
            guard self.opening == nil, self.begunToken == self.generation else { return }
            // Build 104 (P0-B): the terminal's state is looked at every 100 ms; the change applies at once.
            let busy = self.service?.terminalActivity.isBusy ?? false
            // Round 3 (R3-C): the terminal going quiet starts the way back (a stage a second).
            let changed = busy != self.terminalBusy
            self.noteBusy(busy)
            let stage = busy ? nil : self.rampStage(desktopHostMicros())
            // Codex b104 r2 #4: also once after each start (the capture may have started at a frame
            // rate chosen before the terminal turned busy).
            if changed || self.reconcileBusy || stage != self.rampApplied, let base = self.adaptive?.step ?? self.fixedStep, self.source != nil {
                self.reconcileBusy = false
                self.rampApplied = stage
                let step = self.effective(base)
                self.apply(step); self.pace(step.bitrate)
            }
            self.refineIfStill()
            guard ticks % 10 == 0, let adaptive = self.adaptive else { return }
            // Build 104 (P0-B): the host over its CPU budget counts as congestion (a step down a second).
            if self.service?.terminalActivity.overBudget == true { self.frameLock.withLock { self.pressure += 1 } }
            let counts = self.frameLock.withLock { (pressure: self.pressure, skipped: self.starveSkips, captured: self.captures) }
            let step = adaptive.tick(dropped: self.connection.videoDropped + counts.pressure, skipped: counts.skipped, captured: counts.captured, now: desktopHostMicros())
            self.frameLock.withLock { self.adaptiveStatus = (adaptive.rtt, adaptive.level) }
            // Build 112: one line per level change or rebase (counts only), never per frame.
            if let event = adaptive.lastEvent { self.service?.log("desktop: " + event) }
            if let step { let e = self.effective(step); self.apply(e); self.pace(e.bitrate) }
        }
        timer.resume()
        adaptTimer = timer
    }

    /// B6 (build 97): a new step applied in place where it can be: the bitrate and the frame rate
    /// on the live encoder and capture (same window, same size, no raise, no forced key frame); a
    /// new scale needs a capture of another size (the watch re-applied, without raising the window).
    private func apply(_ step: DesktopAdaptive.Step) {
        let tracked = track("adapt"); defer { untrack(tracked) }
        encoder?.setBitrate(step.bitrate)
        if step.scale != applied.scale { refreshCapture(); return }
        guard step.fps != applied.fps, let source else { return }
        applied.fps = step.fps
        // Reuse is decided against the encoder's current rate, including
        // in-place changes since the last stream announcement.
        watchFPS = step.fps
        encoder?.setFrameRate(step.fps); connection.videoFPS = step.fps
        let token = generation
        chain(source) { [weak self] in
            guard let self, self.isCurrent(token) else { return }
            let ok = await source.setFrameRate(step.fps)
            if !ok { self.queue.async { if token == self.generation, self.source === source { self.refreshCapture() } } }
        }
    }

    /// Sharp text when the picture holds still: 400 ms after the last frame, the last picture once
    /// more as a key frame with more bits (once per still period).
    private func refineIfStill() {
        let tracked = track("refine"); defer { untrack(tracked) }
        guard let adaptive, let encoder else { return }
        // The still picture is chosen and the slot taken in one critical section (review r2): no
        // newer frame can be encoded in between; the slot is given back only after the refinement
        // is out and the bitrate restored.
        frameLock.lock()
        let now = desktopHostMicros()
        // Nor a still picture from before a gesture under a time after it.
        guard frontFrom == nil else { frameLock.unlock(); return }
        // Item 3 (build 100): with the low-latency H.264 rate control a still picture is encoded
        // once more as a delta after 150 ms (its quality converges at the bitrate's pace, without
        // a key frame's burst); the refinement after 400 ms is a delta there too.
        if encoder.lowLatency, now &- lastFrameAt > 150_000, stillReencodes == 0, lastPixels != nil, videoEpoch != nil,
           liveEncoder === encoder, !unsent, slot !== encoder, encoder.inFlight == 0, connection.videoReady {
            stillReencodes = 1
            unsent = true; unsentAt = now; lastMicros = now
            frameLock.unlock()
            pump()
            return
        }
        let pixels = lastPixels, idle = now &- lastFrameAt
        // 0.28.0: something that blinks or ticks (a text cursor, a clock, a spinner) ended each
        // pause and bought a key frame at 3 to 5 times the bitrate every half second. A change soon
        // after a refinement doubles the pause the next one waits for (to 3.2 s); a longer
        // quiet spell brings it back to 0.4 s.
        if idle < 400_000 {
            if refined { refineAfter = now &- refinedAt < 2_000_000 ? min(3_200_000, refineAfter * 2) : 400_000 }
            refined = false
        }
        let still = idle > refineAfter
        // Build 104 (P0-B): no refinement burst while the terminal is busy (it comes once it is not).
        guard still, !refined, !terminalBusy, busyEndedAt == nil, let pixels, let epoch = videoEpoch, liveEncoder === encoder, !unsent,
              CVPixelBufferGetWidth(pixels) == Int(encoder.width), CVPixelBufferGetHeight(pixels) == Int(encoder.height),
              slot !== encoder, encoder.inFlight == 0, connection.videoReady else { frameLock.unlock(); return }
        slot = encoder; refining = true
        let mine = ObjectIdentifier(encoder)
        refiner = mine
        frameLock.unlock()
        refined = true; refinedAt = now
        // Build 102 (P0-2): the refinement completes on the encoder's queue, not here; only its
        // own encoder's state is released (a hung one's comes back after it was replaced).
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            let released = self.frameLock.withLock { () -> Bool in
                guard self.refiner == mine else { return false }
                self.refining = false; self.refiner = nil
                if let slot = self.slot, ObjectIdentifier(slot) == mine { self.slot = nil }
                return true
            }
            if released { self.pump() }
        }
        if !encoder.refine(pixels, timestampMicros: desktopHostMicros(), factor: adaptive.mode.refineFactor, tag: epoch,
                           key: !encoder.lowLatency, done: finish) { finish() }
    }


    /// `quality{mode}`: another mode for the current watch.
    private func changeQuality(_ m: [String: Any]) {
        guard let name = m["mode"] as? String, DesktopQualityMode(rawValue: name) != nil else { error("bad_request", "Unknown quality."); return }
        guard target != nil else { request["quality"] = name; return }
        var next = request
        next["quality"] = name
        adaptive = nil
        // A link downgrade is the same target and watch request. Do not
        // raise the window again, reset its click, or extend the deadline.
        watch(next, reapply: true)
    }

    // MARK: P2 — follow focus

    private func startFocus() {
        focusQueue.async {
            guard self.focusTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.focusQueue)
            timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(250), leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.focusTick() }
            timer.resume()
            self.focusTimer = timer
        }
    }

    /// `focus{window_id, rect?}` when the watched window's focused text element moved, appeared or
    /// went (at most 4 a second; rect normalized inside the window).
    /// P0-5 (build 99): after a click of the phone, the next few checks also answer `click_focus`
    /// (whether the click left an editable element in focus; the phone raises or lowers its
    /// keyboard on it), with the click's point for the hit-test fallback (focus queue). `focus`
    /// itself keeps its meaning: the verified focused field, sent on change only.
    private var focusAnswers = 0
    private var focusClick: (point: CGPoint, window: CGWindowID?, seq: Int?, before: [Double]?)?
    /// Build 129: the whole display the click was on (focus queue; nil: a watched window).
    private var focusDisplay: DesktopDisplay?
    /// Astra r2 #19: the latest numbered click seen (focus queue), sent with `focus` (optional `seq`).
    private var focusSeq: Int?
    /// Astra r4 #19: the field in focus is known to be that click's (an answer that was not stale
    /// came); until then `focus` goes without `seq` (a phone keeps its tap).
    private var focusSeqConfirmed = true
    /// Build 103 (P0-1): six answers (about 1.4 s; some apps move their focus a moment after the
    /// click), and one log line per click with what the checks saw.
    static let focusAnswersPerClick = 6
    private var focusLogged = false
    private var focusClickSerial = 0
    private func clickedForFocus(at point: CGPoint, seq: Int?) {
        let until = desktopHostMicros() &+ 2_400_000
        let window = stateLock.withLock {
            if let id = watchedID, let seq { lateField = (id, point, seq, until) }
            else { lateField = nil }
            return watchedID
        }
        var display: DesktopDisplay?
        if window == nil, case .display(let id)? = target { display = env.displays().first { $0.id == id } }
        focusQueue.async {
            self.focusDisplay = display
            // The focus as it was before this click (Astra r2 #19: a stale field is not this click's).
            let before = self.lastFocus.flatMap { $0.0 == window ? $0.1 : nil }
            if let seq { self.focusSeq = seq; self.focusSeqConfirmed = false }
            self.focusAnswers = Self.focusAnswersPerClick; self.focusClick = (point, window, seq, before); self.focusLogged = false
            self.focusClickSerial &+= 1
            let serial = self.focusClickSerial
            self.focusQueue.asyncAfter(deadline: .now() + .milliseconds(120)) {
                // A flurry of earlier taps cannot spend a later tap's checks.
                guard serial == self.focusClickSerial, self.focusAnswers > 0 else { return }
                self.focusTick()
            }
        }
    }

    /// Build 103 (P0-1): the process whose page is exposed for this session's watch (focus queue).
    private var focusPid: pid_t?
    /// Astra r5 #6, r6 #7: the phone's number of the watch being started (with its capture's
    /// token; session queue), and the one `focus` observations carry (focus queue).
    private var streamEpoch: (token: Int, req: Int?)?
    private var focusReqSent: Int?
    private var lastFocusSecure = false
    /// Astra r7 #6, r8 #5 (focus queue): the replace keys of `focus` and `click_focus`, new at each
    /// change of the password flag in either (and at each new watch), so a later message never
    /// replaces an earlier one across a password change, whatever its kind.
    private var secureKeySerial = 0
    private var lastSecureSent = false
    private func focusWatch(_ next: DesktopTarget?, reset: Bool = true, req: Int? = nil) {
        var info: DesktopWindows.Info?
        if case .window(let id)? = next { info = env.window(id) }
        let env = self.env
        if reset { stateLock.withLock { lateField = nil } }
        focusQueue.async {
            if reset {
                self.focusReqSent = req; self.focusAnswers = 0; self.focusClick = nil
                self.focusClickSerial &+= 1; self.focusSeq = nil; self.focusSeqConfirmed = true
                self.focusDisplay = nil
            }
            // Astra r2 #14: a new watch (the same window reopened included) is told the focus
            // afresh (password field or not), never deduplicated against the previous watch.
            if reset { self.lastFocus = nil; self.lastFocusSecure = false; self.secureKeySerial += 1; self.lastSecureSent = false }
            guard info?.pid != self.focusPid else { return }
            if let old = self.focusPid { env.focusWatchEnded(pid: old) }
            self.focusPid = info?.pid
            if let info { env.focusWatchBegan(info) }
        }
    }

    private func focusTick() {
        guard !connection.isClosed else { focusTimer?.cancel(); focusTimer = nil; return }
        guard env.permissions().accessibility else { return }
        guard let id = stateLock.withLock({ watchedID }) else { displayFocusTick(); return }
        guard let info = env.window(id) else { return }
        let focused = env.focusProbe(info)
        let global = focused.rect
        // A click on the window watched before a switch is not answered for the new one (Codex r2).
        if focusAnswers > 0, let click = focusClick, click.window != id { focusAnswers = 0; focusClick = nil }
        // Some web fields take longer than six answers to actually focus.
        // Use only a real field covering the click, already found by the
        // ordinary focus timer. No more AX work, hit tests, or cursor guesses.
        if focusAnswers == 0, !focusSeqConfirmed, let seq = focusSeq, let g = global,
           let rect = DesktopFocus.normalized(g, in: info.frame),
           stateLock.withLock({
               guard let pending = lateField, pending.window == id, pending.seq == seq,
                     desktopHostMicros() <= pending.until, g.contains(pending.point) else { return false }
               lateField = nil
               return true
           }) {
            focusSeqConfirmed = true
            let secure = focused.probe?.maybeSecure == true
            if secure != lastSecureSent { lastSecureSent = secure; secureKeySerial += 1 }
            var o: [String: Any] = ["t": "click_focus", "window_id": id, "seq": seq, "rect": rect,
                                    "editable": true, "state": "editable"]
            if secure { o["secure"] = true }
            send(o, replacing: "click_focus.\(secureKeySerial).\(seq)")
        }
        if focusAnswers > 0 {
            focusAnswers -= 1
            var hint = global
            // Astra r2 #19: for a numbered click, the focused field is this click's only when it is
            // at the click (24 pt around it) or moved since the click (a confirmed transition).
            // Otherwise it may be the previous field, still reported for a moment: the answer is
            // unknown, without its rect, and the checks go on.
            var stale = false
            if let g = global, let click = focusClick, click.seq != nil,
               !g.insetBy(dx: -24, dy: -24).contains(click.point),
               !(click.before != nil && DesktopFocus.changed(click.before, DesktopFocus.normalized(g, in: info.frame))) {
                // (Astra r3 #19: with no field known before the click, only nearness counts.)
                stale = true
            }
            var hit: (rect: CGRect?, probe: DesktopFocusProbe?) = (nil, nil)
            if hint == nil, let at = focusClick?.point { hit = env.textProbe(at: at, in: info); hint = hit.rect }
            var (state, cursor) = Self.focusState(text: hint != nil, focused: focused.probe, hit: hit.probe, remoteClient: env.isRemoteClient(info),
                                                  cursor: { env.cursorShape() })
            if stale { state = .unknown }
            // Astra r5 #19: confirmed only by a field found for this click (not by an empty check).
            if focusClick?.seq != nil, focusClick?.seq == focusSeq, !stale, state == .editable, global != nil { focusSeqConfirmed = true }
            // Astra r5 #6: a subrole that could not be read counts as a password field.
            let secure = [focused.probe, hit.probe].contains { $0?.maybeSecure == true }
            // One content-free line per click: the first answer that finds text, else the last one.
            if !focusLogged, hint != nil || focusAnswers == 0 || state == .editable {
                focusLogged = true
                let via = global != nil ? "focused" : hit.rect != nil ? "hit" : state == .editable ? "cursor" : "none"
                service?.log("desktop: click_focus editable=\(state == .editable ? 1 : 0) via=\(via) state=\(state.rawValue) cursor=\(cursor.rawValue)"
                             + " answer=\(Self.focusAnswersPerClick - focusAnswers)"
                             + " focused[\(focused.probe?.line ?? "none")] hit[\(hit.probe?.line ?? "none")]")
            }
            // Astra r1 #2: `editable` keeps its old meaning (text found by AX), whatever the new
            // signals say; `state` carries the three-state decision for phones that read it.
            var o: [String: Any] = ["t": "click_focus", "window_id": id, "editable": hint != nil, "state": state.rawValue]
            if !stale, let r = hint.flatMap({ DesktopFocus.normalized($0, in: info.frame) }) { o["rect"] = r }
            let seq = focusClick?.seq
            if let seq { o["seq"] = seq }
            if secure { o["secure"] = true }
            // Build 107 (R1-C): for a numbered click (a phone that reads `state`), an editable
            // answer is the click's last (a later check finding the focus elsewhere for a moment no
            // longer takes the keyboard away again). An unnumbered click is answered as before.
            if state == .editable, let seq {
                stateLock.withLock { if lateField?.seq == seq, lateField?.window == id { lateField = nil } }
                focusAnswers = 0; focusClick = nil
            } else if focusAnswers == 0 { focusClick = nil }
            // Astra r7 #6: an answer that changes the password flag is never replaced by a later
            // one still unsent (only answers with the same flag coalesce).
            // Astra r8 #5: one counter for both kinds (a password change in either starts new keys
            // for both), and a numbered answer replaces only an answer to the same click.
            if secure != lastSecureSent { lastSecureSent = secure; secureKeySerial += 1 }
            send(o, replacing: "click_focus.\(secureKeySerial).\(seq ?? -1)")
        }
        let rect = global.flatMap { DesktopFocus.normalized($0, in: info.frame) }
        // Build 107 (Astra r1 #14): whether the focused field is a password field, told with the
        // focus (Tab moves it without a click); optional, only when true. Astra r6 #7: also when
        // its place could not be read (told without `rect`).
        let secureFocus = focused.probe?.maybeSecure == true
        if let last = lastFocus, last.0 == id, !DesktopFocus.changed(last.1, rect), secureFocus == lastFocusSecure { return }
        if lastFocus == nil || lastFocus?.0 != id, rect == nil, !secureFocus { lastFocus = (id, nil); lastFocusSecure = false; return }
        // Astra r7 #6: a change of the password flag is never replaced by a later observation still
        // unsent (only geometry with the same flag coalesces; order is kept).
        if secureFocus != lastSecureSent { lastSecureSent = secureFocus; secureKeySerial += 1 }
        lastFocus = (id, rect)
        lastFocusSecure = secureFocus
        var o: [String: Any] = ["t": "focus", "window_id": id]
        if let rect { o["rect"] = rect }
        if let req = focusReqSent { o["req"] = req }
        if secureFocus { o["secure"] = true }
        // Astra r2 #19: the latest numbered click this observation follows (a phone does not let
        // an observation from before its newest tap replace that tap).
        // Astra r4 #19: only once the field is confirmed as that click's (a stale field still
        // reported after the click never stands for it).
        if let focusSeq, focusSeqConfirmed { o["seq"] = focusSeq }
        send(o, replacing: "focus.\(secureKeySerial)")
    }

    /// Build 129: a click on a whole display is answered as one in a window is: the window under
    /// the click is asked (a password sheet, a system prompt, any app), only right after a click.
    /// `click_focus{display_id, …}` without `window_id` (older phones ignore it), its `rect` inside
    /// the display. No `focus` messages: nothing is followed on a display without a click.
    private func displayFocusTick() {
        guard focusAnswers > 0, let click = focusClick, click.window == nil, let display = focusDisplay else { return }
        focusAnswers -= 1
        let info = env.windowUnder(click.point)
        // A Chromium page is exposed while this display is watched, as for a watched window.
        if let info, info.pid != focusPid {
            if let old = focusPid { env.focusWatchEnded(pid: old) }
            focusPid = info.pid
            env.focusWatchBegan(info)
        }
        typealias Found = (rect: CGRect?, probe: DesktopFocusProbe?)
        let focused: Found = info.map { env.focusProbe($0) } ?? (nil, nil)
        // The focused field counts only at the click (24 pt around it): elsewhere it may be the
        // field from before, still reported for a moment.
        let near = focused.rect.map { $0.insetBy(dx: -24, dy: -24).contains(click.point) } ?? false
        let stale = focused.rect != nil && !near
        let hit: Found = focused.rect == nil ? info.map { env.textProbe(at: click.point, in: $0) } ?? (nil, nil) : (nil, nil)
        let hint = focused.rect ?? hit.rect
        var state = FocusState.unknown, cursor = DesktopCursorShape.unknown
        if let info, !stale {
            (state, cursor) = Self.focusState(text: hint != nil, focused: focused.probe, hit: hit.probe, remoteClient: env.isRemoteClient(info),
                                              cursor: { env.cursorShape() })
        }
        let secure = [focused.probe, hit.probe].contains { $0?.maybeSecure == true }
        if !focusLogged, state == .editable || focusAnswers == 0 {
            focusLogged = true
            service?.log("desktop: click_focus display editable=\(state == .editable ? 1 : 0) state=\(state.rawValue) cursor=\(cursor.rawValue)"
                         + " window=\(info == nil ? 0 : 1) stale=\(stale ? 1 : 0) focused[\(focused.probe?.line ?? "none")] hit[\(hit.probe?.line ?? "none")]")
        }
        var o: [String: Any] = ["t": "click_focus", "display_id": display.id, "editable": state == .editable, "state": state.rawValue]
        if !stale, let rect = hint.flatMap({ DesktopFocus.normalized($0, in: display.frame) }) { o["rect"] = rect }
        if let seq = click.seq { o["seq"] = seq }
        if secure { o["secure"] = true }
        if state == .editable || focusAnswers == 0 { focusAnswers = 0; focusClick = nil }
        if secure != lastSecureSent { lastSecureSent = secure; secureKeySerial += 1 }
        send(o, replacing: "click_focus.\(secureKeySerial).\(click.seq ?? -1)")
    }

    /// Build 129: how keys and text go to `window` now. A password field's go the way a keyboard's
    /// do (HID, the window's app in front), also when the watch asked not to take the front: such a
    /// field is often drawn by another process, which events posted to the app never reach. Asked
    /// only while secure keyboard entry is on, and only for this window's own focused field.
    private func keyDelivery(_ window: DesktopWindows.Info?) -> DesktopInput.Delivery {
        guard delivery == .pid, let window, env.secureInputOn(),
              env.inPasswordField(window, deadline: desktopHostMicros() &+ 100_000),
              // That field is in this window (or its panel), not in another window of the app.
              env.isRecipient(window, delivery: .pid) else { return delivery }
        return .hid
    }

    /// Build 107 (R1-C): what one check after a click says about the keyboard.
    public enum FocusState: String, Sendable { case editable, notEditable = "not_editable", unknown }

    /// Build 107 (R1-C): three states, never "no" for what cannot be known. Text found by AX is
    /// editable. A remote-desktop client's window (by bundle id, or AX showing another computer's
    /// screen) cannot be read: an I-beam cursor (the client shows the other computer's) says
    /// editable, anything else unknown. Nothing from AX at all: the I-beam says editable, another
    /// known cursor not editable, no cursor unknown. Web content AX does not call text, under an
    /// I-beam (selectable text and fields alike): unknown. Otherwise not editable. `cursor` is read
    /// only when it can decide.
    public static func focusState(text: Bool, focused: DesktopFocusProbe?, hit: DesktopFocusProbe?, remoteClient: Bool,
                                  cursor: () -> DesktopCursorShape) -> (FocusState, DesktopCursorShape) {
        if text { return (.editable, .unknown) }
        let roles = [focused?.role, hit?.role].compactMap { $0 }
        if remoteClient || roles.contains(where: DesktopApps.remoteScreenRoles.contains) {
            let c = cursor()
            return (c == .iBeam ? .editable : .unknown, c)
        }
        if focused == nil, hit == nil {
            let c = cursor()
            return (c == .iBeam ? .editable : c == .unknown ? .unknown : .notEditable, c)
        }
        if focused?.web == true || hit?.web == true {
            let c = cursor()
            return (c == .iBeam ? .unknown : .notEditable, c)
        }
        return (.notEditable, .unknown)
    }

    // MARK: P2 — system dialogs

    /// `system_dialog` for a prompt that appeared, `system_dialog_closed` for one that went (list queue).
    private func publishDialogs() {
        let watchedNow = stateLock.withLock { watchedID }
        let watching = watchedNow.flatMap { env.window($0) }
        var now = env.dialogs(watching: watching)
        // A dialog the phone switched to is left out of the list (it is the watched window now):
        // it is not closed while it is still there (review 2 B9).
        if let id = watchedNow, let known = dialogs[id], !now.contains(where: { $0.id == id }), let info = watching, info.onScreen {
            now.append(known)
        }
        let (appeared, gone) = DesktopDialogs.diff(known: dialogs, now: now)
        for d in appeared {
            dialogs[d.id] = d
            var o: [String: Any] = ["t": "system_dialog", "window_id": d.id, "app": d.app, "kind": d.kind.rawValue,
                                    "width": Int(d.frame.width), "height": Int(d.frame.height)]
            if let b = d.bundleID { o["bundle_id"] = b }
            send(o)
        }
        for id in gone {
            dialogs[id] = nil
            send(["t": "system_dialog_closed", "window_id": id])
        }
    }

    // MARK: P2 — clipboard (explicit only; contents never logged)

    /// The clipboard snapshot a `paste` takes before writing (review 4 #5; docs/DESKTOP.md §6): at
    /// most this many bytes and representations, within this time; otherwise none is kept, the
    /// paste goes ahead, and an abandoned one says the old clipboard was not put back.
    public static let pasteSnapshotMaxBytes = 8 << 20
    public static let pasteSnapshotMaxTypes = 64
    public static let pasteSnapshotTimeout: TimeInterval = 0.5

    /// `paste{string}`: the phone's text onto the Mac's pasteboard, then ⌘V in the watched window.
    private func paste(_ m: [String: Any]) {
        stateLock.withLock { lateField = nil }
        let intent = Self.intent(m)
        // Astra r6 #2: every way a paste fails invalidates what came after it.
        guard let string = m["string"] as? String, !string.isEmpty, string.utf8.count <= Self.maxClipboard else {
            error("bad_request", "paste needs a string of at most \(Self.maxClipboard) UTF-8 bytes"); markFailure(intent); return
        }
        guard let (rect, window) = inputTarget(), let board = env.pasteboard() else { markFailure(intent); return }
        let delivery = keyDelivery(window)
        guard lockedUnlessRevoked({ self.deliverable() && self.eligible(intent) && env.prepareInput(window, keyboard: true, delivery: delivery) }) == true else {
            if !isClosed, stillRequested(intent) { dropped() }   // Astra r12 (P2): not when superseded
            markFailure(intent); return
        }
        pasteSerial += 1
        // Astra r6 #2: for this watch's input epoch (a capture re-applied for the same target keeps it).
        let pending = PendingPaste(id: pasteSerial, string: string, rect: rect, window: window, delivery: delivery, generation: inputEpoch, intent: intent)
        pendingPaste = pending
        snapshotWhenFree(pending, board: board, waited: 0)
    }

    /// Build 107 (R1-B, Astra r3 #6): a remote client's text still holding the owner's clipboard is
    /// put back first (after the last ⌘V's read), so this paste saves (and may put back) the
    /// owner's, never that text. Later messages wait behind it meanwhile; after 2 s (a put-back
    /// the board keeps refusing) a snapshot is taken anyway; a stuck save is never written over.
    private func snapshotWhenFree(_ p: PendingPaste, board: DesktopPasteboard, waited: Double) {
        guard pendingPaste?.id == p.id else { return }
        // Astra r10 (P1 #3): a paste no longer wanted (closed, locked, the phone moved on) never
        // touches the shared clipboard; `finishPaste` refuses it before any write.
        // Astra r11 #1: terminal for this paste (never on to a write without a snapshot).
        if isClosed || isRevoked || p.generation != inputEpoch || !stillRequested(p.intent) || !deliverable() {
            pendingPaste = nil
            if macState.locked || env.macState().locked { lockedRefusal() }
            if !isClosed, stillRequested(p.intent) { dropped() }
            markFailure(p.intent); drainDeferred(); return
        }
        if clip.restoreNow(board) { takeSnapshot(p, board: board); return }
        let quiet = clip.quietDeadline, now = desktopHostMicros()
        let delay = quiet > now ? Double(quiet - now) / 1_000_000 + 0.02 : 0.1
        // Astra r8 #2: waited out: a snapshot is still taken (of the board as it is; the hold then
        // adopts its own save, waits for another transaction, or finds it stale and takes another),
        // never a write without one because of the wait.
        if waited + delay > 2 { takeSnapshot(p, board: board); return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.snapshotWhenFree(p, board: board, waited: waited + delay) }
    }

    /// Review 4 (#5): the snapshot is read on its own queue, bounded in bytes, representations
    /// and time; this queue goes on meanwhile (a lock is handled at once), and the stream's later
    /// messages wait their turn behind this paste.
    private func takeSnapshot(_ pending: PendingPaste, board: DesktopPasteboard, afterChange: Bool = false, previous: Int? = nil) {
        // Review 5 (#3): an earlier read is still hung in a provider: no snapshot this time, and
        // nothing (this paste's text included) queued behind it.
        // Astra r18 (P0 #2): the board's count now, carried to the write with or without a snapshot
        // (an owner copy before the write is never taken for the original).
        let observed = board.changeCount
        if snapshotOutstanding {
            // A retake (the board changed) with a read still hung: refused, never a write over the
            // owner's newer copy without a snapshot of it.
            // (Astra r19 check: or a retake after a wait whose board moved since it was first seen.)
            if afterChange || previous.map({ $0 != observed }) == true, !pending.remote {
                pendingPaste = nil; if stillRequested(pending.intent) { dropped() }; markFailure(pending.intent); drainDeferred(); return
            }
            finishPaste(pending, board: board, snapshot: nil, observed: observed); return
        }
        snapshotOutstanding = true
        let timeout = Self.pasteSnapshotTimeout
        let deadline = desktopHostMicros() + UInt64(timeout * 1_000_000)
        let id = pending.id, attempt = pending.snapshots
        clipQueue.async { [weak self] in
            let before = board.changeCount
            let saved = board.saveItems(maxBytes: Self.pasteSnapshotMaxBytes, maxTypes: Self.pasteSnapshotMaxTypes, deadline: deadline)
            // Taken whole, in time, and of the board as it still is. Astra r9 #2: a board that changed
            // during the read (a put-back, the owner) is not "no snapshot": the old count goes on, so
            // the hold answers `.changed` and another is taken (three in all), never a write without one.
            let changed = board.changeCount != before
            let snapshot: (items: [[String: Data]], count: Int)? = changed ? (items: saved ?? [], count: before)
                : saved.flatMap { desktopHostMicros() < deadline ? (items: $0, count: before) : nil }
            self?.queue.async {
                guard let self else { return }
                self.snapshotOutstanding = false
                // Only the paste still waiting for this snapshot takes it (never a later one's text).
                if let p = self.pendingPaste, p.id == id, p.snapshots == attempt { self.finishPaste(p, board: board, snapshot: snapshot, observed: observed) }
            }
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            // Only this snapshot's timeout (Astra r5 #2: never an earlier, stale one's).
            guard let self, self.pendingPaste?.snapshots == attempt else { return }
            self.finishPaste(pending, board: board, snapshot: nil, observed: observed)
        }
    }

    /// The rest of a `paste` once its snapshot is in (or did not come in time): written, the
    /// recipient checked once more, ⌘V. Then the messages that waited behind it.
    private func finishPaste(_ p: PendingPaste, board: DesktopPasteboard, snapshot: (items: [[String: Data]], count: Int)?, observed: Int? = nil) {
        // The other of snapshot / timeout came first (or a remote run is already written).
        guard pendingPaste?.id == p.id, pendingPaste?.written != true else { return }
        if p.remote { finishRemotePaste(p, board: board, snapshot: snapshot); return }
        guard !ended, !isRevoked, !isClosed else { pendingPaste = nil; drainDeferred(); return }
        // Locked meanwhile (as last told, or Astra r6 #5: as the Mac is right now, its notice
        // still queued): nothing is written, nothing posted.
        if macState.locked || !deliverable() {
            pendingPaste = nil
            if macState.locked || env.macState().locked { lockedRefusal() }
            markFailure(p.intent); drainDeferred(); return
        }
        // The watch moved on meanwhile (Astra r7 #4: or the phone asked for another target, still
        // queued): this paste was for the previous one; nothing is written.
        guard p.generation == inputEpoch, stillRequested(p.intent) else {
            pendingPaste = nil; if stillRequested(p.intent) { dropped() }; markFailure(p.intent); drainDeferred(); return
        }
        // Astra r7 #2: the key resolved before anything is written (a layout without ⌘V: nothing).
        let env = self.env
        let pasteGen = env.keyLayoutGeneration()   // Astra r12 #3
        // Astra r13 #2/#3: no layout known, or it changed during the lookup: nothing is written.
        guard let layout = env.keyLayout(), env.keyLayoutGeneration() == pasteGen,
              let pasteCode = layout.commandLayer ? layout.pasteKey : CGKeyCode(9) else {
            pendingPaste = nil; if stillRequested(p.intent) { dropped(reason: "layout_changed") }; markFailure(p.intent); drainDeferred(); return
        }
        // Astra r2 #7/#16, r4 #3: written through the hold, which keeps the owner's original (the
        // snapshot, or a remote run's save) until the ⌘V; never within any stream's ⌘V read.
        // Astra r7 #3: the stream, the Mac's state and the target checked again under the hold,
        // right before the board is touched.
        let written: Int
        var layoutMoved = false
        switch clip.beginOutside(p.string, to: board, snapshot: snapshot, observed: observed, check: {
            // Astra r8 #3: the stream and the target after the live query of the Mac's state.
            // Astra r13 #3, r15: and the ⌘V key still the layout's, compared last (after the live query).
            guard self.deliverable() && !self.isClosed && self.stillRequested(p.intent) else { return false }
            guard env.keyLayoutGeneration() == pasteGen else { layoutMoved = true; return false }
            return true
        }, quick: {
            guard !self.isClosed && self.stillRequested(p.intent) else { return false }
            guard env.keyLayoutGeneration() == pasteGen else { layoutMoved = true; return false }
            return true
        }) {
        case .written(let c): written = c
        case .wait(let seconds):
            pendingPaste?.written = true
            queue.asyncAfter(deadline: .now() + seconds + 0.005) { [weak self] in
                guard let self, self.pendingPaste?.id == p.id else { return }
                self.pendingPaste?.written = false
                // Astra r7 #2: waiting for another transaction is not a snapshot that could not be
                // read: with none yet, one is taken now (three in all), never a write without it.
                if snapshot == nil, (self.pendingPaste?.snapshots ?? 2) < 2 {
                    self.pendingPaste?.snapshots += 1
                    self.takeSnapshot(self.pendingPaste ?? p, board: board, previous: observed)
                } else {
                    self.finishPaste(p, board: board, snapshot: snapshot, observed: observed)
                }
            }
            return
        case .changed where p.snapshots < 2:
            // Astra r5 #2: the snapshot is no longer the board's (or r6 #4: the owner's original was
            // only just put back): another one, nothing cleared; three snapshots at most.
            pendingPaste?.snapshots += 1
            takeSnapshot(pendingPaste ?? p, board: board, afterChange: true)
            return
        case .lost:
            pendingPaste = nil
            send(["t": "error", "code": "input_target_lost", "clipboard_restored": false,
                  "message": "The Mac's clipboard could not be written; its previous content could not be put back yet."])
            markFailure(p.intent); drainDeferred(); return
        case .unsaved, .changed, .refused:
            pendingPaste = nil; if stillRequested(p.intent) { dropped(reason: layoutMoved ? "layout_changed" : nil) }; markFailure(p.intent); drainDeferred(); return
        }
        pendingPaste = nil
        defer { drainDeferred() }
        // Review 3 (#3): the recipient once more right before ⌘V, after the board was written. Not
        // it: no ⌘V, and the owner's original goes back (while the board still holds this paste).
        // Astra r6 (P1): the layout's own Command-layer V (r13: refused above when the layout is not known).
        let clip = self.clip
        var staleInPost = false
        let posted = lockedUnlessRevoked { () -> Bool in
            // Astra r7 #5: the exact check is fresh for the key (checked again when the hold's
            // lock or the board was slow), at most three times.
            for _ in 0..<3 {
                // Codex b101 r2: never a ⌘V after the stream closed.
                guard !self.isClosed, self.deliverable(), env.isRecipient(p.window, delivery: p.delivery) else { return false }
                // Astra r8 #4: timed from the exact check itself.
                let checkedAt = desktopHostMicros()
                guard self.deliverable(), !self.isClosed else { return false }
                // Astra r3 #6/#16, r4 #3/#4: under the hold, like a remote run's: the board still this
                // paste's, the app in front checked right before the key, posted only while the stream
                // is open and still for this target, and only an event actually made counts.
                let why = clip.pasteOutside(board, written: written, checkedAt: checkedAt, check: {
                    env.stillFront(p.window, delivery: p.delivery) && self.deliverable() ? nil : "closed"
                }, send: {
                    self.postIfOpen(p.intent) {
                        // Astra r17: the exact check no older than `recipientFresh` here.
                        guard desktopHostMicros() &- checkedAt <= Self.recipientFresh else { staleInPost = true; return false }
                        guard env.keyLayoutGeneration() == pasteGen else { layoutMoved = true; return false }
                        return env.postChecked(.key(code: pasteCode, modifiers: ["cmd"]), at: CGPoint(x: p.rect.midX, y: p.rect.midY), window: p.window, delivery: p.delivery)
                    }
                })
                if staleInPost { staleInPost = false; continue }
                if why == DesktopClipboardHold.staleCheck { continue }
                return why == nil
            }
            return false
        } ?? false
        guard posted else {
            markFailure(p.intent)
            if !clip.abandonOutside(board, written: written) {
                // Review 4 (#5): the owner's clipboard could not be put back (no complete snapshot,
                // or the board refuses it for now: the hold keeps trying): the phone is told so.
                var o: [String: Any] = ["t": "error", "code": "input_target_lost", "clipboard_restored": false,
                                        "message": "The watched window could not be made to receive the input; the Mac's clipboard now holds the pasted text."]
                if layoutMoved { o["reason"] = "layout_changed" }
                send(o); return
            }
            if stillRequested(p.intent) { dropped(reason: layoutMoved ? "layout_changed" : nil) }   // Astra r12 (P2): superseded: no notice
            return
        }
        send(["t": "pasted"])
    }

    /// The messages that waited behind a paste, in order (until another paste waits), one per
    /// turn of the session queue (review 5 #1): a lock, unlock or teardown queued meanwhile runs
    /// before the next one, which then sees the new state.
    private func drainDeferred() {
        if ended || isRevoked { abandonDeferred(); return }
        guard pendingPaste == nil, remoteJob == nil, clipGate == nil, !deferred.isEmpty, !drainScheduled else { return }
        drainScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.drainScheduled = false
            guard !self.ended, !self.isRevoked else { self.abandonDeferred(); return }
            guard self.pendingPaste == nil, self.remoteJob == nil, self.clipGate == nil, !self.deferred.isEmpty else { return }
            let next = self.deferred.removeFirst()
            // Build 101 (Codex r1): what waited behind a paste follows the same rules as the rest:
            // nothing after the close, stale input dropped (never a release).
            if self.isClosed { self.abandonDeferred(); return }
            self.timed(next.message, receivedAt: next.receivedAt) {
                if let at = next.receivedAt, Self.isStale(next.message, waited: desktopHostMicros() &- at) {
                    let kind = Self.label(next.message)
                    self.noteInput(kind.hasPrefix("input:") ? String(kind.dropFirst(6)) : kind, posted: false, reason: "stale")
                    self.staleText(next.message)
                } else {
                    self.dispatchReceivedAt = next.receivedAt
                    self.dispatch(next.message)
                    self.dispatchReceivedAt = nil
                }
            }
            self.drainDeferred()
        }
    }

    /// `copy{id?}`: ⌘C in the watched window, then the pasteboard's text once, answered with the
    /// request's `id` (review 2 B8). Only a change that is this ⌘C's counts: it came within the
    /// wait, nobody pressed a key or a mouse button on the Mac since, and the watched window is
    /// still the one keys go to; otherwise `clipboard{changed: false}` (with `reason` when the
    /// change could not be attributed). Nothing is ever read otherwise.
    private func copy(_ m: [String: Any]) {
        let intent = Self.intent(m)
        // Astra r7 (P1): every refusal is answered once (unsuccessful, with the request's id).
        guard let (rect, window) = inputTarget(), let board = env.pasteboard() else { gateGivenUp(m, reason: "not_ready"); return }
        let env = self.env, way = delivery, clip = self.clip
        // Astra r6 (P1): the layout's own Command-layer C (r13: refused above when the layout is not known).
        // Astra r12 #3, r13 #2: the generation it was first resolved under, kept across its waits.
        let copyGen = (m["_kite_lg"] as? Int) ?? env.keyLayoutGeneration()
        let m: [String: Any] = m["_kite_lg"] == nil ? m.merging(["_kite_lg": copyGen]) { a, _ in a } : m
        var copyLayoutMoved = false
        var copyAuthorized: UInt64 = 0, copyStale = false
        // Astra r13 #2: no layout known (or it changed during the lookup): no ⌘C on a guess.
        guard let layout = env.keyLayout(), env.keyLayoutGeneration() == copyGen else { gateGivenUp(m, reason: "layout_changed"); return }
        guard let copyCode = layout.commandLayer ? layout.copyKey : CGKeyCode(8) else { gateGivenUp(m, reason: "no_copy_key"); return }
        let gateDeadline: UInt64? = (clipGate?.since ?? dispatchReceivedAt ?? desktopHostMicros()) &+ Self.clipGateLimit
        // Astra r1 #7, r3 #16, r4 #1/#2: checked and ⌘C posted in one critical section, under the
        // hold: never within any stream's ⌘V read nor during a paste (it waits, keeping its place,
        // for this watch), a put-back still due first (never during the wait, where it would look
        // like this ⌘C's change), the count read right before the key.
        var result = DesktopClipboardHold.KeyResult.refused("closed")
        guard let prepared = withFocusLock(until: gateDeadline, { () -> Bool in
            guard !self.isClosed, self.deliverable(), self.eligible(intent), env.prepareInput(window, keyboard: true, delivery: way), self.deliverable() else { return false }
            result = clip.clipboardKey(board, paste: false, prepare: {
                // Astra r6 #6: the exact recipient once more after the clipboard work.
                guard env.isRecipient(window, delivery: way) else { return "not_ready" }
                copyAuthorized = desktopHostMicros()   // Astra r18 (P0 #1)
                return nil
            }, check: {
                guard env.stillFront(window, delivery: way), self.deliverable() else { return "not_ready" }
                if let d = gateDeadline, desktopHostMicros() > d { return "busy" }
                return nil
            }, send: {
                self.postIfOpen(intent) {
                    // Astra r17: the app-in-front check no older than `recipientFresh` here (else again).
                    guard desktopHostMicros() &- copyAuthorized <= Self.recipientFresh else { copyStale = true; return false }
                    guard env.keyLayoutGeneration() == copyGen else { copyLayoutMoved = true; return false }
                    return env.postChecked(.key(code: copyCode, modifiers: ["cmd"]), at: CGPoint(x: rect.midX, y: rect.midY), window: window, delivery: way)
                }
            })
            return true
        }) else { focusBusy(m, deadline: gateDeadline); return }
        // Astra r6: a copy not posted is answered too (once, unsuccessful).
        // Astra r9 (P2): the phone moving on is `superseded`, with no target-loss notice.
        guard prepared else {
            if stillRequested(intent) { dropped(); gateGivenUp(m, reason: "not_ready") } else { gateGivenUp(m, reason: "superseded") }
            return
        }
        let before: Int
        switch result {
        case .posted(let c): before = c
        case .wait(let seconds): waitForClipboard(m, seconds: seconds); return
        case .refused where copyStale: waitForClipboard(m, seconds: 0); return
        case .refused(let why):
            if !stillRequested(intent) { gateGivenUp(m, reason: "superseded"); return }
            dropped(); gateGivenUp(m, reason: copyLayoutMoved ? "layout_changed" : why == "busy" ? "busy" : "not_ready"); return
        }
        func reply(_ o: [String: Any]) { copyReply(m, o) }
        let sentAt = desktopHostMicros()
        let watch = generation
        // Astra r2 #7: a change this process made (a put-back still due, another stream's write)
        // is read with its note under the hold's lock; it is skipped, and the wait goes on.
        func check(_ left: Int, since before: Int) {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                guard let self, !self.ended, !self.isRevoked else { return }
                let sample = clip.sample(board)
                if sample.count != before, sample.internal {
                    if left > 0 { check(left - 1, since: sample.count) } else { reply(["t": "clipboard", "changed": false]) }
                    return
                }
                if sample.count != before {
                    let seen = sample.count
                    guard !clip.isInternal(seen), watch == self.generation, self.env.inputQuiet(since: sentAt), self.env.isRecipient(window, delivery: way) else {
                        reply(["t": "clipboard", "changed": false, "reason": "not_attributable"]); return
                    }
                    let read = board.string()
                    // Review 3 (B8): another change while it was checked and read is not this ⌘C's.
                    guard board.changeCount == seen else { reply(["t": "clipboard", "changed": false, "reason": "not_attributable"]); return }
                    var o: [String: Any] = ["t": "clipboard", "changed": true]
                    if let text = read {
                        let (cut, truncated) = Self.utf8Prefix(text, maxBytes: Self.maxClipboard)
                        o["string"] = cut
                        if truncated { o["truncated"] = true }
                    }
                    reply(o)
                } else if left > 0 { check(left - 1, since: before) }
                else { reply(["t": "clipboard", "changed": false]) }
            }
        }
        check(Self.copyChecks, since: before)
    }

    /// A `copy`'s answer, with its request's `id` (review 2 B8).
    private func copyReply(_ m: [String: Any], _ o: [String: Any]) {
        var o = o
        let id = m["id"]
        if let id = id as? NSNumber { o["id"] = id } else if let id = id as? String, id.utf8.count <= 64 { o["id"] = id }
        send(o)
    }

    /// The longest prefix of whole characters within `maxBytes` UTF-8 bytes; whether it was cut.
    public static func utf8Prefix(_ s: String, maxBytes: Int) -> (String, Bool) {
        guard s.utf8.count > maxBytes else { return (s, false) }
        var out = "", n = 0
        for ch in s {
            let c = ch.utf8.count
            if n + c > maxBytes { break }
            out.append(ch); n += c
        }
        return (out, true)
    }

    // MARK: 远程解锁 (docs/DESKTOP.md §4.3 `unlock`, §5「远程解锁」)

    /// `unlock{id, password}`: answered by exactly one `unlock_result{id, ok, reason?, retry_after?}`.
    /// The password goes straight into a `DesktopSecret` (wiped when the attempt ends); it is never
    /// logged, written, echoed or put in an error.
    private func unlock(_ m: [String: Any]) {
        let id: Any? = (m["id"] as? NSNumber).map { $0 as Any } ?? (m["id"] as? String).flatMap { $0.utf8.count <= 64 ? $0 : nil }
        func reply(_ outcome: DesktopUnlocker.Outcome) {
            var o: [String: Any] = ["t": "unlock_result", "ok": outcome == .ok]
            if let id { o["id"] = id }
            if let reason = outcome.reason { o["reason"] = reason }
            if case .rateLimited(let seconds) = outcome { o["retry_after"] = seconds }
            send(o)
        }
        guard let password = m["password"] as? String, let secret = DesktopSecret(password) else { reply(.badRequest); return }
        // Only from the lock screen (or a sleeping display) of this user's session; the login
        // window (another user, fast user switching) is not this Mac's lock screen.
        guard macState.locked, macState.reason != "login_window" else { secret.wipe(); reply(.notLocked); return }
        guard let service else { secret.wipe(); return }
        let unlocker = service.unlocker
        let screen = env.lockScreen()
        if let refusal = unlocker.claim(permissions: env.permissions(), screen: screen) {
            secret.wipe()
            service.log("desktop: unlock refused (\(refusal.reason ?? "?"))")
            reply(refusal)
            return
        }
        let wakeOnly = macState.reason == "display_asleep"
        DispatchQueue.global(qos: DesktopQoS.control.qosClass).async { [weak self, weak service] in
            let outcome = unlocker.run(secret, screen: screen!, wakeOnly: wakeOnly, cancelled: { [weak self] in
                guard let self else { return true }
                return self.isRevoked || self.connection.isClosed
            })
            // Outcomes and counts only.
            service?.log("desktop: unlock \(outcome.reason ?? "ok") (\(unlocker.recentFailures) recent failures)")
            guard let self else { return }
            self.queue.async {
                guard !self.ended, !self.isRevoked else { return }
                reply(outcome)
                // In: the state is read now rather than at the next notification or poll.
                if outcome == .ok { self.checkMacState() }
            }
        }
    }

    // MARK: Mac locked (docs/DESKTOP.md §5「Mac 已锁定」)

    /// The lock or display state changed: to `state`, as the event that told it means (review 4
    /// #2: every event is its own transition, in order, never a later read).
    func macStateChanged(_ state: DesktopMacState) {
        // A lock closes pixels before its turn. Remember this observation's
        // own sequence so it can never clear a subsequent lock.
        let seen = state.locked ? latchLock(state, check: false) : pixelLock.withLock { latchSeq }
        queue.async {
            guard !self.ended, !self.isRevoked else { return }
            self.transition(to: state, announce: true, latchSeen: seen)
        }
    }

    private func checkMacState() {
        let tracked = track("mac_state"); defer { untrack(tracked) }
        guard !ended, !isRevoked else { return }
        // Astra r19: a latched lock is a lock observation: applied as a lock (the watch stops, the
        // phone told) even when the Mac reads unlocked again now; then the state as it is now.
        // Taken before the read, so a newer latch is never cleared by this older read.
        let (latched, seq) = pixelLock.withLock { () -> (DesktopMacState?, Int) in defer { latchedState = nil }; return (latchedState, latchSeq) }
        let now = env.macState()
        if let latched, !macState.locked, !now.locked { transition(to: latched, announce: true, latchSeen: seq) }
        transition(to: now, announce: true, latchSeen: seq)
    }

    /// The one place the lock state changes (review 3 #1: `hello`, the notifications and the poll
    /// alike). Locked: thumbnail batches are cancelled and their late results discarded, queued
    /// thumbnails dropped, the watch stopped (no capture, no input; the phone watches again when
    /// it is unlocked). `mac_state{locked, reason?}` is queued in order, never replaced (review 3
    /// #8): a lock is never overwritten by the unlock behind it, so the phone always sees both.
    private func transition(to now: DesktopMacState, announce: Bool, latchSeen: Int? = nil) {
        if now == macState {
            // Repeated lock notifications carry a fresh latch. Consume only
            // the one already applied, or the next unlock will stay sealed.
            if now.locked, let latchSeen {
                pixelLock.withLock { if latchSeen == latchSeq { latchedState = nil } }
            }
            return
        }
        macState = now
        if now.locked {
            connection.closeAudio()
            // Video admission closes first (review r2 B2): no unit the encoder still completes is
            // written after this point, before any other cleanup.
            if target != nil || source != nil {
                connection.beginVideoEpoch(nil)
                frameLock.withLock { liveEncoder = nil; slot = nil; videoEpoch = nil; unsent = false; lastPixels = nil; refining = false; refiner = nil }
            }
            pixelLock.withLock {
                if latchSeen.map({ $0 == latchSeq }) ?? true { latchedState = nil }   // Astra r19: applied here, unless a newer latch came
                pixelsBlocked = true
                frameLock.withLock { frameSealed = true }
                thumbEpoch += 1
                discardLockedPictures()
            }
            for task in thumbTasks.values { task.cancel() }
            thumbTasks = [:]
            if target != nil || source != nil { stopWatch(); stoppedByLock = true }
            else { bridgeSerial += 1; service?.setWatching(self, false) }   // an unlock's awake bridge ends with a relock
            unlockedAt = nil
        } else {
            pixelLock.withLock { if latchedState == nil { pixelsBlocked = false; frameLock.withLock { frameSealed = false } } }   // Astra r19: a newer latch stands
            // A5 (build 97): the phone watches again from a fresh list; the display stays awake
            // from the unlock until that watch holds it (or `bridgeSeconds` pass without one).
            let now = desktopHostMicros()
            unlockedAt = now; lastUnlock = now
            if stoppedByLock, helloSeen {
                stoppedByLock = false
                bridgeSerial += 1
                let serial = bridgeSerial
                service?.setWatching(self, true)
                queue.asyncAfter(deadline: .now() + .seconds(Self.bridgeSeconds)) { [weak self] in
                    guard let self, self.bridgeSerial == serial, self.target == nil else { return }
                    self.service?.setWatching(self, false)
                }
                service?.log("desktop: unlocked; holding the display awake for the phone's watch")
            }
        }
        guard announce else { return }
        var o: [String: Any] = ["t": "mac_state", "locked": now.locked]
        if let reason = now.reason { o["reason"] = reason }
        send(o)
    }
}


/// Build 99 (P0-2): what happened to the phone's input, counted per kind and logged at most every
/// 5 s while input comes (desktop.log). Counts, reasons and the delivery mode only: never a key,
/// a character, a point or a title. Session queue only.
public struct DesktopInputLog {
    public private(set) var posted: [String: Int] = [:]
    public private(set) var refused: [String: Int] = [:]   // "kind:reason"
    public private(set) var activations = (tried: 0, ok: 0)
    private var since: UInt64
    public static var interval: UInt64 = 5_000_000
    public init(now: UInt64 = desktopHostMicros()) { since = now }
    public static func kind(_ e: DesktopInputEvent) -> String {
        switch e {
        case .click, .clickPair: return "click"
        case .move: return "move"
        case .down: return "down"
        case .drag: return "drag"
        case .up: return "up"
        case .scroll: return "scroll"
        case .key: return "key"
        }
    }
    public mutating func post(_ kind: String) { posted[kind, default: 0] += 1 }
    public mutating func refuse(_ kind: String, _ reason: String) { refused[kind + ":" + reason, default: 0] += 1 }
    public mutating func activation(_ ok: Bool?) {
        if let ok { if ok { activations.ok += 1 } } else { activations.tried += 1 }
    }
    public var isEmpty: Bool { posted.isEmpty && refused.isEmpty && activations.tried == 0 }
    /// The line to log now (and the counts start again), or nil: nothing yet, or too soon.
    public mutating func line(delivery: String, now: UInt64 = desktopHostMicros(), force: Bool = false) -> String? {
        guard !isEmpty, force || now &- since >= Self.interval else { return nil }
        func list(_ d: [String: Int]) -> String { d.isEmpty ? "-" : d.keys.sorted().map { "\($0)=\(d[$0]!)" }.joined(separator: " ") }
        let text = "desktop input (\(delivery)): posted \(list(posted)); refused \(list(refused)); activations \(activations.tried) ok \(activations.ok)"
        posted = [:]; refused = [:]; activations = (0, 0); since = now
        return text
    }
}

/// Build 102 (P0-2): one capture's changes (start, retarget, frame rate, stop), in order; how long
/// the change running now has taken.
final class DesktopCaptureLane: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    private var runningSince: UInt64?
    func add(_ op: @escaping @Sendable () async -> Void) {
        lock.lock()
        let previous = tail
        tail = Task { [self] in
            await previous?.value
            lock.withLock { runningSince = desktopHostMicros() }
            await op()
            lock.withLock { runningSince = nil }
        }
        lock.unlock()
    }
    /// 0 when no change runs.
    var stuckMicros: UInt64 { lock.withLock { runningSince.map { desktopHostMicros() &- min($0, desktopHostMicros()) } ?? 0 } }
}

/// Build 109 (Astra r1): which capture failures are macOS refusing Screen Recording, as opposed to
/// a stream that was stopped (by the person, the system, a display change) or failed otherwise.
public enum DesktopCaptureDenial {
    /// What `onCaptureRefused` reports for such a failure (the phone still hears `capture_failed`).
    public static let code = "capture_denied"
    /// ScreenCaptureKit's "the user declined" (SCStreamError.userDeclined), also as an underlying error.
    public static func isDenial(_ error: Error) -> Bool {
        var next: NSError? = error as NSError
        var depth = 0
        while let e = next, depth < 4 {
            if e.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && e.code == -3801 { return true }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
