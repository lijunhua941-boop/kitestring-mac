import AVFoundation
// DesktopService checks that need no macOS grant (docs/DESKTOP.md §4): protocol framing, the
// §4.5 flow control over a real socket, the listener's permissions, DesktopHosting's marker and
// socket, and whole sessions against a fake Mac (DesktopEnvironment) with real VideoToolbox.
// Nothing here captures the screen, posts an event or reads a window title. Run by scripts/test_mac.sh.
import AppKit
import CoreGraphics
import CoreVideo
import Darwin
import DesktopHostCore
import Foundation

setbuf(stdout, nil)
signal(SIGPIPE, SIG_IGN)
struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws { if try !condition() { throw Failure(message) } }
var passed = 0, failed = 0
nonisolated(unsafe) var testIndex = 0
let shard: (part: Int, of: Int)? = ProcessInfo.processInfo.environment["KITE_TEST_SHARD"].map { raw in
    let p = raw.split(separator: "/").compactMap { Int($0) }
    guard p.count == 2, p[1] >= 1, (1...p[1]).contains(p[0]) else { fatalError("KITE_TEST_SHARD must be i/n") }
    return (p[0], p[1])
}
func test(_ name: String, _ body: () throws -> Void) {
    if let filter = CommandLine.arguments.dropFirst().first, !name.contains(filter) { return }
    // KITE_TEST_SHARD=2/4: every fourth test from the second (scripts/test_desktop_host.sh).
    testIndex += 1
    if let shard, (testIndex - 1) % shard.of != shard.part - 1 { return }
    do { try body(); passed += 1; print("PASS \(name)") } catch { failed += 1; print("FAIL \(name): \(error)") }
}

func scratch() -> String {
    var template = Array("/tmp/kdt.XXXXXX".utf8CString)
    return String(cString: mkdtemp(&template)!)
}

func socketPair() -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    var on: Int32 = 1
    for fd in fds { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) }
    return (fds[0], fds[1])
}

func connectUnix(_ path: String) -> Int32? {
    var addr = sockaddr_un()
    let bytes = Array(path.utf8)
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    if r != 0 { close(s); return nil }
    return s
}

/// The phone's end of a stream.
final class Client {
    let fd: Int32
    private var reader = DesktopWire.Reader()
    private(set) var eof = false
    init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    /// A control frame with this exact JSON text (values JSONSerialization would not write).
    func sendRaw(_ json: String) {
        let body = Data(json.utf8)
        var data = Data([DesktopWire.control])
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(body)
        data.withUnsafeBytes { raw in var off = 0; while off < raw.count { let w = write(fd, raw.baseAddress! + off, raw.count - off); if w <= 0 { return }; off += w } }
    }

    func send(_ object: [String: Any]) {
        let data = DesktopWire.control(object)
        data.withUnsafeBytes { raw in var off = 0; while off < raw.count { let w = write(fd, raw.baseAddress! + off, raw.count - off); if w <= 0 { return }; off += w } }
    }

    /// The next frame within `timeout` seconds.
    func next(_ timeout: Double = 3) -> (type: UInt8, payload: Data)? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let f = try? reader.next() { return f }
            if eof { return nil }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(max(1, left * 1000))) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { eof = true; continue }
            buffer.withUnsafeBytes { reader.feed(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
        }
    }

    static func json(_ f: (type: UInt8, payload: Data)) -> [String: Any]? {
        guard f.type == DesktopWire.control else { return nil }
        return try? JSONSerialization.jsonObject(with: f.payload) as? [String: Any]
    }

    /// Frames until a control message with `t`; the others are returned in `skipped`.
    func expect(_ t: String, _ timeout: Double = 3, skipped: inout [(UInt8, Data)]) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while let f = next(max(0.01, deadline.timeIntervalSinceNow)) {
            if let o = Client.json(f), o["t"] as? String == t { return o }
            skipped.append(f)
        }
        return nil
    }
    func expect(_ t: String, _ timeout: Double = 3) -> [String: Any]? { var s: [(UInt8, Data)] = []; return expect(t, timeout, skipped: &s) }

    /// The next video frame (`0x03`), with whether a parameter-set frame came right before it.
    func video(_ timeout: Double = 3) -> (key: Bool, withParams: Bool, payload: Data)? {
        let deadline = Date().addingTimeInterval(timeout)
        var params = false
        while let f = next(max(0.01, deadline.timeIntervalSinceNow)) {
            if f.type == DesktopWire.parameterSets { params = true; continue }
            if f.type == DesktopWire.video { return (f.payload.first! & 1 == 1, params, f.payload) }
            params = false
        }
        return nil
    }

    /// Focus and video originate on separate queues after stream. Calling
    /// video() first would consume the only focus notification on a slow encode.
    func firstFocusAndPicture(_ timeout: Double = 3) -> [String: Any]? {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        var focus: [String: Any]?, video = false
        while true {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0, let frame = next(left) else { return nil }
            if focus == nil, let message = Client.json(frame), message["t"] as? String == "focus" { focus = message }
            if frame.type == DesktopWire.video { video = true }
            if video, let focus { return focus }
        }
    }

    /// The first frame within `seconds` other than these control messages.
    func quiet(_ seconds: Double, allowing: Set<String> = ["cursor", "windows", "icon"]) -> (UInt8, Data)? {
        let deadline = Date().addingTimeInterval(seconds)
        while let f = next(max(0.01, deadline.timeIntervalSinceNow)) {
            if let o = Client.json(f), let t = o["t"] as? String, allowing.contains(t) { continue }
            return f
        }
        return nil
    }
}

func u32(_ d: Data, _ i: Int) -> Int { let b = [UInt8](d); return Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }

// MARK: fake Mac

final class FakeSource: DesktopFrameSource {
    var onFrame: ((CVPixelBuffer, UInt64, DesktopTarget) -> Void)?
    var onStopped: ((Error) -> Void)?
    var started = false, stopped = false
    var pixelSize: (width: Int, height: Int)
    let scale = 2.0
    var target: DesktopTarget
    let canRetarget: Bool
    /// A window that changes sends a picture right after the switch; a static one does not.
    var emitsOnRetarget = true
    let env: FakeEnvironment
    init(env: FakeEnvironment, target: DesktopTarget, box: (Int, Int), canRetarget: Bool) {
        self.env = env; self.target = target; self.canRetarget = canRetarget
        pixelSize = FakeSource.size(env, target, box)
    }
    static func size(_ env: FakeEnvironment, _ target: DesktopTarget, _ box: (Int, Int)) -> (Int, Int) {
        let frame: CGRect
        switch target {
        case .window(let id): frame = env.window(id)?.frame ?? .zero
        case .display: frame = env.displays()[0].frame
        }
        return desktopFit(width: frame.width * 2, height: frame.height * 2, boxWidth: box.0, boxHeight: box.1)
    }
    func start() async throws { try await start(proceed: { true }) }
    func start(proceed: @escaping @Sendable () -> Bool) async throws {
        let delay = env.lock.withLock { env.startDelay }
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        // Astra r14: like the real capture, asked once prepared (after its delay).
        guard proceed() else { throw DesktopCaptureError.cancelled }
        let fail = env.lock.withLock { () -> Bool in env.starts += 1; started = true; if env.startFailures > 0 { env.startFailures -= 1; return true }; return false }
        if fail { throw NSError(domain: "SCStreamErrorDomain", code: -3802) }
        if case .window(let id) = target, id == 404 { throw DesktopCaptureError.notFound("window_not_found") }
        emit(shade: env.lock.withLock { env.startShade })
    }
    /// Build 97 (A3): the screenshot of the current target: `env.snapshotShade` (nil: none can be
    /// taken), after `env.snapshotDelay` ms, labelled with `env.snapshotMicros`.
    func snapshot() async -> (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget)? {
        let (shade, delay, micros) = env.lock.withLock { () -> (UInt8?, Int, UInt64) in env.snapshots += 1; return (env.snapshotShade, env.snapshotDelay, env.snapshotMicros) }
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        guard let shade, let pixels = FakeSource.pixels(shade, pixelSize) else { return nil }
        return (pixels, micros, target)
    }
    static func pixels(_ shade: UInt8, _ size: (width: Int, height: Int)) -> CVPixelBuffer? {
        var pixels: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixels)
        guard let pixels else { return nil }
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(shade), CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }
    /// The capture time of the last `emit`.
    var lastMicros: UInt64 = 0
    func stop() async {
        let delay = env.lock.withLock { env.stopDelay }
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        env.lock.withLock { env.stops += 1; stopped = true }
    }
    func setFrameRate(_ fps: Int) async -> Bool {
        env.lock.withLock {
            env.rateChanges.append(fps)
            return env.canAdjustFPS
        }
    }
    func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) async throws -> Bool {
        guard canRetarget else { return false }
        if case .window(let id) = target, let delay = env.lock.withLock({ env.retargetDelay[id] }) { try? await Task.sleep(for: .milliseconds(delay)) }
        env.lock.withLock { env.retargets += 1 }
        self.target = target
        pixelSize = FakeSource.size(env, target, (boxWidth, boxHeight))
        if emitsOnRetarget { emit() }
        return true
    }
    /// One picture (a static window sends just this one), labelled with the current target or `label`.
    func emit(shade: UInt8 = 0x80, label: DesktopTarget? = nil, size: (Int, Int)? = nil) {
        let pixelSize = size.map { (width: $0.0, height: $0.1) } ?? self.pixelSize
        var pixels: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, pixelSize.width, pixelSize.height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixels)
        guard let pixels else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(shade), CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let micros = desktopHostMicros()
        lastMicros = micros
        onFrame?(pixels, micros, label ?? target)
    }
}

final class FakeEnvironment: DesktopEnvironment {
    /// Build 105 (Codex b105 cache review): the fake windows' pids are not real processes; they get one
    /// fixed launch. A real process (the r4 #1 test's sleeper) answers from the kernel, and once it has
    /// exited its pid reads as that fixed launch, which never equals the one offered.
    /// A pid's launch as the test sets it (`.some(nil)`: not readable), before the rule above.
    var launches: [pid_t: Double?] = [:]
    func processStart(_ pid: pid_t) -> Double? {
        if let set = lock.withLock({ launches[pid] }) { return set }
        return DesktopFocus.processStart(pid) ?? 1
    }
    let lock = NSLock()
    var perms = DesktopPermissions(screenRecording: true, accessibility: true, postEvents: true)
    var list: [DesktopWindows.Info] = [
        .init(id: 42, pid: 7, app: "Editor", bundleID: "test.editor", title: "one", frame: CGRect(x: 100, y: 50, width: 800, height: 600), onScreen: true),
        .init(id: 43, pid: 7, app: "Editor", bundleID: "test.editor", title: "two", frame: CGRect(x: 300, y: 50, width: 800, height: 600), onScreen: false, minimized: true),
        .init(id: 50, pid: 8, app: "Browser", bundleID: "test.browser", title: nil, frame: CGRect(x: 0, y: 0, width: 1000, height: 700), onScreen: true),
    ]
    var canRetarget = true
    var canAdjustFPS = false
    var rateChanges: [Int] = []
    var starts = 0, stops = 0, retargets = 0
    var startDelay = 0
    var retargetDelay: [CGWindowID: Int] = [:]
    /// Build 102: a stop that takes this long (ms); the cursor read blocking the session queue.
    var stopDelay = 0
    var cursorDelay = 0
    /// Starts that throw a capture error (not a missing window) before one works.
    var startFailures = 0
    /// What `prepareInput` answers (false: the watched window cannot be made the receiver).
    var inputTargetOK = true
    var deliveries: [DesktopInput.Delivery] = []
    var forwarded: [CGWindowID] = []
    var posted: [(DesktopInputEvent, CGPoint, CGWindowID?)] = []
    var typed: [String] = []
    var cursor = CGPoint(x: 100, y: 50)
    var sources: [FakeSource] = []

    // Review 2
    /// Targets the dev-host-like confinement refuses (nil: all allowed).
    var forbidden: Set<CGWindowID> = []
    /// What `isRecipient` answers, in turn (the last one repeats); empty: true.
    var recipient: [Bool] = []
    var recipientAsked = 0
    var quiet = true
    var mac = DesktopMacState.unlocked
    var awake: [Bool] = []
    /// Windows whose resize (or restore) the "app" refuses.
    var refuseFrame: Set<CGWindowID> = []
    var ignoreResize: Set<CGWindowID> = []
    var deferNextResize = false
    var delayedResize: CGRect?
    func allowsWatch(_ target: DesktopTarget, window: DesktopWindows.Info?) -> Bool {
        if let hook = lock.withLock({ () -> (() -> Void)? in defer { onAllowsWatch = nil }; return onAllowsWatch }) { hook() }
        if case .window(let id) = target { return lock.withLock { !forbidden.contains(id) } }
        return true
    }
    /// Astra r18: runs after every `isRecipient` (not cleared).
    var afterEveryRecipient: (() -> Void)?
    func isRecipient(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        if let hook = lock.withLock({ () -> (() -> Void)? in defer { onRecipient = nil }; return onRecipient }) { hook() }
        defer { if let hook = lock.withLock({ afterEveryRecipient }) { hook() } }
        return lock.withLock {
            defer { recipientAsked += 1 }
            if lockOn == "recipient" { mac = DesktopMacState(locked: true, reason: "screen_locked"); hookFired = true }
            guard !recipient.isEmpty else { return true }
            return recipient[min(recipientAsked, recipient.count - 1)]
        }
    }
    func inputQuiet(since micros: UInt64) -> Bool { lock.withLock { quiet } }
    /// Astra r16: the next N live state queries take this long (µs).
    var macStateDelays: [UInt32] = []
    func macState() -> DesktopMacState {
        let d = lock.withLock { () -> UInt32 in macStateDelays.isEmpty ? 0 : macStateDelays.removeFirst() }
        if d > 0 { usleep(d) }
        return lock.withLock { mac }
    }
    func holdDisplayAwake(_ hold: Bool) { lock.withLock { awake.append(hold) } }

    // Review 3
    /// Each thumbnail takes this long (ms); `thumbCalls` counts the captures begun.
    var thumbDelay = 0
    var thumbCalls = 0
    var thumbCapturing = 0
    /// The window lookup is unavailable (WindowServer not answering): nothing can be told.
    var lookupDown = false
    /// Processes alive without a listed window (others are alive when one of their windows is listed).
    var alivePIDs: Set<pid_t> = []
    func windowPresence(_ id: CGWindowID, pid: pid_t) -> DesktopWindowPresence {
        lock.withLock {
            if lookupDown { return .unknown }
            if let w = list.first(where: { $0.id == id }), w.pid == pid { return .present(w) }
            let alive = alivePIDs.contains(pid) || list.contains { $0.pid == pid }
            return .absent(processGone: !alive)
        }
    }

    func permissions() -> DesktopPermissions { lock.withLock { perms } }
    func displays() -> [DesktopDisplay] { [DesktopDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2, main: true)] }
    func windows() -> [DesktopWindows.Info] {
        lock.withLock {
            // Codex b103 r1: the Mac locks while the list is read (before a close or quit acts).
            if lockOnList { mac = DesktopMacState(locked: true, reason: "screen_locked") }
            return list
        }
    }
    var lockOnList = false
    var lookups = 0
    func window(_ id: CGWindowID) -> DesktopWindows.Info? { lock.withLock { lookups += 1; return lookupDown ? nil : list.first { $0.id == id } } }
    func icon(bundleID: String) -> Data? { Data("png:\(bundleID)".utf8) }
    func thumbnail(window: CGWindowID, width: Int, mayCapture: @escaping @Sendable () -> Bool) async -> DesktopThumbnail? {
        let (delay, gate) = lock.withLock { thumbCalls += 1; return (thumbDelay, enumerationGate) }
        // Review 4: the production order: the window enumeration is awaited, then the screenshot.
        if let gate { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.global().async { gate.wait(); c.resume() } } }
        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
        guard mayCapture() else { return nil }
        lock.withLock { capturesStarted += 1 }
        // Astra r18: the capture itself takes this long (ms), after its last check.
        let capturing = lock.withLock { thumbCapturing }
        if capturing > 0 { try? await Task.sleep(for: .milliseconds(capturing)) }
        return permissions().screenRecording ? DesktopThumbnail(jpeg: Data([0xff, 0xd8, UInt8(window & 0xff)]), width: width, height: width * 3 / 4) : nil
    }
    /// The earlier entry point (no "may capture now" check): a host that calls it starts every screenshot.
    func thumbnail(window: CGWindowID, width: Int) async -> DesktopThumbnail? { await thumbnail(window: window, width: width, mayCapture: { true }) }
    /// Review 4: holds every thumbnail inside its window enumeration until signalled.
    var enumerationGate: DispatchSemaphore?
    /// Screenshots actually started (after the enumeration and the last check).
    var capturesStarted = 0
    /// `prepareInput` takes this long (ms): keeps the session queue busy.
    var prepareDelay = 0
    /// Review 5: `prepareInput` calls so far (a handler under way).
    var prepareCalls = 0
    func makeSource(target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) -> DesktopFrameSource? {
        guard permissions().screenRecording else { return nil }
        let s = FakeSource(env: self, target: target, box: (boxWidth, boxHeight), canRetarget: lock.withLock { canRetarget })
        lock.withLock { sources.append(s) }
        return s
    }
    func bringForward(_ window: DesktopWindows.Info) { lock.withLock { forwarded.append(window.id); restore(window.id) } }
    func allowsInput(_ window: DesktopWindows.Info?) -> Bool { true }
    func prepareInput(_ window: DesktopWindows.Info?, keyboard: Bool, delivery: DesktopInput.Delivery) -> Bool {
        let delay = lock.withLock { prepareCalls += 1; preparing += 1; overlapped = overlapped || preparing > 1; prepared.append(Int(window?.id ?? 0)); return prepareDelay }
        defer { lock.withLock { preparing -= 1 } }
        if delay > 0 { usleep(UInt32(delay) * 1000) }
        lock.withLock { if lockOn == "prepare", inputTargetOK { mac = DesktopMacState(locked: true, reason: "screen_locked"); hookFired = true } }
        defer { if let hook = lock.withLock({ () -> (() -> Void)? in defer { afterPrepare = nil }; return afterPrepare }) { hook() } }
        // Build 97: a window brought forward receives the pointer from then on.
        return lock.withLock { if inputTargetOK, readyAfterPrepare { motionReadyAnswer = true }; return inputTargetOK }
    }
    var readyAfterPrepare = false
    /// Astra r18: runs once at the end of the next `prepareInput`.
    var afterPrepare: (() -> Void)?
    /// Review r1: preparations under way now, whether two ever ran at once, and their windows.
    var preparing = 0
    var overlapped = false
    var prepared: [Int] = []
    func post(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) {
        let text = nsBoard.string(forType: .string)
        lock.withLock { posted.append((event, point, window?.id)); deliveries.append(delivery); order.append("post"); boardAtPost.append(text) }
    }
    func text(_ text: String, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool { lock.withLock { typed.append(text); deliveries.append(delivery); order.append("text") }; return true }
    /// Posted events and typed text, in the order they reached the Mac.
    var order: [String] = []
    // Build 103 (P0-1, P0-4)
    var closed: [CGWindowID] = [], quitPIDs: [pid_t] = []
    var closeAnswer = DesktopCloseResult.closed, quitAnswer = DesktopQuitResult.requested
    var focusWatches: [String] = []
    var probe: DesktopFocusProbe?
    func closeWindow(_ window: DesktopWindows.Info, allowed: () -> Bool) -> DesktopCloseResult {
        if lockBeforePress { lock.withLock { mac = DesktopMacState(locked: true, reason: "screen_locked") } }
        guard allowed() else { return .blocked }
        return lock.withLock { closed.append(window.id); return closeAnswer }
    }
    func quitApp(pid: pid_t, allowed: () -> Bool) -> DesktopQuitResult {
        if lockBeforePress { lock.withLock { mac = DesktopMacState(locked: true, reason: "screen_locked") } }
        guard allowed() else { return .blocked }
        return lock.withLock { quitPIDs.append(pid); return quitAnswer }
    }
    /// Codex b103 r2 #1: the Mac locks between the list check and the press.
    var lockBeforePress = false
    func focusWatchBegan(_ window: DesktopWindows.Info) { lock.withLock { focusWatches.append("began \(window.pid)") } }
    func focusWatchEnded(pid: pid_t) { lock.withLock { focusWatches.append("ended \(pid)") } }
    /// Round 3: focus checks made (the timer stops with the watch).
    var focusProbes = 0
    func focusProbe(_ window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        lock.withLock { focusProbes += 1 }
        guard let probe = lock.withLock({ probe }) else { return (focusedTextRect(window), nil) }
        return (probe.isText ? CGRect(x: window.frame.minX + 10, y: window.frame.maxY - 40, width: 300, height: 30) : nil, probe)
    }
    // 0.28.0
    var audio: DesktopAudioSource?
    var actions: [DesktopSystemAction] = []
    var cursorPicture: DesktopCursorImage?
    func makeAudio() -> DesktopAudioSource? { audio }
    func perform(_ action: DesktopSystemAction) -> Bool { lock.withLock { actions.append(action) }; return true }
    var holdCursorImages = false
    var cursorReplies: [@Sendable (DesktopCursorImage?) -> Void] = []
    let cursorRequested = DispatchSemaphore(value: 0)
    func cursorImage(_ done: @escaping @Sendable (DesktopCursorImage?) -> Void) {
        let held = lock.withLock {
            if holdCursorImages { cursorReplies.append(done) }
            return holdCursorImages
        }
        if held { cursorRequested.signal() }
        else { done(lock.withLock { cursorPicture }) }
    }
    func cursorLocation() -> CGPoint? {
        let delay = lock.withLock { cursorDelay }
        if delay > 0 { lock.withLock { cursorDelay = 0 }; usleep(UInt32(delay) * 1000) }
        return lock.withLock { cursor }
    }

    // P2
    var apps = [DesktopApp(bundleID: "test.editor", name: "Editor", path: "/Applications/Editor.app"),
                DesktopApp(bundleID: "test.calc", name: "Calc", path: "/Applications/Calc.app")]
    var launched: [(String, Bool)] = []
    var holdLaunch = false
    var heldLaunch: (() -> Void)?
    var settingsOpened: [DesktopSettingsPane] = []
    var frames: [(CGWindowID, CGRect)] = []
    /// Windows that refuse to be narrower than this.
    var minWidth: [CGWindowID: CGFloat] = [:]
    var unminimized: [CGWindowID] = []
    var frontOnly: Set<String> = []
    /// Build 108 (R2-B): the app in front (`frontBundleID`) and the last-moment press check.
    var frontBundle: String?
    var pressStill = true
    var pressStillAsked = 0
    func frontBundleID() -> String? { lock.withLock { frontBundle } }
    func pressStillReceives(_ window: DesktopWindows.Info, at point: CGPoint, authorized: CGWindowID?) -> Bool { lock.withLock { pressStillAsked += 1; return pressStill } }
    var focus: [CGWindowID: CGRect] = [:]
    var dialogList: [DesktopDialog] = []
    /// A private named pasteboard (never the user's clipboard), and the host's view of it.
    let nsBoard = NSPasteboard(name: NSPasteboard.Name("kite.desktop.test.\(UUID().uuidString)"))
    lazy var board = SystemPasteboard(nsBoard)
    func installedApps() -> [DesktopApp] { lock.withLock { apps } }
    func launch(bundleID: String, activate: Bool, completion: @escaping (Result<pid_t, DesktopLaunchError>) -> Void) {
        let known = lock.withLock { () -> Bool in launched.append((bundleID, activate)); return apps.contains { $0.bundleID == bundleID } }
        guard known else { completion(.failure(.notFound)); return }
        // Review r5: the system's callback withheld until the test lets it go.
        if lock.withLock({ holdLaunch }) { lock.withLock { heldLaunch = { completion(.success(11)) } }; return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            self.lock.withLock { self.list.insert(.init(id: 70, pid: 11, app: "Calc", bundleID: bundleID, title: "c", frame: CGRect(x: 10, y: 10, width: 300, height: 400), onScreen: true), at: 0) }
            completion(.success(11))
        }
    }
    func open(settings pane: DesktopSettingsPane) -> Bool {
        let delay = lock.withLock { openDelay }
        if delay > 0 { usleep(UInt32(delay) * 1000) }
        lock.withLock { settingsOpened.append(pane) }; return true
    }
    /// Review r6: how long opening Settings takes (ms).
    var openDelay = 0
    func visibleFrame(containing rect: CGRect) -> CGRect? { CGRect(x: 0, y: 25, width: 1512, height: 900) }
    func setFrame(_ window: DesktopWindows.Info, to frame: CGRect) -> CGRect? {
        lock.withLock {
            if refuseFrame.contains(window.id) { return nil }
            if ignoreResize.contains(window.id) { return window.frame }
            if deferNextResize {
                deferNextResize = false; delayedResize = frame
                return window.frame
            }
            if let delayedResize {
                frames.append((window.id, delayedResize))
                self.delayedResize = nil
            }
            var f = frame
            if let min = minWidth[window.id] { f.size.width = max(f.width, min) }
            frames.append((window.id, f))
            if let i = list.firstIndex(where: { $0.id == window.id }) {
                let w = list[i]
                list[i] = .init(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID, title: w.title, frame: f, onScreen: w.onScreen, minimized: w.minimized)
            }
            return f
        }
    }
    /// As the Mac's (build 99, P0-1): the window comes back on screen.
    var onUnminimize: (() -> Void)?
    func unminimize(_ window: DesktopWindows.Info) {
        if let hook = lock.withLock({ () -> (() -> Void)? in defer { onUnminimize = nil }; return onUnminimize }) { hook() }
        lock.withLock { unminimized.append(window.id); restore(window.id) }
    }
    /// Build 99: a window that stays minimized whatever is asked (the settle's bound).
    var stayMinimized = false
    private func restore(_ id: CGWindowID) {
        guard !stayMinimized, let i = list.firstIndex(where: { $0.id == id }), list[i].minimized == true else { return }
        let w = list[i]
        list[i] = DesktopWindows.Info(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID, title: w.title, frame: w.frame, onScreen: true, minimized: false)
    }
    func needsFront(_ window: DesktopWindows.Info) -> Bool { lock.withLock { window.bundleID.map(frontOnly.contains) ?? false } }
    func focusedTextRect(_ window: DesktopWindows.Info) -> CGRect? { lock.withLock { focus[window.id] } }
    /// Build 99: the text element under a click (the hit-test fallback); nil: none.
    var textAt: CGRect?
    var focusHits: [CGPoint] = []
    func textRect(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect? {
        lock.withLock { focusHits.append(point); return textAt }
    }
    /// Build 129: the window under a click on a whole display.
    var under: CGWindowID?
    func windowUnder(_ point: CGPoint) -> DesktopWindows.Info? { lock.withLock { list.first { $0.id == under } } }
    /// As the Mac's: the watched window itself is never in the list.
    func dialogs(watching: DesktopWindows.Info?) -> [DesktopDialog] { lock.withLock { dialogList.filter { $0.id != watching?.id } } }
    var boardOverride: DesktopPasteboard?
    func pasteboard() -> DesktopPasteboard? { boardOverride ?? board }
    func frame(_ id: CGWindowID) -> CGRect? { lock.withLock { list.first { $0.id == id }?.frame } }

    // Build 97
    /// The shade of a new capture's first picture (0: the black of a lock screen's fade).
    var startShade: UInt8 = 0x80
    /// What the capture's screenshot shows (nil: none), how long it takes (ms), its label.
    var snapshotShade: UInt8?
    var snapshotDelay = 0
    var snapshotMicros: UInt64 = 4242
    var snapshots = 0
    /// What the one-check motion readiness answers (nil: as `prepareInput`).
    var motionReadyAnswer: Bool?
    /// Review r4/r5: the Mac locks during one successful check ("prepare", "recipient", "motion"),
    /// and whether that check ran.
    var lockOn: String?
    var hookFired = false
    func motionReady(_ window: DesktopWindows.Info?, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        lock.withLock { if lockOn == "motion" { mac = DesktopMacState(locked: true, reason: "screen_locked"); hookFired = true } }
        if let answer = lock.withLock({ motionReadyAnswer }) { return answer }
        return prepareInput(window, keyboard: false, delivery: delivery)
    }

    // 远程解锁
    var lockFake: FakeLockScreen?
    func lockScreen() -> DesktopLockScreen? { lock.withLock { lockFake } }

    // Build 107
    /// A made-up layout: keys 0…25 type a…z (Shift: A…Z), key 26 "1" (Shift "!"), key 27 "-" (Shift "_").
    var layout: DesktopKeyLayout? = fakeLayout()
    /// Key presses (`keys`), in the order posted.
    var keyed: [[DesktopKeyStroke]] = []
    var shape = DesktopCursorShape.unknown
    var shapeReads = 0
    /// Called inside `isRecipient` (once): the test closes the stream there.
    var onRecipient: (() -> Void)?
    /// Astra r11: what `typedField` reports, and whether secure keyboard entry is on.
    var field = "unknown"
    var secureInput = false
    /// Astra r12: run once inside the next field query (a lock, a lost recipient …); queries counted.
    var onField: (() -> Void)?
    var fieldCalls = 0
    var onAllowsWatch: (() -> Void)?
    var layoutGen = 0
    func keyLayoutGeneration() -> Int { lock.withLock { layoutGen } }
    /// Astra r14: each field read takes this long (ms).
    var fieldDelay = 0
    func typedField(_ window: DesktopWindows.Info, deadline: UInt64) -> String {
        if let hook = lock.withLock({ () -> (() -> Void)? in fieldCalls += 1; defer { onField = nil }; return onField }) { hook() }
        let delay = lock.withLock { fieldDelay }
        if delay > 0 { usleep(UInt32(delay * 1000)) }
        return lock.withLock { field }
    }
    /// Astra r16: each secure-input query takes this long (µs).
    var secureDelay: UInt32 = 0
    func inPasswordField(_ window: DesktopWindows.Info, deadline: UInt64) -> Bool { lock.withLock { probe?.subrole == "AXSecureTextField" } }
    func secureInputOn() -> Bool {
        let d = lock.withLock { secureDelay }
        if d > 0 { usleep(d) }
        return lock.withLock { secureInput }
    }
    /// Astra r14: run once inside the next layout lookup (an input-source change during it).
    var onKeyLayout: (() -> Void)?
    func keyLayout() -> DesktopKeyLayout? {
        if let hook = lock.withLock({ () -> (() -> Void)? in defer { onKeyLayout = nil }; return onKeyLayout }) { hook() }
        return lock.withLock { layout }
    }
    /// Called inside `keys` (each time): the test changes the board, closes, …
    var onKeys: (() -> Void)?
    func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        let hook = lock.withLock { () -> (() -> Void)? in keyed.append(strokes); deliveries.append(delivery); order.append("keys"); return onKeys }
        hook?()
        return true
    }
    func cursorShape() -> DesktopCursorShape { lock.withLock { shapeReads += 1; return shape } }
    /// Called inside `stillFront` (each time): the test closes the stream there (Astra r4 #4).
    var onStillFront: (() -> Void)?
    /// The board's text at each post (Astra r4 #2: what an ordinary ⌘V pastes).
    var boardAtPost: [String?] = []
    func stillFront(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        lock.withLock { onStillFront }?()
        return true
    }
}

func fakeLayout() -> DesktopKeyLayout {
    DesktopKeyLayout.build(id: "fake") { code, shift, option in
        if option { return code == 14 ? (nil, true) : (nil, false) }   // Option-E: a dead key
        switch code {
        case 0..<26: let c = String(UnicodeScalar(UInt8(97 + code))); return (shift ? c.uppercased() : c, false)
        case 26: return (shift ? "!" : "1", false)
        case 27: return (shift ? "_" : "-", false)
        case 36: return ("\r", false)
        case 82: return ("0", false)   // keypad 0: never chosen
        default: return (nil, false)
        }
    }
}

/// A service on a fake Mac with one stream over a socketpair; the phone's end.
func session(_ env: FakeEnvironment, poll: TimeInterval = 0.2) -> (DesktopService, Client) {
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = poll
    let (a, b) = socketPair()
    let connection = DesktopConnection(fd: a)
    service.adopt(connection)
    connection.start()
    return (service, Client(b))
}

// MARK: tests

test("wire：帧头、参数集与视频帧的字节布局，逐字节喂入的读取器，超长帧结束流") {
    let control = DesktopWire.control(["t": "ping", "n": 1])
    try require(control[0] == 1 && u32(control, 1) == control.count - 5, "control framing")
    let params = DesktopWire.parameterSets(.hevc, [Data([1, 2]), Data([3])])
    try require([UInt8](params) == [2, 0, 0, 0, 13, 1, 2, 0, 0, 0, 2, 1, 2, 0, 0, 0, 1, 3], "parameter sets: \([UInt8](params))")
    let video = DesktopWire.video(key: true, timestampMicros: 0x0102030405060708, bitstream: Data([9, 9]))
    try require([UInt8](video) == [3, 0, 0, 0, 15, 1, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 2, 9, 9], "video: \([UInt8](video))")
    var reader = DesktopWire.Reader()
    var got: [(type: UInt8, payload: Data)] = []
    for byte in control + params + video { reader.feed(Data([byte])); while let f = try reader.next() { got.append(f) } }
    try require(got.map(\.type) == [1, 2, 3] && got[2].payload == video.dropFirst(5), "reader: \(got.map(\.type))")
    var bad = DesktopWire.Reader()
    bad.feed(Data([3, 0x7f, 0xff, 0xff, 0xff]))
    do { _ = try bad.next(); throw Failure("oversized frame accepted") } catch is DesktopWire.Reader.Failure {}
}

test("flow：控制消息先于视频；写不动时只留 1 帧，丢帧后要关键帧，关键帧顶替待发帧") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    let keyAsked = NSLock(); var asked = 0
    c.onNeedKeyFrame = { keyAsked.withLock { asked += 1 } }
    c.start()
    let big = Data(repeating: 0xaa, count: 4 << 20)   // far beyond the socket buffer: the writer blocks on it
    func unit(_ tag: UInt8, key: Bool) -> Data { DesktopWire.video(key: key, timestampMicros: UInt64(tag), bitstream: tag == 1 ? big : Data([tag])) }
    try require(c.offerVideo(unit(1, key: false), key: false), "first frame taken")
    usleep(100_000)   // the writer is now stuck inside frame 1
    try require(c.offerVideo(unit(2, key: false), key: false), "second frame waits in the slot")
    try require(!c.offerVideo(unit(3, key: false), key: false), "third frame dropped")
    try require(!c.offerVideo(unit(4, key: false), key: false), "later non-key frames dropped too")
    try require(keyAsked.withLock { asked } == 1, "one key frame request: \(asked)")
    try require(c.offerVideo(unit(5, key: true), key: true), "key frame takes the slot")
    c.send(["t": "pong", "n": 1])
    let client = Client(b)
    var order: [String] = []
    while let f = client.next(3) {
        if f.type == 3 { order.append("v\(Int([UInt8](f.payload)[8]))") } else if let o = Client.json(f) { order.append(o["t"] as! String) }
        if order.count == 3 { break }
    }
    try require(order == ["v1", "pong", "v5"], "order: \(order)")
    try require(c.videoDropped == 2, "dropped: \(c.videoDropped)")
    c.close()
}

test("flow：收到 ack 后未确认的视频最多 4 帧（有分量的帧；小帧见 0.28.0）；从不 ack 的手机照常收到每一帧") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.maxInFlightBytes = 8_000   // a frame of 1 KB weighs something here (and fits the socket's own buffer)
    c.start()
    let client = Client(b)
    client.send(["t": "ack", "n": 0])
    usleep(100_000)
    for i in 1...6 { c.offerVideo(DesktopWire.video(key: false, timestampMicros: UInt64(i), bitstream: Data([UInt8(i)] + [UInt8](repeating: 0, count: 1_000))), key: false); usleep(40_000) }
    var seen: [Int] = []
    while let f = client.next(0.5) { if f.type == 3 { seen.append(Int([UInt8](f.payload)[8])) } }
    try require(seen == [1, 2, 3, 4], "window of 4: \(seen)")
    client.send(["t": "ack", "n": 4])
    var after: [Int] = []
    while let f = client.next(0.5) { if f.type == 3 { after.append(Int([UInt8](f.payload)[8])) } }
    try require(after == [5] && c.videoDropped == 1, "the waiting frame after the ack: \(after), dropped \(c.videoDropped)")
    c.close()

    let (a2, b2) = socketPair()
    let plain = DesktopConnection(fd: a2)
    plain.start()
    let phone = Client(b2)
    var count = 0
    for i in 1...10 {
        plain.offerVideo(DesktopWire.video(key: false, timestampMicros: UInt64(i), bitstream: Data([1])), key: false)
        if let f = phone.next(1), f.type == 3 { count += 1 }
    }
    try require(count == 10, "never-acking phone got \(count)/10")
    plain.close()
}

test("listener：目录 0700、套接字 0600；拒绝抢占在用的套接字，替换残留的") {
    let dir = scratch() + "/state/desktop"
    let path = dir + "/desktop.sock"
    let opened = NSLock(); var n = 0
    let listener = DesktopListener(path: path) { c in opened.withLock { n += 1 }; c.close() }
    try listener.start()
    var st = stat()
    stat(dir, &st); try require(st.st_mode & 0o777 == 0o700, "dir mode \(String(st.st_mode & 0o777, radix: 8))")
    stat(path, &st); try require(st.st_mode & 0o777 == 0o600, "socket mode \(String(st.st_mode & 0o777, radix: 8))")
    if let fd = connectUnix(path) { close(fd) } else { throw Failure("cannot connect") }
    usleep(100_000)
    try require(opened.withLock { n } == 1, "accepted one")
    let second = DesktopListener(path: path) { $0.close() }
    var refused = false
    do { try second.start() } catch { refused = true }
    try require(refused, "a live socket was taken over")
    usleep(100_000)
    listener.stop()
    try require(!FileManager.default.fileExists(atPath: path), "stop removes the socket")
    try require(connectUnix(path) == nil, "stopped: nothing answers")
    // A socket file nobody answers on (a service that crashed): replaced.
    let stale = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: Array(path.utf8)); raw[path.utf8.count] = 0 }
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    close(stale)
    try require(FileManager.default.fileExists(atPath: path), "stale socket file in place")
    let third = DesktopListener(path: path) { $0.close() }
    try third.start()
    try require(connectUnix(path).map { close($0); return true } ?? false, "replaced and answering")
    third.stop()
}

test("hosting：开 = 标记 + 套接字；一键断开发 stopped_on_mac；退出保留标记；关 = 都删除") {
    let state = scratch()
    let hosting = DesktopHosting(stateDirectory: state, environment: FakeEnvironment())
    hosting.service.log = { _ in }
    let counts = NSLock(); var viewers: [Int] = []
    hosting.service.onViewersChanged = { n in counts.withLock { viewers.append(n) } }
    try require(!FileManager.default.fileExists(atPath: hosting.socketPath) && !hosting.isRunning, "off by default: no socket")
    try hosting.enable()
    try require(FileManager.default.fileExists(atPath: hosting.markerPath) && FileManager.default.fileExists(atPath: hosting.socketPath), "on: marker + socket")
    try require(hosting.socketPath == state + "/desktop/desktop.sock" && hosting.markerPath == state + "/desktop/enabled", "paths")
    // Build 105: no App Nap while a phone is served (a napped Mac left the first stream unserved
    // 6-23 s). Build 108: held the whole time it listens (the accept is what napped).
    try require(hosting.service.holdsNapGuard, "on, no phone yet: App Nap guard held (listening)")
    guard let fd = connectUnix(hosting.socketPath) else { throw Failure("connect") }
    let phone = Client(fd)
    usleep(150_000)
    try require(hosting.service.viewerCount == 1, "one viewer")
    try require(hosting.service.holdsNapGuard, "a phone connected: App Nap guard held")
    hosting.disconnectAll()
    let bye = phone.expect("error")
    try require(bye?["code"] as? String == "stopped_on_mac", "stopped_on_mac: \(String(describing: bye))")
    try require(phone.next(1) == nil && phone.eof, "then the stream ends")
    usleep(150_000)
    try require(hosting.service.viewerCount == 0 && counts.withLock { viewers } == [1, 0], "viewer counts: \(viewers)")
    try require(hosting.service.holdsNapGuard, "the last phone gone, still listening: App Nap guard kept")
    try require(hosting.isRunning && FileManager.default.fileExists(atPath: hosting.socketPath), "still listening after a disconnect")
    hosting.suspend()
    try require(!FileManager.default.fileExists(atPath: hosting.socketPath) && FileManager.default.fileExists(atPath: hosting.markerPath), "quit: socket gone, marker kept")
    try require(!hosting.service.holdsNapGuard, "quit: App Nap guard released")
    try hosting.enable()
    guard let fd2 = connectUnix(hosting.socketPath) else { throw Failure("connect again") }
    let phone2 = Client(fd2)
    usleep(150_000)
    hosting.disable()
    try require(phone2.expect("error")?["code"] as? String == "stopped_on_mac", "turning off tells the phone")
    try require(!FileManager.default.fileExists(atPath: hosting.socketPath) && !FileManager.default.fileExists(atPath: hosting.markerPath), "off: both gone")
    try require(connectUnix(hosting.socketPath) == nil, "nothing listens")
    try require(!hosting.service.holdsNapGuard, "off: App Nap guard released")
    // Setting off at launch (build 95 feedback): marker + dead socket go; a live socket stays.
    try require(!hosting.reconcileOff(), "nothing to remove")
    FileManager.default.createFile(atPath: hosting.markerPath, contents: Data())
    let dead = socket(AF_UNIX, SOCK_STREAM, 0)
    var deadAddr = sockaddr_un(); deadAddr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &deadAddr.sun_path) { raw in raw.copyBytes(from: Array(hosting.socketPath.utf8)); raw[hosting.socketPath.utf8.count] = 0 }
    _ = withUnsafePointer(to: &deadAddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    close(dead)
    try require(FileManager.default.fileExists(atPath: hosting.socketPath) && !hosting.socketAnswers, "a dead socket file")
    try require(hosting.reconcileOff(), "leftovers removed")
    try require(!FileManager.default.fileExists(atPath: hosting.socketPath) && !FileManager.default.fileExists(atPath: hosting.markerPath), "reconciled: both gone")
    let live = DesktopHosting(stateDirectory: state, environment: FakeEnvironment())
    live.service.log = { _ in }
    try live.enable()
    try require(!hosting.reconcileOff() && live.socketAnswers && FileManager.default.fileExists(atPath: hosting.markerPath), "a live service is left alone")
    live.disable()
    // Build 109 (M5a): the marker only once it listens; a start that fails leaves none (a socket
    // path too long for sun_path cannot be bound), also not one an earlier run left.
    let long = state + "/" + String(repeating: "x", count: 120)
    let failing = DesktopHosting(stateDirectory: long, environment: FakeEnvironment())
    failing.service.log = { _ in }
    try FileManager.default.createDirectory(atPath: failing.directory, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: failing.markerPath, contents: Data())
    var threw = false
    do { try failing.enable() } catch { threw = true }
    try require(threw && !failing.isRunning, "a socket path too long for sun_path does not start")
    try require(!FileManager.default.fileExists(atPath: failing.markerPath), "failed start: no marker")
    try require(FileManager.default.fileExists(atPath: failing.listenFailedPath), "failed start: listen_failed for the gate")
    failing.disable()
    try require(!FileManager.default.fileExists(atPath: failing.listenFailedPath), "off: listen_failed gone")
    try require(DesktopHosting.defaultStateDirectory(environment: ["HOME": "/h"]) == "/h/.local/state/vibeterm"
                && DesktopHosting.defaultStateDirectory(environment: ["HOME": "/h", "VIBETERM_STATE_DIR": "/s"]) == "/s", "state directory as the helper's")
}

test("session：hello → ready、windows、icon；list；未知消息忽略；ping；变化时主动推 windows 与新 App 的 icon") {
    let env = FakeEnvironment()
    let (service, phone) = session(env)
    _ = service
    phone.send(["t": "hello", "v": 1, "screen": [393, 852], "scale": 3, "codecs": ["hevc", "h264"]])
    guard let ready = phone.expect("ready") else { throw Failure("no ready") }
    let perms = ready["permissions"] as? [String: Bool]
    try require(ready["v"] as? Int == 1 && perms == ["screen_recording": true, "accessibility": true, "post_events": true], "ready: \(ready)")
    let display = (ready["displays"] as? [[String: Any]])?.first
    try require(display?["id"] as? Int == 1 && display?["width"] as? Int == 1512 && display?["scale"] as? Double == 2 && display?["main"] as? Bool == true, "displays: \(String(describing: display))")
    try require(Set(ready["features"] as? [String] ?? []).isSuperset(of: ["windows_push", "icons", "thumbs", "switch", "pointer", "cursor"]), "features")
    guard let windows = phone.expect("windows")?["windows"] as? [[String: Any]] else { throw Failure("no windows") }
    try require(windows.map { $0["id"] as? Int } == [42, 43, 50], "order kept: \(windows)")
    try require(windows[1]["minimized"] as? Bool == true && windows[1]["on_screen"] as? Bool == false && windows[0]["minimized"] == nil
                && windows[2]["title"] == nil && windows[0]["bundle_id"] as? String == "test.editor" && windows[0]["width"] as? Int == 800, "fields: \(windows)")
    var icons: [String] = []
    for _ in 0..<2 {
        guard let i = phone.expect("icon") else { break }
        icons.append(i["bundle_id"] as! String)
        try require(Data(base64Encoded: i["png"] as! String) == Data("png:\(icons.last!)".utf8), "png")
    }
    try require(icons == ["test.editor", "test.browser"], "one icon per app: \(icons)")
    try require(phone.quiet(0.6, allowing: []) == nil, "nothing more while the list is unchanged")
    phone.send(["t": "list"])
    try require(phone.expect("windows") != nil, "list answers at once")
    phone.send(["t": "some_future_thing", "x": 1])
    phone.send(["t": "ping", "n": 7])
    var skipped: [(UInt8, Data)] = []
    let pong = phone.expect("pong", skipped: &skipped)
    try require(pong?["n"] as? Int == 7 && ((pong?["host_us"] as? NSNumber)?.uint64Value ?? 0) > 0 && skipped.isEmpty, "pong only: \(String(describing: pong)) skipped \(skipped.count)")
    env.lock.withLock {
        env.list.insert(.init(id: 60, pid: 9, app: "Terminal", bundleID: "test.terminal", title: "t", frame: CGRect(x: 0, y: 0, width: 600, height: 400), onScreen: true), at: 0)
    }
    let pushed = phone.expect("windows", 2)?["windows"] as? [[String: Any]]
    try require(pushed?.first?["id"] as? Int == 60, "pushed on change: \(String(describing: pushed))")
    try require(phone.expect("icon")?["bundle_id"] as? String == "test.terminal", "icon for the new app only")
    env.lock.withLock { env.list.swapAt(0, 1) }
    try require((phone.expect("windows", 2)?["windows"] as? [[String: Any]])?.first?["id"] as? Int == 42, "order change pushed")
}

test("session：watch → stream、参数集 + 关键帧；输入换算坐标；切换窗口不重连；静止画面 key_frame 重编码；unwatch") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("error")?["code"] as? String == "not_watching", "input before watch")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "fps": 30])
    guard let stream = phone.expect("stream") else { throw Failure("no stream") }
    try require(stream["window_id"] as? Int == 42 && stream["width"] as? Int == 1178 && stream["height"] as? Int == 884
                && stream["codec"] as? String == "h264" && stream["scale"] as? Double == 2 && stream["fps"] as? Int == 30 && stream["source"] as? String == "dev_render",
                "stream: \(stream)")
    guard let first = phone.video() else { throw Failure("no video") }
    try require(first.key && first.withParams, "first frame is a key frame after its parameter sets")
    try require(first.payload.count == 13 + u32(first.payload, 9), "video header length")
    try require(env.lock.withLock { env.forwarded } == [42], "brought forward on watch")
    phone.send(["t": "key_frame"])
    guard let again = phone.video() else { throw Failure("static picture: no key frame on request") }
    try require(again.key && again.withParams, "re-encoded key frame for a static picture")

    phone.send(["t": "input", "kind": "click", "x": 0.25, "y": 0.5, "button": "right", "count": 2, "modifiers": ["cmd", "bogus"]])
    phone.send(["t": "input", "kind": "scroll", "x": 1.5, "y": 0, "dx": 0, "dy": 120])
    phone.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": ["cmd"]])
    phone.send(["t": "input", "kind": "teleport"])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "unknown input kind")
    phone.send(["t": "text", "text": "你好 ok"])
    usleep(200_000)
    let posted = env.lock.withLock { env.posted }
    try require(posted.count == 3, "three events: \(posted.count)")
    try require(posted[0].0 == .click(.right, count: 2, modifiers: ["cmd"]) && posted[0].1 == CGPoint(x: 300, y: 350) && posted[0].2 == 42, "click: \(posted[0])")
    try require(posted[1].0 == .scroll(dx: 0, dy: 120) && posted[1].1 == CGPoint(x: 900, y: 50), "scroll clamped to the window: \(posted[1])")
    try require(posted[2].0 == .key(code: 8, modifiers: ["cmd"]), "key")
    try require(env.lock.withLock { env.typed } == ["你好 ok"], "text")
    env.lock.withLock { env.cursor = CGPoint(x: 500, y: 350) }
    var cursor = phone.expect("cursor")
    while let c = cursor, c["x"] as? Double == 0 { cursor = phone.expect("cursor") }   // the one sent at watch time
    try require(cursor?["x"] as? Double == 0.5 && cursor?["y"] as? Double == 0.5 && cursor?["visible"] as? Bool == true, "cursor: \(String(describing: cursor))")

    // Switch: the same stream and capture, another filter.
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "fps": 30])
    let switched = phone.expect("stream")
    try require(switched?["window_id"] as? Int == 43, "stream for the new window: \(String(describing: switched))")
    try require(phone.video()?.key == true, "key frame after the switch")
    try require(env.lock.withLock { (env.starts, env.retargets) } == (1, 1), "retargeted, not restarted: \(env.starts) \(env.retargets)")
    try require(env.lock.withLock { env.forwarded } == [42, 43], "the minimized window brought forward")
    env.lock.withLock { env.cursor = CGPoint(x: 2000, y: 10) }
    let outside = phone.expect("cursor")
    try require(outside?["visible"] as? Bool == false, "cursor left the window: \(String(describing: outside))")
    // A display, then unwatch: no more video.
    phone.send(["t": "watch", "display_id": 1, "width": 2000, "height": 2000])
    let disp = phone.expect("stream")
    try require(disp?["display_id"] as? Int == 1 && disp?["width"] as? Int == 2000 && disp?["height"] as? Int == 1298, "display stream: \(String(describing: disp))")
    try require(phone.video()?.key == true, "display key frame")
    env.lock.withLock { env.posted = [] }
    phone.send(["t": "input", "kind": "move", "x": 0.5, "y": 0.5])
    usleep(150_000)
    try require(env.lock.withLock { env.posted.first.map { $0.1 == CGPoint(x: 756, y: 491) && $0.2 == nil } } == true, "display coordinates")
    phone.send(["t": "unwatch"])
    usleep(200_000)
    for s in env.lock.withLock({ env.sources }) { s.emit(shade: 0x10) }
    try require(phone.video(0.5) == nil, "no video after unwatch")
    phone.send(["t": "input", "kind": "click"])
    try require(phone.expect("error")?["code"] as? String == "not_watching", "unwatched")
}

test("session：缺屏幕录制 / 辅助功能、目标不存在、thumbs、无法换过滤器时重开抓取") {
    let env = FakeEnvironment()
    env.perms = DesktopPermissions(screenRecording: false, accessibility: false, postEvents: false)
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1])
    try require((phone.expect("ready")?["permissions"] as? [String: Bool])?["screen_recording"] == false, "ready says so")
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("error")?["code"] as? String == "screen_recording_denied", "no Screen Recording")
    phone.send(["t": "thumbs", "ids": [42, 50], "width": 320])
    try require(phone.quiet(0.5, allowing: ["windows", "icon"]) == nil, "no thumbnails without Screen Recording")
    phone.send(["t": "watch", "window_id": 999])
    try require(phone.expect("error")?["code"] as? String == "window_not_found", "unknown window")
    phone.send(["t": "watch", "display_id": 9])
    try require(phone.expect("error")?["code"] as? String == "display_not_found", "unknown display")
    phone.send(["t": "watch"])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "no target")

    env.lock.withLock { env.perms.screenRecording = true; env.canRetarget = false }
    phone.send(["t": "thumbs", "ids": [42, 50], "width": 320])
    let t1 = phone.expect("thumb"), t2 = phone.expect("thumb")
    try require(t1?["window_id"] as? Int == 42 && t2?["window_id"] as? Int == 50 && t1?["width"] as? Int == 320 && t1?["height"] as? Int == 240
                && Data(base64Encoded: t1?["jpeg"] as? String ?? "")?.first == 0xff, "thumbs: \(String(describing: t1))")
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("stream") != nil && phone.video()?.key == true, "watching")
    phone.send(["t": "input", "kind": "click", "x": 0.1, "y": 0.1])
    phone.send(["t": "input", "kind": "click", "x": 0.1, "y": 0.1])
    phone.send(["t": "text", "text": "x"])
    try require(phone.expect("error")?["code"] as? String == "accessibility_denied", "no Accessibility")
    try require(phone.quiet(0.5) == nil, "at most one accessibility_denied a second")
    try require(env.lock.withLock { env.posted.isEmpty && env.typed.isEmpty }, "nothing posted")
    phone.send(["t": "watch", "window_id": 50])
    try require(phone.expect("stream")?["window_id"] as? Int == 50 && phone.video()?.key == true, "switched by restarting the capture")
    try require(env.lock.withLock { (env.starts, env.stops) } == (2, 1), "old source stopped, new started: \(env.starts) \(env.stops)")
    env.lock.withLock { env.list.removeAll { $0.id == 50 }; env.perms.accessibility = true }
    phone.send(["t": "input", "kind": "click"])
    try require(phone.expect("error")?["code"] as? String == "window_not_found", "watched window gone")
    env.lock.withLock { env.list.append(.init(id: 404, pid: 9, app: "Gone", bundleID: nil, title: nil, frame: CGRect(x: 0, y: 0, width: 200, height: 200), onScreen: true)) }
    phone.send(["t": "watch", "window_id": 404, "width": 100, "height": 100])
    try require(phone.expect("error")?["code"] as? String == "window_not_found", "capture start: window vanished")
}

// MARK: review fixes (P1 review, docs/DESKTOP.md §6)

test("review H1：一键断开时手机不读也立即收回输入、停止抓屏，流在限时内结束") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    let (a, b) = socketPair()
    let connection = DesktopConnection(fd: a)
    service.adopt(connection)
    connection.start()
    let phone = Client(b)
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream"); _ = phone.video()
    // The phone stops reading: a big message fills the socket and the writer blocks.
    connection.send(["t": "pad", "x": String(repeating: "x", count: 6 << 20)])
    usleep(200_000)
    service.disconnectAll()
    try require(env.lock.withLock { env.sources.allSatisfy { $0.stopped } } || { usleep(200_000); return env.lock.withLock { env.sources.allSatisfy { $0.stopped } } }(),
                "capture stopped when disconnectAll returned")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    phone.send(["t": "text", "text": "after"])
    usleep(300_000)
    try require(env.lock.withLock { env.posted.isEmpty && env.typed.isEmpty }, "no input after the disconnect")
    usleep(1_200_000)
    try require(connection.isClosed, "the stream ended although the phone never read")
}

test("review H2：服务停止后才到的连接不会被接纳") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.stop()
    let (a, b) = socketPair()
    let late = DesktopConnection(fd: a)
    service.adopt(late)
    late.start()
    let phone = Client(b)
    phone.send(["t": "hello", "v": 1])
    try require(phone.expect("error")?["code"] as? String == "stopped_on_mac", "refused with stopped_on_mac")
    try require(phone.next(2) == nil && phone.eof, "and closed")
    try require(service.viewerCount == 0, "never counted as a viewer")
}

test("review H3：连续切换时抓取过滤器按顺序生效，画面与输入目标一致") {
    let env = FakeEnvironment()
    env.retargetDelay = [43: 400]
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream")
    phone.send(["t": "watch", "window_id": 43])   // slow filter change
    usleep(50_000)
    phone.send(["t": "watch", "window_id": 50])   // fast one, asked later
    var last: Int?
    while let st = phone.expect("stream", 2) { last = st["window_id"] as? Int }
    let captured = env.lock.withLock { env.sources.last?.target }
    try require(captured == .window(50) && last == 50, "capture on \(String(describing: captured)), last stream \(String(describing: last))")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(200_000)
    try require(env.lock.withLock { env.posted.last?.2 } == 50, "input goes to the window shown")
}

test("review H4：无法确认被看窗口接收输入时丢弃按键与文字并告诉手机") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream")
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "text", "text": "secret"])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost", "the phone is told")
    phone.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": ["cmd"]])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost", "keys too")
    try require(env.lock.withLock { env.typed.isEmpty && env.posted.isEmpty }, "nothing posted anywhere")
}

test("review M5：启动中离开，抓取在启动完成后仍被停止") {
    let env = FakeEnvironment()
    env.startDelay = 300
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    usleep(50_000)
    phone.send(["t": "unwatch"])
    usleep(700_000)
    let leaked = env.lock.withLock { env.sources.filter { $0.started && !$0.stopped }.count }
    try require(leaked == 0, "\(leaked) capture(s) left running")
    try require(phone.quiet(0.3, allowing: ["windows", "icon", "cursor"]) == nil, "no stream for the abandoned watch")
}

test("review M6：换目标时丢掉旧目标的待发帧，只接受新目标的关键帧") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    let big = Data(repeating: 1, count: 4 << 20)
    c.offerVideo(DesktopWire.video(key: false, timestampMicros: 1, bitstream: big), key: false)
    usleep(100_000)
    try require(c.offerVideo(DesktopWire.video(key: false, timestampMicros: 2, bitstream: Data([2])), key: false), "old frame pending")
    c.beginVideoEpoch()
    try require(!c.offerVideo(DesktopWire.video(key: false, timestampMicros: 3, bitstream: Data([3])), key: false), "late old frame refused")
    try require(c.offerVideo(DesktopWire.video(key: true, timestampMicros: 4, bitstream: Data([4])), key: true), "new key frame")
    let phone = Client(b)
    var seen: [Int] = []
    while let f = phone.next(1) { if f.type == 3 { seen.append(Int([UInt8](f.payload)[8])) } }
    try require(seen == [1, 4], "frames: \(seen)")
    c.close()
}

test("review M7：可替换的更新合并，缩略图等在积压时有上限") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.maxQueuedControlBytes = 64 << 10
    c.start()
    c.send(["t": "pad", "x": String(repeating: "x", count: 4 << 20)])   // the writer blocks
    usleep(100_000)
    for i in 0..<50 { c.send(["t": "cursor", "x": Double(i) / 50, "y": 0, "visible": true], replacing: "cursor") }
    for _ in 0..<20 { c.send(["t": "thumb", "window_id": 1, "jpeg": String(repeating: "j", count: 8000)], replacing: "thumb:1", droppable: true) }
    try require(c.queuedControls == 2, "coalesced: \(c.queuedControls)")
    for i in 0..<40 { c.send(["t": "thumb", "window_id": 100 + i, "jpeg": String(repeating: "j", count: 8000)], replacing: "thumb:\(100 + i)", droppable: true) }
    try require(c.queuedControls < 12 && c.controlsDropped > 0, "bounded: \(c.queuedControls) queued, \(c.controlsDropped) dropped")
    c.send(["t": "pong", "n": 1])
    try require(c.queuedControls < 13, "a non-droppable message still queues")
    _ = Client(b)
    c.close()
}

test("review M9：连接关闭后会话被释放") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    weak var weakSession: DesktopSession?
    do {
        let (a, b) = socketPair()
        let connection = DesktopConnection(fd: a)
        weakSession = service.adopt(connection)
        connection.start()
        let phone = Client(b)
        phone.send(["t": "hello", "v": 1])
        _ = phone.expect("ready")
    }
    for _ in 0..<40 where weakSession != nil { usleep(50_000) }
    try require(weakSession == nil, "the session outlived its stream")
}

test("review M10：抓取意外停止时结束观看并拒绝输入") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream")
    env.lock.withLock { env.sources.last }?.onStopped?(NSError(domain: "SCStreamErrorDomain", code: -3821))
    try require(phone.expect("error")?["code"] as? String == "capture_failed", "the phone is told")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("error")?["code"] as? String == "not_watching", "no input to a frozen picture")
}

test("review M12：拖动中保持按下时的修饰键") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream")
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "modifiers": ["alt"]])
    phone.send(["t": "input", "kind": "drag", "x": 0.2, "y": 0.2])
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2, "modifiers": ["alt"]])
    phone.send(["t": "input", "kind": "drag", "x": 0.3, "y": 0.3])
    usleep(200_000)
    let events = env.lock.withLock { env.posted.map(\.0) }
    // Review 2 B6: a drag after the release belongs to no press: not posted.
    try require(events.count == 3 && events[1] == .drag(.left, modifiers: ["alt"]), "events: \(events)")
}

// MARK: P2 (docs/DESKTOP.md §4.3, §5)

/// A watching session on the fake Mac (hello, ready, watch of `window` with `extra` fields, stream).
func watching(_ env: FakeEnvironment, _ window: Int = 42, _ extra: [String: Any] = [:]) -> (DesktopService, Client, [String: Any]?) {
    let (service, phone) = session(env, poll: 0.2)
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    var m: [String: Any] = ["t": "watch", "window_id": window, "width": 1179, "height": 2556]
    for (k, v) in extra { m[k] = v }
    phone.send(m)
    return (service, phone, phone.expect("stream"))
}

test("p2 apps：bundle id 校验、系统设置面板白名单、扫描已装 App、需前台的 App") {
    for good in ["com.apple.Safari", "com.todesktop.230313mzl4w4u92", "org.mozilla.firefox", "a_b-c.d"] { try require(DesktopApps.isValidBundleID(good), good) }
    for bad in ["", ".com.x", "com.x.", "com..x", "/Applications/X.app", "com.x;rm", "com x", "file://x", String(repeating: "a", count: 256)] {
        try require(!DesktopApps.isValidBundleID(bad), "accepted \(bad)")
    }
    try require(DesktopSettingsPane.allCases.map(\.rawValue) == ["screen_recording", "accessibility", "sharing", "displays", "lock_screen", "login_items", "software_update", "general"], "pane list")
    try require(DesktopSettingsPane.allCases.allSatisfy { $0.url.scheme == "x-apple.systempreferences" }, "only settings links")
    try require(DesktopSettingsPane(rawValue: "https://example.com") == nil && DesktopSettingsPane(rawValue: "x-apple.systempreferences:x") == nil, "no free URLs")
    let root = scratch()
    func app(_ path: String, _ plist: [String: Any]) {
        try? FileManager.default.createDirectory(atPath: root + path + "/Contents", withIntermediateDirectories: true)
        (plist as NSDictionary).write(toFile: root + path + "/Contents/Info.plist", atomically: true)
    }
    app("/Zed.app", ["CFBundleIdentifier": "dev.zed.Zed", "CFBundleName": "Zed"])
    app("/Utilities/Alpha.app", ["CFBundleIdentifier": "test.alpha", "CFBundleDisplayName": "Alpha"])
    app("/Agent.app", ["CFBundleIdentifier": "test.agent", "LSUIElement": true])
    app("/Bad.app", ["CFBundleIdentifier": "bad id"])
    app("/Zed copy.app", ["CFBundleIdentifier": "dev.zed.Zed", "CFBundleName": "Zed copy"])
    let found = DesktopApps.installed(roots: [root])
    try require(found.map(\.bundleID) == ["test.alpha", "dev.zed.Zed"] && found[0].name == "Alpha", "installed: \(found.map(\.bundleID))")
    try require(DesktopApps.needsFront(bundleID: "com.google.Chrome", bundlePath: nil) && !DesktopApps.needsFront(bundleID: "com.apple.Safari", bundlePath: nil), "front list")
    try? FileManager.default.createDirectory(atPath: root + "/E.app/Contents/Frameworks/Electron Framework.framework", withIntermediateDirectories: true)
    try require(DesktopApps.needsFront(bundleID: "x.y", bundlePath: root + "/E.app"), "an Electron app needs the front")
}

test("p2 frames：手机比例尺寸、留在屏幕内；原始位置簿与日志") {
    let visible = CGRect(x: 0, y: 25, width: 1512, height: 900)
    let f = DesktopPhoneLayout.frame(requested: CGSize(width: 393, height: 852), original: CGRect(x: 1300, y: 100, width: 1200, height: 800), visible: visible)
    try require(f == CGRect(x: 1119, y: 73, width: 393, height: 852), "the phone's size, moved onto the display: \(f)")
    let tall = DesktopPhoneLayout.frame(requested: CGSize(width: 786, height: 1704), original: CGRect(x: 0, y: 30, width: 800, height: 600), visible: visible)
    try require(tall.height == 900 && abs(tall.width - 415) < 1, "no taller than the display, aspect kept: \(tall)")
    let small = DesktopPhoneLayout.frame(requested: CGSize(width: 100, height: 100), original: CGRect(x: 0, y: 0, width: 800, height: 600), visible: visible)
    try require(small.width >= DesktopPhoneLayout.minWidth && small.height >= DesktopPhoneLayout.minHeight && small.minY >= 25, "minimums: \(small)")
    let dir = scratch()
    let book = DesktopFrameBook(journal: dir + "/frames.json")
    let a = ObjectIdentifier(book), b = ObjectIdentifier(NSObject())
    try require(book.claim(windowID: 1, pid: 7, current: CGRect(x: 1, y: 2, width: 3, height: 4), owner: a) == .fresh(CGRect(x: 1, y: 2, width: 3, height: 4)), "fresh")
    try require(book.claim(windowID: 1, pid: 7, current: CGRect(x: 9, y: 9, width: 9, height: 9), owner: a) == .existing(CGRect(x: 1, y: 2, width: 3, height: 4)), "a re-fit keeps the first original")
    try require(book.claim(windowID: 1, pid: 7, current: CGRect(x: 9, y: 9, width: 9, height: 9), owner: b) == .inUse, "another session's window")
    _ = book.claim(windowID: 2, pid: 8, current: CGRect(x: 5, y: 5, width: 5, height: 5), owner: b)
    try require(book.original(1) == CGRect(x: 1, y: 2, width: 3, height: 4), "the first original is kept")
    var st = stat(); stat(dir + "/frames.json", &st)
    try require(st.st_mode & 0o777 == 0o600, "journal 0600")
    let reopened = DesktopFrameBook(journal: dir + "/frames.json")
    try require(reopened.loadJournal().map(\.windowID) == [1, 2] && reopened.owner(of: 1) == .some(nil), "a crash leaves the journal to restore from, as orphans")
    try require(book.entries(owner: a).map(\.windowID) == [1] && book.count == 2, "by owner")
    book.release(owner: b)
    try require(book.owner(of: 2) == .some(nil) && book.claim(windowID: 2, pid: 8, current: .zero, owner: a) == .existing(CGRect(x: 5, y: 5, width: 5, height: 5)),
                "an orphan is adopted, original kept")
}

test("p2 focus 与 dialogs：文字元素判定、归一化、变化阈值；系统弹窗分类与增减") {
    try require(DesktopFocus.isText(role: "AXTextField", subrole: nil) && DesktopFocus.isText(role: "AXTextArea", subrole: nil)
                && DesktopFocus.isText(role: "AXGroup", subrole: nil, editable: true) && DesktopFocus.isText(role: "AXTextField", subrole: "AXSecureTextField")
                && !DesktopFocus.isText(role: "AXButton", subrole: nil), "text roles")
    let w = CGRect(x: 100, y: 100, width: 400, height: 800)
    try require(DesktopFocus.normalized(CGRect(x: 200, y: 700, width: 200, height: 40), in: w) == [0.25, 0.75, 0.5, 0.05], "normalized")
    try require(DesktopFocus.normalized(CGRect(x: 0, y: 0, width: 10, height: 10), in: w) == nil, "outside")
    try require(!DesktopFocus.changed([0.1, 0.1, 0.1, 0.1], [0.1005, 0.1, 0.1, 0.1]) && DesktopFocus.changed([0.1, 0.1, 0.1, 0.1], nil), "threshold")
    try require(DesktopDialogs.isSystem(bundleID: "com.apple.SecurityAgent", ownerName: nil, frame: CGRect(x: 0, y: 0, width: 400, height: 200))
                && DesktopDialogs.isSystem(bundleID: nil, ownerName: "UserNotificationCenter", frame: CGRect(x: 0, y: 0, width: 400, height: 200))
                && !DesktopDialogs.isSystem(bundleID: "com.apple.SecurityAgent", ownerName: nil, frame: CGRect(x: 0, y: 0, width: 20, height: 20))
                && !DesktopDialogs.isSystem(bundleID: "com.apple.Safari", ownerName: "Safari", frame: CGRect(x: 0, y: 0, width: 400, height: 200)), "system owners")
    try require(DesktopDialogs.isSheet(role: "AXSheet", subrole: nil) && DesktopDialogs.isSheet(role: "AXWindow", subrole: "AXDialog")
                && !DesktopDialogs.isSheet(role: "AXWindow", subrole: "AXStandardWindow"), "sheets")
    let d1 = DesktopDialog(id: 1, pid: 1, app: "a", bundleID: nil, kind: .system, frame: .zero), d2 = DesktopDialog(id: 2, pid: 1, app: "a", bundleID: nil, kind: .system, frame: .zero)
    let change = DesktopDialogs.diff(known: [1: d1], now: [d2])
    try require(change.appeared == [d2] && change.gone == [1], "diff")
}

test("p2 adaptive：拥塞降档、平稳后升档、间隔限制，模式上限") {
    // Build 97 (B3, B5/B6): 60 fps at the top for phones that ask for it; only sustained
    // congestion steps down; the connection's earlier drops are not new; a calm LAN steps up sooner.
    var now: UInt64 = 1_000_000
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: now, dropped: 7)
    try require(a.step == .init(bitrate: 3_500_000, fps: 60, scale: 1), "best step first: \(a.step)")
    try require(DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 30, now: now).step.fps == 30, "a phone asking 30 fps keeps 30")
    now += 2_000_000
    try require(a.tick(dropped: 7, now: now) == nil && a.level == 0, "the drops before the controller are not new")
    now += 1_000_000
    try require(a.tick(dropped: 8, now: now) == nil && a.level == 0, "one drop is not congestion")
    now += 1_000_000
    try require(a.tick(dropped: 9, now: now) != nil && a.level == 1, "drops in 2 of 3 seconds step down")
    now += 500_000
    try require(a.tick(dropped: 30, now: now) == nil && a.level == 1, "not twice within the gap")
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) != nil && a.level == 2, "a burst steps down once the gap allows")
    // Build 104 (P0-B): the link's own round trip first (a 200 ms Tailscale link), then a queue over it.
    for _ in 0..<10 { a.roundTrip(200_000) }
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) == nil && a.level == 2 && a.baseRTT == 200_000, "the base round trip is learnt")
    for _ in 0..<10 { a.roundTrip(500_000) }
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) == nil && a.level == 2, "one slow second is not congestion")
    // Build 112: each tick is judged by its own acks (the old test let an idle second count as slow).
    for _ in 0..<10 { a.roundTrip(500_000) }
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) != nil && a.level == 3, "a slow round trip for 2 s steps down: \(a.level)")
    for _ in 0..<30 { a.roundTrip(40_000) }
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) == nil, "calm, but not long enough yet")
    now += 1_000_000
    try require(a.tick(dropped: 30, now: now) != nil && a.level == 2, "a calm LAN: up after 2 s")
    for _ in 0..<30 { a.roundTrip(65_000) }
    now += 2_000_000
    try require(a.tick(dropped: 30, now: now) == nil, "calm but not a LAN: 4 s")
    now += 2_000_000
    try require(a.tick(dropped: 30, now: now) != nil && a.level == 1, "calm for long enough: up one")
    // Build 104 (P0-B): a long link is not congestion; a queue over it is, and calm there steps up.
    var t: UInt64 = 1_000_000
    let far = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: t)
    for _ in 0..<20 { far.roundTrip(210_000) }
    for _ in 0..<6 { t += 1_000_000; _ = far.tick(dropped: 0, now: t) }
    try require(far.level == 0, "a steady 210 ms link is not congestion: \(far.level)")
    for _ in 0..<20 { far.roundTrip(330_000) }   // 120 ms of queue
    t += 1_000_000; _ = far.tick(dropped: 0, now: t)
    for _ in 0..<5 { far.roundTrip(330_000) }
    t += 1_000_000
    try require(far.tick(dropped: 0, now: t) != nil && far.level == 1, "120 ms of queue over the base for 2 s steps down: \(far.level) q=\(far.queueDelay ?? -1)")
    for _ in 0..<30 { far.roundTrip(215_000) }
    for _ in 0..<5 { t += 1_000_000; _ = far.tick(dropped: 0, now: t) }
    try require(far.level == 0, "calm over a 210 ms base steps up again (build 103 never did there): \(far.level)")
    let saver = DesktopAdaptive(mode: .dataSaver, pixels: 4_000_000, maxFPS: 60, now: 0)
    try require(saver.step.fps == 15 && saver.step.scale == 0.75 && saver.step.bitrate < 3_000_000, "data saver unchanged: \(saver.step)")
    let sharp = DesktopAdaptive(mode: .sharp, pixels: 1_000_000, maxFPS: 60, now: 0)
    try require(sharp.step.fps == 60, "sharp: 60 fps at the top")
    try require(DesktopQualityMode(rawValue: "sharp")?.refineFactor ?? 0 > DesktopQualityMode.balanced.refineFactor, "sharp refines more")
}

test("p2 session：apps、icons、launch（合法 / 非法 / 未装）") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 0.2)
    _ = service
    phone.send(["t": "hello", "v": 1])
    let ready = phone.expect("ready")
    try require(Set(ready?["features"] as? [String] ?? []).isSuperset(of: ["apps", "launch", "fit", "focus", "clipboard", "settings", "system_dialogs", "quality", "raise"]), "features")
    phone.send(["t": "apps"])
    let apps = phone.expect("apps")?["apps"] as? [[String: Any]]
    try require(apps?.map { $0["bundle_id"] as? String } == ["test.editor", "test.calc"] && apps?[0]["running"] as? Bool == true && apps?[1]["running"] as? Bool == false, "apps: \(String(describing: apps))")
    phone.send(["t": "icons", "bundle_ids": ["test.calc", "bad id", "test.editor"]])
    var icons: [String] = []
    while let i = phone.expect("icon", 0.5) { icons.append(i["bundle_id"] as! String) }
    try require(icons.contains("test.calc") && !icons.contains("bad id"), "icons on request: \(icons)")
    phone.send(["t": "launch", "bundle_id": "/Applications/Calc.app"])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "a path is refused")
    phone.send(["t": "launch", "bundle_id": "test.missing"])
    let missing = phone.expect("error")
    try require(missing?["code"] as? String == "app_not_found" && missing?["bundle_id"] as? String == "test.missing", "not installed")
    phone.send(["t": "launch", "bundle_id": "test.calc"])
    let launched = phone.expect("launched")
    try require(launched?["bundle_id"] as? String == "test.calc" && launched?["pid"] as? Int == 11, "launched: \(String(describing: launched))")
    try require(env.lock.withLock { env.launched.map(\.0) } == ["test.missing", "test.calc"] && env.lock.withLock { env.launched.last?.1 } == false, "never activated unless asked; never with a path")
    var sawWindow = false
    for _ in 0..<5 { if let w = phone.expect("windows", 1)?["windows"] as? [[String: Any]], w.first?["id"] as? Int == 70 { sawWindow = true; break } }
    try require(sawWindow, "its window is pushed")
    phone.send(["t": "open_settings", "pane": "accessibility"])
    try require(phone.expect("settings_opened")?["pane"] as? String == "accessibility", "settings")
    phone.send(["t": "open_settings", "pane": "x-apple.systempreferences:com.apple.anything"])
    try require(phone.expect("error")?["code"] as? String == "bad_request" && env.lock.withLock { env.settingsOpened } == [.accessibility], "only the fixed panes")
    // Build 97 r5: Settings coming forward holds every session's input for a settle window.
    usleep(UInt32(DesktopSession.settingsSettleSeconds * 1_000_000) + 100_000)
}

test("p2 session：手机版式 fit / restore；拒绝的尺寸如实报告；离开、切换、断开、服务停止都还原") {
    let env = FakeEnvironment()
    env.minWidth[42] = 500
    let (service, phone, _) = watching(env)
    phone.send(["t": "fit", "window_id": 50, "w": 393, "h": 852])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "only the watched window")
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    let fitted = phone.expect("fitted")
    try require(fitted?["width"] as? Int == 500 && (fitted?["requested_width"] as? Int ?? 0) < 500 && fitted?["height"] as? Int == 852, "actual size reported: \(String(describing: fitted))")
    let resized = phone.expect("stream")
    try require(resized?["window_id"] as? Int == 42 && resized?["layout_original"] as? Bool == true, "the capture follows the new size")
    phone.send(["t": "watch", "window_id": 42, "req": 99, "raise": false])
    try require(phone.expect("stream")?["layout_original"] as? Bool == true && env.frame(42)?.width == 500, "same window watch keeps the layout")
    phone.send(["t": "restore", "window_id": 42])
    try require(phone.expect("restored")?["width"] as? Int == 800 && env.frame(42) == CGRect(x: 100, y: 50, width: 800, height: 600), "restored")
    try require(phone.expect("stream")?["layout_original"] as? Bool == false, "verified restore clears the original")
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone.expect("fitted"); _ = phone.expect("stream")
    env.lock.withLock { env.refuseFrame = [42] }
    phone.send(["t": "unwatch"]); phone.send(["t": "watch", "window_id": 42, "req": 100])
    try require(phone.expect("stream")?["layout_original"] as? Bool == true && env.frame(42)?.width == 500, "failed restore remains visible")
    let priorCaptures = env.lock.withLock { (env.starts, env.retargets) }
    phone.send(["t": "fit", "window_id": 42, "w": 400, "h": 845])
    let failure = phone.expect("error")
    try require(failure?["code"] as? String == "fit_failed" && failure?["layout_original"] as? Bool == true &&
                failure?["window_id"] as? Int == 42 && service.frames.count == 1, "fit failed but original still needed")
    phone.send(["t": "ping", "n": 123])
    var skipped: [(UInt8, Data)] = []
    try require(phone.expect("pong", 2, skipped: &skipped) != nil && !skipped.contains { Client.json($0)?["t"] as? String == "stream" },
                "no stream on fit failure: older phones must not refit")
    try require(phone.expect("stream", 0.35) == nil && env.lock.withLock { (env.starts, env.retargets) == priorCaptures },
                "failure must not refresh capture behind the pong")
    phone.send(["t": "unwatch"]); phone.send(["t": "ping", "n": 124])
    try require(phone.expect("pong") != nil && env.frame(42)?.width == 500 && service.frames.count == 1, "unwatch failed to restore")
    env.lock.withLock { env.refuseFrame = [] }
    phone.send(["t": "watch", "window_id": 42, "req": 101])
    try require(phone.expect("stream")?["layout_original"] as? Bool == false && env.frame(42)?.width == 800, "restored on subsequent watch")
    // Switch away, unwatch: put back.
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone.expect("fitted")
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(env.frame(42) == CGRect(x: 100, y: 50, width: 800, height: 600), "switching away restores")
    phone.send(["t": "fit", "window_id": 50, "w": 393, "h": 852]); _ = phone.expect("fitted")
    phone.send(["t": "unwatch"]); usleep(200_000)
    try require(env.frame(50) == CGRect(x: 0, y: 0, width: 1000, height: 700) && service.frames.count == 0, "unwatch restores")
    // The phone goes away (crash, lost link): put back.
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone.expect("fitted")
    close(phone.fd)
    for _ in 0..<20 where env.frame(42)?.width != 800 { usleep(50_000) }
    try require(env.frame(42) == CGRect(x: 100, y: 50, width: 800, height: 600), "a closed stream restores")
    // The service stops while a window is resized.
    let (service2, phone2, _) = watching(env)
    phone2.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone2.expect("fitted")
    service2.stop()
    try require(env.frame(42) == CGRect(x: 100, y: 50, width: 800, height: 600), "service stop restores")
    // Without Accessibility: refused.
    let env3 = FakeEnvironment()
    let (_, phone3, _) = watching(env3)
    env3.lock.withLock { env3.perms.accessibility = false }
    phone3.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    try require(phone3.expect("error")?["code"] as? String == "accessibility_denied", "needs Accessibility")
}

test("p2 session：上次运行留下的缩放窗口在服务启动时还原") {
    let env = FakeEnvironment()
    let dir = scratch()
    let book = DesktopFrameBook(journal: dir + "/frames.json")
    let crashed = ObjectIdentifier(book)
    _ = book.claim(windowID: 42, pid: 7, current: CGRect(x: 1, y: 2, width: 640, height: 480), owner: crashed)
    _ = book.claim(windowID: 50, pid: 999, current: CGRect(x: 1, y: 2, width: 640, height: 480), owner: crashed)   // another process now
    let service = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
    service.log = { _ in }
    try service.start()
    try require(env.frame(42) == CGRect(x: 1, y: 2, width: 640, height: 480) && env.frame(50)?.width == 1000, "restored only the same window of the same process")
    service.stop()
}

test("p2 session：不抢前台（raise:false）按 pid 投递；只认前台的 App 回落；旧手机照 P1") {
    let env = FakeEnvironment()
    env.frontOnly = ["test.browser"]
    let (_, phone, stream) = watching(env, 43, ["raise": false])
    try require(stream?["delivery"] as? String == "pid", "pid delivery: \(String(describing: stream))")
    try require(env.lock.withLock { env.forwarded.isEmpty && env.unminimized == [43] }, "only un-minimized, not raised")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(100_000)   // (Astra r7 #4: a switch received before a click is posted stops it.)
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556, "raise": false])
    try require(phone.expect("stream")?["delivery"] as? String == "front", "an app that takes events in front only")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(100_000)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.expect("stream")?["delivery"] as? String == "front" && env.lock.withLock { env.forwarded } == [42], "no raise field: P1 behaviour")
    usleep(200_000)
    try require(env.lock.withLock { env.deliveries } == [.pid, .hid], "deliveries: \(env.deliveries)")
}

test("p2 session：剪贴板 paste / copy（私有剪贴板）") {
    let env = FakeEnvironment()
    let (_, phone, _) = watching(env)
    phone.send(["t": "paste", "string": "from the phone ✓"])
    try require(phone.expect("pasted") != nil && env.board.string() == "from the phone ✓", "on the Mac's pasteboard")
    phone.send(["t": "paste", "string": String(repeating: "a", count: 256 * 1024 + 1)])
    try require(phone.expect("error")?["code"] as? String == "bad_request" && env.board.string() == "from the phone ✓", "too long: refused, pasteboard untouched")
    try require(env.lock.withLock { env.posted.last?.0 } == .key(code: 9, modifiers: ["cmd"]), "then ⌘V")
    phone.send(["t": "copy"])
    try require(phone.expect("clipboard")?["changed"] as? Bool == false, "⌘C that copied nothing: said once, no text")
    try require(env.lock.withLock { env.posted.last?.0 } == .key(code: 8, modifiers: ["cmd"]), "⌘C posted")
    phone.send(["t": "copy"])
    usleep(80_000)
    env.board.setString("copied on the Mac")
    let clip = phone.expect("clipboard")
    try require(clip?["string"] as? String == "copied on the Mac" && clip?["changed"] as? Bool == true, "the copied text once: \(String(describing: clip))")
    try require(phone.quiet(0.5, allowing: ["windows", "icon", "cursor", "stream"]) == nil, "no background sync")
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "paste", "string": "x"])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost" && env.board.string() == "copied on the Mac", "not pasted when the window cannot take it")
}

test("p2 session：跟随焦点 focus；系统弹窗出现与关闭") {
    let env = FakeEnvironment()
    let (_, phone, _) = watching(env)
    env.lock.withLock { env.focus[42] = CGRect(x: 300, y: 500, width: 400, height: 30) }
    let focus = phone.expect("focus", 2)
    try require(focus?["window_id"] as? Int == 42 && focus?["rect"] as? [Double] == [0.25, 0.75, 0.5, 0.05], "focus: \(String(describing: focus))")
    env.lock.withLock { env.focus[42] = nil }
    let gone = phone.expect("focus", 2)
    try require(gone != nil && gone?["rect"] == nil, "focus gone")
    env.lock.withLock { env.dialogList = [DesktopDialog(id: 900, pid: 3, app: "SecurityAgent", bundleID: "com.apple.SecurityAgent", kind: .system, frame: CGRect(x: 0, y: 0, width: 400, height: 220))] }
    let dialog = phone.expect("system_dialog", 2)
    try require(dialog?["window_id"] as? Int == 900 && dialog?["kind"] as? String == "system" && dialog?["bundle_id"] as? String == "com.apple.SecurityAgent", "dialog: \(String(describing: dialog))")
    try require(phone.expect("system_dialog", 1.2) == nil, "said once")
    env.lock.withLock { env.dialogList = [] }
    try require(phone.expect("system_dialog_closed", 2)?["window_id"] as? Int == 900, "closed")
}

test("p2 session：画质模式（quality）决定码率，旧手机不变") {
    let env = FakeEnvironment()
    let (_, phone, stream) = watching(env, 42, ["quality": "data_saver"])
    try require(stream?["quality"] as? String == "data_saver" && (stream?["bitrate"] as? Int ?? 0) < 1_500_000, "data saver: \(String(describing: stream))")
    phone.send(["t": "quality", "mode": "sharp"])
    let sharp = phone.expect("stream")
    try require(sharp?["quality"] as? String == "sharp" && (sharp?["bitrate"] as? Int ?? 0) > (stream?["bitrate"] as? Int ?? 0), "sharp: \(String(describing: sharp))")
    phone.send(["t": "quality", "mode": "ultra"])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "unknown mode")
    let (_, _, old) = watching(FakeEnvironment())
    try require(old?["quality"] == nil && old?["bitrate"] as? Int == max(1_500_000, min(12_000_000, 1178 * 884 * 30 / 10)), "P1 phone: P1 bitrate")
}


// MARK: review 2 (docs/DESKTOP.md §4.5, §6)

/// A fake-Mac session that watches `window` and has had its first key frame.
func watched(_ env: FakeEnvironment, _ window: Int = 42, _ extra: [String: Any] = [:]) -> (DesktopService, Client) {
    let (service, phone, _) = watching(env, window, extra)
    _ = phone.video()
    return (service, phone)
}

test("review2 B1：同尺寸切换时，旧目标的画面不会成为新目标的关键帧；视频纪元把关") {
    let env = FakeEnvironment()
    env.retargetDelay = [43: 300]
    let (service, phone) = watched(env)
    _ = service
    guard let source = env.lock.withLock({ env.sources.last }) else { throw Failure("no source") }
    source.emitsOnRetarget = false   // 43 is a static window: nothing comes until it changes
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556])
    usleep(100_000)
    // While the filter changes, the capture still delivers 42's pictures (same size as 43's).
    source.emit(shade: 0x42, label: .window(42))
    var skipped: [(UInt8, Data)] = []
    guard let st = phone.expect("stream", 2, skipped: &skipped), st["window_id"] as? Int == 43 else { throw Failure("no stream for 43") }
    try require(phone.video(0.6) == nil, "a picture of 42 was sent as 43's")
    source.emit(shade: 0x43)   // 43's own first picture
    try require(phone.video()?.key == true, "43's own picture is its key frame")
    // The connection's epoch: a unit of another watch is refused, whatever its kind.
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.beginVideoEpoch(5)
    try require(!c.offerVideo(DesktopWire.video(key: true, timestampMicros: 1, bitstream: Data([1])), key: true, epoch: 4), "an older watch's key frame refused")
    try require(c.offerVideo(DesktopWire.video(key: true, timestampMicros: 2, bitstream: Data([2])), key: true, epoch: 5), "this watch's accepted")
    c.beginVideoEpoch(nil)
    try require(!c.offerVideo(DesktopWire.video(key: true, timestampMicros: 3, bitstream: Data([3])), key: true, epoch: 5), "none between watches")
    c.close(); close(b)
}

test("review2 B2：环境的观看限制在每次 watch（含热切换）都生效") {
    let env = FakeEnvironment()
    env.forbidden = [43]
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556])
    try require(phone.expect("error")?["code"] as? String == "window_not_found", "refused")
    usleep(200_000)
    try require(env.lock.withLock { env.retargets == 0 && env.sources.count == 1 && env.sources[0].target == .window(42) }, "the capture never moved to 43")
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "raise": false])
    try require(phone.expect("error")?["code"] as? String == "window_not_found" && env.lock.withLock { env.unminimized.isEmpty }, "nothing done to it either")
}

test("review2 B3：长文字逐段核对接收窗口，焦点一变就停下并告诉手机；分段不拆字符") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.recipient = [true, false] }
    phone.send(["t": "text", "text": String(repeating: "a", count: 40)])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost", "the phone is told")
    try require(env.lock.withLock { env.typed } == [String(repeating: "a", count: 16)], "only the first piece: \(env.typed)")
    let pieces = DesktopSession.chunks("👍🏽👍🏽👍🏽👍🏽👍🏽 héllo 你好")
    try require(pieces.joined() == "👍🏽👍🏽👍🏽👍🏽👍🏽 héllo 你好" && pieces.allSatisfy { $0.utf16.count <= 16 } && pieces[0] == "👍🏽👍🏽👍🏽👍🏽", "pieces: \(pieces)")
}

test("review2 B4：还原失败保留记录（预写日志），下次时机重试；失败的 fit 不丢原位；restored 只在真还原时发") {
    let env = FakeEnvironment()
    let dir = scratch()
    let service = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    let original = CGRect(x: 100, y: 50, width: 800, height: 600)
    func connect() -> Client {
        let (a, b) = socketPair()
        let c = DesktopConnection(fd: a)
        service.adopt(c); c.start()
        let phone = Client(b)
        phone.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = phone.expect("ready")
        phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
        return phone
    }
    let phone = connect()
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone.expect("fitted")
    try require(FileManager.default.fileExists(atPath: dir + "/frames.json"), "journaled")
    env.lock.withLock { env.refuseFrame = [42] }
    phone.send(["t": "restore", "window_id": 42])
    var skipped: [(UInt8, Data)] = []
    let failed = phone.expect("error", 2, skipped: &skipped)
    try require(failed?["code"] as? String == "restore_failed" && !skipped.contains { Client.json($0)?["t"] as? String == "restored" }, "no restored: \(String(describing: failed))")
    try require(service.frames.count == 1 && FileManager.default.fileExists(atPath: dir + "/frames.json"), "the record is kept")
    close(phone.fd)
    for _ in 0..<20 where service.viewerCount > 0 { usleep(50_000) }
    usleep(100_000)
    try require(service.frames.count == 1 && service.frames.owner(of: 42) == .some(nil), "the stream ended: kept, now an orphan")
    service.stop()
    try require(FileManager.default.fileExists(atPath: dir + "/frames.json") && env.frame(42) != original, "a failed stop keeps the journal")
    env.lock.withLock { env.refuseFrame = [] }
    let next = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
    next.log = { _ in }
    try next.start()
    try require(env.frame(42) == original && !FileManager.default.fileExists(atPath: dir + "/frames.json") && next.frames.count == 0, "the next start puts it back")
    // A refused fit followed by a refused rollback is still unverified,
    // even if the window server continues to report the old size.
    let phone2 = { () -> Client in
        let (a, b) = socketPair(); let c = DesktopConnection(fd: a); next.adopt(c); c.start()
        let p = Client(b); p.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = p.expect("ready")
        p.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = p.expect("stream"); return p
    }()
    env.lock.withLock { env.refuseFrame = [42] }
    phone2.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    let uncertain = phone2.expect("error")
    try require(uncertain?["code"] as? String == "fit_failed" && uncertain?["layout_original"] as? Bool == true &&
                next.frames.count == 1 && env.frame(42) == original, "refused rollback retains evidence")
    let recovery = DesktopFrameBook(journal: dir + "/frames.json")
    try require(recovery.loadJournal().first?.requiresWrite == true && recovery.restore(42, in: env) == .failed &&
                recovery.count == 1, "old size is not proof of rollback even after restart")
    env.lock.withLock { env.refuseFrame = []; env.deferNextResize = true }
    phone2.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    try require(phone2.expect("error")?["code"] as? String == "fit_failed" && next.frames.count == 0 &&
                env.lock.withLock { env.delayedResize == nil && env.frames.suffix(2).map { $0.1.width } == [393, 800] } &&
                env.frame(42) == original, "late resize followed by an explicit write of the original")
    env.lock.withLock { env.refuseFrame = []; env.ignoreResize = [42] }
    phone2.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    try require(phone2.expect("error")?["code"] as? String == "fit_failed" && next.frames.count == 0 && env.frame(42) == original,
                "unchanged frame is not a successful fit")
    // A second fit keeps the first original.
    env.lock.withLock { env.ignoreResize = [] }
    phone2.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone2.expect("fitted")
    phone2.send(["t": "fit", "window_id": 42, "w": 300, "h": 852]); _ = phone2.expect("fitted")
    phone2.send(["t": "restore", "window_id": 42])
    try require(phone2.expect("restored")?["width"] as? Int == 800 && env.frame(42) == original, "back to the first original")
    next.stop()
}

test("review2 B7：两部手机：先调的一方拥有原位，另一方不能改、不能还原") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/desktop.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    func connect() -> Client {
        let (a, b) = socketPair(); let c = DesktopConnection(fd: a); service.adopt(c); c.start()
        let p = Client(b); p.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = p.expect("ready")
        p.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = p.expect("stream"); return p
    }
    let one = connect(), two = connect()
    one.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    guard let fitted = one.expect("fitted") else { throw Failure("no fit") }
    two.send(["t": "fit", "window_id": 42, "w": 500, "h": 852])
    try require(two.expect("error")?["code"] as? String == "fit_failed", "the second viewer cannot fit it")
    two.send(["t": "watch", "window_id": 42, "req": 102])
    try require(two.expect("stream")?["layout_original"] as? Bool == false, "another viewer's original cannot be restored")
    two.send(["t": "restore", "window_id": 42])
    try require(two.expect("error")?["code"] as? String == "restore_failed" && env.frame(42)?.width == CGFloat(fitted["width"] as? Int ?? 0), "nor undo the first viewer's layout")
    one.send(["t": "restore", "window_id": 42])
    try require(one.expect("restored")?["width"] as? Int == 800, "the owner can")
    service.stop()
}

test("review2 B6：一次按压只认一个已核对的接收者；按下被丢则拖动与松开也丢；点按处的窗口须属于被看窗口") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost", "down dropped")
    env.lock.withLock { env.inputTargetOK = true }
    phone.send(["t": "input", "kind": "drag", "x": 0.2, "y": 0.2])
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2])
    usleep(200_000)
    try require(env.lock.withLock { env.posted.isEmpty }, "its drag and up are not posted: \(env.posted.map(\.0))")
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1])
    phone.send(["t": "input", "kind": "drag", "x": 0.2, "y": 0.2])
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2])
    usleep(200_000)
    try require(env.lock.withLock { env.posted.count } == 3, "a validated press goes through")
    // The recipient rule itself (the Mac's answers given).
    let w = DesktopWindows.Info(id: 42, pid: 7, app: "A", bundleID: nil, title: nil, frame: .zero, onScreen: true)
    let none: () -> [(id: CGWindowID?, role: String?)] = { [] }
    try require(DesktopWindows.receives(w, frontPID: 7, top: (42, 7, 0), chain: none, focused: { nil }), "the window itself")
    try require(!DesktopWindows.receives(w, frontPID: 8, top: (42, 7, 0), chain: none, focused: { nil }), "its app not in front")
    try require(!DesktopWindows.receives(w, frontPID: 7, top: (60, 9, 0), chain: none, focused: { true }), "another app's window on top")
    try require(!DesktopWindows.receives(w, frontPID: 7, top: (43, 7, 3), chain: { [(43, "AXButton"), (43, "AXWindow"), (nil, "AXApplication")] }, focused: { true }),
                "a floating panel of the same app is not the watched window")
    try require(DesktopWindows.receives(w, frontPID: 7, top: (44, 7, 0), chain: { [(44, "AXButton"), (44, "AXSheet"), (42, "AXWindow")] }, focused: { false }),
                "a sheet of the watched window is")
    try require(DesktopWindows.receives(w, frontPID: 7, top: (45, 7, 101), chain: { [(nil, "AXMenuItem"), (nil, "AXMenu"), (nil, "AXApplication")] }, focused: { true })
                && !DesktopWindows.receives(w, frontPID: 7, top: (45, 7, 101), chain: { [(nil, "AXMenuItem"), (nil, "AXMenu")] }, focused: { nil }),
                "a menu only while the watched window is its app's focused one")
}

test("review2 B8：拷贝只回应带 id 的那次请求、只认本次 ⌘C 造成的变化；大小按 UTF-8 字节") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "copy", "id": 7])
    usleep(80_000)
    env.board.setString("copied")
    let reply = phone.expect("clipboard")
    try require(reply?["id"] as? Int == 7 && reply?["string"] as? String == "copied", "answered with its id: \(String(describing: reply))")
    // A change with someone at the Mac pressing keys meanwhile: not this ⌘C's, nothing read.
    env.lock.withLock { env.quiet = false }
    phone.send(["t": "copy", "id": 8])
    usleep(80_000)
    env.board.setString("someone else's")
    let other = phone.expect("clipboard")
    try require(other?["id"] as? Int == 8 && other?["changed"] as? Bool == false && other?["string"] == nil && other?["reason"] as? String == "not_attributable",
                "not attributable: \(String(describing: other))")
    env.lock.withLock { env.quiet = true }
    // The recipient changed during the wait: refused too.
    env.lock.withLock { env.recipient = [false] }
    phone.send(["t": "copy", "id": 9])
    usleep(80_000)
    env.board.setString("x")
    try require(phone.expect("clipboard")?["changed"] as? Bool == false, "the window was no longer the recipient")
    env.lock.withLock { env.recipient = [] }
    // UTF-8 bytes, both ways.
    phone.send(["t": "paste", "string": String(repeating: "é", count: 140_000)])   // 280 000 bytes, 140 000 characters
    try require(phone.expect("error")?["code"] as? String == "bad_request", "over 256 KiB of UTF-8 refused")
    phone.send(["t": "copy", "id": 10])
    usleep(80_000)
    env.board.setString(String(repeating: "你", count: 100_000))   // 300 000 bytes
    let big = phone.expect("clipboard", 5)
    let text = big?["string"] as? String ?? ""
    try require(big?["truncated"] as? Bool == true && text.utf8.count <= 256 * 1024 && text.utf8.count > 256 * 1024 - 3 && text.allSatisfy { $0 == "你" },
                "cut at a character within 256 KiB: \(text.utf8.count)")
    try require(DesktopSession.utf8Prefix("aé", maxBytes: 2) == ("a", true) && DesktopSession.utf8Prefix("ab", maxBytes: 2) == ("ab", false), "prefix")
}

test("review2 B9：正在看的表单仍在时不报关闭") {
    let env = FakeEnvironment()
    let sheet = DesktopDialog(id: 900, pid: 7, app: "Editor", bundleID: "test.editor", kind: .sheet, frame: CGRect(x: 150, y: 80, width: 400, height: 200))
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock {
        env.list.append(.init(id: 900, pid: 7, app: "Editor", bundleID: "test.editor", title: nil, frame: sheet.frame, onScreen: true))
        env.dialogList = [sheet]
    }
    try require(phone.expect("system_dialog", 2)?["window_id"] as? Int == 900, "announced")
    phone.send(["t": "watch", "window_id": 900, "width": 1179, "height": 2556])
    try require(phone.expect("system_dialog_closed", 1.5) == nil, "not reported closed while it is watched and still there")
    env.lock.withLock { env.dialogList = []; env.list.removeAll { $0.id == 900 } }
    try require(phone.expect("system_dialog_closed", 2)?["window_id"] as? Int == 900, "closed once it went")
}

test("review2 B10：焦点矩形只认被看窗口里的元素") {
    try require(DesktopFocus.inWindow([(nil, "AXTextField"), (42, "AXWindow")], 42), "inside")
    try require(!DesktopFocus.inWindow([(43, "AXTextField"), (43, "AXWindow"), (nil, "AXApplication")], 42), "a sibling window's field")
    try require(!DesktopFocus.inWindow([], 42), "unknown")
}

test("review2 B11：省流量从第一帧起就是 15 fps、0.75 缩放") {
    let env = FakeEnvironment()
    let (_, _, stream) = watching(env, 42, ["quality": "data_saver"])
    try require(stream?["fps"] as? Int == 15 && stream?["width"] as? Int == 884 && stream?["quality"] as? String == "data_saver", "data saver: \(String(describing: stream))")
    let (_, _, balanced) = watching(FakeEnvironment(), 42, ["quality": "balanced"])
    try require(balanced?["fps"] as? Int == 30 && balanced?["width"] as? Int == 1178, "balanced keeps the full box: \(String(describing: balanced))")
}

test("review2 M7：替换也受上限；手机只发不读时必要消息也有硬上限") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.maxQueuedControlBytes = 64 << 10
    c.maxQueuedControlBytesHard = 256 << 10
    c.start()
    c.send(["t": "pad", "x": String(repeating: "x", count: 4 << 20)])
    usleep(100_000)
    c.send(["t": "thumb", "window_id": 1, "jpeg": "small"], replacing: "thumb:1", droppable: true)
    try require(!c.send(["t": "thumb", "window_id": 1, "jpeg": String(repeating: "j", count: 100 << 10)], replacing: "thumb:1", droppable: true), "a replacement past the limit is dropped")
    for i in 0..<100 { c.send(["t": "pong", "n": i, "pad": String(repeating: "p", count: 4000)]) }
    try require(c.isClosed, "past the hard limit the stream ends")
    close(b)
}

test("review2 M9：接纳前已关闭的连接不会留下会话") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    weak var weakSession: DesktopSession?
    do {
        let (a, b) = socketPair()
        let connection = DesktopConnection(fd: a)
        connection.close()
        weakSession = service.adopt(connection)
        close(b)
    }
    for _ in 0..<20 where weakSession != nil { usleep(50_000) }
    try require(service.viewerCount == 0 && weakSession == nil, "viewers \(service.viewerCount), session alive \(weakSession != nil)")
}

test("review2 M10：热切换之后抓取意外停止同样结束观看") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556])
    try require(phone.expect("stream")?["window_id"] as? Int == 43, "switched")
    env.lock.withLock { env.sources.last }?.onStopped?(NSError(domain: "SCStreamErrorDomain", code: -3821))
    try require(phone.expect("error")?["code"] as? String == "capture_failed", "the phone is told")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("error")?["code"] as? String == "not_watching", "no input to a frozen picture")
}

test("add 锁屏：ready 带状态；锁定时推 mac_state、停抓屏、拒输入；解锁再推，手机重新 watch") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    let ready = phone.expect("ready")
    try require(ready?["locked"] as? Bool == false && (ready?["features"] as? [String] ?? []).contains("mac_state"), "ready: \(String(describing: ready))")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    service.macStateChanged()
    let locked = phone.expect("mac_state")
    try require(locked?["locked"] as? Bool == true && locked?["reason"] as? String == "screen_locked", "told: \(String(describing: locked))")
    usleep(100_000)
    try require(env.lock.withLock { env.sources.allSatisfy(\.stopped) }, "capture stopped")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("error")?["code"] as? String == "mac_locked" && env.lock.withLock { env.posted.isEmpty }, "no input while locked")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.quiet(0.4, allowing: ["windows", "icon", "cursor", "error"]) == nil, "no watch while locked")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged()
    try require(phone.expect("mac_state")?["locked"] as? Bool == false, "unlocked")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.expect("stream") != nil, "watching again")
    // The once-a-second check finds it without a notification too.
    let (service2, phone2) = session(env, poll: 0.2)
    _ = service2
    phone2.send(["t": "hello", "v": 1]); _ = phone2.expect("ready")
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "login_window") }
    try require(phone2.expect("mac_state", 2)?["reason"] as? String == "login_window", "polled")
}

test("add 防休眠：有人在看时保持显示器唤醒，所有退出路径都释放") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    func connect() -> Client {
        let (a, b) = socketPair(); let c = DesktopConnection(fd: a); service.adopt(c); c.start()
        let p = Client(b); p.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = p.expect("ready"); return p
    }
    let one = connect(), two = connect()
    one.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = one.expect("stream")
    two.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556]); _ = two.expect("stream")
    try require(env.lock.withLock { env.awake } == [true] && service.holdsDisplayAwake, "held once: \(env.awake)")
    one.send(["t": "unwatch"]); usleep(150_000)
    try require(env.lock.withLock { env.awake } == [true], "still held for the other")
    close(two.fd)
    for _ in 0..<20 where env.lock.withLock({ env.awake.count }) < 2 { usleep(50_000) }
    try require(env.lock.withLock { env.awake } == [true, false] && !service.holdsDisplayAwake, "released when the last stream closed: \(env.awake)")
    one.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = one.expect("stream")
    service.disconnectAll()
    try require(env.lock.withLock { env.awake } == [true, false, true, false], "released on Disconnect: \(env.awake)")
    let three = connect()
    three.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = three.expect("stream")
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    service.macStateChanged()
    _ = three.expect("mac_state"); usleep(100_000)
    try require(env.lock.withLock { env.awake.last } == false, "released when the Mac locks")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(); _ = three.expect("mac_state")
    three.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = three.expect("stream")
    service.stop()
    try require(env.lock.withLock { env.awake.last } == false && !service.holdsDisplayAwake, "released when the service stops: \(env.awake)")
}


// MARK: review 3 (docs/DESKTOP.md §4.3–§4.5, §6)

/// A service on a fake Mac with one stream; its connection too (to stall its writer).
func session3(_ env: FakeEnvironment, dir: String = scratch(), codecs: [String] = ["h264"]) -> (DesktopService, DesktopConnection, Client) {
    let service = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 30
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    service.adopt(c); c.start()
    let phone = Client(b)
    phone.send(["t": "hello", "v": 1, "codecs": codecs]); _ = phone.expect("ready")
    return (service, c, phone)
}
let lockedState = DesktopMacState(locked: true, reason: "screen_locked")
/// Fills the socket so the host's writer blocks (the phone is not reading).
func stall(_ c: DesktopConnection) { c.send(["t": "pad", "x": String(repeating: "x", count: 4 << 20)]); usleep(100_000) }

test("review3 #1：锁定即停缩略图：批次取消、锁前抓到而锁后返回的丢弃、已排队的丢弃；重复 hello 也走同一状态切换") {
    // A batch under way when the Mac locks.
    let env = FakeEnvironment()
    env.thumbDelay = 250
    let (service, _, phone) = session3(env)
    phone.send(["t": "thumbs", "ids": [42, 43, 50], "width": 200])
    guard phone.expect("thumb", 2)?["window_id"] as? Int == 42 else { throw Failure("no first thumb") }
    env.lock.withLock { env.mac = lockedState }   // 43 is being captured now
    service.macStateChanged()
    _ = phone.expect("mac_state")
    let late = phone.quiet(1.0, allowing: ["windows", "icon", "cursor"])
    try require(late == nil, "a picture after the lock: \(late.flatMap { Client.json($0) } ?? [:])")
    try require(env.lock.withLock { env.thumbCalls } == 2, "no capture begun after the lock: \(env.thumbCalls)")
    // A thumbnail queued (the writer stalled) when the Mac locks is never written.
    let env2 = FakeEnvironment()
    let (service2, c2, phone2) = session3(env2)
    stall(c2)
    phone2.send(["t": "thumbs", "ids": [42], "width": 200])
    for _ in 0..<40 where env2.lock.withLock({ env2.thumbCalls }) == 0 { usleep(25_000) }
    usleep(100_000)
    env2.lock.withLock { env2.mac = lockedState }
    service2.macStateChanged()
    var skipped: [(UInt8, Data)] = []
    try require(phone2.expect("mac_state", 10, skipped: &skipped) != nil, "told")
    skipped += phone2.quiet(0.5).map { [$0] } ?? []
    try require(!skipped.contains { Client.json($0)?["t"] as? String == "thumb" }, "a queued thumbnail went out after the lock")
    // A repeated hello that sees the lock first stops the watch like the notification would.
    let env3 = FakeEnvironment()
    let (service3, _, phone3) = session3(env3)
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone3.expect("stream")
    env3.lock.withLock { env3.mac = lockedState }   // no notification yet
    phone3.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    try require(phone3.expect("mac_state")?["locked"] as? Bool == true, "the phone is told")
    usleep(150_000)
    try require(env3.lock.withLock { env3.sources.allSatisfy(\.stopped) } && !service3.holdsDisplayAwake, "the watch stopped")
}

test("review3 #2：原位写不进日志就不调窗口；查询失败不删记录；确实没了才删（进程不在立即删，窗口不在连续 3 次后删）") {
    let env = FakeEnvironment()
    let dir = scratch()
    let original = CGRect(x: 100, y: 50, width: 800, height: 600)
    let (service, _, phone) = session3(env, dir: dir)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    chmod(dir, 0o500)   // the journal cannot be written
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852])
    let refused = phone.expect("error")
    chmod(dir, 0o700)
    try require(refused?["code"] as? String == "fit_failed" && env.frame(42) == original && service.frames.count == 0, "not resized: \(String(describing: refused))")
    phone.send(["t": "fit", "window_id": 42, "w": 393, "h": 852]); _ = phone.expect("fitted")
    try require(FileManager.default.fileExists(atPath: dir + "/frames.json") && env.frame(42) != original, "journaled, then resized")
    // The App ended without putting it back; the next start cannot look windows up yet.
    env.lock.withLock { env.lookupDown = true }
    let next = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
    next.log = { _ in }
    next.restoreLeftovers()
    try require(next.frames.count == 1 && FileManager.default.fileExists(atPath: dir + "/frames.json"), "kept while it cannot be told")
    env.lock.withLock { env.lookupDown = false }
    next.restoreLeftovers()
    try require(env.frame(42) == original && next.frames.count == 0, "put back once the lookup answers")
    // Bounded retention.
    let book = DesktopFrameBook(journal: scratch() + "/frames.json")
    let owner = ObjectIdentifier(book)
    _ = book.claim(windowID: 77, pid: 7, current: original, owner: owner)       // its app (pid 7) lives on
    _ = book.claim(windowID: 78, pid: 4242, current: original, owner: owner)    // its process ended
    book.release(owner: owner)
    try require("\(book.restore(78, in: env))" == "gone" && book.count == 1, "a process that ended: dropped at once")
    try require("\(book.restore(77, in: env))" == "missing" && book.count == 1, "absent once: kept")
    let reloaded = DesktopFrameBook(journal: book.journal)
    reloaded.loadJournal()
    try require("\(reloaded.restore(77, in: env))" == "missing" && "\(reloaded.restore(77, in: env))" == "gone" && reloaded.count == 0,
                "absent three times in a row (across a restart): dropped")
    env.lock.withLock { env.lookupDown = true }
    let unknown = DesktopFrameBook(journal: nil)
    _ = unknown.claim(windowID: 42, pid: 7, current: original, owner: owner)
    try require("\(unknown.restore(42, in: env))" == "failed" && unknown.count == 1, "unknown is never gone")
    env.lock.withLock { env.lookupDown = false }
    service.stop()
}

test("review3 #3：超长字符不在代理对中间切开、一次核对后整段发；粘贴写剪贴板后 ⌘V 前再核对") {
    let family = "👨🏽‍👩🏽‍👧🏽‍👦🏽"
    try require(family.count == 1 && family.utf16.count > 16, "a long grapheme")
    let pieces = DesktopInput.eventPieces("ab" + family)
    try require(pieces.allSatisfy { $0.count <= 16 && Array(String(decoding: $0, as: UTF16.self).utf16) == $0 }, "a piece cut inside a surrogate pair: \(pieces.map(\.count))")
    try require(String(decoding: pieces.flatMap { $0 }, as: UTF16.self) == "ab" + family, "nothing lost")
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "text", "text": String(repeating: "x", count: 10) + family + "y"])
    for _ in 0..<40 where env.lock.withLock({ env.typed.count }) < 3 { usleep(25_000) }
    try require(env.lock.withLock { env.typed } == [String(repeating: "x", count: 10), family, "y"] && env.lock.withLock { env.recipientAsked } == 3,
                "one check per piece, the long character whole: \(env.typed)")
    env.board.setString("before")
    env.lock.withLock { env.recipient = [false]; env.recipientAsked = 0 }
    phone.send(["t": "paste", "string": "from the phone"])
    try require(phone.expect("error")?["code"] as? String == "input_target_lost", "the phone is told")
    try require(env.lock.withLock { env.posted.isEmpty } && env.board.string() == "before", "no ⌘V, the board put back: \(String(describing: env.board.string()))")
    env.lock.withLock { env.recipient = [] }
    phone.send(["t": "paste", "string": "from the phone"])
    try require(phone.expect("pasted") != nil && env.board.string() == "from the phone" && env.lock.withLock { env.posted.count } == 1, "pasted")
}

test("review3 #4：不可丢的替换消息同样受硬上限") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    stall(c)   // the writer is inside the pad now; the limits apply to what queues behind it
    c.maxQueuedControlBytes = 64 << 10
    c.maxQueuedControlBytesHard = 256 << 10
    try require(c.send(["t": "windows", "windows": []], replacing: "windows"), "queued")
    try require(!c.send(["t": "windows", "pad": String(repeating: "w", count: 300 << 10)], replacing: "windows") && c.isClosed, "past the hard limit: the stream ends")
    close(b)
}

test("review3 #5：按压按键位与窗口认；别的键的松开不会吃掉这次按压；生产环境的拖动 / 松开要窗口的 App 仍在前台") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2, "button": "right"])
    phone.send(["t": "input", "kind": "drag", "x": 0.2, "y": 0.2, "button": "right"])
    phone.send(["t": "input", "kind": "drag", "x": 0.3, "y": 0.3, "button": "left"])
    phone.send(["t": "input", "kind": "up", "x": 0.3, "y": 0.3, "button": "left"])
    usleep(250_000)
    let posted = env.lock.withLock { env.posted.map(\.0) }
    try require(posted == [.down(.left, modifiers: []), .drag(.left, modifiers: []), .up(.left, modifiers: [])], "posted: \(posted)")
    let w = DesktopWindows.Info(id: 42, pid: 7, app: "A", bundleID: nil, title: nil, frame: .zero, onScreen: true)
    try require(DesktopWindows.continues(w, frontPID: 7) && !DesktopWindows.continues(w, frontPID: 8) && !DesktopWindows.continues(w, frontPID: nil), "front app rule")
}

test("review3 #6：所有权在串行区内核对：显式还原与无主清扫都不会还原刚被别的手机认领的窗口") {
    let env = FakeEnvironment()
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    let other = NSObject()
    let narrow = CGRect(x: 100, y: 50, width: 400, height: 600)
    func orphanThenAdopted() -> DispatchSemaphore {
        _ = service.frames.claim(windowID: 42, pid: 7, current: CGRect(x: 100, y: 50, width: 800, height: 600), owner: ObjectIdentifier(other))
        _ = env.setFrame(env.window(42)!, to: narrow)
        service.frames.release(owner: ObjectIdentifier(other))
        // Another viewer's fit holds the book and adopts the orphan meanwhile.
        let held = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            service.frames.serialized {
                held.signal(); usleep(300_000)
                _ = service.frames.claim(windowID: 42, pid: 7, current: narrow, owner: ObjectIdentifier(other))
            }
            done.signal()
        }
        held.wait()
        return done
    }
    var done = orphanThenAdopted()
    phone.send(["t": "restore", "window_id": 42])
    try require(phone.expect("error")?["code"] as? String == "restore_failed" && env.frame(42) == narrow, "explicit restore of an adopted record")
    done.wait()
    service.frames.release(owner: ObjectIdentifier(other))
    phone.send(["t": "unwatch"]); usleep(150_000)
    _ = service.frames.claim(windowID: 42, pid: 7, current: narrow, owner: ObjectIdentifier(other))
    service.frames.release(owner: ObjectIdentifier(other))
    // An orphan swept while a fit adopts it.
    _ = service.frames.restore(42, in: env)
    done = orphanThenAdopted()
    service.restoreLeftovers()
    done.wait()
    try require(env.frame(42) == narrow && service.frames.owner(of: 42) == .some(ObjectIdentifier(other)), "the sweep left the adopted record alone")
    service.frames.release(owner: ObjectIdentifier(other))
    service.stop()
}

test("review3 #7：替换的抓取源起不来时走同一条结束路径，释放显示器唤醒") {
    let env = FakeEnvironment()
    env.canRetarget = false
    let (service, phone) = watched(env)
    try require(service.holdsDisplayAwake, "held")
    env.lock.withLock { env.perms.screenRecording = false }
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556])
    try require(phone.expect("error")?["code"] as? String == "screen_recording_denied", "told")
    usleep(100_000)
    try require(!service.holdsDisplayAwake && env.lock.withLock { env.awake.last } == false, "released: \(env.awake)")
}

test("review3 #8：快速锁定 / 解锁按顺序送达，手机不会漏掉锁定") {
    let env = FakeEnvironment()
    let (service, c, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    stall(c)
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(); usleep(100_000)
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(); usleep(100_000)
    var states: [Bool] = []
    let began = Date(), deadline = began.addingTimeInterval(8)
    var frames = 0
    while states.count < 2, Date() < deadline, let f = phone.next(min(1, deadline.timeIntervalSinceNow)) {
        frames += 1
        if let o = Client.json(f), o["t"] as? String == "mac_state", let l = o["locked"] as? Bool { states.append(l) }
    }
    try require(states == [true, false], "in order: \(states), \(frames) frames over \(Date().timeIntervalSince(began)) s, queue \(c.queuedControls), eof \(phone.eof)")
}

test("review3 #8：延迟处理和两次相同锁屏通知仍同步给两台手机，解锁后立即能看") {
    let env = FakeEnvironment()
    let (service, c, one) = session3(env)
    let (a, b) = socketPair()
    let second = DesktopConnection(fd: a), two = Client(b)
    service.adopt(second); second.start()
    defer { c.close(); second.close(); service.stop() }
    two.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    try require(two.expect("ready") != nil, "second phone")
    one.send(["t": "watch", "window_id": 42])
    try require(one.expect("stream") != nil, "initial stream")
    env.lock.withLock { env.cursorDelay = 550 }
    let until = Date().addingTimeInterval(1)
    while env.lock.withLock({ env.cursorDelay != 0 }) && Date() < until { usleep(5_000) }
    try require(env.lock.withLock { env.cursorDelay == 0 }, "session queue was not held")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged()
    service.macStateChanged()
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged()
    for client in [one, two] {
        let first = client.expect("mac_state"), last = client.expect("mac_state")
        try require(first?["locked"] as? Bool == true && last?["locked"] as? Bool == false, "exact ordered observations even on a busy queue")
        client.send(["t": "watch", "window_id": 42])
        var skipped: [(UInt8, Data)] = []
        let stream = client.expect("stream", 2, skipped: &skipped)
        try require(stream != nil && !skipped.contains { Client.json(($0.0, $0.1))?["t"] as? String == "mac_state" }
                    && client.video(2)?.key == true, "a duplicate lock must neither reseal nor deliver another state")
    }
}

test("review3 #9：抓屏流在启动前登记，启动中的停止不会丢") {
    let slot = DesktopCurrentStream<NSObject>()
    let s = NSObject(), bad = NSObject()
    let box = NSLock(); var seen = false, failedCleared = false
    let sem = DispatchSemaphore(value: 0)
    Task {
        try? await slot.start(s) { started in box.withLock { seen = slot.matches(started) } }
        struct E: Error {}
        let before = slot.take()
        try? await slot.start(bad) { _ in throw E() }
        box.withLock { failedCleared = before === s && slot.value == nil }
        sem.signal()
    }
    sem.wait()
    try require(box.withLock { seen }, "a stop during startup matches the stream")
    try require(box.withLock { failedCleared }, "a failed startup leaves nothing current")
}

test("review3 #10：协议里的尺寸、帧率、码率先限界再计算；极端值、负数、零、非数字都不会让主机崩溃") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    let values = ["1e300", "-1e300", "1e400", "-5", "0", "9223372036854775807", "-9223372036854775808", "18446744073709551615",
                  "4294967296", "0.0000001", "\"abc\"", "null", "true", "[]", "{}"]
    for v in values {
        for quality in ["", ", \"quality\": \"balanced\"", ", \"quality\": \"data_saver\""] {
            phone.sendRaw("{\"t\": \"watch\", \"window_id\": 42, \"width\": \(v), \"height\": \(v), \"fps\": \(v), \"bitrate\": \(v)\(quality)}")
            phone.sendRaw("{\"t\": \"watch\", \"window_id\": 42, \"width\": \(v)\(quality)}")
        }
        phone.sendRaw("{\"t\": \"fit\", \"window_id\": 42, \"w\": \(v), \"h\": \(v)}")
        phone.sendRaw("{\"t\": \"fit\", \"window_id\": 42, \"w\": 393, \"h\": \(v)}")
        phone.sendRaw("{\"t\": \"thumbs\", \"ids\": [42], \"width\": \(v)}")
        phone.sendRaw("{\"t\": \"input\", \"kind\": \"click\", \"x\": \(v), \"y\": \(v), \"count\": \(v)}")
        phone.sendRaw("{\"t\": \"input\", \"kind\": \"scroll\", \"x\": 0.5, \"y\": 0.5, \"dx\": \(v), \"dy\": \(v)}")
        phone.sendRaw("{\"t\": \"input\", \"kind\": \"key\", \"key_code\": \(v)}")
        phone.sendRaw("{\"t\": \"hello\", \"v\": \(v), \"screen\": [\(v), \(v)], \"scale\": \(v)}")
        phone.sendRaw("{\"t\": \"ack\", \"n\": \(v)}")
    }
    phone.send(["t": "ping", "n": 4321])
    try require(phone.expect("pong", 20)?["n"] as? Int == 4321, "the host is still serving")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    let st = phone.expect("stream", 5)
    try require((st?["width"] as? Int ?? 0) > 0 && (st?["width"] as? Int ?? 0) <= 16384, "and still watches: \(String(describing: st))")
}

/// A pasteboard another writer (a clipboard manager, Universal Clipboard) changes again while it is read.
final class RacyBoard: DesktopPasteboard {
    private let lock = NSLock()
    private var count = 0, text: String?
    var raceOnRead = false
    var changeCount: Int { lock.withLock { count } }
    func setString(_ string: String) { lock.withLock { text = string; count += 1 } }
    func string() -> String? { lock.withLock { defer { if raceOnRead { text = "someone else's"; count += 1 } }; return text } }
}

test("review3 B8：读取剪贴板期间又有变化时不算这次 ⌘C 的") {
    let env = FakeEnvironment()
    let racy = RacyBoard()
    env.boardOverride = racy
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "copy", "id": 1])
    usleep(80_000)
    racy.setString("copied")
    try require(phone.expect("clipboard")?["string"] as? String == "copied", "a single change is read")
    racy.raceOnRead = true
    phone.send(["t": "copy", "id": 2])
    usleep(80_000)
    racy.setString("copied again")
    let reply = phone.expect("clipboard")
    try require(reply?["changed"] as? Bool == false && reply?["string"] == nil && reply?["reason"] as? String == "not_attributable", "raced: \(String(describing: reply))")
}

// MARK: review 4

test("review4 #1：缩略图在等待窗口枚举之后、截图开始之前再核对锁定与取消；锁定期间等待中的批次一张不截") {
    let env = FakeEnvironment()
    let gate = DispatchSemaphore(value: 0)
    env.enumerationGate = gate
    let (service, _, phone) = session3(env)
    phone.send(["t": "thumbs", "ids": [42, 50], "width": 200])
    for _ in 0..<80 where env.lock.withLock({ env.thumbCalls }) == 0 { usleep(25_000) }
    try require(env.lock.withLock { env.thumbCalls } == 1, "inside the window enumeration")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    try require(phone.expect("mac_state")?["locked"] as? Bool == true, "told")
    gate.signal(); gate.signal()   // the enumeration answers after the lock was handled
    let late = phone.quiet(0.8, allowing: ["windows", "icon", "cursor"])
    try require(late == nil, "a picture after the lock: \(late.flatMap { Client.json($0) } ?? [:])")
    try require(env.lock.withLock { env.capturesStarted } == 0, "a screenshot started after the lock: \(env.capturesStarted)")
    // Unlocked: a new batch captures again (the check is not stuck shut).
    env.lock.withLock { env.mac = .unlocked; env.enumerationGate = nil }
    service.macStateChanged(.unlocked)
    try require(phone.expect("mac_state")?["locked"] as? Bool == false, "unlocked")
    phone.send(["t": "thumbs", "ids": [42], "width": 200])
    try require(phone.expect("thumb")?["window_id"] as? Int == 42 && env.lock.withLock { env.capturesStarted } == 1, "captures after the unlock")
}

test("review4 #2：锁定 / 解锁事件自带状态；会话队列忙时连发锁定、解锁，观看停下且手机依次收到 locked:true、locked:false") {
    let env = FakeEnvironment()
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    usleep(100_000)
    try require(service.holdsDisplayAwake, "watching")
    env.lock.withLock { env.prepareDelay = 500 }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "button": "left"])
    usleep(150_000)   // the session queue is inside prepareInput now
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(.unlocked)
    var states: [Bool] = []
    let deadline = Date().addingTimeInterval(4)
    while states.count < 2, Date() < deadline, let f = phone.next(1) {
        if let o = Client.json(f), o["t"] as? String == "mac_state", let l = o["locked"] as? Bool { states.append(l) }
    }
    env.lock.withLock { env.prepareDelay = 0 }
    try require(states == [true, false], "both transitions, in order: \(states)")
    usleep(100_000)
    // Build 97 (A5): after the unlock the display stays awake for the phone's new watch.
    try require(env.lock.withLock { env.sources.allSatisfy(\.stopped) } && service.holdsDisplayAwake, "the watch was stopped by the lock; awake for the re-watch")
}

test("review4 #3：协议数值 0 和 1 按数值生效（不当成布尔）；JSON 的 true / false 仍当作非数字") {
    let parsed = try JSONSerialization.jsonObject(with: Data(#"{"a": 0, "b": 1, "c": true, "d": false, "e": 1.0}"#.utf8)) as! [String: Any]
    try require(DesktopSession.int(parsed, "a", 0...60, default: 30) == 0 && DesktopSession.int(parsed, "b", 0...60, default: 30) == 1
                && DesktopSession.int(parsed, "e", 0...60, default: 30) == 1, "0 and 1 are numbers")
    try require(DesktopSession.int(parsed, "c", 0...60, default: 30) == 30 && DesktopSession.int(parsed, "d", 0...60, default: 30) == 30, "booleans are not")
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    for v in ["0", "1"] {
        phone.sendRaw("{\"t\": \"watch\", \"window_id\": 42, \"width\": \(v), \"height\": \(v), \"fps\": \(v), \"bitrate\": \(v)}")
        let st = phone.expect("stream")
        try require(st?["fps"] as? Int == 1 && st?["bitrate"] as? Int == 100_000 && (st?["width"] as? Int ?? 99) <= 16 && (st?["height"] as? Int ?? 99) <= 16,
                    "\(v): fps, bitrate, box applied: \(String(describing: st))")
        phone.sendRaw("{\"t\": \"thumbs\", \"ids\": [42], \"width\": \(v)}")
        let th = phone.expect("thumb")
        try require(th?["width"] as? Int == 16, "\(v): thumbnail width applied: \(String(describing: th))")
    }
    for v in ["true", "false"] {
        phone.sendRaw("{\"t\": \"watch\", \"window_id\": 42, \"width\": \(v), \"height\": \(v), \"fps\": \(v), \"bitrate\": \(v)}")
        let st = phone.expect("stream")
        try require(st?["fps"] as? Int == 30 && st?["bitrate"] as? Int == 4_000_000 && (st?["width"] as? Int ?? 0) > 1000,
                    "\(v): defaults: \(String(describing: st))")
        phone.sendRaw("{\"t\": \"thumbs\", \"ids\": [42], \"width\": \(v)}")
        try require(phone.expect("thumb")?["width"] as? Int == 320, "\(v): default thumbnail width")
        phone.sendRaw("{\"t\": \"fit\", \"window_id\": 42, \"w\": \(v), \"h\": \(v)}")
        try require(phone.expect("error")?["code"] as? String == "bad_request", "\(v): fit refuses a boolean size")
    }
}

test("review4 #4：每个键位各记一次按压；第二个键按下不吞掉第一个键的松开；换目标、停止观看、锁定时松开仍按着的键") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    func posted() -> [DesktopInputEvent] { env.lock.withLock { env.posted.map(\.0) } }
    func clear() { env.lock.withLock { env.posted = [] } }
    clear()
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    phone.send(["t": "input", "kind": "down", "x": 0.2, "y": 0.2, "button": "right"])
    phone.send(["t": "input", "kind": "up", "x": 0.3, "y": 0.3, "button": "left"])
    phone.send(["t": "input", "kind": "up", "x": 0.3, "y": 0.3, "button": "right"])
    usleep(250_000)
    try require(posted() == [.down(.left, modifiers: []), .down(.right, modifiers: []), .up(.left, modifiers: []), .up(.right, modifiers: [])],
                "both presses released: \(posted())")
    // The same button pressed again before its release: the earlier press is let go first.
    clear()
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    phone.send(["t": "input", "kind": "down", "x": 0.2, "y": 0.2, "button": "left"])
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2, "button": "left"])
    usleep(250_000)
    try require(posted() == [.down(.left, modifiers: []), .up(.left, modifiers: []), .down(.left, modifiers: []), .up(.left, modifiers: [])], "re-press: \(posted())")
    // Held when the watch stops.
    clear()
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    // (Astra r7 #4: an unwatch received before the press is posted stops it; this press goes first.)
    usleep(100_000)
    phone.send(["t": "unwatch"])
    usleep(250_000)
    try require(posted() == [.down(.left, modifiers: []), .up(.left, modifiers: [])], "released on unwatch: \(posted())")
    // Held when the watch moves to another window.
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    clear()
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "right"])
    usleep(100_000)
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(posted() == [.down(.right, modifiers: []), .up(.right, modifiers: [])], "released on a switch: \(posted())")
    // Held when the Mac locks.
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    clear()
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    usleep(150_000)
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    _ = phone.expect("mac_state")
    usleep(100_000)
    try require(posted() == [.down(.left, modifiers: []), .up(.left, modifiers: [])], "released on lock: \(posted())")
}

/// A pasteboard whose snapshot is slow (a lazy provider, a large image).
final class SlowBoard: DesktopPasteboard {
    private let lock = NSLock()
    private var count = 0, text: String? = "before"
    let delay: UInt32
    init(delay: UInt32) { self.delay = delay }
    var changeCount: Int { lock.withLock { count } }
    func setString(_ string: String) { lock.withLock { text = string; count += 1 } }
    func string() -> String? { lock.withLock { text } }
    private func slowItems() -> [[String: Data]] { usleep(delay); return [["public.utf8-plain-text": Data((string() ?? "").utf8)]] }
    func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]? { slowItems() }
    func saveItems() -> [[String: Data]]? { slowItems() }
    func restoreItems(_ items: [[String: Data]]) { lock.withLock { text = items.first?["public.utf8-plain-text"].map { String(decoding: $0, as: UTF8.self) }; count += 1 } }
}

test("review4 #5：粘贴前的剪贴板快照有上限、要么完整要么不算；慢的剪贴板不挡锁定；不能放回时告诉手机") {
    // A slow provider: the lock is handled at once, and the paste writes nothing while locked.
    let env = FakeEnvironment()
    let slow = SlowBoard(delay: 2_000_000)
    env.boardOverride = slow
    let (service, phone) = watched(env)
    env.lock.withLock { env.posted = [] }
    phone.send(["t": "paste", "string": "from the phone"])
    usleep(100_000)
    env.lock.withLock { env.mac = lockedState }
    let t0 = Date()
    service.macStateChanged(lockedState)
    let told = phone.expect("mac_state", 1.5)
    let took = Date().timeIntervalSince(t0)
    try require(told?["locked"] as? Bool == true && took < 0.4, "the lock waited behind the snapshot: \(took) s")
    usleep(700_000)
    try require(slow.string() == "before" && env.lock.withLock { env.posted.isEmpty }, "nothing written or posted while locked")
    // Over the byte cap: no snapshot; the paste goes ahead, and when abandoned the phone is told the
    // old clipboard was not put back.
    let env2 = FakeEnvironment()
    let (service2, phone2) = watched(env2)
    _ = service2
    let big = NSPasteboard.PasteboardType("test.kitestring.big"), small = NSPasteboard.PasteboardType("test.kitestring.small")
    env2.nsBoard.declareTypes([.string, big], owner: nil)
    env2.nsBoard.setString("before", forType: .string)
    env2.nsBoard.setData(Data(count: DesktopSession.pasteSnapshotMaxBytes), forType: big)
    env2.lock.withLock { env2.recipient = [false]; env2.recipientAsked = 0 }
    phone2.send(["t": "paste", "string": "from the phone"])
    let over = phone2.expect("error")
    try require(over?["code"] as? String == "input_target_lost" && over?["clipboard_restored"] as? Bool == false, "told: \(String(describing: over))")
    try require(env2.board.string() == "from the phone", "not pretended: the paste's text stays")
    // Too many representations: likewise.
    let many = (0..<DesktopSession.pasteSnapshotMaxTypes).map { NSPasteboard.PasteboardType("test.kitestring.t\($0)") }
    env2.nsBoard.declareTypes([.string] + many, owner: nil)
    env2.nsBoard.setString("before", forType: .string)
    for t in many { env2.nsBoard.setData(Data([1]), forType: t) }
    env2.lock.withLock { env2.recipientAsked = 0 }
    phone2.send(["t": "paste", "string": "from the phone"])
    let tooMany = phone2.expect("error")
    try require(tooMany?["code"] as? String == "input_target_lost" && tooMany?["clipboard_restored"] as? Bool == false, "told: \(String(describing: tooMany))")
    // Within the bounds: every representation is put back, nothing extra said.
    env2.nsBoard.declareTypes([.string, small], owner: nil)
    env2.nsBoard.setString("before", forType: .string)
    env2.nsBoard.setData(Data([9, 8, 7]), forType: small)
    env2.lock.withLock { env2.recipientAsked = 0 }
    phone2.send(["t": "paste", "string": "from the phone"])
    let within = phone2.expect("error")
    try require(within?["code"] as? String == "input_target_lost" && within?["clipboard_restored"] == nil, "restored: \(String(describing: within))")
    try require(env2.board.string() == "before" && env2.nsBoard.data(forType: small) == Data([9, 8, 7]), "every representation put back")
    // The stream's order is kept: text sent right after a paste whose snapshot is slow is typed after its ⌘V.
    let env3 = FakeEnvironment()
    env3.boardOverride = SlowBoard(delay: 200_000)
    let (service3, phone3) = watched(env3)
    _ = service3
    env3.lock.withLock { env3.order = [] }
    phone3.send(["t": "paste", "string": "from the phone"])
    phone3.send(["t": "text", "text": "z"])
    _ = phone3.expect("pasted")
    usleep(200_000)
    try require(env3.lock.withLock { env3.order } == ["post", "text"], "in order: \(env3.order)")
}

// MARK: review 5

test("review5 #1：粘贴后积压的消息逐条让出会话队列；重放第一条时到来的锁定挡住后面的输入与截图") {
    let env = FakeEnvironment()
    env.boardOverride = SlowBoard(delay: 300_000)
    let (service, phone) = watched(env)
    env.lock.withLock { env.posted = []; env.prepareCalls = 0; env.prepareDelay = 400 }
    phone.send(["t": "paste", "string": "from the phone"])
    phone.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.2, "button": "left"])
    phone.send(["t": "input", "kind": "click", "x": 0.4, "y": 0.4, "button": "left"])
    phone.send(["t": "thumbs", "ids": [42], "width": 200])
    // The paste's prepareInput is call 1; the first replayed click's is call 2.
    let deadline = Date().addingTimeInterval(5)
    while env.lock.withLock({ env.prepareCalls }) < 2, Date() < deadline { usleep(10_000) }
    try require(env.lock.withLock { env.prepareCalls } == 2, "inside the first replayed handler")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    usleep(1_200_000)
    env.lock.withLock { env.prepareDelay = 0 }
    let posted = env.lock.withLock { env.posted.map(\.0) }
    let clicks = posted.filter { if case .click = $0 { return true }; return false }.count
    // Build 97 (review r3): the lock state is read again right before each post, so even the click
    // whose check was under way when the lock came is not posted (before: exactly that one was).
    try require(clicks == 0, "no click after the lock, not even the one under way: \(posted)")
    try require(env.lock.withLock { env.thumbCalls } == 0, "no capture after the lock: \(env.thumbCalls)")
}

test("review5 #2：积压超过上限按过载断流：松开按着的键、停止观看、放开显示器唤醒，手机收到 overloaded") {
    let env = FakeEnvironment()
    env.boardOverride = SlowBoard(delay: 400_000)
    let (service, phone) = watched(env)
    usleep(100_000)
    env.lock.withLock { env.posted = [] }
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    phone.send(["t": "paste", "string": "from the phone"])
    // (Moves: a ping is answered at once even behind a paste, Astra r2 #11.)
    for i in 0...DesktopSession.maxDeferred { phone.send(["t": "input", "kind": "move", "x": 0.2 + Double(i % 5) / 100, "y": 0.2]) }
    var skipped: [(UInt8, Data)] = []
    let over = phone.expect("error", 5, skipped: &skipped)
    try require(over?["code"] as? String == "overloaded", "told: \(String(describing: over))")
    usleep(300_000)
    let posted = env.lock.withLock { env.posted.map(\.0) }
    try require(posted.contains(.up(.left, modifiers: [])), "the held button released: \(posted)")
    try require(env.lock.withLock { env.sources.allSatisfy(\.stopped) } && !service.holdsDisplayAwake, "watch stopped, display hold released")
    var ended = false
    let until = Date().addingTimeInterval(3)
    while Date() < until { if phone.next(0.2) == nil, phone.eof { ended = true; break } }
    try require(ended, "the stream closed")
}

/// A pasteboard whose snapshot read hangs in a provider until released; counts the reads begun.
final class HungBoard: DesktopPasteboard {
    private let lock = NSLock()
    private var count = 0, text: String? = "before"
    let gate = DispatchSemaphore(value: 0)
    private(set) var reads = 0
    var changeCount: Int { lock.withLock { count } }
    func setString(_ string: String) { lock.withLock { text = string; count += 1 } }
    func string() -> String? { lock.withLock { text } }
    private func hang() -> [[String: Data]]? { lock.withLock { reads += 1 }; gate.wait(); return [] }
    func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]? { hang() }
    func saveItems() -> [[String: Data]]? { hang() }
    var readsBegun: Int { lock.withLock { reads } }
}

test("review5 #3：剪贴板提供方卡住时，之后的粘贴不再排在它后面（不拍快照、不积压），放弃时照样说没放回") {
    let env = FakeEnvironment()
    let hung = HungBoard()
    env.boardOverride = hung
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "paste", "string": "one"])
    try require(phone.expect("pasted", 3) != nil, "the first paste goes ahead after its timeout")
    // (Build 107: the board is left alone 0.3 s after any ⌘V, Astra r3 #16; then measured.)
    usleep(350_000)
    let t0 = Date()
    phone.send(["t": "paste", "string": "two"])
    let second = phone.expect("pasted", 3)
    let waited = Date().timeIntervalSince(t0)
    try require(second != nil && waited < 0.3, "the next paste does not wait for a snapshot: \(waited) s")
    env.lock.withLock { env.recipient = [false]; env.recipientAsked = 0 }
    phone.send(["t": "paste", "string": "three"])
    let lost = phone.expect("error", 3)
    try require(lost?["code"] as? String == "input_target_lost" && lost?["clipboard_restored"] as? Bool == false, "told: \(String(describing: lost))")
    for _ in 0..<5 { hung.gate.signal() }
    usleep(300_000)
    try require(hung.readsBegun == 1, "nothing queued behind the hung read: \(hung.readsBegun) reads")
    // Once the hung read ends, a later paste takes a snapshot again.
    env.lock.withLock { env.recipient = [] }
    phone.send(["t": "paste", "string": "four"])
    _ = phone.expect("pasted", 3)
    try require(hung.readsBegun == 2, "snapshots resume: \(hung.readsBegun)")
}


// MARK: 远程解锁 (docs/DESKTOP.md §5「远程解锁」): a fake lock screen; nothing here touches the real one.

/// The lock screen as the unlock sees it. Characters that reach the field are kept as typed (to
/// compare with the account's password); anything typed or pressed while the focus is elsewhere
/// is recorded apart, and must stay empty.
final class FakeLockScreen: DesktopLockScreen {
    enum Focus: Equatable { case window, field, other }
    let lock = NSLock()
    var locked = true, asleep = false
    var focus: Focus = .window
    var field: [String] = []
    let account: String
    var routes: Set<DesktopUnlockTap> = [.hid, .session]
    var revealWorks = true
    /// Shift does nothing; only an ordinary character key brings the field up (as measured).
    var characterOnly = false
    /// The waking character key lands in the field it brought up (instead of being swallowed).
    var wakeKeyLands = false
    /// The field comes up on this reveal (1 = the first Shift; Shift and waking keys both count).
    var revealsNeeded = 1
    var reveals = 0
    /// What was posted, without characters: `type:hid`, `delete`, `return`, `reveal`, `wake`, `finish`.
    var events: [String] = []
    var returns = 0
    /// Reached anything but the lock screen's field (must stay empty / zero).
    var otherTyped: [String] = []
    var otherKeys = 0
    /// Once the field holds this many characters, the focus leaves it (someone clicked elsewhere).
    var focusLeavesAt: Int?
    /// While the field holds this many characters, a character does not land (either route).
    var stuckAt: Int?
    /// While the field holds this many characters, a character lands twice.
    var doubleAt: Int?
    /// Already in the field when the attempt starts (typed at the Mac).
    var leftover = 0
    /// The display was only asleep: waking it shows the desktop, no lock screen.
    var unlockedOnWake = false
    /// Holds the first character until signalled (one attempt under way).
    var gate: DispatchSemaphore?
    var env: FakeEnvironment?
    init(account: String) { self.account = account }

    func screenLocked() -> Bool { lock.withLock { locked } }
    func displayAsleep() -> Bool { lock.withLock { asleep } }
    func wake() {
        lock.withLock {
            events.append("wake"); asleep = false
            if unlockedOnWake { locked = false }
            if leftover > 0, field.isEmpty { field = Array(repeating: "x", count: leftover) }
        }
    }
    func secureFieldLength() -> Int? {
        lock.withLock {
            guard locked, console, focus == .field else { return nil }
            let n = field.count
            // Right after this length is read, something happens at the Mac.
            if let (at, change) = afterRead, n == at {
                afterRead = nil
                switch change {
                case .leave: focus = .other
                case .typeAtMac: field.append("m")
                }
            }
            return n
        }
    }
    enum Change { case leave, typeAtMac }
    /// Once the field is read holding this many characters, the change happens (between the
    /// unlock's checks and its next key).
    var afterRead: (Int, Change)?
    /// Our session has the console (false: another user switched in).
    var console = true
    /// Once the field holds this many characters, another user takes the console.
    var consoleLostAt: Int?
    /// Key-ups seen, and the ones that reached anything but the lock screen's field; a key-up that
    /// carried a character (must stay zero).
    var ups = 0, upsElsewhere = 0, upsWithCharacter = 0
    /// After the last reveal, the field comes up holding what the owner types at the Mac, on this
    /// many console checks later (2: the reveal's own guard, then the first check after the waits).
    var ownerFieldAfterReveals: Int?
    private var consoleChecksAfterReveals = 0
    func onConsole() -> Bool {
        lock.withLock {
            if let n = ownerFieldAfterReveals, reveals >= DesktopUnlocker.Timing().revealTries {
                consoleChecksAfterReveals += 1
                if consoleChecksAfterReveals == n { focus = .field; field = ["m", "m"] }
            }
            return console
        }
    }
    private func revealLocked(_ name: String, character: Bool) {
        reveals += 1; events.append(name)
        guard locked, console, focus != .other else { otherKeys += 1; return }
        guard revealWorks, focus == .window, reveals >= revealsNeeded, !(characterOnly && !character) else { return }
        focus = .field
        if character, wakeKeyLands { field.append("a") }
    }
    func characterDown(_ units: UnsafeBufferPointer<UInt16>, via tap: DesktopUnlockTap) {
        let c = String(decoding: units, as: UTF16.self)
        let g = lock.withLock { () -> DispatchSemaphore? in defer { gate = nil }; return gate }
        g?.wait()
        lock.withLock {
            events.append(tap == .hid ? "type:hid" : "type:session")
            guard locked, console, focus == .field else { otherTyped.append(c); return }
            guard routes.contains(tap), field.count != stuckAt else { return }
            let twice = field.count == doubleAt
            field.append(c)
            if twice { field.append(c) }
            if let n = focusLeavesAt, field.count >= n { focus = .other }
            if let n = consoleLostAt, field.count >= n { console = false }
        }
    }
    func characterUp(via tap: DesktopUnlockTap) {
        lock.withLock {
            ups += 1
            if !(locked && console && focus == .field) { upsElsewhere += 1 }
        }
    }
    func key(_ key: DesktopUnlockKey, down: Bool, via tap: DesktopUnlockTap) {
        if !down {
            lock.withLock {
                ups += 1
                if key != .shift, !(locked && console && focus == .field) { upsElsewhere += 1 }
                if key == .returnKey { events.append("return-up") }
            }
            return
        }
        switch key {
        case .shift: lock.withLock { revealLocked("reveal", character: false) }
        case .wake: lock.withLock { revealLocked(tap == .hid ? "wakekey:hid" : "wakekey:session", character: true) }
        case .delete:
            lock.withLock {
                events.append("delete")
                guard locked, console, focus == .field else { otherKeys += 1; return }
                if !field.isEmpty { field.removeLast() }
            }
        case .returnKey:
            let unlocked = lock.withLock { () -> Bool in
                events.append("return")
                guard locked, console, focus == .field else { otherKeys += 1; return false }
                returns += 1
                if field.joined() == account { locked = false; focus = .window; field = []; return true }
                if let afterReturn { field = afterReturn; return false }
                field = []   // macOS shakes the field and empties it
                return false
            }
            if unlocked, let env { env.lock.withLock { env.mac = .unlocked } }
        }
    }
    /// After a wrong Return the field holds this (the owner typing at the Mac meanwhile).
    var afterReturn: [String]?
    func finish() { lock.withLock { events.append("finish") } }
    var typedEvents: Int { lock.withLock { events.filter { $0.hasPrefix("type:") }.count } }
}

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 1000.0
    func now() -> Double { lock.withLock { t } }
    func sleep(_ s: Double) { lock.withLock { t += s } }
    func advance(_ s: Double) { lock.withLock { t += s } }
}

func fastUnlocker(_ clock: FakeClock? = nil) -> DesktopUnlocker {
    var timing = DesktopUnlocker.Timing()
    if clock == nil { timing.displayWake = 0.3; timing.revealTotal = 0.4; timing.perCharacter = 0.2; timing.perDelete = 0.1; timing.unlock = 0.3; timing.poll = 0.005 }
    guard let clock else { return DesktopUnlocker(timing: timing) }
    return DesktopUnlocker(timing: timing, now: clock.now, sleep: clock.sleep, wall: clock.now)
}

let unlockPassword = "Kite-pw#7731é"

/// A locked fake Mac with an unlockable lock screen, one stream; every log line kept.
final class UnlockRig {
    let env = FakeEnvironment()
    let screen: FakeLockScreen
    let service: DesktopService
    let phone: Client
    let dir: String
    let logLock = NSLock()
    var logs: [String] = []
    var received: [[String: Any]] = []
    init(account: String = unlockPassword, reason: String = "screen_locked", configure: (FakeLockScreen) -> Void = { _ in }) {
        screen = FakeLockScreen(account: account)
        screen.env = env
        configure(screen)
        env.lockFake = screen
        env.mac = DesktopMacState(locked: true, reason: reason)
        dir = scratch()
        service = DesktopService(socketPath: dir + "/desktop.sock", environment: env)
        service.windowPollInterval = 30
        service.unlocker = fastUnlocker()
        let (a, b) = socketPair()
        let connection = DesktopConnection(fd: a)
        phone = Client(b)
        service.log = { [weak self] line in self?.logLock.withLock { self?.logs.append(line) } }
        service.adopt(connection)
        connection.start()
    }
    func hello() -> [String: Any]? {
        phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
        return phone.expect("ready")
    }
    /// Sends `unlock` and waits for its result; every control message on the way is kept.
    func unlock(_ password: String?, id: Int = 1, timeout: Double = 5) -> [String: Any]? {
        var m: [String: Any] = ["t": "unlock", "id": id]
        if let password { m["password"] = password }
        phone.send(m)
        var skipped: [(UInt8, Data)] = []
        let r = phone.expect("unlock_result", timeout, skipped: &skipped)
        received += skipped.compactMap { Client.json(($0.0, $0.1)) }
        if let r { received.append(r) }
        return r
    }
}

test("unlock 秘密：只存在可清零的缓冲里，打印不出；空、过长、单字超长都不收") {
    let secret = DesktopSecret(unlockPassword)!
    try require(secret.count == unlockPassword.count, "characters: \(secret.count)")
    try require(!"\(secret)".contains("Kite") && !String(reflecting: secret).contains("Kite"), "no description of the password")
    secret.wipe()
    try require(secret.isWiped && secret.count == 0, "wiped")
    try require(DesktopSecret("") == nil, "empty refused")
    try require(DesktopSecret(String(repeating: "a", count: DesktopSecret.maxCharacters + 1)) == nil, "too long refused")
    try require(DesktopSecret(String(repeating: "a", count: DesktopSecret.maxCharacters)) != nil, "the longest taken")
    // A run wipes it whatever the outcome.
    let s2 = DesktopSecret("abc")!
    let screen = FakeLockScreen(account: "zzz"); screen.locked = false
    _ = fastUnlocker(FakeClock()).run(s2, screen: screen)
    try require(s2.isWiped && screen.events.last == "finish", "wiped and finished after a run")
}

test("unlock 会话：ready 宣告 unlock；输对密码只进密码框、逐字核对、回车一次，ok 后推 mac_state 解锁") {
    let rig = UnlockRig()
    let ready = rig.hello()
    try require((ready?["features"] as? [String] ?? []).contains("unlock") && ready?["unlock_needs"] == nil, "advertised: \(String(describing: ready?["features"]))")
    try require(ready?["locked"] as? Bool == true, "locked at hello")
    let r = rig.unlock(unlockPassword, id: 7)
    try require(r?["ok"] as? Bool == true && (r?["id"] as? NSNumber)?.intValue == 7 && r?["reason"] == nil, "result: \(String(describing: r))")
    let s = rig.screen
    try require(s.returns == 1 && s.events.filter { $0 == "return" }.count == 1, "Return exactly once: \(s.events)")
    try require(s.otherTyped.isEmpty && s.otherKeys == 0, "nothing reached anything else")
    try require(s.typedEvents == unlockPassword.count, "one key event per character: \(s.typedEvents)")
    try require(s.events.first == "wake" && s.events.contains("reveal") && s.events.last == "finish", "woke, revealed, finished: \(s.events)")
    try require(rig.phone.expect("mac_state", 2)?["locked"] as? Bool == false, "mac_state{locked:false} follows")
    try require(rig.service.unlocker.recentFailures == 0, "no failure counted")
}

test("unlock 守卫：焦点中途离开密码框立即停、不回车；字数不符（没打进 / 打进两次）清空、不回车") {
    // The focus leaves after 3 characters: nothing more is typed, nothing elsewhere, no Return.
    let left = FakeLockScreen(account: unlockPassword); left.focusLeavesAt = 3
    let u = fastUnlocker(FakeClock())
    try require(u.run(DesktopSecret(unlockPassword)!, screen: left) == .typingFailed, "typing_failed")
    try require(left.typedEvents == 3 && left.otherTyped.isEmpty && left.otherKeys == 0, "stopped at once: \(left.events)")
    try require(!left.events.contains("return"), "no Return")
    // The focus leaves right after the 4th character was confirmed: the check before the 5th
    // sees it, nothing more is typed anywhere.
    let between = FakeLockScreen(account: unlockPassword); between.afterRead = (4, .leave)
    try require(u.run(DesktopSecret(unlockPassword)!, screen: between) == .typingFailed, "typing_failed (between)")
    try require(between.typedEvents == 4 && between.otherTyped.isEmpty && between.otherKeys == 0 && !between.events.contains("return"),
                "nothing after the focus left: \(between.events)")
    // Someone types at the Mac after the last character was confirmed: the length check before
    // Return sees it; cleared, no Return.
    let extra = FakeLockScreen(account: unlockPassword); extra.afterRead = (unlockPassword.count, .typeAtMac)
    try require(u.run(DesktopSecret(unlockPassword)!, screen: extra) == .typingFailed, "typing_failed (extra)")
    try require(extra.field.isEmpty && !extra.events.contains("return"), "cleared, no Return: \(extra.events)")
    // A character that never lands (either route): what was typed is cleared, no Return.
    let stuck = FakeLockScreen(account: unlockPassword); stuck.stuckAt = 4
    try require(u.run(DesktopSecret(unlockPassword)!, screen: stuck) == .typingFailed, "typing_failed (stuck)")
    try require(stuck.field.isEmpty && !stuck.events.contains("return") && stuck.otherTyped.isEmpty, "cleared, no Return: \(stuck.events)")
    try require(stuck.typedEvents == 5, "4 typed, then the 5th once (the route is known by then): \(stuck.typedEvents)")
    // A character that lands twice: the length is wrong before the next one; cleared, no Return.
    let double = FakeLockScreen(account: unlockPassword); double.doubleAt = 2
    try require(u.run(DesktopSecret(unlockPassword)!, screen: double) == .typingFailed, "typing_failed (double)")
    try require(double.field.isEmpty && !double.events.contains("return"), "cleared, no Return: \(double.events)")
    try require(double.typedEvents == 3, "stopped before the 4th: \(double.typedEvents)")
    // The field holds characters typed at the Mac: emptied first, then the password.
    let typedAtMac = FakeLockScreen(account: unlockPassword); typedAtMac.leftover = 3; typedAtMac.focus = .field
    try require(u.run(DesktopSecret(unlockPassword)!, screen: typedAtMac) == .ok, "emptied first, then in")
    try require(typedAtMac.events.filter { $0 == "delete" }.count == 3, "3 Deletes first: \(typedAtMac.events)")
    // The field never comes up: nothing typed at all.
    let hidden = FakeLockScreen(account: unlockPassword); hidden.revealWorks = false
    try require(u.run(DesktopSecret(unlockPassword)!, screen: hidden) == .fieldNotFound, "field_not_found")
    try require(hidden.typedEvents == 0 && !hidden.events.contains("delete") && !hidden.events.contains("return"), "nothing typed: \(hidden.events)")
    try require(hidden.reveals == DesktopUnlocker.Timing().revealTries, "bounded reveals: \(hidden.reveals)")
    try require(hidden.events.filter { $0 == "reveal" }.count == 2 && hidden.events.contains("wakekey:hid") && hidden.events.contains("wakekey:session"),
                "Shift twice, then a character key on each tap: \(hidden.events)")
    // The field comes up only after the reveals gave up, holding the owner's own typing: reported,
    // and that text is left alone (no Delete, no Return).
    let lateOwner = FakeLockScreen(account: unlockPassword); lateOwner.revealWorks = false; lateOwner.ownerFieldAfterReveals = 2
    try require(u.run(DesktopSecret(unlockPassword)!, screen: lateOwner) == .fieldNotFound, "late field: field_not_found")
    try require(lateOwner.field == ["m", "m"] && !lateOwner.events.contains("delete") && lateOwner.returns == 0 && lateOwner.typedEvents == 0,
                "the owner's text left alone: \(lateOwner.field) \(lateOwner.events)")
    // Shift does nothing (as measured); the first ordinary character key brings the field up.
    let late = FakeLockScreen(account: unlockPassword); late.characterOnly = true
    let lateOutcome = u.run(DesktopSecret(unlockPassword)!, screen: late)
    try require(lateOutcome == .ok && late.reveals == 3, "found on the waking key: \(lateOutcome) \(late.reveals) \(late.events)")
    try require(Array(late.events.prefix(4)) == ["wake", "reveal", "reveal", "wakekey:hid"] && late.returns == 1, "Shift, Shift, a key: \(late.events)")
    // The waking key lands in the field: cleared before the password, Return once, nothing elsewhere.
    let landed = FakeLockScreen(account: unlockPassword); landed.characterOnly = true; landed.wakeKeyLands = true
    try require(u.run(DesktopSecret(unlockPassword)!, screen: landed) == .ok, "in after clearing the waking key")
    let afterKey = Array(landed.events.drop { $0 != "wakekey:hid" }.dropFirst())
    try require(afterKey.first == "delete" && afterKey.dropFirst().first == "type:hid", "Delete before the first character: \(landed.events)")
    try require(landed.returns == 1 && landed.otherTyped.isEmpty && landed.otherKeys == 0 && !landed.events.prefix(while: { !$0.hasPrefix("type:") }).contains("return"),
                "no Return during reveal, nothing elsewhere: \(landed.events)")
    // The first route does not take characters: the other one, for every character.
    let hidDead = FakeLockScreen(account: unlockPassword); hidDead.routes = [.session]
    try require(u.run(DesktopSecret(unlockPassword)!, screen: hidDead) == .ok, "the session tap")
    try require(hidDead.events.filter { $0 == "type:hid" }.count == 1 && hidDead.events.filter { $0 == "type:session" }.count == unlockPassword.count,
                "one try on the HID tap, then the session tap: \(hidDead.events)")
    // Cancelled (the stream went away) while typing: stops, clears, no Return.
    var cancelAfter = 0
    let cancelled = FakeLockScreen(account: unlockPassword)
    let outcome = u.run(DesktopSecret(unlockPassword)!, screen: cancelled, cancelled: { cancelAfter += 1; return cancelAfter > 4 })
    try require(outcome == .typingFailed && cancelled.field.isEmpty && !cancelled.events.contains("return"), "cancelled: stops, cleared, no Return: \(cancelled.events)")
}

test("unlock 密码错误：回车一次后仍锁定 → wrong_password；限流 5 分钟 3 次，过期或成功后清零") {
    let clock = FakeClock()
    let u = fastUnlocker(clock)
    let perms = DesktopPermissions(screenRecording: true, accessibility: true, postEvents: true)
    for i in 1...3 {
        let s = FakeLockScreen(account: unlockPassword)
        try require(u.claim(permissions: perms, screen: s) == nil, "claim \(i)")
        try require(u.run(DesktopSecret("wrong-\(i)")!, screen: s) == .wrongPassword, "wrong \(i)")
        try require(s.returns == 1 && s.locked && s.field.isEmpty, "one Return, still locked, field empty")
        clock.advance(10)
    }
    let s4 = FakeLockScreen(account: unlockPassword)
    guard case .rateLimited(let after)? = u.claim(permissions: perms, screen: s4) else { throw Failure("4th not rate limited") }
    try require(after > 200 && after <= 300, "retry_after counts from the oldest failure: \(after)")
    try require(s4.events.isEmpty, "nothing posted when limited")
    clock.advance(Double(after))
    try require(u.claim(permissions: perms, screen: s4) == nil, "allowed once the oldest is 5 minutes old")
    try require(u.run(DesktopSecret(unlockPassword)!, screen: s4) == .ok && u.recentFailures == 0, "a success clears the count")
    // field_not_found and typing_failed count too; not_locked does not.
    let hidden = FakeLockScreen(account: unlockPassword); hidden.revealWorks = false
    _ = u.claim(permissions: perms, screen: hidden); _ = u.run(DesktopSecret("x")!, screen: hidden)
    let open = FakeLockScreen(account: unlockPassword); open.locked = false
    _ = u.claim(permissions: perms, screen: open)
    try require(u.run(DesktopSecret("x")!, screen: open) == .notLocked && u.recentFailures == 1, "not_locked not counted: \(u.recentFailures)")
    // Over the stream: rate_limited carries retry_after.
    let rig = UnlockRig()
    _ = rig.hello()
    for i in 1...3 { try require(rig.unlock("nope", id: i)?["reason"] as? String == "wrong_password", "wrong \(i) over the stream") }
    let limited = rig.unlock(unlockPassword, id: 4)
    try require(limited?["ok"] as? Bool == false && limited?["reason"] as? String == "rate_limited" && ((limited?["retry_after"] as? NSNumber)?.intValue ?? 0) > 0,
                "limited: \(String(describing: limited))")
    try require(rig.screen.returns == 3, "no Return while limited")
}

test("unlock 拒绝：没锁 / 登录窗口 → not_locked；缺授权 → no_permission 且不宣告；同时第二个 → busy；无密码 → bad_request；只是显示器休眠 → 唤醒即 ok") {
    // Not locked.
    let open = UnlockRig(); open.env.mac = .unlocked
    _ = open.hello()
    try require(open.unlock(unlockPassword)?["reason"] as? String == "not_locked" && open.screen.events.isEmpty, "not_locked, nothing posted")
    // The login window (another user): not this Mac's lock screen.
    let other = UnlockRig(reason: "login_window")
    _ = other.hello()
    try require(other.unlock(unlockPassword)?["reason"] as? String == "not_locked" && other.screen.events.isEmpty, "login window refused")
    // No Accessibility: not advertised, says what is missing, refused.
    let bare = UnlockRig()
    bare.env.perms = DesktopPermissions(screenRecording: true, accessibility: false, postEvents: false)
    let ready = bare.hello()
    try require(!(ready?["features"] as? [String] ?? []).contains("unlock") && (ready?["unlock_needs"] as? [String]) == ["accessibility", "post_events"],
                "not advertised: \(String(describing: ready))")
    try require(bare.unlock(unlockPassword)?["reason"] as? String == "no_permission" && bare.screen.events.isEmpty, "no_permission")
    // A host without a lock screen (the dev host): neither advertised nor `unlock_needs`.
    let env = FakeEnvironment()
    let (_, devPhone) = session(env)
    devPhone.send(["t": "hello", "v": 1])
    let devReady = devPhone.expect("ready")
    try require(!(devReady?["features"] as? [String] ?? []).contains("unlock") && devReady?["unlock_needs"] == nil, "dev host: nothing")
    // Busy: a second phone while one attempt runs.
    let gate = DispatchSemaphore(value: 0)
    let first = UnlockRig { $0.gate = gate }
    _ = first.hello()
    first.phone.send(["t": "unlock", "id": 1, "password": unlockPassword])
    usleep(100_000)
    let (a, b) = socketPair()
    let second = DesktopConnection(fd: a)
    first.service.adopt(second); second.start()
    let phone2 = Client(b)
    phone2.send(["t": "hello", "v": 1]); _ = phone2.expect("ready")
    phone2.send(["t": "unlock", "id": 2, "password": unlockPassword])
    let busy = phone2.expect("unlock_result")
    try require(busy?["reason"] as? String == "busy" && (busy?["id"] as? NSNumber)?.intValue == 2, "busy: \(String(describing: busy))")
    gate.signal()
    try require(first.phone.expect("unlock_result")?["ok"] as? Bool == true, "the first goes on")
    try require(first.screen.returns == 1, "one Return in all")
    // Bad requests: no password, an empty one, a number.
    let bad = UnlockRig()
    _ = bad.hello()
    try require(bad.unlock(nil)?["reason"] as? String == "bad_request", "no password")
    try require(bad.unlock("")?["reason"] as? String == "bad_request", "empty")
    bad.phone.send(["t": "unlock", "id": 3, "password": 1234])
    try require(bad.phone.expect("unlock_result")?["reason"] as? String == "bad_request" && bad.screen.events.isEmpty, "a number")
    // Only the display was asleep: woken, no lock screen, nothing typed.
    let asleep = UnlockRig(reason: "display_asleep") { $0.asleep = true; $0.unlockedOnWake = true }
    _ = asleep.hello()
    try require(asleep.unlock(unlockPassword)?["ok"] as? Bool == true, "woken")
    try require(asleep.screen.typedEvents == 0 && !asleep.screen.events.contains("return"), "nothing typed: \(asleep.screen.events)")
    // Asleep and locked behind it: woken, then the usual unlock.
    let both = UnlockRig(reason: "display_asleep") { $0.asleep = true }
    _ = both.hello()
    try require(both.unlock(unlockPassword)?["ok"] as? Bool == true && both.screen.returns == 1, "woken, then unlocked")
    // The stream closes mid-attempt: the attempt stops before Return and clears the field.
    let gate2 = DispatchSemaphore(value: 0)
    let closing = UnlockRig { $0.gate = gate2 }
    _ = closing.hello()
    closing.phone.send(["t": "unlock", "id": 1, "password": unlockPassword])
    usleep(100_000)
    close(closing.phone.fd)
    usleep(200_000)
    gate2.signal()
    usleep(500_000)
    try require(!closing.screen.events.contains("return") && closing.screen.field.isEmpty && closing.screen.events.last == "finish",
                "stopped and cleared: \(closing.screen.events)")
}

test("unlock 绑定：每个按下、抬起、删除、回车前都重新核对；抬起不带字符；焦点在按下后离开则不再发抬起") {
    let u = fastUnlocker(FakeClock())
    // A normal run: every up reached the field, none elsewhere; downs and ups pair up.
    let fine = FakeLockScreen(account: unlockPassword); fine.focus = .field
    try require(u.run(DesktopSecret(unlockPassword)!, screen: fine) == .ok, "in")
    try require(fine.upsElsewhere == 0 && fine.ups == unlockPassword.count, "a character-less up per character: \(fine.ups)")
    // The focus leaves with the 3rd character's down: its up is not posted, nothing after it.
    let left = FakeLockScreen(account: unlockPassword); left.focus = .field; left.focusLeavesAt = 3
    try require(u.run(DesktopSecret(unlockPassword)!, screen: left) == .typingFailed, "typing_failed")
    try require(left.ups == 2 && left.upsElsewhere == 0 && left.typedEvents == 3 && left.otherKeys == 0 && !left.events.contains("return"),
                "no up after the focus left: ups \(left.ups), \(left.events)")
    // The Mac unlocks with Return's down (the right password): its up is not posted; a wrong one
    // leaves the field there, so the up goes to it.
    try require(!fine.events.contains("return-up"), "nothing after the unlock: \(fine.events)")
    let wrong = FakeLockScreen(account: "other-pw"); wrong.focus = .field
    try require(u.run(DesktopSecret(unlockPassword)!, screen: wrong) == .wrongPassword && wrong.events.filter { $0 == "return-up" }.count == 1 && wrong.upsElsewhere == 0,
                "Return's up into the field: \(wrong.events)")
    // The waking key: its up only while the lock screen is ours; the Shift up always (no modifier left down).
    let shifty = FakeLockScreen(account: unlockPassword); shifty.characterOnly = true
    try require(u.run(DesktopSecret(unlockPassword)!, screen: shifty) == .ok && shifty.upsElsewhere == 0, "reveal ups: \(shifty.events)")
}

test("unlock 控制台：快速切换用户（本会话离开控制台）立即停，不再发任何键，回 not_on_console；状态判断里离开控制台优先于锁定") {
    let u = fastUnlocker(FakeClock())
    let away = FakeLockScreen(account: unlockPassword); away.focus = .field; away.consoleLostAt = 4
    try require(u.run(DesktopSecret(unlockPassword)!, screen: away) == .notOnConsole, "not_on_console")
    try require(away.typedEvents == 4 && !away.events.contains("delete") && !away.events.contains("return") && away.otherTyped.isEmpty && away.upsElsewhere == 0,
                "nothing after the switch: \(away.events)")
    try require(u.recentFailures == 0, "not a failed attempt")
    // Not on the console from the start: nothing posted at all.
    let gone = FakeLockScreen(account: unlockPassword); gone.console = false
    try require(u.run(DesktopSecret(unlockPassword)!, screen: gone) == .notOnConsole && gone.events == ["wake", "finish"], "nothing posted: \(gone.events)")
    try require(DesktopUnlocker.Outcome.notOnConsole.reason == "not_on_console", "reason")
    // The state: a locked session off the console is the login window, not this user's lock screen.
    let both: [String: Any] = ["CGSSessionScreenIsLocked": NSNumber(value: true), kCGSessionOnConsoleKey as String: NSNumber(value: false)]
    try require(DesktopMacState.classify(session: both, displayAsleep: { false }) == DesktopMacState(locked: true, reason: "login_window"), "off console wins")
    let mine: [String: Any] = ["CGSSessionScreenIsLocked": NSNumber(value: true), kCGSessionOnConsoleKey as String: NSNumber(value: true)]
    try require(DesktopMacState.classify(session: mine, displayAsleep: { false }) == DesktopMacState(locked: true, reason: "screen_locked"), "own lock screen")
}

test("unlock 取消：流断开后不再发任何字符（包括换路重试）；回车后断开就停止等待，回车后从不动密码框") {
    let u = fastUnlocker(FakeClock())
    // The first character does not land; the stream goes away meanwhile: no retry on the other route.
    let stuck = FakeLockScreen(account: unlockPassword); stuck.focus = .field; stuck.stuckAt = 0
    try require(u.run(DesktopSecret(unlockPassword)!, screen: stuck, cancelled: { stuck.typedEvents >= 1 }) == .typingFailed, "typing_failed")
    try require(stuck.typedEvents == 1 && !stuck.events.contains("return"), "no retry after cancel: \(stuck.events)")
    // Wrong password; the owner starts typing at the Mac: the field is not touched after Return.
    let wrong = FakeLockScreen(account: "other-pw"); wrong.focus = .field; wrong.afterReturn = ["o", "w"]
    try require(u.run(DesktopSecret(unlockPassword)!, screen: wrong) == .wrongPassword, "wrong_password")
    try require(wrong.field == ["o", "w"] && !wrong.events.drop(while: { $0 != "return" }).contains("delete"), "untouched after Return: \(wrong.events)")
    // The stream goes away after Return: the wait ends at once, nothing more posted.
    let clock = FakeClock()
    let v = fastUnlocker(clock)
    let closing = FakeLockScreen(account: "other-pw"); closing.focus = .field; closing.afterReturn = ["o"]
    let start = clock.now()
    try require(v.run(DesktopSecret(unlockPassword)!, screen: closing, cancelled: { closing.returns > 0 }) == .typingFailed, "typing_failed (closed)")
    try require(clock.now() - start < DesktopUnlocker.Timing().unlock, "did not wait out the unlock bound: \(clock.now() - start)")
    try require(closing.field == ["o"] && closing.events.last(where: { $0 != "finish" }) != "delete", "untouched: \(closing.events)")
}

test("unlock 限流跨重启：失败时间写在 0600 文件里（只有时间），新的 DesktopService 接着算；成功清零删文件") {
    let dir = scratch()
    chmod(dir, 0o700)
    let sock = dir + "/desktop.sock"
    var timing = DesktopUnlocker.Timing()
    timing.displayWake = 0.1; timing.revealTotal = 0.1; timing.perCharacter = 0.1; timing.perDelete = 0.05; timing.unlock = 0.05; timing.poll = 0.005
    let perms = DesktopPermissions(screenRecording: true, accessibility: true, postEvents: true)
    let first = DesktopService(socketPath: sock, environment: FakeEnvironment())
    first.unlocker.timing = timing
    for _ in 0..<DesktopUnlocker.maxFailures {
        let s = FakeLockScreen(account: "other-pw"); s.focus = .field
        try require(first.unlocker.claim(permissions: perms, screen: s) == nil, "claimed")
        try require(first.unlocker.run(DesktopSecret(unlockPassword)!, screen: s) == .wrongPassword, "wrong")
    }
    let store = dir + "/unlock-failures.json"
    var st = stat()
    try require(stat(store, &st) == 0 && st.st_mode & 0o777 == 0o600, "kept 0600")
    let text = String(decoding: FileManager.default.contents(atPath: store) ?? Data(), as: UTF8.self)
    try require(!text.contains(unlockPassword) && (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Double])?.count == 3, "timestamps only: \(text)")
    // The App restarts: a new service on the same directory still refuses.
    let second = DesktopService(socketPath: sock, environment: FakeEnvironment())
    second.unlocker.timing = timing
    let s = FakeLockScreen(account: unlockPassword); s.focus = .field
    guard case .rateLimited(let after)? = second.unlocker.claim(permissions: perms, screen: s) else { throw Failure("not limited after a restart") }
    try require(after > 250 && after <= 300, "retry_after \(after)")
    // Older than the window (a fake wall clock): allowed; a success clears the file.
    let clock = FakeClock()
    let third = DesktopUnlocker(timing: timing, wall: { Date().timeIntervalSince1970 + 301 + clock.now() - 1000 }, store: store)
    try require(third.claim(permissions: perms, screen: s) == nil, "expired")
    try require(third.run(DesktopSecret(unlockPassword)!, screen: s) == .ok && !FileManager.default.fileExists(atPath: store), "success removes the file")
}

test("desktop 关闭：先删标记再停服务（停的过程中网关不会再为它打开 App）") {
    let state = scratch()
    let hosting = DesktopHosting(stateDirectory: state, environment: FakeEnvironment())
    hosting.service.log = { _ in }
    try hosting.enable()
    guard let fd = DesktopListener.connect(hosting.service.socketPath) else { throw Failure("no service") }
    defer { close(fd) }
    let lock = NSLock(); var markerAtStop: Bool?
    var opened = false
    hosting.service.onViewersChanged = { n in
        lock.withLock {
            if n > 0 { opened = true } else if opened, markerAtStop == nil { markerAtStop = FileManager.default.fileExists(atPath: hosting.markerPath) }
        }
    }
    for _ in 0..<100 where !lock.withLock({ opened }) { usleep(10_000) }
    hosting.disable()
    for _ in 0..<100 where lock.withLock({ markerAtStop }) == nil { usleep(10_000) }
    try require(lock.withLock { markerAtStop } == false, "the marker was gone when the service stopped: \(String(describing: markerAtStop))")
}

test("unlock 卫生：密码不出现在任何日志、回复、错误或写出的文件里") {
    var all: [String] = []
    var files: [String] = []
    for scenario in 0..<4 {
        let rig = UnlockRig { s in
            switch scenario {
            case 1: s.focusLeavesAt = 2
            case 2: s.stuckAt = 3
            case 3: s.revealWorks = false
            default: break
            }
        }
        _ = rig.hello()
        _ = rig.unlock(scenario == 0 ? "not-" + unlockPassword : unlockPassword)
        _ = rig.unlock(unlockPassword, id: 2)
        usleep(100_000)
        all += rig.logLock.withLock { rig.logs }
        all += rig.received.compactMap { (try? JSONSerialization.data(withJSONObject: $0)).flatMap { String(data: $0, encoding: .utf8) } }
        if let names = try? FileManager.default.subpathsOfDirectory(atPath: rig.dir) {
            for n in names { if let d = FileManager.default.contents(atPath: rig.dir + "/" + n) { files.append(String(decoding: d, as: UTF8.self)) } }
        }
    }
    try require(all.contains { $0.contains("desktop: unlock") }, "outcomes are logged: \(all.filter { $0.hasPrefix("desktop") })")
    for needle in [unlockPassword, "Kite-pw", "pw#7731", "7731é"] {
        try require(!all.contains { $0.contains(needle) }, "\(needle.count)-char piece found in a log line or reply")
        try require(!files.contains { $0.contains(needle) }, "piece found in a written file")
    }
}


// MARK: build 97 (docs/DESKTOP.md §4.5, §5, §6)

extension Client {
    /// Video frames within `seconds`: (key, capture timestamp µs).
    func videos(_ seconds: Double) -> [(key: Bool, micros: UInt64)] {
        var out: [(Bool, UInt64)] = []
        let deadline = Date().addingTimeInterval(seconds)
        while let f = next(max(0.01, deadline.timeIntervalSinceNow)) {
            guard f.type == DesktopWire.video else { continue }
            let p = [UInt8](f.payload)
            out.append((p[0] & 1 == 1, p[1...8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
            if deadline.timeIntervalSinceNow <= 0 { break }
        }
        return out.map { (key: $0.0, micros: $0.1) }
    }
}

test("b97 A3：解锁后的第一帧是黑的、窗口静止：约 300 ms 的核对截图仍给出正确画面（关键帧）") {
    let env = FakeEnvironment()
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream"); _ = phone.video()
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    try require(phone.expect("mac_state")?["locked"] as? Bool == true, "locked")
    // The unlock: the capture's first picture is the lock screen's fade (black), then nothing (static).
    let mark = desktopHostMicros() + 5_000_000   // later than any picture before it, as a real one
    env.lock.withLock { env.mac = .unlocked; env.startShade = 0x00; env.snapshotShade = 0x80; env.snapshotMicros = mark }
    let unlockedAt = Date()
    service.macStateChanged(.unlocked)
    try require(phone.expect("mac_state")?["locked"] as? Bool == false, "unlocked")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    // Measured: from the unlock to the right picture (the settle screenshot's key frame).
    var rightAt: Date?
    var seen: [(key: Bool, micros: UInt64)] = []
    let until = Date().addingTimeInterval(1.6)
    while Date() < until, let f = phone.next(max(0.01, until.timeIntervalSinceNow)) {
        guard f.type == DesktopWire.video else { continue }
        let p = [UInt8](f.payload)
        let v = (key: p[0] & 1 == 1, micros: p[1...8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        seen.append(v)
        if v.micros == mark, rightAt == nil { rightAt = Date() }
    }
    print(String(format: "MEASURE lock→unlock→right picture (fake lock, black first frame, static window): %@",
                 rightAt.map { String(format: "%.0f ms", $0.timeIntervalSince(unlockedAt) * 1000) } ?? "never"))
    try require(seen.first?.key == true, "the black first picture came as the key frame: \(seen.map(\.key))")
    try require(seen.contains { $0.key && $0.micros == mark }, "the settle screenshot's picture came, as a key frame: \(seen.map { ($0.key, $0.micros) })")
    try require(seen.filter { $0.micros == mark }.count == 1, "the second screenshot (the same picture) is not sent again")
}

test("b97 A3：截图在锁定之后才回来就不发；静止窗口无新帧 3 s 后再截一次") {
    let env = FakeEnvironment()
    env.snapshotShade = 0x81; env.snapshotDelay = 250
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream"); _ = phone.video()
    usleep(400_000)   // the 300 ms screenshot is under way
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    var skipped: [(UInt8, Data)] = []
    _ = phone.expect("mac_state", 2, skipped: &skipped)
    try require(phone.videos(1.0).isEmpty, "nothing after the lock")
    env.lock.withLock { env.mac = .unlocked; env.snapshotShade = nil; env.snapshotDelay = 0 }
    service.macStateChanged(.unlocked); _ = phone.expect("mac_state")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream"); _ = phone.video()
    usleep(1_500_000)
    let mark = desktopHostMicros() + 5_000_000
    env.lock.withLock { env.snapshotShade = 0x90; env.snapshotMicros = mark }
    let later = phone.videos(3.5)
    try require(later.contains { $0.key && $0.micros == mark }, "a still window is looked at again: \(later.map(\.micros))")
}

test("b97 B5：手机读得慢时不编码会被丢的帧；放开后送最新一帧，不丢帧不补关键帧") {
    let env = FakeEnvironment()
    let (_, c, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream"); _ = phone.video()
    guard let source = env.lock.withLock({ env.sources.last }) else { throw Failure("no source") }
    usleep(200_000)
    stall(c)
    for i in 0..<20 { source.emit(shade: UInt8(0x20 + i)); usleep(15_000) }
    let last = source.lastMicros
    usleep(200_000)
    let dropped = c.videoDropped
    let seen = phone.videos(2.5)
    try require(dropped <= 1, "frames dropped after encoding: \(dropped)")
    try require(seen.last?.micros == last, "the latest picture went out last: \(seen.suffix(3).map(\.micros)) vs \(last)")
}

test("b97 A2/B1：指针移动不在会话队列里等窗口到前台；合并后只发一次；失败只提示一次") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.motionReadyAnswer = false; env.prepareDelay = 400; env.readyAfterPrepare = true }
    for i in 0..<10 { phone.send(["t": "input", "kind": "move", "x": 0.1 + Double(i) * 0.01, "y": 0.5]) }
    for _ in 0..<3 { phone.send(["t": "input", "kind": "scroll", "dx": 0, "dy": 3, "x": 0.5, "y": 0.5]) }
    let asked = Date()
    phone.send(["t": "ping", "n": 7])
    try require(phone.expect("pong", 2) != nil && Date().timeIntervalSince(asked) < 0.3, "the session queue is not held by the activation: \(Date().timeIntervalSince(asked))")
    usleep(600_000)
    let (posted, calls) = env.lock.withLock { (env.posted.map(\.0), env.prepareCalls) }
    try require(calls == 1, "one activation for the burst: \(calls)")
    try require(posted == [.move, .scroll(dx: 0, dy: 9)], "merged: \(posted)")
    // A refused activation: the burst is dropped with one notice.
    env.lock.withLock { env.posted = []; env.inputTargetOK = false; env.prepareDelay = 100; env.motionReadyAnswer = false }
    for i in 0..<10 { phone.send(["t": "input", "kind": "move", "x": 0.2 + Double(i) * 0.01, "y": 0.5]); usleep(30_000) }
    usleep(400_000)
    var notices = 0
    while let f = phone.next(0.3) { if Client.json(f)?["code"] as? String == "input_target_lost" { notices += 1 } }
    try require(notices == 1 && env.lock.withLock { env.posted.isEmpty }, "one notice, nothing posted: \(notices)")
    // Ready: posted at once, no activation.
    env.lock.withLock { env.motionReadyAnswer = true; env.prepareCalls = 0 }
    phone.send(["t": "input", "kind": "move", "x": 0.5, "y": 0.5]); usleep(150_000)
    try require(env.lock.withLock { env.posted.count == 1 && env.prepareCalls == 0 }, "fast path")
}

test("b97 B9：松开时核对失败也松开按键（不丢记录、不留按下）") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1]); usleep(150_000)
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "input", "kind": "up", "x": 0.2, "y": 0.2]); usleep(150_000)
    let posted = env.lock.withLock { env.posted.map(\.0) }
    try require(posted == [.down(.left, modifiers: []), .up(.left, modifiers: [])], "released: \(posted)")
    env.lock.withLock { env.inputTargetOK = true }
    phone.send(["t": "unwatch"]); usleep(150_000)
    try require(env.lock.withLock { env.posted.count } == 2, "no second release later")
}

test("b97 A5：解锁后在手机重新 watch 之前一直保持显示器唤醒，超时放开") {
    let env = FakeEnvironment()
    DesktopSession.bridgeSeconds = 1
    defer { DesktopSession.bridgeSeconds = 10 }
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState); _ = phone.expect("mac_state"); usleep(100_000)
    try require(!service.holdsDisplayAwake, "not while locked")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(.unlocked); _ = phone.expect("mac_state"); usleep(100_000)
    try require(service.holdsDisplayAwake, "held from the unlock")
    usleep(1_300_000)
    try require(!service.holdsDisplayAwake, "let go when no watch came")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState); _ = phone.expect("mac_state")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(.unlocked); _ = phone.expect("mac_state")
    try require(!service.holdsDisplayAwake, "nothing was being watched: no hold")
}

test("b97 B7：状态消息先走，然后是视频，缩略图与图标最后") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    stall(c)   // the writer is inside a 4 MiB message
    c.send(["t": "thumb", "window_id": 1, "jpeg": "x"], replacing: "thumb:1", droppable: true)
    c.send(["t": "icon", "bundle_id": "a", "png": "x"], replacing: "icon:a", droppable: true)
    try require(c.offerVideo(DesktopWire.video(key: true, timestampMicros: 9, bitstream: Data([9])), key: true), "key taken")
    c.send(["t": "mac_state", "locked": false])
    let phone = Client(b)
    var order: [String] = []
    while order.count < 5, let f = phone.next(3) {
        if f.type == DesktopWire.video { order.append("video") } else if let o = Client.json(f) { order.append(o["t"] as! String) }
    }
    try require(order == ["pad", "mac_state", "video", "thumb", "icon"], "order: \(order)")
    c.close()
}

test("b97 r1：激活与按下的准备不重叠；切换观看后排队的激活不再提旧窗口") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.motionReadyAnswer = false; env.prepareDelay = 300; env.prepared = [] }
    phone.send(["t": "input", "kind": "move", "x": 0.3, "y": 0.5]); usleep(50_000)
    phone.send(["t": "input", "kind": "click", "x": 0.3, "y": 0.5])
    usleep(900_000)
    try require(env.lock.withLock { !env.overlapped && env.prepared.count >= 2 }, "serialized: \(env.lock.withLock { env.prepared })")
    // An activation waiting for the focus lock (another phone's press holds it), for a watch that
    // is gone by then: never runs; this phone's queue never waited for the lock meanwhile.
    let (a, b) = socketPair()
    let other = DesktopConnection(fd: a)
    service.adopt(other); other.start()
    let phone2 = Client(b)
    phone2.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = phone2.expect("ready")
    phone2.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556]); _ = phone2.expect("stream")
    usleep(200_000)
    env.lock.withLock { env.prepared = []; env.prepareDelay = 500; env.motionReadyAnswer = false; env.readyAfterPrepare = false }
    phone2.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(100_000)   // holds the lock 500 ms
    phone.send(["t": "input", "kind": "move", "x": 0.4, "y": 0.5])                      // 42's activation waits
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "raise": false])
    let asked = Date()
    try require(phone.expect("stream", 2) != nil && Date().timeIntervalSince(asked) < 0.3, "the queue did not wait for the lock: \(Date().timeIntervalSince(asked))")
    usleep(700_000)
    try require(env.lock.withLock { env.prepared } == [43], "only the other phone's press; 42 not brought forward after it stopped being watched: \(env.lock.withLock { env.prepared })")
    other.close()
}

test("b97 r3：等焦点锁时 Mac 锁定：整屏观看的按键不发出（按下的松开照发）") {
    let env = FakeEnvironment()
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    let (a, b) = socketPair()
    let other = DesktopConnection(fd: a)
    service.adopt(other); other.start()
    let phone2 = Client(b)
    phone2.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = phone2.expect("ready")
    phone2.send(["t": "watch", "display_id": 1, "width": 2000, "height": 2000]); _ = phone2.expect("stream")
    usleep(200_000)
    env.lock.withLock { env.posted = []; env.prepareDelay = 500 }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(100_000)    // holds the focus lock
    phone2.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": ["cmd"]])       // waits for it
    phone2.send(["t": "input", "kind": "move", "x": 0.5, "y": 0.5])
    usleep(50_000)
    env.lock.withLock { env.mac = lockedState }                                            // the notification is behind
    usleep(800_000)
    let keys = env.lock.withLock { env.posted.filter { if case .key = $0.0 { return true }; return false }.count }
    let moves = env.lock.withLock { env.posted.filter { $0.0 == .move }.count }
    try require(keys == 0 && moves == 0, "nothing posted after the lock: keys \(keys), moves \(moves)")
    env.lock.withLock { env.mac = .unlocked; env.prepareDelay = 0 }
    other.close()
}

test("b97 r4/r5：核对通过的同时 Mac 锁上：⌘C、文字、粘贴、移动（直发与合并）、点按都不发") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    // (message, the check that locks the Mac, whether the focus lock is held while it is sent)
    let cases: [([String: Any], String, Bool)] = [
        (["t": "copy", "id": 1], "prepare", false),
        (["t": "text", "text": "secret"], "recipient", false),
        (["t": "paste", "string": "p"], "recipient", false),
        (["t": "input", "kind": "move", "x": 0.5, "y": 0.5], "motion", false),   // fast path
        (["t": "input", "kind": "move", "x": 0.6, "y": 0.5], "motion", true),    // merged, after the activation
        (["t": "input", "kind": "click", "x": 0.5, "y": 0.5], "prepare", false)]
    for (m, hook, busy) in cases {
        let name = "\(m["t"]!) \(m["kind"] ?? "") \(hook)\(busy ? " merged" : "")"
        env.lock.withLock { env.mac = .unlocked; env.posted = []; env.typed = []; env.hookFired = false; env.recipientAsked = 0
                            env.lockOn = hook; env.motionReadyAnswer = true }
        let prepares0 = env.lock.withLock { env.prepareCalls }
        if busy { DesktopSession.focusLock.lock() }
        phone.send(m); usleep(150_000)
        if busy { DesktopSession.focusLock.unlock() }
        var fired = false
        for _ in 0..<40 where !fired { usleep(50_000); fired = env.lock.withLock { env.hookFired } }
        usleep(300_000)   // the request finished
        let (posted, typed) = env.lock.withLock { (env.posted.map(\.0), env.typed) }
        try require(fired, "\(name): the intended check ran")
        // Merged: delivered after the activation (which prepares first), not on the fast path (review r6).
        if busy { try require(env.lock.withLock { env.prepareCalls } > prepares0, "\(name): went through the activation") }
        try require(posted.isEmpty && typed.isEmpty, "\(name): nothing after the lock: \(posted) \(typed)")
        // Back to a watched, unlocked Mac for the next case.
        env.lock.withLock { env.lockOn = nil; env.mac = .unlocked }
        usleep(300_000)
        phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream", 2)
        usleep(200_000)
    }
}

test("b97 r5：带激活的启动等不到回调时，回调之前谁的输入都不发；回调后照常") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    let wait = DesktopSession.activationWaitSeconds
    DesktopSession.activationWaitSeconds = 0.3
    defer { DesktopSession.activationWaitSeconds = wait }
    env.lock.withLock { env.holdLaunch = true; env.posted = []; env.motionReadyAnswer = true }
    phone.send(["t": "launch", "bundle_id": "test.calc", "activate": true])
    usleep(700_000)   // the focus lock is free again; the callback has not come
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    phone.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": [String]()])
    phone.send(["t": "input", "kind": "move", "x": 0.4, "y": 0.4])
    usleep(400_000)
    try require(env.lock.withLock { env.posted.isEmpty }, "nothing while the activation is pending: \(env.lock.withLock { env.posted.map(\.0) })")
    let held = env.lock.withLock { () -> (() -> Void)? in env.holdLaunch = false; defer { env.heldLaunch = nil }; return env.heldLaunch }
    try require(held != nil, "the launch ran")
    held?()
    try require(phone.expect("launched", 2) != nil, "launched")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(400_000)
    try require(env.lock.withLock { env.posted.contains { if case .click = $0.0 { return true }; return false } }, "input again after the callback: \(env.lock.withLock { env.posted.map(\.0) }) \(env.lock.withLock { env.prepared })")
}

test("b97 r5：打开系统设置走同一把焦点锁；排队等锁的启动在断开后不执行") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    env.lock.withLock { env.settingsOpened = []; env.launched = [] }
    DesktopSession.focusLock.lock()
    phone.send(["t": "open_settings", "pane": DesktopSettingsPane.allCases.first!.rawValue])
    usleep(300_000)
    let early = env.lock.withLock { env.settingsOpened.count }
    DesktopSession.focusLock.unlock()
    try require(early == 0, "not opened while another holds the focus lock")
    try require(phone.expect("settings_opened", 2) != nil, "opened once the lock is free")
    // Within the settle window input is not posted; after it, it is. The window starts when the open
    // returned, however long it took (review r6).
    usleep(UInt32(DesktopSession.settingsSettleSeconds * 1_000_000) + 100_000)
    env.lock.withLock { env.openDelay = Int(DesktopSession.settingsSettleSeconds * 1000) + 300 }
    phone.send(["t": "open_settings", "pane": DesktopSettingsPane.allCases.first!.rawValue])
    try require(phone.expect("settings_opened", 4) != nil, "a slow open")
    env.lock.withLock { env.openDelay = 0; env.posted = []; env.motionReadyAnswer = true }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(300_000)
    try require(env.lock.withLock { env.posted.isEmpty }, "no input right after Settings came forward")
    usleep(UInt32(DesktopSession.settingsSettleSeconds * 1_000_000))
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(400_000)
    try require(env.lock.withLock { env.posted.contains { if case .click = $0.0 { return true }; return false } }, "input after the settle window")
    // A launch queued behind a held lock, its phone gone meanwhile: nothing launched.
    env.lock.withLock { env.launched = [] }
    DesktopSession.focusLock.lock()
    phone.send(["t": "launch", "bundle_id": "test.calc", "activate": true]); usleep(200_000)
    shutdown(phone.fd, SHUT_RDWR); usleep(300_000)
    DesktopSession.focusLock.unlock(); usleep(400_000)
    try require(env.lock.withLock { env.launched.isEmpty }, "no launch for a closed stream: \(env.lock.withLock { env.launched.map(\.0) })")
    _ = service
}

test("b97 r1：锁定停掉观看后不再有视频；解锁后的唤醒在再次锁定时立即放开") {
    let env = FakeEnvironment()
    DesktopSession.bridgeSeconds = 5
    defer { DesktopSession.bridgeSeconds = 10 }
    let (service, _, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    guard let source = env.lock.withLock({ env.sources.last }) else { throw Failure("no source") }
    final class Flag: @unchecked Sendable { let lock = NSLock(); var on = false }
    let stop = Flag()
    DispatchQueue(label: "feed").async { var shade: UInt8 = 0; while !stop.lock.withLock({ stop.on }) { shade &+= 1; source.emit(shade: shade); usleep(8_000) } }
    usleep(300_000)
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState)
    var afterLock = 0, sawLock = false
    let until = Date().addingTimeInterval(1)
    while Date() < until, let f = phone.next(max(0.01, until.timeIntervalSinceNow)) {
        if Client.json(f)?["t"] as? String == "mac_state" { sawLock = true } else if sawLock, f.type == DesktopWire.video { afterLock += 1 }
    }
    stop.lock.withLock { stop.on = true }
    try require(sawLock && afterLock == 0, "no video after the lock: \(afterLock)")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged(.unlocked); _ = phone.expect("mac_state"); usleep(100_000)
    try require(service.holdsDisplayAwake, "held from the unlock")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged(lockedState); _ = phone.expect("mac_state"); usleep(100_000)
    try require(!service.holdsDisplayAwake, "a relock lets the bridge go at once")
}

test("b97 日志文件：目录 0700、文件 0600，约 1 MB 轮换为 .1，只留两份") {
    let dir = scratch() + "/logs/Kitestring"
    let log = DesktopLogFile(path: dir + "/desktop.log", maxBytes: 4096)
    for i in 0..<200 { log.write("desktop: line \(i) 30.0 fps") }
    var st = stat()
    stat(dir, &st); try require(st.st_mode & 0o777 == 0o700, "dir \(String(st.st_mode & 0o777, radix: 8))")
    stat(dir + "/desktop.log", &st); try require(st.st_mode & 0o777 == 0o600 && st.st_size <= 4096, "file \(String(st.st_mode & 0o777, radix: 8)) \(st.st_size)")
    stat(dir + "/desktop.log.1", &st); try require(st.st_mode & 0o777 == 0o600 && st.st_size <= 4096, "rotated")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    try require(Set(names) == ["desktop.log", "desktop.log.1"], "two files: \(names)")
    let text = (try? String(contentsOfFile: dir + "/desktop.log", encoding: .utf8)) ?? ""
    try require(text.contains("line 199") && text.hasSuffix("\n"), "the latest line is kept")
}

test("b98 inventory：只列用户认得出的窗口（ChatGPT 的隐藏助手窗口、细条、透明窗口不列；最小化、别的桌面空间的保留）") {
    typealias E = DesktopInventory.CGEntry; typealias A = DesktopInventory.AXEntry
    func r(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
    let apps: [pid_t: DesktopInventory.App] = [
        100: .init(name: "ChatGPT", bundleID: "com.openai.chat", regular: true),
        101: .init(name: "ChatGPT", bundleID: "com.openai.chat", regular: true),   // a second process
        200: .init(name: "Finder", bundleID: "com.apple.finder", regular: true),
        300: .init(name: "Safari", bundleID: "com.apple.Safari", regular: true),
        400: .init(name: "System Settings", bundleID: "com.apple.systempreferences", regular: true),
        500: .init(name: "Notes", bundleID: "com.apple.Notes", regular: true),
        550: .init(name: "Calendar", bundleID: "com.apple.iCal", regular: true),
        600: .init(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", regular: false),
    ]
    // Front to back, as CGWindowList gives them; the exact ChatGPT shape seen on the owner's Mac
    // (1920 × 1080 @1x, build 97): the helper 77347, strips, the minimized real window 77345, and
    // the second process's titled panels with an empty AX window list.
    let windows: [E] = [
        E(id: 10, pid: 200, frame: r(100, 100, 900, 600), title: "Downloads", onScreen: true),
        E(id: 11, pid: 200, frame: r(0, 0, 400, 300), alpha: 0, title: nil, onScreen: true),        // transparent
        E(id: 12, pid: 200, frame: r(0, 0, 1920, 24), title: nil, onScreen: true),                  // a strip
        E(id: 13, pid: 200, frame: r(0, 0, 70, 100), title: "x", onScreen: true),                  // too narrow
        E(id: 20, pid: 300, frame: r(50, 40, 1200, 800), title: "Start Page", onScreen: true),
        E(id: 21, pid: 300, frame: r(0, 580, 500, 500), title: nil, onScreen: false),               // Safari's helper too
        E(id: 22, pid: 300, frame: r(60, 60, 1100, 760), title: "Docs", onScreen: false),           // minimized
        E(id: 23, pid: 300, frame: r(60, 60, 1100, 760), title: "Other Space", onScreen: false),    // another Space
        E(id: 30, pid: 400, frame: r(300, 200, 715, 600), title: "Wi-Fi", onScreen: true),
        E(id: 40, pid: 600, layer: 0, frame: r(700, 300, 420, 260), title: "Password", onScreen: true),
        E(id: 41, pid: 200, layer: 3, frame: r(700, 300, 420, 260), title: "Panel", onScreen: true),
        E(id: 77350, pid: 100, frame: r(0, 0, 1920, 30), title: nil, onScreen: false),
        E(id: 77351, pid: 100, frame: r(0, 0, 1920, 30), title: "", onScreen: false),
        E(id: 77347, pid: 100, frame: r(0, 580, 500, 500), title: nil, onScreen: false),
        E(id: 77345, pid: 100, frame: r(87, 77, 1507, 849), title: "ChatGPT", onScreen: false),
        E(id: 77360, pid: 101, frame: r(400, 300, 600, 282), title: "ChatGPT", onScreen: false),
        E(id: 77361, pid: 101, frame: r(400, 300, 600, 246), title: "ChatGPT", onScreen: false),
        E(id: 50, pid: 500, frame: r(200, 100, 1000, 700), title: "Shopping list", onScreen: false),  // Notes, all on another Space
        E(id: 55, pid: 550, frame: r(200, 100, 935, 598), title: "Calendar", onScreen: false),        // a hidden app
    ]
    let ax: [pid_t: [A]] = [
        100: [A(id: 77345, subrole: "AXStandardWindow", minimized: true)],
        101: [],
        300: [A(id: 22, subrole: "AXStandardWindow", minimized: true)],
        500: [],
        550: [A(id: 55, subrole: "AXStandardWindow", minimized: false)],
    ]
    try require(DesktopInventory.needsAX(windows, apps: apps) == [100, 101, 300, 500, 550], "AX asked for off-screen owners")
    let chatOnly = DesktopInventory.select(windows.filter { $0.pid == 100 || $0.pid == 101 }, apps: apps, ax: ax)
    try require(chatOnly.map(\.id) == [77345], "ChatGPT: only the real window \(chatOnly.map(\.id))")
    try require(chatOnly.first?.minimized == true && chatOnly.first?.onScreen == false, "and it is minimized")
    let all = DesktopInventory.select(windows, apps: apps, ax: ax)
    try require(all.map(\.id) == [10, 20, 22, 23, 30, 77345, 50, 55], "with Accessibility: \(all.map(\.id))")
    try require(all.first { $0.id == 23 }?.minimized == nil && all.first { $0.id == 50 }?.minimized == nil, "another Space: not minimized")
    try require(all.first { $0.id == 22 }?.minimized == true && all.first { $0.id == 55 }?.minimized == false, "AX states")
    // Without Accessibility: as before, but no off-screen untitled windows.
    let noAX = DesktopInventory.select(windows, apps: apps, ax: nil)
    try require(noAX.map(\.id) == [10, 20, 22, 23, 30, 77345, 77360, 77361, 50, 55], "without Accessibility: \(noAX.map(\.id))")
    // Without Screen Recording (no titles) and with Accessibility: AX-known ones only off screen.
    let untitled = windows.map { E(id: $0.id, pid: $0.pid, layer: $0.layer, frame: $0.frame, alpha: $0.alpha, title: nil, onScreen: $0.onScreen) }
    try require(DesktopInventory.select(untitled, apps: apps, ax: ax).map(\.id) == [10, 20, 22, 30, 77345, 55], "no titles")
    // A second process of an app whose main process is all on another Space too: kept (cannot tell).
    let spaced: [pid_t: [A]] = [100: [], 101: []]
    let both = DesktopInventory.select(windows.filter { $0.pid == 100 || $0.pid == 101 }, apps: apps, ax: spaced)
    try require(both.map(\.id) == [77345, 77360, 77361], "no AX anywhere: titled kept \(both.map(\.id))")
    // Review r1: a fully transparent off-screen window is never offered, whatever AX or its title
    // say; a process whose AX query failed (absent) is unknown, never a helper.
    let ghost: [E] = [E(id: 90, pid: 100, frame: r(0, 0, 800, 600), alpha: 0, title: "Ghost", onScreen: false),
                      E(id: 91, pid: 100, frame: r(0, 0, 800, 600), alpha: 0, title: "Ghost", onScreen: false)]
    let ghostAX: [pid_t: [A]] = [100: [A(id: 90, subrole: "AXFloatingWindow", minimized: false), A(id: 91, subrole: nil, minimized: true)]]
    try require(DesktopInventory.select(ghost, apps: apps, ax: ghostAX).isEmpty && DesktopInventory.select(ghost, apps: apps, ax: nil).isEmpty,
                "transparent off-screen windows: never")
    var failedAX = ax; failedAX[101] = nil
    try require(DesktopInventory.select(windows.filter { $0.pid == 100 || $0.pid == 101 }, apps: apps, ax: failedAX).map(\.id) == [77345, 77360, 77361],
                "a second process whose AX failed: unknown, its titled windows kept")
    // Review r2: a narrow on-screen window is listed (build 97's 80 × 60 minimum); a small titled
    // minimized window of a process whose AX timed out (absent) is kept by its title.
    let narrow = [E(id: 97, pid: 300, frame: r(10, 10, 110, 80), title: "Mini", onScreen: true),
                  E(id: 98, pid: 500, frame: r(10, 10, 150, 100), title: "Small", onScreen: false)]
    try require(DesktopInventory.select(narrow, apps: apps, ax: [300: [], 101: []]).map(\.id) == [97, 98], "narrow on screen, AX-unknown titled small")
    // A 110 × 80 sheet on screen (offered as system_dialog) stays watchable; an on-screen strip does not.
    let sheet = [E(id: 95, pid: 300, frame: r(500, 300, 110, 80), title: nil, onScreen: true), E(id: 96, pid: 300, frame: r(0, 0, 1920, 30), title: nil, onScreen: true)]
    try require(DesktopInventory.watchable(95, windows: sheet, apps: apps, ax: ax) && !DesktopInventory.watchable(96, windows: sheet, apps: apps, ax: ax), "sheet vs strip")
    // Watch refusal (a stale phone): the hidden helper, a strip, the transparent one; system
    // prompts, other layers and unknown ids are not this rule's.
    for id: CGWindowID in [77347, 77350, 77360, 11, 12, 21] {
        try require(!DesktopInventory.watchable(id, windows: windows, apps: apps, ax: ax), "refuses \(id)")
    }
    for id: CGWindowID in [77345, 10, 22, 23, 50, 40, 41, 9999] {
        try require(DesktopInventory.watchable(id, windows: windows, apps: apps, ax: ax), "allows \(id)")
    }
}

test("b97 测量：窗口未就绪时指针移动到发出的延迟（假环境，激活耗时 300 ms）") {
    // Before: every move waited in the session queue for the activation (here 300 ms each);
    // after: one activation, the latest move posted when it is done, a ping answered at once.
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.motionReadyAnswer = false; env.prepareDelay = 300; env.posted = []; env.readyAfterPrepare = true }
    let start = Date()
    for i in 0..<12 { phone.send(["t": "input", "kind": "move", "x": 0.1 + Double(i) * 0.01, "y": 0.5]); usleep(8_333) }
    phone.send(["t": "ping", "n": 1])
    _ = phone.expect("pong", 10)
    let pong = Date().timeIntervalSince(start)
    for _ in 0..<200 where env.lock.withLock({ env.posted.isEmpty }) { usleep(10_000) }
    let first = Date().timeIntervalSince(start)
    usleep(500_000)
    let during = env.lock.withLock { env.posted.count }
    env.lock.withLock { env.motionReadyAnswer = true; env.prepareDelay = 0; env.posted = [] }
    var lat: [Double] = []
    for i in 0..<60 {
        let t0 = Date()
        phone.send(["t": "input", "kind": "move", "x": 0.2 + Double(i) * 0.005, "y": 0.5])
        for _ in 0..<200 where env.lock.withLock({ env.posted.count }) <= i { usleep(200) }
        lat.append(Date().timeIntervalSince(t0) * 1000)
    }
    lat.sort()
    print(String(format: "MEASURE motion: 12 moves at 120 Hz while activating: pong after %.0f ms, first post after %.0f ms, %d posted; ready: input→post p50 %.2f ms p95 %.2f ms",
                 pong * 1000, first * 1000, during, lat[30], lat[56]))
}

// MARK: build 99 (the owner's usability bugs)

/// Changes the frame of a fake window (the Mac moved or resized it).
func resize(_ env: FakeEnvironment, _ id: CGWindowID, to size: CGSize) {
    env.lock.withLock {
        guard let i = env.list.firstIndex(where: { $0.id == id }) else { return }
        let w = env.list[i]
        env.list[i] = DesktopWindows.Info(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID, title: w.title,
                                          frame: CGRect(origin: w.frame.origin, size: size), onScreen: w.onScreen, minimized: w.minimized)
    }
}

test("b99 P0-1：观看中窗口变大（从程序坞回来、拖大）→ 画面跟到新尺寸：新的 stream 与关键帧；小抖动不重配") {
    let env = FakeEnvironment()
    resize(env, 42, to: CGSize(width: 21, height: 15))   // the 42 × 30 capture of the owner's Mac
    let (service, phone, first) = watching(env)
    _ = service
    try require(first?["width"] as? Int == 42 && first?["height"] as? Int == 30, "the tiny first stream: \(String(describing: first))")
    _ = phone.video()
    resize(env, 42, to: CGSize(width: 750, height: 420))
    let grown = phone.expect("stream", 3)
    let want = desktopFit(width: 1500, height: 840, boxWidth: 1179, boxHeight: 2556)   // the phone's box
    try require(grown?["width"] as? Int == want.0 && grown?["height"] as? Int == want.1, "followed to the window's size \(want): \(String(describing: grown))")
    try require(phone.video()?.key == true, "a key frame of the new size")
    // A few points of jitter (a shadow, a rounding) are not a new size.
    resize(env, 42, to: CGSize(width: 752, height: 421))
    try require(phone.expect("stream", 1.2) == nil, "no reconfiguration for 4 px")
}

test("b99 P0-1：最小化的窗口被观看时，等它回到屏幕再开始画面（不在动画中途取尺寸）；别的桌面空间的窗口不等") {
    let env = FakeEnvironment()
    let (service, phone) = session(env)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = phone.expect("ready")
    let t0 = Date()
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "raise": false])
    try require(phone.expect("stream", 3) != nil, "the stream came")
    let waited = Date().timeIntervalSince(t0)
    try require(env.lock.withLock { env.unminimized } == [43] && waited < 0.6, "un-minimized, then the capture (once its frame held still): \(waited) s")
    let cap = DesktopSession.settleSeconds
    DesktopSession.settleSeconds = 0.4
    defer { DesktopSession.settleSeconds = cap }
    env.lock.withLock {
        let i = env.list.firstIndex { $0.id == 43 }!
        let w = env.list[i]
        env.list[i] = DesktopWindows.Info(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID, title: w.title, frame: w.frame, onScreen: false, minimized: true)
        env.stayMinimized = true
    }
    let t1 = Date()
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "raise": false, "fps": 30])
    let stayed = Date().timeIntervalSince(t1)
    try require(phone.expect("stream", 3) != nil && Date().timeIntervalSince(t1) < 0.6, "a window that stays off screen (another Space) is waited for briefly: \(stayed)")
}

test("b99 P0-1：从程序坞还原的窗口在动画中（尺寸在变）时不开抓，停稳后按完整尺寸开抓") {
    let env = FakeEnvironment()
    env.lock.withLock { env.stayMinimized = true }
    let (service, phone) = session(env)
    _ = service
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = phone.expect("ready")
    // The Dock's animation: on screen, growing every 50 ms for 400 ms, then still.
    let animation = Thread {
        usleep(30_000)
        for step in 1...8 {
            env.lock.withLock {
                let i = env.list.firstIndex { $0.id == 43 }!
                let w = env.list[i]
                env.list[i] = DesktopWindows.Info(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID, title: w.title,
                                                  frame: CGRect(x: 300, y: 50, width: 100 * step, height: 75 * step), onScreen: true, minimized: false)
            }
            usleep(50_000)
        }
    }
    animation.start()
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "raise": false])
    let stream = phone.expect("stream", 3)
    let want = desktopFit(width: 1600, height: 1200, boxWidth: 1179, boxHeight: 2556)
    try require(stream?["width"] as? Int == want.0 && stream?["height"] as? Int == want.1, "the settled size \(want), not a frame of the animation: \(String(describing: stream))")
}

test("b99 P0-2：输入诊断每 5 秒一行：各类已发/拒收计数、拒收原因、送达方式，不含内容") {
    var log = DesktopInputLog(now: 0)
    log.post("click"); log.post("move"); log.post("move"); log.refuse("key", "not_focused"); log.refuse("click", "covered_by_other_app")
    log.activation(nil); log.activation(true); log.activation(nil); log.activation(false)
    try require(log.line(delivery: "pid", now: 1_000_000) == nil, "not before 5 s")
    let line = log.line(delivery: "pid", now: 5_000_000) ?? ""
    try require(line == "desktop input (pid): posted click=1 move=2; refused click:covered_by_other_app=1 key:not_focused=1; activations 2 ok 1", line)
    try require(log.line(delivery: "pid", now: 20_000_000) == nil, "counts start again; nothing new, no line")
    // Through a session: a refused click says why (the fake Mac does not bring the window forward).
    let env = FakeEnvironment()
    let logLock = NSLock()
    nonisolated(unsafe) var lines: [String] = []
    let (service, phone) = watched(env)
    service.log = { line in logLock.withLock { lines.append(line) } }
    DesktopInputLog.interval = 0
    defer { DesktopInputLog.interval = 5_000_000 }
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("error", 2)?["code"] as? String == "input_target_lost", "refused")
    phone.send(["t": "text", "text": "secret words"])
    _ = phone.expect("error", 2)
    usleep(300_000)
    let all = logLock.withLock { lines }.filter { $0.hasPrefix("desktop input") }
    try require(all.contains { $0.contains("click:not_ready=1") } && all.contains { $0.contains("text:") }, "the refusals with reasons: \(all)")
    try require(!all.joined().contains("secret"), "never the text")
}

test("b99 P0-5：手机点按后几次回答 click_focus（键盘据此升降；应用不报焦点时按点击处判断）；focus 仍只报核实的焦点、变化才发") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.focus[42] = CGRect(x: 300, y: 500, width: 400, height: 30) }
    try require(phone.expect("focus", 2)?["rect"] != nil, "the field, on its own")
    // A click into it: click_focus says editable; focus unchanged, so no focus message.
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    var skipped: [(UInt8, Data)] = []
    let first = phone.expect("click_focus", 1, skipped: &skipped)
    try require(first?["editable"] as? Bool == true && first?["rect"] != nil, "editable: \(String(describing: first))")
    // A click that leaves text.
    env.lock.withLock { env.focus[42] = nil }
    phone.send(["t": "input", "kind": "click", "x": 0.1, "y": 0.1])
    var sawFocusGone = false, sawNotEditable = false
    let until = Date().addingTimeInterval(1.2)
    while Date() < until, let f = phone.next(0.3) {
        guard let o = Client.json(f) else { continue }
        if o["t"] as? String == "focus" { sawFocusGone = o["rect"] == nil }
        if o["t"] as? String == "click_focus", o["editable"] as? Bool == false { sawNotEditable = true }
    }
    try require(sawFocusGone && sawNotEditable, "focus went (verified, once) and click_focus says not editable: \(sawFocusGone) \(sawNotEditable)")
    try require(phone.expect("click_focus", 0.8) == nil && phone.expect("focus", 0.1) == nil, "quiet without a click")
    // An app that reports no focused element: the editable element under the click, in click_focus
    // only (focus keeps meaning the verified focused field).
    env.lock.withLock { env.textAt = CGRect(x: 120, y: 300, width: 200, height: 24) }
    phone.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.4])
    var hitFocus = false
    var hit: [String: Any]?
    let until2 = Date().addingTimeInterval(1.0)
    while Date() < until2, let f = phone.next(0.3) {
        guard let o = Client.json(f) else { continue }
        if o["t"] as? String == "focus" { hitFocus = true }
        if o["t"] as? String == "click_focus", hit == nil { hit = o }
    }
    try require(hit?["editable"] as? Bool == true && !hitFocus, "the hit-test fallback, click_focus only: \(String(describing: hit)) focus=\(hitFocus)")
    try require(DesktopSession.features.contains("click_focus"), "announced")
}

// MARK: Build 129

test("b129 整个桌面：点按后按点中的那个窗口回答 click_focus（display_id，不带 window_id）；密码框标 secure；没点中就不说可编辑") {
    let env = FakeEnvironment()
    env.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true)
    env.under = 42
    let (service, phone, _) = watching(env)
    _ = service
    phone.send(["t": "watch", "display_id": 1, "width": 2000, "height": 2000])
    var shown = false
    for _ in 0..<5 where !shown { shown = phone.expect("stream", 2)?["display_id"] as? Int == 1 }
    try require(shown, "the display is watched")
    guard let display = env.displays().first(where: { $0.id == 1 }) else { throw Failure("no display") }
    func at(_ x: Double, _ y: Double) -> (Double, Double) { ((x - display.frame.minX) / display.frame.width, (y - display.frame.minY) / display.frame.height) }
    // The field is at (110…410, 610…640) on the Mac.
    let on = at(200, 625)
    phone.send(["t": "input", "kind": "click", "x": on.0, "y": on.1, "seq": 1])
    let a = phone.expect("click_focus", 2)
    try require(a?["state"] as? String == "editable" && a?["editable"] as? Bool == true && a?["secure"] as? Bool == true && a?["seq"] as? Int == 1, "a password field: \(String(describing: a))")
    try require(a?["display_id"] as? Int == 1 && a?["window_id"] == nil, "named by its display (an older phone ignores it)")
    let r = a?["rect"] as? [Double] ?? []
    try require(r.count == 4 && abs(r[0] - at(110, 0).0) < 0.001 && abs(r[1] - at(0, 610).1) < 0.001, "the rect inside the display: \(r)")
    try require(phone.expect("click_focus", 1) == nil, "an editable answer is the click's last")
    // Elsewhere while that field keeps the focus: unknown, six times, never editable.
    let off = at(700, 200)
    phone.send(["t": "input", "kind": "click", "x": off.0, "y": off.1, "seq": 2])
    var states: [String] = []
    while let o = phone.expect("click_focus", 1) { states.append(o["state"] as? String ?? "-") }
    try require(!states.isEmpty && Set(states) == ["unknown"], "a click elsewhere: \(states)")
    // Nothing known under the click: unknown.
    env.lock.withLock { env.under = nil }
    phone.send(["t": "input", "kind": "click", "x": on.0, "y": on.1, "seq": 3])
    try require(phone.expect("click_focus", 2)?["state"] as? String == "unknown", "no window known there")
}

test("b129 附着在窗口上的密码面板算这个窗口的焦点；同一 App 的另一个窗口不算") {
    try require(DesktopWindows.holdsFocus([(42, "AXWindow"), (nil, "AXApplication")], 42), "the window itself")
    try require(DesktopWindows.holdsFocus([(77, "AXSheet"), (42, "AXWindow"), (nil, "AXApplication")], 42), "its sheet")
    try require(!DesktopWindows.holdsFocus([(77, "AXSheet"), (43, "AXWindow"), (nil, "AXApplication")], 42), "another window's sheet")
    try require(!DesktopWindows.holdsFocus([(43, "AXWindow"), (nil, "AXApplication")], 42), "a sibling window")
    try require(!DesktopWindows.holdsFocus([], 42), "nothing known")
    try require(DesktopWindows.attachedElsewhere([(77, "AXSheet"), (43, "AXWindow"), (nil, "AXApplication")], 77, 42), "another window's panel is refused outright")
    try require(!DesktopWindows.attachedElsewhere([(77, "AXSheet"), (nil, "AXApplication")], 77, 42), "a panel that names no window: the focused element decides")
}

test("b129 不抢前台的观看里，密码框的文字和按键改走系统事件；普通输入框照旧按进程投递") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env, 42, ["raise": false])
    _ = service
    phone.send(["t": "text", "text": "a", "id": 1])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "an ordinary field")
    env.lock.withLock { env.secureInput = true }   // secure entry on somewhere else: this window's field is no password field
    phone.send(["t": "text", "text": "b", "id": 2])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "still by process")
    env.lock.withLock { env.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true) }
    phone.send(["t": "text", "text": "c", "id": 3])
    let done = phone.expect("text_done", 2)
    try require(done?["ok"] as? Bool == true && done?["field"] as? String == "secure", "a password field: \(String(describing: done))")
    let ways = env.lock.withLock { env.deliveries }
    try require(ways == [.pid, .pid, .hid], "by process, by process, as a keyboard: \(ways)")
    // The password field is in another window of the app: this window's typing does not take the front.
    env.lock.withLock { env.recipient = [false, true]; env.recipientAsked = 0 }
    phone.send(["t": "text", "text": "d", "id": 4])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "typed")
    try require(env.lock.withLock { env.deliveries.last } == .pid, "by process still")
}

// MARK: Build 100

test("b100 item 6：已 ack 的手机未确认的视频不超过 512 KiB（至少一帧总能发出）；帧数窗口照旧") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    let client = Client(b)
    client.send(["t": "ack", "n": 0])
    usleep(100_000)
    // 200 KiB frames: two fit in 512 KiB; the third would pass it and waits for an ack.
    func big(_ i: Int) -> Data { DesktopWire.video(key: false, timestampMicros: UInt64(i), bitstream: Data([UInt8(i)]) + Data(count: 200 * 1024)) }
    var seen: [Int] = []
    for i in 1...3 {
        _ = c.offerVideo(big(i), key: false)
        while let f = client.next(0.4) { if f.type == 3 { seen.append(Int([UInt8](f.payload)[8])) } }
    }
    try require(seen == [1, 2], "two frames, never past 512 KiB in flight: \(seen)")
    client.send(["t": "ack", "n": 2])
    while let f = client.next(0.5) { if f.type == 3 { seen.append(Int([UInt8](f.payload)[8])) } }
    try require(seen == [1, 2, 3], "the waiting frame after the ack: \(seen)")
    // One frame larger than the cap still goes when nothing is in flight.
    client.send(["t": "ack", "n": 3])
    usleep(50_000)
    let huge = DesktopWire.video(key: true, timestampMicros: 9, bitstream: Data([9]) + Data(count: 700 * 1024))
    _ = c.offerVideo(huge, key: true)
    var got = false
    while let f = client.next(0.5) { if f.type == 3 { got = true } }
    try require(got, "a frame above the cap alone is written")
    let t = c.timings.take()
    try require((t[.queue]?.count ?? 0) >= 4 && (t[.ack]?.count ?? 0) >= 2, "queue and ack times sampled: \(t.mapValues(\.count))")
    c.close()
}

test("b100 item 4：每 5 秒一行各段延迟（p50/p90 毫秒），只有时间") {
    let t = DesktopTimings()
    for v in [1000, 2000, 3000, 4000, 100_000] as [UInt64] { t.add(.encode, v) }
    t.add(.ack, 40_000)
    let line = DesktopTimings.summary(t.take()) ?? ""
    try require(line == "encode 3.0/100.0, ack 40.0/40.0", "summary: \(line)")
    try require(DesktopTimings.summary(t.take()) == nil, "taken: empty")
}

test("b100 item 3：H.264 用低延迟码率控制（只设平均码率、无限 GOP、关 LTR）；HEVC 保留突发上限") {
    let h264 = try DesktopEncoder(width: 640, height: 360, fps: 60, bitrate: 2_000_000, preferHEVC: false)
    try require(h264.codec == .h264 && h264.lowLatency, "H.264 low latency")
    print("MEASURE encoder h264 refused: \(h264.refusedProperties)")
    try require(!h264.refusedProperties.contains { $0.hasPrefix("AverageBitRate") || $0.hasPrefix("MaxKeyFrameInterval") || $0.hasPrefix("RealTime") },
                "core properties taken: \(h264.refusedProperties)")
    if let hevc = try? DesktopEncoder(width: 640, height: 360, fps: 60, bitrate: 2_000_000, preferHEVC: true), hevc.codec == .hevc {
        try require(!hevc.lowLatency, "HEVC not low latency")
        print("MEASURE encoder hevc refused: \(hevc.refusedProperties)")
    }
    // Encode times: a moving picture, 60 frames per codec (this Mac's hardware).
    for preferHEVC in [false, true] {
        guard let enc = try? DesktopEncoder(width: 1920, height: 1080, fps: 60, bitrate: 8_000_000, preferHEVC: preferHEVC) else { continue }
        let lock = NSLock()
        var times: [UInt64] = []
        var keys = 0
        enc.onEncoded = { us, _ in lock.withLock { times.append(us) } }
        enc.onUnit = { _, key, _, _ in if key { lock.withLock { keys += 1 } } }
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        for i in 0..<60 {
            guard let pb else { break }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                memset(base, Int32(i * 4 % 255), CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * 540)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            while enc.inFlight > 0 { usleep(500) }
            enc.encode(pb, timestampMicros: UInt64(i) * 16_667)
            usleep(16_000)
        }
        while enc.inFlight > 0 { usleep(1000) }
        let sorted = lock.withLock { times.sorted() }
        let k = lock.withLock { keys }
        print(String(format: "MEASURE encode %@ 1920x1080: p50 %.1f ms p90 %.1f ms (%d frames, %d key)", enc.codec.name,
                     Double(sorted[sorted.count / 2]) / 1000, Double(sorted[sorted.count * 9 / 10]) / 1000, sorted.count, k))
        try require(sorted.count >= 50 && k == 1, "\(enc.codec.name): one key frame (infinite GOP), all encoded: \(sorted.count) \(k)")
        enc.invalidate()
    }
}

test("b101 P0-A：通知中心的全屏点击穿透窗口（层 21、不透明度 1、1920×1080）不算挡住；Dock、Stage Manager、菜单栏背景同样；真的覆盖层与小面板照算") {
    // The exact on-screen list of the owner's Mac (2026-12-08, layer > 0 and the window below),
    // front to back, ids and pids made up.
    let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    var list: [DesktopHitTest.Window] = []
    let menuX: [CGFloat] = [1261, 1295, 1333, 1396, 1434, 1466, 1504, 1542, 1575, 1613, 1657, 1695, 1727, 1769]
    let menuW: [CGFloat] = [34, 38, 63, 38, 32, 38, 38, 33, 38, 44, 38, 32, 42, 151]
    for (i, x) in menuX.enumerated() {
        list.append(.init(id: CGWindowID(100 + i), pid: 50, layer: 25, frame: CGRect(x: x, y: 0, width: menuW[i], height: 30), bundleID: "com.apple.controlcenter", ownerName: "控制中心"))
    }
    list.append(.init(id: 200, pid: 51, layer: 24, frame: CGRect(x: 0, y: 0, width: 1920, height: 30), ownerName: "Window Server"))
    list.append(.init(id: 201, pid: 52, layer: 21, frame: display, bundleID: "com.apple.notificationcenterui", ownerName: "通知中心"))
    list.append(.init(id: 202, pid: 53, layer: 20, frame: display, bundleID: "com.apple.dock", ownerName: "程序坞"))
    list.append(.init(id: 300, pid: 60, layer: 0, frame: CGRect(x: 0, y: 30, width: 1920, height: 1050), bundleID: nil, ownerName: "App"))
    for w in list.prefix(17) where w.layer == 21 { try require(w.frame == display, "the overlay is display-sized") }
    let centre = CGPoint(x: 960, y: 540)
    try require(DesktopHitTest.topmost(at: centre, in: list, displays: [display])?.id == 300, "the app's window takes the click, not Notification Center")
    try require(DesktopHitTest.topmost(at: CGPoint(x: 1300, y: 10), in: list, displays: [display])?.id == 101, "a menu bar item covers its spot")
    try require(DesktopHitTest.topmost(at: CGPoint(x: 100, y: 10), in: list, displays: [display]) == nil, "the menu bar backdrop takes no click; nothing below")
    // Codex b101 r1: the same shape with any other owner covers (refused rather than clicked into
    // an overlay); so does a Notification Center banner (small, clickable).
    var unknown = list; unknown[15] = .init(id: 201, pid: 52, layer: 21, frame: display, bundleID: "com.example.overlay", ownerName: "Overlay")
    try require(DesktopHitTest.topmost(at: centre, in: unknown, displays: [display])?.id == 201, "an unknown display-sized overlay covers")
    var real = list; real[15] = .init(id: 201, pid: 52, layer: 21, frame: display, bundleID: "com.apple.screencaptureui", ownerName: "Screenshot")
    try require(DesktopHitTest.topmost(at: centre, in: real, displays: [display])?.id == 201, "a real overlay covers")
    let banner = DesktopHitTest.Window(id: 210, pid: 52, layer: 23, frame: CGRect(x: 1500, y: 40, width: 380, height: 90), bundleID: "com.apple.notificationcenterui")
    try require(DesktopHitTest.topmost(at: CGPoint(x: 1600, y: 80), in: [banner] + list, displays: [display])?.id == 210, "a notification banner covers")
    // Codex b101 r2: a small Dock window (its icons) and a panel above level 105 cover too.
    let dockBar = DesktopHitTest.Window(id: 211, pid: 53, layer: 20, frame: CGRect(x: 600, y: 1000, width: 700, height: 80), bundleID: "com.apple.dock")
    try require(DesktopHitTest.topmost(at: CGPoint(x: 900, y: 1040), in: [dockBar] + list, displays: [display])?.id == 211, "the Dock's icons cover")
    let high = DesktopHitTest.Window(id: 212, pid: 63, layer: 1000, frame: CGRect(x: 900, y: 500, width: 200, height: 100), bundleID: "com.example.panel")
    try require(DesktopHitTest.topmost(at: centre, in: [high] + list, displays: [display])?.id == 212, "a window above level 105 covers")
    // Smaller windows above the normal level (a popover, a panel) still count; transparent ones do not.
    let popover = DesktopHitTest.Window(id: 400, pid: 61, layer: 101, frame: CGRect(x: 900, y: 500, width: 200, height: 100), bundleID: "com.example.other")
    try require(DesktopHitTest.topmost(at: centre, in: [popover] + list, displays: [display])?.id == 400, "a popover of another app covers")
    let clear = DesktopHitTest.Window(id: 401, pid: 61, layer: 3, alpha: 0, frame: CGRect(x: 900, y: 500, width: 200, height: 100), bundleID: "com.example.other")
    try require(DesktopHitTest.topmost(at: centre, in: [clear] + list, displays: [display])?.id == 300, "a transparent window does not")
    // The decision of ensureFront with it: the watched window receives the click.
    let w = DesktopWindows.Info(id: 300, pid: 60, app: "App", bundleID: nil, title: nil, frame: list.last!.frame, onScreen: true)
    let top = DesktopHitTest.topmost(at: centre, in: list, displays: [display]).map { ($0.id, $0.pid, $0.layer) }
    try require(DesktopWindows.receives(w, frontPID: 60, top: top, chain: { [] }, focused: { nil }), "ready: the click is posted")
    // A second display: Notification Center's overlay spanning only it is click-through there too.
    let right = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
    let wide = [DesktopHitTest.Window(id: 500, pid: 52, layer: 21, frame: right, bundleID: "com.apple.notificationcenterui"),
                DesktopHitTest.Window(id: 501, pid: 62, layer: 0, frame: CGRect(x: 2000, y: 100, width: 800, height: 600))]
    try require(DesktopHitTest.topmost(at: CGPoint(x: 2100, y: 200), in: wide, displays: [display, right])?.id == 501, "second display")
    // Live, on this Mac: WindowServer's hit test answers, and never with a click-through overlay.
    if let hit = DesktopHitTest.windowServer(at: centre) {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], hit) as? [[String: Any]])?.first
        let owner = (info?[kCGWindowOwnerPID as String] as? NSNumber).flatMap { NSRunningApplication(processIdentifier: $0.int32Value)?.bundleIdentifier }
        print("MEASURE windowServer hit at the centre: layer \((info?[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -999)")
        try require(owner.map { !DesktopHitTest.clickThroughOwners.contains($0) } ?? true, "the live hit is not a click-through overlay")
    } else { print("MEASURE windowServer hit test unavailable (locked, or no display): list rules only") }
    if let top = DesktopWindows.topmost(at: centre) {
        let owner = NSRunningApplication(processIdentifier: top.pid)?.bundleIdentifier
        try require(owner != "com.apple.notificationcenterui", "live topmost is never Notification Center's overlay")
    }
}

test("b101 P0-C：会话队列忙时积下的输入超过 3 秒即作废（松开除外，按键不卡住）；流结束后不再处理；慢处理与卡住都记一行类型与时长") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    let old = DesktopSession.staleInputMicros
    DesktopSession.staleInputMicros = 400_000
    defer { DesktopSession.staleInputMicros = old }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    usleep(100_000)
    // A press that takes 1.2 s to prepare holds the queue; what comes meanwhile waits.
    env.lock.withLock { env.posted = []; env.prepareDelay = 1200 }
    phone.send(["t": "input", "kind": "down", "x": 0.5, "y": 0.5, "button": "left"])
    usleep(50_000)
    env.lock.withLock { env.prepareDelay = 0 }
    phone.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.2, "button": "left"])
    phone.send(["t": "input", "kind": "drag", "x": 0.3, "y": 0.3, "button": "left"])
    phone.send(["t": "input", "kind": "up", "x": 0.3, "y": 0.3, "button": "left"])
    usleep(1_800_000)
    let posted = env.lock.withLock { env.posted.map { "\($0.0)" } }
    try require(!posted.contains(where: { $0.hasPrefix("click") }) && !posted.contains(where: { $0.hasPrefix("drag") }), "stale click and drag dropped: \(posted)")
    try require(posted.first?.hasPrefix("down") == true && posted.last?.hasPrefix("up") == true, "the press and its release went: \(posted)")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: slow input:down ") } }, "the slow handler is logged: \(lines.withLock { log })")
    // Busy for more than 5 s: the watchdog says so while it lasts; a close meanwhile is logged,
    // and nothing queued behind it is posted after the stream ended.
    env.lock.withLock { env.posted = []; env.prepareDelay = 7500; env.prepareCalls = 0 }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "button": "left"])
    let started = Date()
    while env.lock.withLock({ env.prepareCalls }) == 0, Date().timeIntervalSince(started) < 2 { usleep(10_000) }
    env.lock.withLock { env.prepareDelay = 0 }
    phone.send(["t": "input", "kind": "click", "x": 0.6, "y": 0.6, "button": "left"])
    usleep(7_000_000)
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: session busy input:click ") } }, "busy watchdog: \(lines.withLock { log.suffix(3) })")
    connection.close()
    usleep(800_000)
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: stream ended while the session handles input:click") } }, "close while busy logged")
    let after = env.lock.withLock { env.posted.count }
    try require(after <= 1, "only the click already being prepared, nothing queued after it: \(after)")
    // (Build 108: the press timing line is milliseconds only; the coordinates are what must not appear.)
    let text = lines.withLock { log.filter { !$0.hasPrefix("desktop: input ms") }.joined(separator: "\n") }
    try require(!text.contains("0.6") && !text.contains("0.5,"), "types and times only")
}

test("b101 P0-B：手机的 diag 只记各类允许的字段、数字与短代码；别的字段、自由文本、嵌套一律丢掉") {
    let line = DesktopSession.diagLine(["t": "diag", "kind": "crash", "exception": "NSInvalidArgumentException", "frames": ["0x1a2b", "0x3c4d"],
                                        "reason": "my secret text", "title": "Inbox", "image_uuid": "AB-12", "signal": 6,
                                        "crumbs": ["desk_watch", ["nested": 1]], "termination": "Namespace SIGNAL, Code 11"]) ?? ""
    try require(line.hasPrefix("diag crash ") && line.contains("exception=NSInvalidArgumentException") && line.contains("frames=0x1a2b,0x3c4d")
                && line.contains("signal=6") && line.contains("crumbs=desk_watch") && line.contains("termination=NamespaceSIGNAL,Code11") == false
                && line.contains("termination=NamespaceSIGNALCode11"), "kept: \(line)")
    try require(!line.contains("secret") && !line.contains("Inbox") && !line.contains("nested"), "dropped: \(line)")
    try require(DesktopSession.diagLine(["t": "diag", "kind": "screen", "x": 1]) == nil, "unknown kind")
    let media = DesktopSession.diagLine(["t": "diag", "kind": "media", "stalls": 2, "shown_ms": [120, 340], "age_s": 5, "nan": Double.nan]) ?? ""
    try require(media == "diag media shown_ms=120,340 stalls=2", "media: \(media)")
    // Codex b101 r2: a counter that is a string is dropped.
    let words = DesktopSession.diagLine(["t": "diag", "kind": "media", "stalls": "private meeting notes", "shown_ms": [1, "x"]]) ?? ""
    try require(words == "diag media ", "string counters dropped: \(words)")
}

test("桌面编码预热：真实缩略图触发，锁屏、空请求和观看中不抢占，立即观看仍收到首帧") {
    for mode in ["locked", "direct", "picker", "immediate"] {
        let env = FakeEnvironment(), primer = DesktopEncoderPrimer()
        if mode == "locked" { env.mac = lockedState }
        let service = DesktopService(socketPath: scratch() + "/desktop.sock", environment: env)
        service.encoderPrimer = primer
        let hung = DispatchSemaphore(value: 0), warmed = DispatchSemaphore(value: 0)
        service.log = { line in
            if line.contains("encoder hung") { hung.signal() }
            if line.contains("warmup ready") { warmed.signal() }
        }
        let (a, b) = socketPair()
        let c = DesktopConnection(fd: a)
        service.adopt(c); c.start()
        let phone = Client(b)
        defer { service.stop() }
        phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
        try require(phone.expect("ready") != nil, "ready")
        phone.send(["t": "thumbs", "ids": []])
        phone.send(["t": "ping", "n": 7])
        try require(phone.expect("pong") != nil && !primer.hasStarted, "空缩略图触发")
        if mode != "direct" { phone.send(["t": "thumbs", "ids": [42]]) }
        if mode == "locked" {
            phone.send(["t": "ping", "n": 8])
            try require(phone.expect("pong") != nil && !primer.hasStarted, "锁屏时预热")
            continue
        }
        if mode == "picker" {
            try require(phone.expect("thumb") != nil && warmed.wait(timeout: .now() + 5) == .success, "没有真正完成预热")
            try require(primer.hasStarted && !primer.watchingStarted, "未观看却登记了观看")
        }
        let begin = desktopHostMicros()
        phone.send(["t": "watch", "window_id": 42])
        try require(phone.expect("stream") != nil && phone.video(3)?.key == true && primer.watchingStarted, "没有可解码的首帧 \(mode)")
        print("primer \(mode) first key \((desktopHostMicros() &- begin) / 1000) ms")
        try require(hung.wait(timeout: .now()) == .timedOut, "预热与首帧争用超时")
        if mode == "direct" {
            phone.send(["t": "thumbs", "ids": [42]])
            try require(phone.expect("thumb") != nil && !primer.hasStarted, "首帧后仍预热")
        }
    }
}

test("桌面编码预热：并发只做一次，启动观看不等慢预热，直接观看后不再启动") {
    let primer = DesktopEncoderPrimer(), entered = DispatchSemaphore(value: 0)
    let leave = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
    let extra = DispatchSemaphore(value: 0)
    defer { leave.signal() }
    primer.prepare {
        entered.signal()
        _ = leave.wait(timeout: .now() + 3)
        finished.signal()
    }
    try require(entered.wait(timeout: .now() + 2) == .success, "没有启动")
    DispatchQueue.concurrentPerform(iterations: 24) { _ in primer.prepare { extra.signal() } }
    primer.beganWatch()
    try require(finished.wait(timeout: .now()) == .timedOut, "观看被慢预热堵住")
    leave.signal()
    try require(finished.wait(timeout: .now() + 1) == .success, "没有退出")
    primer.prepare { extra.signal() }
    let direct = DesktopEncoderPrimer()
    direct.beganWatch()
    direct.prepare { extra.signal() }
    try require(extra.wait(timeout: .now() + 0.2) == .timedOut, "重复预热")
}

test("桌面编码初始化：HEVC 创建卡住仍能控制，切换 H.264，迟到的同一代结果不能替代现有画面") {
    let old = (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC)
    DesktopSession.encoderHangMicros = 700_000; DesktopEncoder.avoidHEVC = false
    let entered = DispatchSemaphore(value: 0), wait = DispatchSemaphore(value: 0)
    let starts = DesktopEncoderStarts { hevc in
        if hevc { entered.signal(); _ = wait.wait(timeout: .now() + 6) }
    }
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    service.encoderStarts = starts
    defer {
        wait.signal()
        service.stop()
        (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC) = old
    }
    phone.send(["t": "hello", "v": 1, "codecs": ["hevc", "h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42, "req": 19, "width": 960, "height": 1080])
    try require(entered.wait(timeout: .now() + 2) == .success, "未进入 HEVC 创建")
    phone.send(["t": "ping", "n": 27])
    try require(phone.expect("pong", 0.45) != nil, "控制队列被阻塞")
    let stream = phone.expect("stream", 2)
    try require(stream?["codec"] as? String == "h264" && stream?["req"] as? Int == 19 &&
                DesktopEncoder.avoidHEVC && phone.video(2)?.key == true, "未降级或没有新画面")
    wait.signal()
    for _ in 0..<200 where starts.occupied != 0 { usleep(10_000) }
    try require(starts.occupied == 0 && phone.expect("stream", 0.25) == nil, "迟到的第一次创建重新发了 stream")
}

test("桌面编码初始化：快速换窗、停止、锁屏与撤销，未完成的创建不能重新开图") {
    for mode in ["switch", "stop", "lock", "revoke", "close"] {
        let env = FakeEnvironment()
        let (service, connection, phone) = session3(env)
        let entered = DispatchSemaphore(value: 0), wait = DispatchSemaphore(value: 0)
        let published = DispatchSemaphore(value: 0)
        service.log = { if $0.hasPrefix("desktop: encoder h") { published.signal() } }
        let first = DispatchSemaphore(value: 0)
        first.signal() // a one-shot marker, not a held resource
        let starts = DesktopEncoderStarts { _ in
            if first.wait(timeout: .now()) == .success { entered.signal(); _ = wait.wait(timeout: .now() + 5) }
        }
        service.encoderStarts = starts
        defer { wait.signal(); connection.close(); service.stop() }
        phone.send(["t": "watch", "window_id": 42, "req": 21])
        try require(entered.wait(timeout: .now() + 2) == .success, "创建未开始")
        switch mode {
        case "revoke": service.disconnectAll()
        case "close": connection.close()
        case "switch":
            phone.send(["t": "watch", "window_id": 50, "req": 22])
            let stream = phone.expect("stream", 1.5)
            try require(stream?["window_id"] as? Int == 50 && stream?["req"] as? Int == 22 && phone.video(2)?.key == true, "切换时等旧编码器")
        case "lock":
            env.lock.withLock { env.mac = lockedState }
            service.macStateChanged(lockedState)
            try require(phone.expect("mac_state", 0.5)?["locked"] as? Bool == true, "没有及时锁屏")
        default:
            phone.send(["t": "unwatch"]); phone.send(["t": "ping", "n": 28])
            try require(phone.expect("pong", 0.5) != nil, "停止未及时处理")
        }
        wait.signal()
        for _ in 0..<200 where starts.occupied != 0 { usleep(10_000) }
        try require(starts.occupied == 0, "创建槽未释放")
        var skipped: [(UInt8, Data)] = []
        try require(phone.expect("stream", 0.25, skipped: &skipped) == nil, "旧画面回来 \(mode)")
        if mode != "switch" {
            try require(service.terminalActivity.watchCount == 0 && published.wait(timeout: .now()) == .timedOut,
                        "撤销后仍建立编码或持有活动 \(mode)")
            try require(!skipped.contains { $0.0 == DesktopWire.video || $0.0 == DesktopWire.parameterSets }, "停止后有视频 \(mode)")
        }
    }
}

test("桌面编码初始化：连续换窗不堆积任务，资源用尽有明确失败，释放后仍可再次观看") {
    let old = (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs, DesktopEncoder.avoidHEVC)
    DesktopSession.encoderHangMicros = 350_000; DesktopSession.maxEncoderHangs = 1; DesktopEncoder.avoidHEVC = false
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env, codecs: ["hevc", "h264"])
    let entered = DispatchSemaphore(value: 0), wait = DispatchSemaphore(value: 0)
    let starts = DesktopEncoderStarts(capacity: 1) { _ in entered.signal(); _ = wait.wait(timeout: .now() + 7) }
    service.encoderStarts = starts
    defer {
        wait.signal()
        connection.close(); service.stop()
        (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs, DesktopEncoder.avoidHEVC) = old
    }
    DesktopEncoder.avoidHEVC = true
    phone.send(["t": "watch", "window_id": 42])
    try require(entered.wait(timeout: .now() + 2) == .success, "未占用资源")
    DesktopEncoder.avoidHEVC = false
    for i in 1...15 { phone.send(["t": "watch", "window_id": i.isMultiple(of: 2) ? 42 : 50, "req": i]) }
    try require(phone.expect("error", 3)?["code"] as? String == "encoder_failed", "没有返回具体错误")
    try require(starts.occupied == 1 && entered.wait(timeout: .now()) == .timedOut && !DesktopEncoder.avoidHEVC, "资源超额或错误降级")
    wait.signal()
    for _ in 0..<200 where starts.occupied != 0 { usleep(10_000) }
    try require(starts.occupied == 0 && entered.wait(timeout: .now() + 0.15) == .timedOut, "旧观看排队")
    DesktopSession.encoderHangMicros = old.0
    wait.signal()
    phone.send(["t": "watch", "window_id": 42, "req": 150])
    try require(phone.expect("stream", 2)?["req"] as? Int == 150 && phone.video(2)?.key == true, "资源恢复后无法重新观看")
}

test("桌面编码初始化：快速切换不能耗尽 HEVC 以外的恢复名额，超时跟随实际创建") {
    let old = (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC)
    DesktopSession.encoderHangMicros = 1_200_000; DesktopEncoder.avoidHEVC = false
    let env = FakeEnvironment()
    let (service, c, phone) = session3(env, codecs: ["hevc", "h264"])
    let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
    let starts = DesktopEncoderStarts(capacity: 3) { hevc in
        if hevc { entered.signal(); _ = gate.wait(timeout: .now() + 8) }
    }
    service.encoderStarts = starts
    defer {
        gate.signal(); gate.signal()
        c.close(); service.stop()
        (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC) = old
    }
    for i in 0...1 {
        phone.send(["t": "watch", "window_id": i == 0 ? 42 : 50, "req": 300 + i])
        try require(entered.wait(timeout: .now() + 1) == .success, "未开始第 \(i+1) 个 HEVC 创建")
    }
    try require(!DesktopEncoder.avoidHEVC && starts.occupied == 2, "第一次创建尚未超时")
    for i in 2...10 { phone.send(["t": "watch", "window_id": i.isMultiple(of: 2) ? 42 : 50, "req": 300 + i]) }
    var stream: [String: Any]?
    let end = Date().addingTimeInterval(3)
    repeat {
        stream = phone.expect("stream", 1)
    } while stream?["req"] as? Int != 310 && Date() < end
    try require(stream?["req"] as? Int == 310 && stream?["codec"] as? String == "h264" && phone.video(2)?.key == true,
                "没有保留 H.264 恢复名额")
    for _ in 0..<220 where !DesktopEncoder.avoidHEVC { usleep(10_000) }
    try require(DesktopEncoder.avoidHEVC && starts.occupied == 2 && entered.wait(timeout: .now()) == .timedOut, "换窗后未判定旧创建超时")
    gate.signal(); gate.signal()
    for _ in 0..<200 where starts.occupied != 0 { usleep(10_000) }
    try require(starts.occupied == 0 && phone.expect("stream", 0.25) == nil, "旧编码器覆盖新窗口")
}

test("桌面编码初始化：排队和创建分开计时，终端转忙时第一份 stream 已限速") {
    let old = (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC)
    DesktopSession.encoderHangMicros = 1_000_000; DesktopEncoder.avoidHEVC = true
    let env = FakeEnvironment()
    let (service, c, phone) = session3(env, codecs: ["hevc", "h264"])
    let entered = DispatchSemaphore(value: 0), wait = DispatchSemaphore(value: 0)
    let hevcIn = DispatchSemaphore(value: 0)
    let timedOut = DispatchSemaphore(value: 0)
    service.log = { if $0.contains("encoder start timed out") { timedOut.signal() } }
    let starts = DesktopEncoderStarts(capacity: 1) { hevc in
        if hevc { hevcIn.signal() } else { entered.signal() }
        _ = wait.wait(timeout: .now() + 5)
    }
    service.encoderStarts = starts
    service.terminalActivity.override = false
    defer {
        wait.signal(); wait.signal()
        c.close(); service.stop()
        (DesktopSession.encoderHangMicros, DesktopEncoder.avoidHEVC) = old
    }
    phone.send(["t": "watch", "window_id": 42])
    try require(entered.wait(timeout: .now() + 2) == .success, "H.264 没占用名额")
    DesktopEncoder.avoidHEVC = false
    phone.send(["t": "watch", "window_id": 50, "fps": 60, "bitrate": 6_000_000, "req": 332])
    usleep(700_000); wait.signal()
    try require(hevcIn.wait(timeout: .now() + 0.6) == .success, "等待名额后未尝试 HEVC")
    service.terminalActivity.override = true
    usleep(500_000)
    try require(!DesktopEncoder.avoidHEVC && timedOut.wait(timeout: .now()) == .timedOut, "不能把排队时间算作创建超时")
    wait.signal()
    let stream = phone.expect("stream", 2)
    try require(stream?["req"] as? Int == 332 && stream?["fps"] as? Int == 15 &&
                stream?["bitrate"] as? Int == 2_000_000 && c.paceBitsPerSecond == 2_000_000 &&
                !DesktopEncoder.avoidHEVC && phone.video(2)?.key == true, "转忙后限速或过早降级有误")
}

test("桌面编码初始化：同一窗口的慢创建先于重试完成时只发布一次") {
    let old = DesktopSession.encoderHangMicros; DesktopSession.encoderHangMicros = 400_000
    let env = FakeEnvironment()
    let (service, c, phone) = session3(env)
    let entered = DispatchSemaphore(value: 0), first = DispatchSemaphore(value: 0), later = DispatchSemaphore(value: 0)
    let once = DispatchSemaphore(value: 0); once.signal()
    let starts = DesktopEncoderStarts { _ in
        let gate = once.wait(timeout: .now()) == .success ? first : later
        entered.signal(); _ = gate.wait(timeout: .now() + 5)
    }
    service.encoderStarts = starts
    defer {
        first.signal()
        for _ in 0..<4 { later.signal() }
        c.close(); service.stop(); DesktopSession.encoderHangMicros = old
    }
    phone.send(["t": "watch", "window_id": 42, "req": 333])
    try require(entered.wait(timeout: .now() + 2) == .success && entered.wait(timeout: .now() + 1) == .success, "重试没有发生")
    first.signal()
    try require(phone.expect("stream", 1)?["req"] as? Int == 333 && phone.video(2)?.key == true, "丢掉同一窗口的首次成功")
    for _ in 0..<4 { later.signal() }
    for _ in 0..<200 where starts.occupied != 0 { usleep(10_000) }
    try require(starts.occupied == 0 && phone.expect("stream", 0.2) == nil, "重复发布")
}

test("桌面编码初始化：重试创建先失败仍可采用旧尝试的成功结果") {
    let old = DesktopSession.encoderHangMicros; DesktopSession.encoderHangMicros = 400_000
    let (service, c, phone) = session3(FakeEnvironment())
    let wait = DispatchSemaphore(value: 0), failed = DispatchSemaphore(value: 0)
    let once = DispatchSemaphore(value: 0); once.signal()
    let starts = DesktopEncoderStarts { _ in
        if once.wait(timeout: .now()) == .success { _ = wait.wait(timeout: .now() + 5) }
        else { failed.signal(); throw Failure("simulated driver refusal") }
    }
    service.encoderStarts = starts
    defer { wait.signal(); c.close(); service.stop(); DesktopSession.encoderHangMicros = old }
    phone.send(["t": "watch", "window_id": 42, "req": 334])
    try require(failed.wait(timeout: .now() + 2) == .success, "没有重试")
    var skipped: [(UInt8, Data)] = []
    phone.send(["t": "ping", "n": 42])
    try require(phone.expect("pong", 0.35, skipped: &skipped) != nil &&
                !skipped.contains { Client.json($0)?["code"] as? String == "encoder_failed" }, "重试失败却提前终止")
    wait.signal()
    try require(phone.expect("stream", 1)?["req"] as? Int == 334 && phone.video(2)?.key == true, "没有采用仍有效的首次成功")
}

test("桌面编码初始化：等待和驱动超时交错仍有总时限，失败只报一次，迟到不复活") {
    let old = (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs)
    DesktopSession.encoderHangMicros = 1_100_000
    DesktopSession.maxEncoderHangs = 9  // exercise the absolute bound independently
    let (service, c, phone) = session3(FakeEnvironment())
    let gate = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
    service.encoderStarts = DesktopEncoderStarts(capacity: 1) { _ in
        entered.signal()
        _ = gate.wait(timeout: .now() + 8)
    }
    defer {
        gate.signal()
        c.close(); service.stop()
        (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs) = old
    }
    phone.send(["t": "watch", "window_id": 42])
    try require(entered.wait(timeout: .now() + 2) == .success, "first attempt did not start")
    let start = Date()
    try require(phone.expect("error", 5.6)?["code"] as? String == "encoder_failed" && Date().timeIntervalSince(start) > 4,
                "pool contention cannot extend the total creation deadline")
    gate.signal()
    for _ in 0..<150 where service.encoderStarts.occupied != 0 { usleep(10_000) }
    try require(service.encoderStarts.occupied == 0, "slot not released")
    var extra: [(UInt8, Data)] = []
    let late = phone.expect("stream", 0.4, skipped: &extra)
    try require(late == nil && !extra.contains { row in
        guard let message = try? JSONSerialization.jsonObject(with: row.1) as? [String: Any] else { return false }
        return message["t"] as? String == "error"
    }, "one failure, no late stream")
}

test("桌面编码初始化：跨会话默认上限 6/2，纯 HEVC 等待耗尽会明确报错") {
    let old = (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs, DesktopEncoder.avoidHEVC)
    DesktopSession.encoderHangMicros = 3_000_000; DesktopSession.maxEncoderHangs = 0; DesktopEncoder.avoidHEVC = false
    let started = DispatchSemaphore(value: 0), hevcIn = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
    let starts = DesktopEncoderStarts { hevc in
        if hevc { hevcIn.signal() }
        started.signal()
        _ = gate.wait(timeout: .now() + 8)
    }
    var clients: [(DesktopService, DesktopConnection, Client)] = []
    defer {
        for _ in 0..<6 { gate.signal() }
        for (service, c, _) in clients { c.close(); service.stop() }
        for _ in 0..<150 where starts.occupied != 0 { usleep(10_000) }
        (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs, DesktopEncoder.avoidHEVC) = old
    }
    func watch(_ codecs: [String]) -> Client {
        let client = session3(FakeEnvironment(), codecs: codecs)
        clients.append(client)
        client.0.encoderStarts = starts
        client.2.send(["t": "watch", "window_id": 42])
        return client.2
    }
    for _ in 0..<2 {
        _ = watch(["hevc", "h264"])
        try require(started.wait(timeout: .now() + 1) == .success && hevcIn.wait(timeout: .now()) == .success, "HEVC 启动名额")
    }
    DesktopSession.encoderHangMicros = 300_000
    try require(watch(["hevc"]).expect("error", 1)?["code"] as? String == "encoder_failed" && starts.occupied == 2,
                "仅支持 HEVC 时错误降到 H.264 或未报告失败")
    DesktopSession.encoderHangMicros = 3_000_000
    for _ in 0..<4 {
        _ = watch(["hevc", "h264"])
        try require(started.wait(timeout: .now() + 1) == .success, "H.264 启动名额")
    }
    DesktopSession.encoderHangMicros = 300_000
    try require(watch(["h264"]).expect("error", 1)?["code"] as? String == "encoder_failed" && starts.occupied == 6 &&
                hevcIn.wait(timeout: .now()) == .timedOut && started.wait(timeout: .now()) == .timedOut, "总名额超限")
}

test("b102 P0-2：编码器卡住（硬件 HEVC 在机主 Mac 上卡过 120 秒）不再占住会话队列；2 秒内换一个新编码器重发画面") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    let old = DesktopSession.encoderHangMicros
    DesktopSession.encoderHangMicros = 800_000
    defer { DesktopSession.encoderHangMicros = old; DesktopEncoder.testHang = nil }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(phone.video(3) != nil, "the first picture")
    // The next picture hangs in the encoder for 6 s (on the encoder's own queue).
    DesktopEncoder.testHang = (.h264, 1, 6)
    let source = env.lock.withLock { env.sources.last! }
    source.emit(shade: 0x30)
    usleep(200_000)
    // The session still answers at once while the encoder hangs.
    let asked = Date()
    phone.send(["t": "list"])
    try require(phone.expect("windows", 1) != nil, "the session answers during the hang")
    try require(Date().timeIntervalSince(asked) < 0.5, "at once: \(Date().timeIntervalSince(asked))")
    // Replaced: a new `stream` and a key frame, well before the hang ends.
    let began = Date()
    try require(phone.expect("stream", 3) != nil, "a new stream after the hang was seen")
    source.emit(shade: 0x40)
    try require(phone.video(2)?.key == true, "a key frame from the new encoder")
    try require(Date().timeIntervalSince(began) < 2.5, "within the bound: \(Date().timeIntervalSince(began))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: encoder hung (h264 ") } }, "logged: \(lines.withLock { log.suffix(4) })")
    connection.close()
}

test("b102 e2e switch-hang：编码器卡住的次数按手机的每次观看算，前几个窗口卡过不让下一个窗口直接结束") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    let old = (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs)
    DesktopSession.encoderHangMicros = 600_000; DesktopSession.maxEncoderHangs = 1
    defer { (DesktopSession.encoderHangMicros, DesktopSession.maxEncoderHangs) = old; DesktopEncoder.testHang = nil }
    for (k, id) in [42, 50].enumerated() {
        phone.send(["t": "watch", "window_id": id, "width": 1179, "height": 2556]); _ = phone.expect("stream")
        try require(phone.video(3) != nil, "window \(k): the first picture")
        DesktopEncoder.testHang = (nil, 1, 4)
        let source = env.lock.withLock { env.sources.last! }
        source.emit(shade: 0x30)
        let next = phone.expect("stream", 3)
        try require(next != nil, "window \(k): replaced after its hang, not ended (\(String(describing: phone.expect("error", 0.2))))")
        try require(lines.withLock { log.filter { $0.hasPrefix("desktop: encoder hung") }.count } == k + 1, "window \(k): one more hang logged")
        try require(!lines.withLock { log.contains { $0.contains("the watch ends") } }, "window \(k): the watch goes on")
    }
    connection.close()
}

test("b102 Codex r1 #1：精修的帧出来后、收尾卡住，也算编码器卡住并换新的") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    let old = DesktopSession.encoderHangMicros
    DesktopSession.encoderHangMicros = 800_000
    DesktopEncoder.testRefineHang = 6
    defer { DesktopSession.encoderHangMicros = old; DesktopEncoder.testRefineHang = nil }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "quality": "balanced"]); _ = phone.expect("stream")
    // The still picture is refined after 0.4 s; its completion hangs.
    var restreamed = false
    let began = Date()
    while Date().timeIntervalSince(began) < 4 { if phone.expect("stream", 0.5) != nil { restreamed = true; break } }
    try require(restreamed, "a new stream after the refinement hung: \(lines.withLock { log.suffix(4) })")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: encoder hung (") } }, "logged")
    let source = env.lock.withLock { env.sources.last! }
    source.emit(shade: 0x50)
    try require(phone.video(2) != nil, "pictures flow from the new encoder")
    connection.close()
}

test("b102 P0-2：上一个观看的停止卡 5 秒，下一个窗口的画面不等它；当前抓屏的更改卡住时开新的抓屏") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    env.lock.withLock { env.stopDelay = 5000 }
    phone.send(["t": "unwatch"])
    usleep(100_000)
    let asked = Date()
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    let stream = phone.expect("stream", 3)
    try require((stream?["window_id"] as? NSNumber)?.intValue == 50, "the next window's stream: \(String(describing: stream))")
    try require(Date().timeIntervalSince(asked) < 1.0, "not behind the stuck stop: \(Date().timeIntervalSince(asked))")
    try require(phone.video(2) != nil, "and its picture")
    env.lock.withLock { env.stopDelay = 0 }
    // A retarget of the live capture that hangs: the next watch after 1.5 s gets a new capture.
    env.lock.withLock { env.retargetDelay[42] = 6000 }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    usleep(1_700_000)
    let again = Date()
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    var got: [String: Any]?
    while Date().timeIntervalSince(again) < 3, let s = phone.expect("stream", 3) { if (s["window_id"] as? NSNumber)?.intValue == 50 { got = s; break } }
    try require(got != nil && Date().timeIntervalSince(again) < 1.5, "a new capture for the next watch: \(Date().timeIntervalSince(again))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: capture change stuck ") } }, "logged")
    connection.close()
}

test("b102 Codex r2 #1：空闲抓屏上的换目标卡住，同一次观看 1.5 秒后换新抓屏（不等下一个 watch）") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(phone.video(2) != nil, "the first picture")
    env.lock.withLock { env.retargetDelay[50] = 6000 }
    let asked = Date()
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    var got: [String: Any]?
    while Date().timeIntervalSince(asked) < 3.5, let st = phone.expect("stream", 3.5) { if (st["window_id"] as? NSNumber)?.intValue == 50 { got = st; break } }
    try require(got != nil && Date().timeIntervalSince(asked) < 2.5, "the watch got a new capture: \(Date().timeIntervalSince(asked))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: capture change stuck ") } }, "logged")
    env.lock.withLock { env.retargetDelay[50] = nil }
    connection.close()
}

test("b102 旅程 J4：抓屏启动失败一次，300 毫秒后换新抓屏再试，画面照出；连续失败才报 capture_failed") {
    let env = FakeEnvironment()
    env.canRetarget = false
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    env.lock.withLock { env.startFailures = 1 }
    let asked = Date()
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.expect("stream", 3) != nil && phone.video(2) != nil, "the picture after one more try")
    try require(Date().timeIntervalSince(asked) < 1.5, "quickly: \(Date().timeIntervalSince(asked))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: capture start failed (-3802); one more try") } }, "logged")
    env.lock.withLock { env.startFailures = 2 }
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    let err = phone.expect("error", 3)
    try require(err?["code"] as? String == "capture_failed", "two failures in a row: \(String(describing: err))")
    connection.close()
}

test("b102 P0-2：会话队列被消息以外的工作卡住，也从别的队列记一行（卡在什么上、多久）") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    let old = DesktopSession.stallSeconds
    DesktopSession.stallSeconds = 1
    defer { DesktopSession.stallSeconds = old }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    // The watchdog queues its heartbeat on its first 1 s tick after the stall begins (≤ ~1.1 s),
    // counts whole seconds from then, and looks once a second: the line comes up to
    // stallSeconds + ~2.1 s after the stall begins. The stall (4 s against stallSeconds 2) used
    // to end inside that window on a loaded Mac (1 in 3 alone during release gates); now 5 s
    // against 1 s (line ≤ ~3.2 s), and the test looks for it until the stall ends.
    let stallMicros: UInt64 = 5_000_000
    env.lock.withLock { env.cursorDelay = Int(stallMicros / 1000) }
    let start = DispatchTime.now().uptimeNanoseconds
    func elapsed() -> UInt64 { (DispatchTime.now().uptimeNanoseconds - start) / 1000 }
    func named() -> Bool { lines.withLock { log.contains { $0.hasPrefix("desktop: session busy cursor ") } } }
    while !named() && elapsed() < stallMicros { usleep(50_000) }
    try require(named(), "the stall named: \(lines.withLock { log.suffix(4) })")
    // Close once the stalled tick is over, as before.
    if elapsed() < stallMicros + 300_000 { usleep(UInt32(stallMicros + 300_000 - elapsed())) }
    connection.close()
}

test("b102 P0-3：在途帧数随往返时间 × 帧率增长（不低于 4、不高于 30），字节上限不变") {
    try require(DesktopConnection.inFlightFrames(baseRoundTripMicros: nil, fps: 60, floor: 4, cap: 30) == 4, "no ack yet")
    try require(DesktopConnection.inFlightFrames(baseRoundTripMicros: 10_000, fps: 60, floor: 4, cap: 30) == 4, "LAN")
    try require(DesktopConnection.inFlightFrames(baseRoundTripMicros: 200_000, fps: 60, floor: 4, cap: 30) == 16, "Tailscale 200 ms")
    try require(DesktopConnection.inFlightFrames(baseRoundTripMicros: 130_000, fps: 30, floor: 4, cap: 30) == 6, "130 ms at 30 fps")
    try require(DesktopConnection.inFlightFrames(baseRoundTripMicros: 1_000_000, fps: 60, floor: 4, cap: 30) == 30, "capped")
}

test("b103 P0-1：文字元素判定——网页元素不靠“可设值”，自定义文本视图靠；有光标的焦点算文字；记录行不含内容") {
    // Chromium gives every web element a settable value and selection: those say nothing there.
    try require(DesktopFocusProbe(role: "AXGroup", subrole: nil, valueSettable: true, selectionSettable: true, web: true).rule == nil, "a web group is not text")
    try require(DesktopFocusProbe(role: "AXTextArea", subrole: nil, web: true).rule == "role", "a web textarea")
    try require(DesktopFocusProbe(role: "AXGroup", subrole: nil, editable: true, web: true).rule == "editable", "contenteditable (AXEditable)")
    try require(DesktopFocusProbe(role: "AXStaticText", subrole: nil, editableAncestor: true, web: true).rule == "ancestor", "inside an editable region")
    try require(DesktopFocusProbe(role: "AXGroup", subrole: nil, web: true, caret: true, focused: true).rule == nil, "a web element's caret line says nothing")
    // A custom NSTextView / SwiftUI TextEditor that reports a plain role.
    try require(DesktopFocusProbe(role: "AXScrollArea", subrole: nil, valueSettable: true, selectionSettable: true).rule == "settable", "custom text view")
    try require(DesktopFocusProbe(role: "AXGroup", subrole: nil, caret: true, focused: true).rule == "caret", "a focused element with a caret")
    try require(DesktopFocusProbe(role: "AXGroup", subrole: nil, caret: true, focused: false).rule == nil, "a caret only counts on the focused element")
    try require(DesktopFocusProbe(role: "AXButton", subrole: nil).rule == nil, "a button")
    var p = DesktopFocusProbe(role: "AXText Area<secret>", subrole: nil, editable: false, web: true)
    p.exposure = .enhanced
    try require(p.line == "role=AXTextAreasecret sub=- ed=0 anc=0 val=0 sel=0 web=1 caret=0 rule=none exposed=enhanced", "line: \(p.line)")
}

test("b103 P0-1：Chromium 家族按包的结构识别（Electron、带 Renderer 助手的框架，如 ChatGPT 的 Codex Framework），不按名字") {
    let fm = FileManager.default
    let root = NSTemporaryDirectory() + "kite-chromium-\(getpid())"
    defer { try? fm.removeItem(atPath: root) }
    func make(_ app: String, _ paths: [String]) -> String {
        let base = root + "/" + app
        for p in paths { try? fm.createDirectory(atPath: base + "/Contents/Frameworks/" + p, withIntermediateDirectories: true) }
        try? fm.createDirectory(atPath: base + "/Contents/MacOS", withIntermediateDirectories: true)
        return base
    }
    let chatgpt = make("ChatGPT.app", ["Codex Framework.framework/Versions/A/Helpers/ChatGPT Helper (Renderer).app"])
    try? fm.createSymbolicLink(atPath: chatgpt + "/Contents/Frameworks/Codex Framework.framework/Versions/Current", withDestinationPath: "A")
    let chrome = make("Chrome.app", ["Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app"])
    let electron = make("Slack.app", ["Electron Framework.framework"])
    let flat = make("Flat.app", ["Flat Helper (Renderer).app"])
    let native = make("Notes.app", ["Plain.framework/Versions/A/Resources"])
    try require(DesktopApps.isChromium(bundleID: nil, bundlePath: chatgpt), "ChatGPT (Codex Framework)")
    try require(DesktopApps.isChromium(bundleID: nil, bundlePath: chrome) && DesktopApps.isChromium(bundleID: nil, bundlePath: electron)
                && DesktopApps.isChromium(bundleID: nil, bundlePath: flat), "Chrome, Electron, a flat helper")
    try require(!DesktopApps.isChromium(bundleID: nil, bundlePath: native) && !DesktopApps.isChromium(bundleID: nil, bundlePath: root + "/missing.app"), "native apps are not")
    try require(DesktopApps.needsFront(bundleID: nil, bundlePath: chatgpt), "ChatGPT comes to the front for input too")
}

test("b103 P0-1：观看开始就让网页元素可见（按进程计数，换窗口、结束都收回）；每次点击记一行判定") {
    let env = FakeEnvironment()
    env.probe = DesktopFocusProbe(role: "AXTextArea", subrole: nil, web: true, focused: true)
    let (service, phone, _) = watching(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    usleep(200_000)
    try require(env.lock.withLock { env.focusWatches } == ["began 7"], "began: \(env.lock.withLock { env.focusWatches })")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.9])
    var answer: [String: Any]?
    for _ in 0..<6 { if let a = phone.expect("click_focus", 1) { answer = a; break } }
    try require(answer?["editable"] as? Bool == true && answer?["rect"] != nil, "editable with its rect: \(String(describing: answer))")
    usleep(300_000)
    let line = lines.withLock { log.first { $0.hasPrefix("desktop: click_focus ") } } ?? ""
    try require(line.contains("editable=1 via=focused") && line.contains("role=AXTextArea") && line.contains("rule=role"), "logged: \(line)")
    try require(!line.contains("Editor") && !line.contains("=one"), "no app name or title: \(line)")
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556]); _ = phone.expect("stream", 3)
    usleep(300_000)
    try require(env.lock.withLock { env.focusWatches } == ["began 7", "ended 7", "began 8"], "switched: \(env.lock.withLock { env.focusWatches })")
    phone.send(["t": "unwatch"])
    usleep(300_000)
    try require(env.lock.withLock { env.focusWatches }.last == "ended 8", "unwatched: \(env.lock.withLock { env.focusWatches })")
    _ = service
}

test("b103 P0-4：close_window 按窗口自己的关闭按钮、quit_app 请 App 退出；只认列表里的窗口；锁屏时拒绝；结果原样回给手机") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 0.2)
    phone.send(["t": "hello", "v": 1])
    let ready = phone.expect("ready")
    try require(Set(ready?["features"] as? [String] ?? []).isSuperset(of: ["close_window", "quit_app"]), "features")
    // Build 105: a phone closes windows it was offered (the list comes first).
    _ = phone.expect("windows")
    phone.send(["t": "close_window", "window_id": 42])
    let closed = phone.expect("closed")
    try require(closed?["window_id"] as? Int == 42 && closed?["result"] as? String == "closed" && env.lock.withLock { env.closed } == [42], "closed: \(String(describing: closed))")
    phone.send(["t": "close_window", "window_id": 999])
    try require(phone.expect("closed")?["result"] as? String == "window_not_found" && env.lock.withLock { env.closed } == [42], "an unknown window")
    phone.send(["t": "close_window"])
    try require(phone.expect("error")?["code"] as? String == "bad_request", "no window id")
    env.lock.withLock { env.closeAnswer = .noCloseButton }
    phone.send(["t": "close_window", "window_id": 50])
    try require(phone.expect("closed")?["result"] as? String == "no_close_button", "no close button")
    phone.send(["t": "quit_app", "window_id": 50])
    let quit = phone.expect("quit")
    try require(quit?["result"] as? String == "requested" && env.lock.withLock { env.quitPIDs } == [8], "quit by the window's pid: \(String(describing: quit))")
    env.lock.withLock { env.quitAnswer = .refused }
    phone.send(["t": "quit_app", "window_id": 42])
    try require(phone.expect("quit")?["result"] as? String == "refused", "refused")
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    usleep(500_000)
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("error")?["code"] as? String == "mac_locked" && env.lock.withLock { env.closed }.count == 2, "locked: nothing closed")
    _ = service
}

test("b103 P0-4：从不退出 Kitestring、访达、登录窗口、系统界面与非常规 App") {
    try require(!DesktopApps.mayQuit(bundleID: "com.apple.finder", pid: 10, regular: true, own: 1, ownBundleID: "x"), "Finder")
    try require(!DesktopApps.mayQuit(bundleID: "sh.kitestring.mac", pid: 10, regular: true, own: 1, ownBundleID: "x"), "Kitestring")
    try require(!DesktopApps.mayQuit(bundleID: "com.apple.loginwindow", pid: 10, regular: true, own: 1, ownBundleID: "x"), "loginwindow")
    try require(!DesktopApps.mayQuit(bundleID: "com.apple.dock", pid: 10, regular: true, own: 1, ownBundleID: "x"), "Dock")
    try require(!DesktopApps.mayQuit(bundleID: "test.app", pid: 1, regular: true, own: 1, ownBundleID: "x"), "this process")
    try require(!DesktopApps.mayQuit(bundleID: "test.own", pid: 10, regular: true, own: 1, ownBundleID: "test.own"), "this bundle")
    try require(!DesktopApps.mayQuit(bundleID: "test.agent", pid: 10, regular: false, own: 1, ownBundleID: "x"), "an agent")
    try require(!DesktopApps.mayQuit(bundleID: nil, pid: 10, regular: true, own: 1, ownBundleID: "x"), "no bundle id")
    try require(DesktopApps.mayQuit(bundleID: "com.google.Chrome", pid: 10, regular: true, own: 1, ownBundleID: "x"), "a regular app")
    // Codex b103 r1 #2: closing follows the same list, except Finder (closing its window loses nothing).
    try require(DesktopApps.mayClose(bundleID: "com.apple.finder", pid: 10, own: 1, ownBundleID: "x"), "a Finder window closes")
    try require(!DesktopApps.mayClose(bundleID: "sh.kitestring.mac", pid: 10, own: 1, ownBundleID: "x"), "Kitestring's do not")
    try require(!DesktopApps.mayClose(bundleID: "com.apple.SecurityAgent", pid: 10, own: 1, ownBundleID: "x"), "system UI does not")
    try require(!DesktopApps.mayClose(bundleID: "test.app", pid: 1, own: 1, ownBundleID: "x"), "this process does not")
    try require(!DesktopApps.mayClose(bundleID: "test.own", pid: 10, own: 1, ownBundleID: "test.own"), "this bundle does not")
    try require(DesktopApps.mayClose(bundleID: "com.google.Chrome", pid: 10, own: 1, ownBundleID: "x"), "a regular app's")
}

test("b103 Codex r1 #1 / b105：关窗口、退出按最后发给手机的清单（不现读清单、不查窗口）；动手前 Mac 锁了都不做，回 mac_locked") {
    let env = FakeEnvironment()
    let (service, phone) = session(env, poll: 30)
    phone.send(["t": "hello", "v": 1]); _ = phone.expect("ready"); _ = phone.expect("windows")
    // Build 105: a window the last list did not offer is not found, whatever the Mac has now.
    phone.send(["t": "close_window", "window_id": 4242])
    try require(phone.expect("closed")?["result"] as? String == "window_not_found", "not offered")
    // Locked by the time the action runs: refused (the session's own lock check comes first).
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("error")?["code"] as? String == "mac_locked", "close refused")
    env.lock.withLock { env.mac = .unlocked }
    usleep(1_100_000)   // the refusal is said at most once a second
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    phone.send(["t": "quit_app", "window_id": 50])
    try require(phone.expect("error")?["code"] as? String == "mac_locked", "quit refused")
    try require(env.lock.withLock { env.closed.isEmpty && env.quitPIDs.isEmpty }, "nothing closed or quit")
    // Codex b103 r2 #1: the Mac locks right before the press.
    env.lock.withLock { env.mac = .unlocked; env.lockBeforePress = true; env.lookups = 0 }
    usleep(1_100_000)
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("error")?["code"] as? String == "mac_locked", "close blocked at the press")
    env.lock.withLock { env.mac = .unlocked }
    usleep(1_100_000)
    phone.send(["t": "quit_app", "window_id": 50])
    try require(phone.expect("error")?["code"] as? String == "mac_locked", "quit blocked at the terminate")
    try require(env.lock.withLock { env.closed.isEmpty && env.quitPIDs.isEmpty }, "still nothing closed or quit")
    // Build 105: no window lookup on the way to the press (a busy WindowServer took 1.4 s).
    try require(env.lock.withLock { env.lookups } == 0, "no lookup: \(env.lock.withLock { env.lookups })")
    _ = service
}

test("b105 Codex r4 #1：清单里的窗口的进程已不是那次启动（pid 换了进程或已退出）：不关、不退出") {
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["60"]
    try sleeper.run()
    let pid = sleeper.processIdentifier
    let env = FakeEnvironment()
    env.lock.withLock {
        env.list.append(.init(id: 77, pid: pid, app: "Gone", bundleID: "test.gone", title: nil, frame: CGRect(x: 0, y: 0, width: 400, height: 300), onScreen: true))
    }
    let (service, phone) = session(env, poll: 30)
    phone.send(["t": "hello", "v": 1]); _ = phone.expect("ready"); _ = phone.expect("windows")
    sleeper.terminate(); sleeper.waitUntilExit()
    phone.send(["t": "close_window", "window_id": 77])
    try require(phone.expect("closed")?["result"] as? String == "window_not_found", "close: not that launch")
    phone.send(["t": "quit_app", "window_id": 77])
    try require(phone.expect("quit")?["result"] as? String == "not_running", "quit: not that launch")
    try require(env.lock.withLock { env.closed.isEmpty && env.quitPIDs.isEmpty }, "nothing closed or quit")
    // The windows of launches still running are closed as before.
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("closed")?["result"] as? String == "closed", "a live launch closes")
    _ = service
}

test("b105 Codex 缓存审核（P0）：读不到启动时间的进程不关、不退出；能读到之后下一份清单重读，照常关") {
    let env = FakeEnvironment()
    env.lock.withLock { env.launches[7] = .some(nil) }
    let (service, phone) = session(env)   // the list every 0.2 s: the unknown launch is asked again each time
    phone.send(["t": "hello", "v": 1]); _ = phone.expect("ready"); _ = phone.expect("windows")
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("closed")?["result"] as? String == "window_not_found", "close: launch unknown")
    phone.send(["t": "quit_app", "window_id": 42])
    try require(phone.expect("quit")?["result"] as? String == "not_running", "quit: launch unknown")
    try require(env.lock.withLock { env.closed.isEmpty && env.quitPIDs.isEmpty }, "nothing closed or quit")
    // Readable again: not cached as unknown, the next list reads it and the close goes through.
    env.lock.withLock { env.launches[7] = .some(5) }
    Thread.sleep(forTimeInterval: 0.6)
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("closed")?["result"] as? String == "closed", "close after the launch is known")
    _ = service
}

test("b105 Codex 缓存复审（P2）：读不到时不记；中间没有任何动作，能读到之后下一份清单也重读，照常关") {
    let env = FakeEnvironment()
    env.lock.withLock { env.launches[7] = .some(nil) }
    let (service, phone) = session(env)
    phone.send(["t": "hello", "v": 1]); _ = phone.expect("ready"); _ = phone.expect("windows")
    Thread.sleep(forTimeInterval: 0.5)   // several lists with the launch unreadable, no action in between
    env.lock.withLock { env.launches[7] = .some(5) }
    Thread.sleep(forTimeInterval: 0.6)
    phone.send(["t": "close_window", "window_id": 42])
    try require(phone.expect("closed")?["result"] as? String == "closed", "the next list read the launch")
    _ = service
}

test("b103 Codex r2 #5：换不了目标、新抓屏启动又卡住，到期结束观看并报 capture_failed") {
    let saved = DesktopSession.startDeadlineSeconds
    DesktopSession.startDeadlineSeconds = 2
    defer { DesktopSession.startDeadlineSeconds = saved }
    let env = FakeEnvironment()
    env.canRetarget = false
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(phone.video(2) != nil, "the first picture")
    env.lock.withLock { env.startDelay = 9000 }
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    let failed = phone.expect("error", 5)
    try require(failed?["code"] as? String == "capture_failed", "capture_failed: \(String(describing: failed))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: capture start took over ") } }, "logged")
    env.lock.withLock { env.startDelay = 0 }
    connection.close()
}

test("b103 Codex r1 #6：换目标卡住后的新抓屏启动也卡住，观看结束并报 capture_failed（不永远停在旧画面）") {
    let env = FakeEnvironment()
    let (service, connection, phone) = session3(env)
    let lines = NSLock(); var log: [String] = []
    service.log = { l in lines.withLock { log.append(l) } }
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    try require(phone.video(2) != nil, "the first picture")
    env.lock.withLock { env.retargetDelay[50] = 9000; env.startDelay = 9000 }
    phone.send(["t": "watch", "window_id": 50, "width": 1179, "height": 2556])
    let failed = phone.expect("error", 6)
    try require(failed?["code"] as? String == "capture_failed", "capture_failed: \(String(describing: failed))")
    try require(lines.withLock { log.contains { $0.hasPrefix("desktop: capture start stuck ") } }, "logged")
    env.lock.withLock { env.retargetDelay[50] = nil; env.startDelay = 0 }
    connection.close()
}

test("b103 P0-2：teardown diag 只留原因代码与毫秒数；同一份崩溃报告只记一次") {
    let line = DesktopSession.diagLine(["t": "diag", "kind": "teardown", "reason": "no_picture", "watching": "window", "since_frame_ms": 3200,
                                        "since_ack_ms": 3200, "since_pong_ms": 900, "attempt": 1, "shown": false, "received": 12, "title": "Inbox",
                                        "since_pong_ms_x": "secret"]) ?? ""
    try require(line == "diag teardown attempt=1 reason=no_picture received=12 shown=0 since_ack_ms=3200 since_frame_ms=3200 since_pong_ms=900 watching=window",
                "teardown: \(line)")
    let cause = DesktopSession.diagLine(["t": "diag", "kind": "teardown", "reason": "lost", "cause": "posix_54"]) ?? ""
    try require(cause == "diag teardown cause=posix_54 reason=lost", "b104 cause: \(cause)")
    for bad in ["mac.example.ts.net", "error_Foo.bar", "posix_54 x", "Users_demo", "mac_demos_laptop", "error_MyMacName"] {
        let line = DesktopSession.diagLine(["t": "diag", "kind": "teardown", "reason": "lost", "cause": bad]) ?? ""
        try require(line == "diag teardown reason=lost" || line == "diag teardown cause=other reason=lost", "b104 cause allowlist: \(line)")
    }
    for good in ["eof", "mac_capture_failed", "ssh_auth_failed", "posix_60"] {
        let line = DesktopSession.diagLine(["t": "diag", "kind": "teardown", "reason": "lost", "cause": good]) ?? ""
        try require(line == "diag teardown cause=\(good) reason=lost", "b104 cause kept: \(line)")
    }
    let act = DesktopSession.diagLine(["t": "diag", "kind": "breaker", "stage": 2, "action": "pause"]) ?? ""
    let badAct = DesktopSession.diagLine(["t": "diag", "kind": "breaker", "stage": 2, "action": "my-mac"]) ?? ""
    try require(act == "diag breaker action=pause stage=2" && badAct == "diag breaker stage=2", "b104 action allowlist: \(act) / \(badAct)")
    let words = DesktopSession.diagLine(["t": "diag", "kind": "teardown", "since_frame_ms": "a b"]) ?? ""
    try require(words == "diag teardown ", "numbers only: \(words)")
    let crash = "diag crash report=x-\(getpid())-\(UInt64.random(in: 0...UInt64.max))"
    try require(DesktopSession.firstTime(crash) && !DesktopSession.firstTime(crash), "a crash report once")
    try require(DesktopSession.firstTime("diag media stalls=1") && DesktopSession.firstTime("diag media stalls=1"), "media every time")
}

test("b104 P0-B：终端忙时远程降档（码率三分之一、≤15 fps），任何客户端的终端都算；不忙时全速") {
    func stream(busy: Bool) -> [String: Any]? {
        let env = FakeEnvironment()
        let (service, phone) = session(env, poll: 30)
        service.terminalActivity.override = busy
        phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
        _ = phone.expect("ready")
        phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "quality": "sharp"])
        return phone.expect("stream")
    }
    let calm = stream(busy: false), busy = stream(busy: true)
    let cb = calm?["bitrate"] as? Int ?? 0, bb = busy?["bitrate"] as? Int ?? 0
    try require(cb > 0 && bb > 0 && bb <= max(250_000, cb / 3) && (busy?["fps"] as? Int ?? 99) <= 15, "busy: \(String(describing: busy)) calm: \(String(describing: calm))")
    // Codex b104 r1 #3: a fixed-rate watch (its own bitrate, or no quality) is held back too.
    func fixed(busy: Bool, _ extra: [String: Any]) -> [String: Any]? {
        let env = FakeEnvironment()
        let (service, phone) = session(env, poll: 30)
        service.terminalActivity.override = busy
        phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
        _ = phone.expect("ready")
        phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "fps": 60].merging(extra) { $1 })
        return phone.expect("stream")
    }
    for extra in [["bitrate": 4_000_000], [:]] as [[String: Any]] {
        let c = fixed(busy: false, extra), b = fixed(busy: true, extra)
        let cbr = c?["bitrate"] as? Int ?? 0, bbr = b?["bitrate"] as? Int ?? 0
        try require(cbr > 0 && bbr > 0 && bbr <= max(250_000, cbr / 3) && (b?["fps"] as? Int ?? 99) <= 15 && (c?["fps"] as? Int ?? 0) > 15,
                    "fixed \(extra): busy \(String(describing: b)) calm \(String(describing: c))")
    }
}

test("b104 P0-B：同一窗口和画质改帧率上限或切回固定码率，不因沿用旧阶梯反复重启") {
    let env = FakeEnvironment()
    let (service, _, phone) = session3(env)
    defer { withExtendedLifetime(service) {} }
    service.terminalActivity.override = false
    func rate(_ fps: Int?, bitrate: Int? = nil) throws {
        var msg: [String: Any] = ["t": "watch", "window_id": 42, "quality": "sharp"]
        if let fps { msg["fps"] = fps }
        if let bitrate { msg["bitrate"] = bitrate }
        phone.send(msg)
        let reply = phone.expect("stream")
        try require(reply?["fps"] as? Int == (fps ?? 30), "new cap is authoritative: \(String(describing: reply))")
        if let bitrate { try require(reply?["bitrate"] as? Int == bitrate, "fixed bitrate replaces adaptive step") }
        try require(phone.expect("stream", 0.28) == nil, "one watch, one stable capture")
    }
    try rate(60)
    try rate(10)
    try rate(nil)
    try rate(60, bitrate: 2_000_000)
    try rate(30)
    try require(env.lock.withLock { env.starts + env.retargets == 5 }, "no hidden capture restarts")
}

test("b104 P0-B：oversized or recycled process records never trap, block or misdirect the sampler") {
    let state = scratch(), fm = FileManager.default
    defer { try? fm.removeItem(atPath: state) }
    let file = state + "/server-origin.json", url = URL(fileURLWithPath: file)
    let spin = Process(); spin.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
    spin.standardOutput = FileHandle.nullDevice
    try spin.run()
    defer { if spin.isRunning { spin.terminate() }; spin.waitUntilExit() }
    let pid = spin.processIdentifier
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    try require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, "live test process")
    let start = info.pbi_start_tvsec, micro = info.pbi_start_tvusec
    let row = #"{"server_pid":\#(pid),"process_start":\#(start),"process_micro":\#(micro)}"#
    let activity = DesktopTerminalActivity(stateDirectory: state)
    activity.interval = 0.07; activity.hold = 0.26
    func eventually(_ expected: Bool, seconds: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while activity.isBusy != expected && Date() < until { usleep(30_000) }
        return activity.isBusy == expected
    }
    for dirty in [#"{"server_pid":9223372036854775807}"#, #"{"server_pid":\#(pid),"process_start":\#(start)}"#,
                  #"{"server_pid":\#(pid),"process_start":\#(start),"process_micro":\#((micro + 1) % 1_000_000)}"#,
                  row + String(repeating:" ", count: 65_536)] {
        try Data(dirty.utf8).write(to: url)
        activity.retain()
        try require(!eventually(true, seconds: 0.5), "invalid identity must not mark busy")
        activity.release()
    }
    try fm.removeItem(at: url)
    try require(mkfifo(file, 0o600) == 0, "FIFO fixture")
    activity.retain()
    defer { activity.release() }
    usleep(250_000)
    try fm.removeItem(at: url)
    try Data(row.utf8).write(to: url, options: .atomic)
    try require(eventually(true, seconds: 3), "recovery after a replaced FIFO")
    try fm.removeItem(at: url)
    try require(eventually(false, seconds: 4), "detached server no longer affects pacing while still alive")
    try Data(row.utf8).write(to: url, options: .atomic)
    try require(eventually(true, seconds: 3), "same process can be seen after repair")
}

test("b104 P0-B：终端活动按 tmux 服务器的 CPU 判忙（server-origin.json 的 pid），空闲不忙") {
    let state = scratch()
    let activity = DesktopTerminalActivity(stateDirectory: state)
    activity.interval = 0.1; activity.hold = 0.3
    func record(_ pid: Int32) throws { try Data("{\"server_pid\": \(pid)}".utf8).write(to: URL(fileURLWithPath: state + "/server-origin.json")) }
    let spin = Process(); spin.executableURL = URL(fileURLWithPath: "/usr/bin/yes"); spin.standardOutput = FileHandle.nullDevice
    try spin.run()
    defer { if spin.isRunning { spin.terminate() } }
    try record(spin.processIdentifier)
    activity.retain()
    defer { activity.release() }
    var t0 = Date()
    while !activity.isBusy && Date().timeIntervalSince(t0) < 3 { usleep(50_000) }
    try require(activity.isBusy, "a busy server counts as busy")
    let idle = Process(); idle.executableURL = URL(fileURLWithPath: "/bin/sleep"); idle.arguments = ["30"]
    try idle.run()
    defer { if idle.isRunning { idle.terminate() } }
    try record(idle.processIdentifier)
    spin.terminate(); spin.waitUntilExit()
    t0 = Date()
    while activity.isBusy && Date().timeIntervalSince(t0) < 3 { usleep(50_000) }
    try require(!activity.isBusy, "an idle server (a new one after a restart) is not busy")
    // Codex b104 r1 #4: the server stops while busy: the hold runs out (busy never sticks).
    let spin2 = Process(); spin2.executableURL = URL(fileURLWithPath: "/usr/bin/yes"); spin2.standardOutput = FileHandle.nullDevice
    try spin2.run()
    defer { if spin2.isRunning { spin2.terminate() } }
    try record(spin2.processIdentifier)
    idle.terminate(); idle.waitUntilExit()
    t0 = Date()
    while !activity.isBusy && Date().timeIntervalSince(t0) < 3 { usleep(50_000) }
    try require(activity.isBusy, "busy again")
    try FileManager.default.removeItem(atPath: state + "/server-origin.json")
    spin2.terminate(); spin2.waitUntilExit()
    t0 = Date()
    while activity.isBusy && Date().timeIntervalSince(t0) < 3 { usleep(50_000) }
    try require(!activity.isBusy, "no server: the busy hold runs out")
}

test("b104 换手机：发过一次 ping 的手机此后静默超限，Mac 结束它的流（停止观看）；从不 ping 的旧手机不超时") {
    let saved = DesktopSession.silentPhoneSeconds
    DesktopSession.silentPhoneSeconds = 1
    defer { DesktopSession.silentPhoneSeconds = saved }
    let env = FakeEnvironment()
    let (_, old) = session(env, poll: 30)
    old.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = old.expect("ready")
    let (_, phone) = session(env, poll: 30)
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.expect("stream") != nil, "watching")
    phone.send(["t": "ping", "n": 1])   // one ping is enough (Codex b104 r1 #5)
    let gone = phone.expect("error", 5)
    try require(gone?["code"] as? String == "phone_silent", "closed: \(String(describing: gone))")
    old.send(["t": "list"])
    try require(old.expect("windows", 2) != nil, "a phone that never pinged is still served")
}

test("b105 换手机：观看中静默 silentPhoneSeconds 就释放；没在观看（窗口台、后台前已 unwatch）按更长的 silentIdlePhoneSeconds") {
    let saved = (DesktopSession.silentPhoneSeconds, DesktopSession.silentIdlePhoneSeconds)
    DesktopSession.silentPhoneSeconds = 1; DesktopSession.silentIdlePhoneSeconds = 4
    defer { DesktopSession.silentPhoneSeconds = saved.0; DesktopSession.silentIdlePhoneSeconds = saved.1 }
    let env = FakeEnvironment()
    let (_, phone) = session(env, poll: 30)
    phone.send(["t": "hello", "v": 1, "codecs": ["h264"]])
    _ = phone.expect("ready")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    try require(phone.expect("stream") != nil, "watching")
    phone.send(["t": "unwatch"])
    phone.send(["t": "ping", "n": 1])
    let t0 = Date()
    let early = phone.expect("error", 2.5)
    try require(early == nil, "not watching: not closed after the watching limit: \(String(describing: early))")
    let gone = phone.expect("error", 5)
    try require(gone?["code"] as? String == "phone_silent" && Date().timeIntervalSince(t0) >= 3.5, "closed after the idle limit: \(String(describing: gone))")
}

// MARK: Build 107 (remote desktop round 1)

/// A remote-desktop client's window (Apple's Screen Sharing), added to the fake Mac's list.
func addRemoteClient(_ env: FakeEnvironment) {
    env.lock.withLock {
        env.list.append(.init(id: 60, pid: 9, app: "Screen Sharing", bundleID: "com.apple.ScreenSharing", title: "studio", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), onScreen: true))
    }
}

test("b107 R1-B 键位反查：每个字符的键码与 Shift/Option；死键、小键盘、控制字符不选；回车 Tab 空格固定") {
    let l = fakeLayout()
    try require(l.stroke(for: "a") == DesktopKeyStroke(code: 0, character: "a") && l.stroke(for: "A") == DesktopKeyStroke(code: 0, shift: true, character: "A"), "letters")
    try require(l.stroke(for: "!") == DesktopKeyStroke(code: 26, shift: true, character: "!") && l.stroke(for: "_")?.shift == true, "shifted symbols")
    try require(l.stroke(for: "0") == nil, "a keypad key is never chosen")
    try require(l.stroke(for: "\n")?.code == 36 && l.stroke(for: "\t")?.code == 48 && l.stroke(for: " ")?.code == 49, "return, tab, space")
    try require(l.stroke(for: "中") == nil && l.stroke(for: "😀") == nil && l.stroke(for: "é") == nil, "no key: pasted instead")
    // The real U.S. layout (installed on every Mac), through UCKeyTranslate.
    guard let us = DesktopKeyLayout.named("com.apple.keylayout.US") else { throw Failure("U.S. layout not readable") }
    let expect: [(Character, CGKeyCode, Bool, Bool)] = [
        ("a", 0, false, false), ("A", 0, true, false), ("z", 6, false, false), ("1", 18, false, false), ("0", 29, false, false),
        ("!", 18, true, false), ("@", 19, true, false), ("#", 20, true, false), ("$", 21, true, false), ("%", 23, true, false),
        ("^", 22, true, false), ("&", 26, true, false), ("*", 28, true, false), ("(", 25, true, false), (")", 29, true, false),
        ("-", 27, false, false), ("_", 27, true, false), ("=", 24, false, false), ("+", 24, true, false), ("[", 33, false, false),
        ("{", 33, true, false), ("]", 30, false, false), ("}", 30, true, false), ("\\", 42, false, false), ("|", 42, true, false),
        (";", 41, false, false), (":", 41, true, false), ("'", 39, false, false), ("\"", 39, true, false), (",", 43, false, false),
        ("<", 43, true, false), (".", 47, false, false), (">", 47, true, false), ("/", 44, false, false), ("?", 44, true, false),
        ("`", 50, false, false), ("~", 50, true, false), ("π", 35, false, true),
    ]
    for (c, code, shift, option) in expect {
        let s = us.stroke(for: c)
        try require(s?.code == code && s?.shift == shift && s?.option == option, "\(c): \(String(describing: s))")
    }
    try require(us.stroke(for: "é") == nil && us.stroke(for: "你") == nil, "a dead-key accent and Chinese have no key")
    let printable = (0x20...0x7e).map { Character(UnicodeScalar($0)!) }
    try require(printable.allSatisfy { us.stroke(for: $0) != nil }, "every printable ASCII character has a key")
}

test("b107 R1-B 远程桌面窗口：文字变成真实按键（逐段核对）；没有键的字走剪贴板 ⌘V，之后放回主人原来的剪贴板；text_done 回执") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteClipboardRestore = 0.4
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    try require(DesktopApps.isRemoteClient(bundleID: "com.apple.ScreenSharing") && DesktopApps.needsFront(bundleID: "com.apple.ScreenSharing", bundlePath: nil), "Screen Sharing: a remote client, input by HID")
    try require(!DesktopApps.isRemoteClient(bundleID: "com.apple.Notes") && !DesktopApps.isRemoteClient(bundleID: nil), "others are not")
    env.nsBoard.clearContents()
    env.nsBoard.setString("owner's", forType: .string)
    env.nsBoard.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("test.private"))
    let (service, phone, stream) = watching(env, 60)
    _ = service
    try require(stream?["remote_client"] as? Bool == true, "the stream says so: \(String(describing: stream))")
    phone.send(["t": "text", "text": "Hi!", "id": 1])
    let done = phone.expect("text_done", 2)
    try require(done?["id"] as? Int == 1 && done?["ok"] as? Bool == true, "acknowledged: \(String(describing: done))")
    let first = env.lock.withLock { env.keyed }
    // One key per call (the recipient checked before each: Astra r1 #4).
    try require(first.count == 3 && first.allSatisfy { $0.count == 1 } && first.flatMap { $0 }.map(\.code) == [7, 8, 26]
                && first.flatMap { $0 }.map(\.shift) == [true, false, true], "real keys: \(first)")
    try require(env.lock.withLock { env.typed.isEmpty }, "no Unicode text event for a remote client")
    // Mixed: keys, then the Chinese by the clipboard, then keys again, in order.
    phone.send(["t": "text", "text": "ab你好c", "id": 2])
    let done2 = phone.expect("text_done", 3)
    try require(done2?["id"] as? Int == 2 && done2?["ok"] as? Bool == true, "acknowledged once all went: \(String(describing: done2))")
    let order = env.lock.withLock { env.order }
    try require(Array(order.suffix(3)) == ["keys", "keys", "keys"], "keys, ⌘V, keys: \(order)")
    // ⌘V as a checked, marked key press (Astra r2 #13/#15), on the layout's V key.
    let cmdV = env.lock.withLock { env.keyed.flatMap { $0 }.filter(\.command) }
    try require(cmdV.count == 1 && cmdV[0].code == 21 && cmdV[0].character.isEmpty, "⌘V on the layout's V key: \(cmdV)")
    try require(env.nsBoard.string(forType: .string) == "你好", "the run is on the clipboard while it is pasted")
    usleep(700_000)
    try require(env.nsBoard.string(forType: .string) == "owner's" && env.nsBoard.data(forType: NSPasteboard.PasteboardType("test.private")) == Data([1, 2, 3]),
                "the owner's clipboard back, every type: \(String(describing: env.nsBoard.string(forType: .string)))")
    // Someone copies on the Mac before the restore: theirs stays.
    phone.send(["t": "text", "text": "中", "id": 3])
    try require(phone.expect("text_done", 3)?["ok"] as? Bool == true, "third")
    env.nsBoard.clearContents(); env.nsBoard.setString("copied meanwhile", forType: .string)
    usleep(700_000)
    try require(env.nsBoard.string(forType: .string) == "copied meanwhile", "a newer copy is never overwritten")
    // Key press runs are checked like text: the focus moves away → the rest is not typed.
    let keyedBefore = env.lock.withLock { env.keyed.count }
    env.lock.withLock { env.recipient = [false]; env.recipientAsked = 0 }
    phone.send(["t": "text", "text": "xyz", "id": 4])
    var skipped: [(UInt8, Data)] = []
    let refused = phone.expect("text_done", 2, skipped: &skipped)
    try require(refused?["ok"] as? Bool == false && refused?["reason"] != nil, "refused: \(String(describing: refused))")
    let told = skipped.compactMap { Client.json($0) }.contains { $0["code"] as? String == "input_target_lost" } || phone.expect("error", 1)?["code"] as? String == "input_target_lost"
    try require(told && env.lock.withLock { env.keyed.count } == keyedBefore, "the phone is told as before, nothing typed")
}

test("b107 R1-B 远程桌面窗口粘贴途中流结束：立即放回剪贴板，不再 ⌘V") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore)
    DesktopSession.remotePasteSettle = 0.4; DesktopSession.remoteClipboardRestore = 5
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": "你好", "id": 9])
    usleep(150_000)
    try require(env.nsBoard.string(forType: .string) == "你好", "written, ⌘V not yet")
    shutdown(phone.fd, SHUT_RDWR)
    usleep(800_000)
    try require(env.nsBoard.string(forType: .string) == "owner's", "put back when the stream ended")
    try require(env.lock.withLock { env.keyed.flatMap { $0 }.filter(\.command) }.isEmpty, "no ⌘V after the end")
}

test("b107 R1-E 文字在流关闭后不再注入：每段之前核对关闭、观看纪元与接收窗口") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    var hookRan = false
    env.lock.withLock {
        env.onRecipient = { shutdown(phone.fd, SHUT_RDWR); usleep(300_000); hookRan = true }
        env.recipient = []
    }
    // Three pieces: the stream closes during the first one's check.
    phone.send(["t": "text", "text": String(repeating: "a", count: 40), "id": 5])
    usleep(900_000)
    try require(hookRan, "the stream closed during the first check")
    try require(env.lock.withLock { env.typed }.isEmpty, "nothing typed after the close: \(env.lock.withLock { env.typed })")
    // And the plain path still types every piece with an acknowledgement.
    let env2 = FakeEnvironment()
    let (service2, phone2) = watched(env2)
    _ = service2
    phone2.send(["t": "text", "text": String(repeating: "b", count: 40), "id": 6])
    let done = phone2.expect("text_done", 2)
    try require(done?["ok"] as? Bool == true && env2.lock.withLock { env2.typed.count } == 3, "three pieces: \(String(describing: done))")
    phone2.send(["t": "text", "text": "", "id": 7])
    try require(phone2.expect("text_done", 2)?["reason"] as? String == "bad_request", "an empty text is answered too")
    phone2.send(["t": "text", "text": "no id"])
    try require(phone2.expect("text_done", 0.6) == nil, "no id, no answer (older phones)")
    try require(Set(DesktopSession.features).isSuperset(of: ["text_ack", "click_state", "focus_state", "remote_client"]), "announced")
}

test("b107 R1-E 双击：第二下 click_state 2 只发一对按下抬起；旧手机的 count 2 含义不变") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "count": 2, "click_state": 2])
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "count": 3, "click_state": 3])
    usleep(400_000)
    let events = env.lock.withLock { env.posted.map(\.0) }
    try require(events == [.click(.left, count: 1, modifiers: []), .clickPair(.left, state: 2, modifiers: []), .clickPair(.left, state: 3, modifiers: [])], "events: \(events)")
    // Down/up pairs reaching the Mac: 1 + 1 + 1 (a double tap is two pairs, a triple three).
    let pairs = events.reduce(0) { n, e in if case .click(_, let c, _) = e { return n + c }; if case .clickPair = e { return n + 1 }; return n }
    try require(pairs == 3, "pairs: \(pairs)")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "count": 2])
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "count": 2, "click_state": true])
    usleep(300_000)
    let old = env.lock.withLock { Array(env.posted.map(\.0).suffix(2)) }
    try require(old == [.click(.left, count: 2, modifiers: []), .click(.left, count: 2, modifiers: [])], "count 2 without a numeric click_state: as before: \(old)")
}

test("b107 R1-C 三态焦点：可编辑 / 不可编辑 / 未知；远程桌面窗口与网页只认 I 形光标；回答带点击编号") {
    func state(_ text: Bool, _ f: DesktopFocusProbe?, _ h: DesktopFocusProbe?, remote: Bool = false, cursor: DesktopCursorShape) -> DesktopSession.FocusState {
        DesktopSession.focusState(text: text, focused: f, hit: h, remoteClient: remote, cursor: { cursor }).0
    }
    let web = DesktopFocusProbe(role: "AXGroup", subrole: nil, web: true, focused: true)
    let button = DesktopFocusProbe(role: "AXButton", subrole: nil, web: false, focused: true)
    let shared = DesktopFocusProbe(role: "AXSharedScreen", subrole: nil, web: false, focused: true)
    try require(state(true, button, nil, cursor: .arrow) == .editable && state(true, nil, nil, remote: true, cursor: .arrow) == .editable, "text found: editable")
    try require(state(false, nil, nil, remote: true, cursor: .arrow) == .unknown && state(false, shared, nil, cursor: .other) == .unknown, "remote client, no I-beam: unknown")
    try require(state(false, shared, nil, cursor: .iBeam) == .editable && state(false, nil, nil, remote: true, cursor: .iBeam) == .editable, "remote client under an I-beam: editable")
    try require(state(false, nil, nil, cursor: .iBeam) == .editable && state(false, nil, nil, cursor: .arrow) == .notEditable && state(false, nil, nil, cursor: .unknown) == .unknown, "no AX at all: by the cursor")
    try require(state(false, web, nil, cursor: .iBeam) == .unknown && state(false, web, nil, cursor: .arrow) == .notEditable, "web content: an I-beam is only unknown (page text shows one too)")
    try require(state(false, button, nil, cursor: .iBeam) == .notEditable, "a native control AX can read: not editable")
    let m = { (w: CGFloat, h: CGFloat, x: CGFloat, y: CGFloat) in DesktopCursorShape.Metrics(size: CGSize(width: w, height: h), hotSpot: CGPoint(x: x, y: y)) }
    let ibeams = [m(23, 22, 12, 11), m(22, 21, 11, 10)], arrow = m(28, 40, 5, 5)
    try require(DesktopCursorShape.classify(m(23, 22, 12, 11), ibeams: ibeams, arrow: arrow) == .iBeam && DesktopCursorShape.classify(m(22, 21, 11, 10), ibeams: ibeams, arrow: arrow) == .iBeam, "I-beams")
    try require(DesktopCursorShape.classify(m(28, 40, 5, 5), ibeams: ibeams, arrow: arrow) == .arrow && DesktopCursorShape.classify(m(32, 32, 13, 8), ibeams: ibeams, arrow: arrow) == .other, "arrow, hand")
    try require(DesktopCursorShape.classify(m(0, 0, 0, 0), ibeams: ibeams, arrow: arrow) == .unknown, "no cursor")

    // On the wire: a click in Screen Sharing is answered unknown (never "no"), with its number.
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.lock.withLock { env.shape = .arrow }
    let (service, phone) = watched(env, 60)
    _ = service
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "seq": 7])
    let a = phone.expect("click_focus", 2)
    try require(a?["state"] as? String == "unknown" && a?["editable"] as? Bool == false && a?["seq"] as? Int == 7, "remote: \(String(describing: a))")
    env.lock.withLock { env.shape = .iBeam }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.6, "seq": 8])
    var b: [String: Any]?
    for _ in 0..<6 { if let o = phone.expect("click_focus", 1), o["seq"] as? Int == 8 { b = o; break } }
    // `editable` keeps its old meaning (AX found text) for older phones (Astra r1 #2).
    try require(b?["state"] as? String == "editable" && b?["editable"] as? Bool == false, "an I-beam over the other computer's field: \(String(describing: b))")
    // A native window: AX finds the field, and a password field is flagged (never its text).
    let env2 = FakeEnvironment()
    env2.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true)
    let (service2, phone2) = watched(env2)
    _ = service2
    // At the field (Astra r3 #19: with no field known before, the answer must be at the click).
    phone2.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.97, "seq": 3])
    let c = phone2.expect("click_focus", 2)
    try require(c?["state"] as? String == "editable" && c?["seq"] as? Int == 3 && c?["secure"] as? Bool == true && c?["rect"] != nil, "secure: \(String(describing: c))")
    try require(phone2.expect("click_focus", 1.0) == nil, "an editable answer is the click's last")
    // A press-drag's release is a click for the focus too, numbered.
    phone2.send(["t": "input", "kind": "down", "x": 0.4, "y": 0.9])
    phone2.send(["t": "input", "kind": "up", "x": 0.5, "y": 0.9, "seq": 4])
    try require(phone2.expect("click_focus", 2)?["seq"] as? Int == 4, "the release's number")
}

test("b107 Astra r1：⌘V 用布局的 Command 层（Dvorak – QWERTY ⌘）；没有就不粘贴") {
    // Plain layer types V at 21, the Command layer has it at 9.
    let l = DesktopKeyLayout.build(id: "cmd", translate: { code, shift, _ in
        code == 21 ? (shift ? "V" : "v", false) : code == 9 ? ("k", false) : (nil, false)
    }, command: { code in code == 9 ? "v" : code == 21 ? "k" : nil })
    try require(l.pasteKey == 9 && l.stroke(for: "v")?.code == 21, "Command layer: \(String(describing: l.pasteKey))")
    let none = DesktopKeyLayout.build(id: "none", translate: { code, _, _ in code == 21 ? ("v", false) : (nil, false) }, command: { _ in nil })
    try require(none.pasteKey == nil, "no ⌘V key: none")
    try require(fakeLayout().pasteKey == 21, "no Command layer given: the plain V key")
    guard let us = DesktopKeyLayout.named("com.apple.keylayout.US") else { throw Failure("U.S. layout not readable") }
    try require(us.pasteKey == 9, "U.S.: \(String(describing: us.pasteKey))")
    if let dq = DesktopKeyLayout.named("com.apple.keylayout.DVORAK-QWERTYCMD") {
        try require(dq.pasteKey == 9 && dq.stroke(for: "v")?.code != 9, "Dvorak – QWERTY ⌘: ⌘V is QWERTY's V (\(String(describing: dq.pasteKey)), v at \(String(describing: dq.stroke(for: "v")?.code)))")
    }
    // On the wire: a layout without ⌘V never writes the clipboard for a remote client.
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.lock.withLock { env.layout = none }
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": "中", "id": 1])
    let done = phone.expect("text_done", 2)
    try require(done?["ok"] as? Bool == false && done?["reason"] as? String == "no_paste_key", "refused: \(String(describing: done))")
    try require(env.nsBoard.string(forType: .string) == "owner's", "the clipboard untouched")
}

test("b107 Astra r1：等待 ⌘V 时主人换了剪贴板：不粘贴、回执失败、主人的留着") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore)
    DesktopSession.remotePasteSettle = 0.3; DesktopSession.remoteClipboardRestore = 0.3
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": "你好", "id": 1])
    usleep(120_000)
    try require(env.nsBoard.string(forType: .string) == "你好", "written, waiting")
    env.nsBoard.clearContents(); env.nsBoard.setString("owner copied", forType: .string)
    let done = phone.expect("text_done", 2)
    try require(done?["ok"] as? Bool == false && done?["reason"] as? String == "clipboard_changed", "refused: \(String(describing: done))")
    try require(env.lock.withLock { env.keyed.flatMap { $0 }.filter(\.command) }.isEmpty, "no ⌘V")
    usleep(500_000)
    try require(env.nsBoard.string(forType: .string) == "owner copied" && !service.clipboard.holding, "the owner's newer copy stays")
}

test("b107 Astra r1/r2：两个流共用一份保存：B 在 A 放回前写入，最后放回的仍是主人的；⌘V 之后 0.3 秒内不再写") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let env = FakeEnvironment()
    let board = env.board
    env.nsBoard.clearContents(); env.nsBoard.setString("original", forType: .string)
    let hold = DesktopClipboardHold()
    let saved = DesktopClipboardHold.rewriteGap
    DesktopClipboardHold.rewriteGap = 0.2
    defer { DesktopClipboardHold.rewriteGap = saved }
    let snap = board.saveItems(maxBytes: 1 << 20, maxTypes: 8, deadline: desktopHostMicros() + 1_000_000).map { (items: $0, count: env.nsBoard.changeCount) }
    guard case .written(let a) = hold.write("A", to: board, snapshot: snap) else { throw Failure("A not written") }
    try require(hold.owns(board, written: a), "A written")
    // B: the board holds A's write: the save is reused (never A's text taken for the owner's).
    try require(hold.holds(board), "held")
    guard case .written(let b) = hold.write("B", to: board, snapshot: nil) else { throw Failure("B not written") }
    try require(!hold.owns(board, written: a) && hold.owns(board, written: b), "B written; A's ⌘V would be refused now")
    var sent = 0
    try require(hold.paste(board, written: a, restoreAfter: 5, check: { nil }, send: { sent += 1; return true }) == "clipboard_changed" && sent == 0, "A's ⌘V refused")
    try require(hold.paste(board, written: b, restoreAfter: 0.3, check: { nil }, send: { sent += 1; return true }) == nil && sent == 1, "B's ⌘V")
    // Within the ⌘V's read: neither a write (any stream) nor a put-back.
    guard case .wait = hold.write("C", to: board, snapshot: nil) else { throw Failure("a write right after a ⌘V must wait") }
    try require(hold.restoreNow(board) == false && env.nsBoard.string(forType: .string) == "B", "the put-back waits too")
    usleep(500_000)
    try require(env.nsBoard.string(forType: .string) == "original" && !hold.holding, "the owner's original back: \(String(describing: env.nsBoard.string(forType: .string)))")
    try require(hold.sample(board).internal, "the put-back is known as this process's change")
    // Nothing held and no save: nothing is written.
    try require(hold.write("C", to: board, snapshot: nil) == .unsaved && env.nsBoard.string(forType: .string) == "original", "no save, no write")
    // A snapshot of a board that changed since it was read: nothing written.
    let old = board.saveItems(maxBytes: 1 << 20, maxTypes: 8, deadline: desktopHostMicros() + 1_000_000).map { (items: $0, count: env.nsBoard.changeCount) }
    env.nsBoard.clearContents(); env.nsBoard.setString("newer", forType: .string)
    try require(hold.write("D", to: board, snapshot: old) == .changed && env.nsBoard.string(forType: .string) == "newer" && !hold.holding, "stale snapshot refused")
}

/// A pasteboard on which another writer clears the board right after this process's clearing
/// (`interleave`), or that refuses every put-back (`refuseRestores`).
final class ContestedBoard: DesktopPasteboard {
    // Recursive: the writer's check reads the count again under the write (Astra r16), as on a real board.
    private let lock = NSRecursiveLock()
    private var count = 0, text: String? = "owner's"
    var interleave = false, refuseRestores = false, refuseWrites = false
    /// Astra r18: the board's content cannot be saved (until the owner copies something new).
    private var unsaveable = false
    func setUnsaveable(_ on: Bool) { lock.withLock { unsaveable = on } }
    func ownerCopies(_ string: String) { lock.withLock { text = string; count += 1; unsaveable = false } }
    func setRefuseRestores(_ on: Bool) { lock.withLock { refuseRestores = on } }
    var changeCount: Int { let d = lock.withLock { countDelay }; if d > 0 { usleep(d) }; return lock.withLock { count } }
    private var countDelay: UInt32 = 0
    func setCountDelay(_ micros: UInt32) { lock.withLock { countDelay = micros } }
    func setString(_ string: String) { lock.withLock { text = string; count += 1 } }
    func string() -> String? { lock.withLock { text } }
    func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]? {
        lock.withLock { unsaveable ? nil : [["public.utf8-plain-text": Data((text ?? "").utf8)]] }
    }
    func writeString(_ string: String, ifCount expected: Int?, check: () -> Bool) -> DesktopBoardWrite {
        lock.withLock {
            if let expected, count != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
            guard check() else { return DesktopBoardWrite(ok: false, cleared: nil) }
            count += 1; let c = count; text = string
            if refuseWrites { text = nil; return DesktopBoardWrite(ok: false, cleared: c) }
            if interleave { count += 1; text = "someone else's" }
            return DesktopBoardWrite(ok: count == c, cleared: c)
        }
    }
    func restore(_ items: [[String: Data]], ifCount expected: Int?) -> DesktopBoardWrite {
        lock.withLock {
            if let expected, count != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
            count += 1
            if refuseRestores { text = nil; return DesktopBoardWrite(ok: false, cleared: count) }
            text = items.first?["public.utf8-plain-text"].map { String(decoding: $0, as: UTF8.self) }
            return DesktopBoardWrite(ok: true, cleared: count)
        }
    }
}

test("b107 Astra r2：别人在我们清空后立刻写入：不认作自己的写入、不 ⌘V、不覆盖；放回一直被拒时保存不丢、也不再写") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let board = ContestedBoard()
    let hold = DesktopClipboardHold()
    board.interleave = true
    let r = hold.write("中", to: board, snapshot: (items: board.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, count: board.changeCount))
    try require(r == .refused && board.string() == "someone else's" && !hold.holding, "theirs is never adopted nor overwritten: \(r)")
    board.interleave = false
    // Put-backs refused: the save is kept through the retries and after; no other text goes on.
    let savedRetry = DesktopClipboardHold.retryAfter
    DesktopClipboardHold.retryAfter = 0.05
    defer { DesktopClipboardHold.retryAfter = savedRetry }
    var stuck = 0
    hold.onStuck = { stuck += 1 }
    guard case .written(let w) = hold.write("中", to: board, snapshot: (items: [["public.utf8-plain-text": Data("owner's 2".utf8)]], count: board.changeCount)) else { throw Failure("not written") }
    board.refuseRestores = true
    _ = w
    try require(hold.restoreNow(board) == false, "refused")
    usleep(400_000)
    try require(hold.holding && stuck == 1, "kept after the retries (\(stuck))")
    try require(hold.write("文", to: board, snapshot: nil) == .refused && board.string() == nil, "no other text over a pending put-back")
    board.refuseRestores = false
    try require(hold.restoreNow(board) && board.string() == "owner's 2" && !hold.holding, "put back at the next chance")
}

test("b107 Astra r1：长文字途中手机换窗口：立即停下、回执失败、剪贴板放回；之后的消息照常") {
    let saved = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": String(repeating: "a", count: 300), "id": 1])
    usleep(150_000)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    let done = phone.expect("text_done", 2)
    try require(done?["ok"] as? Bool == false && done?["reason"] as? String == "superseded", "stopped: \(String(describing: done))")
    let typed = env.lock.withLock { env.keyed.count }
    try require(typed > 0 && typed < 100, "stopped early: \(typed) keys")
    try require(phone.expect("stream", 2) != nil, "the watch that stopped it goes ahead")
    usleep(200_000)
    try require(env.lock.withLock { env.keyed.count } == typed, "nothing after the stop")
}

test("b107 Astra r1：锁定的 text{id} 也有回执；复制前先放回剪贴板，放回不当成 ⌘C 的结果") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteClipboardRestore = 0.8
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's secret", forType: .string)
    let (service, phone, _) = watching(env, 60)
    phone.send(["t": "text", "text": "中", "id": 1])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "pasted")
    try require(env.nsBoard.string(forType: .string) == "中", "held")
    phone.send(["t": "copy", "id": 5])
    let c = phone.expect("clipboard", 3)
    try require(c?["changed"] as? Bool == false && c?["string"] == nil, "the put-back is never sent as a copy: \(String(describing: c))")
    try require(env.nsBoard.string(forType: .string) == "owner's secret", "put back before the ⌘C")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged()
    _ = phone.expect("mac_state")
    phone.send(["t": "text", "text": "x", "id": 2])
    let l = phone.expect("text_done", 2)
    try require(l?["ok"] as? Bool == false && l?["reason"] as? String == "locked", "locked: \(String(describing: l))")
}

// Hold the page past the initial set of probes. Require every precondition
// so a timeout or a refused input cannot pass a negative test by accident.
func drainFocusChecks(_ phone: Client, _ env: FakeEnvironment, seq: Int, x: CGFloat = 500) throws {
    // The wire deliberately coalesces pending negative replies. Count real
    // per-point AX hit tests, not packets. At least one reply must arrive.
    let until = desktopHostMicros() + 2_000_000
    var answered = false
    func probes() -> Int { env.lock.withLock { env.focusHits.filter { abs($0.x - x) < 1 }.count } }
    while desktopHostMicros() < until {
        if let answer = phone.expect("click_focus", 0.08) {
            guard answer["seq"] as? Int == seq else { continue }
            try require(answer["state"] as? String != "editable", "unconfirmed field")
            answered = true
        } else if probes() == 6 && answered {
            // The hit test can be counted just before its answer is sent.
            while let extra = phone.expect("click_focus", 0.05) {
                try require(extra["state"] as? String != "editable", "unconfirmed final reply")
            }
            return
        }
    }
    throw Failure("expected six checks at x=\(x), saw \(probes()), seq=\(seq) replied=\(answered)")
}

test("延迟焦点：六轮探测后同位置才确认，自动变画质不丢编号，同窗重开作废") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env, 42, ["req": 220])
    _ = service
    // Window 42 is (100,50) 800×600. The click is at (500,350).
    let here = CGRect(x: 400, y: 330, width: 240, height: 40)
    let away = CGRect(x: 140, y: 80, width: 160, height: 36)
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "seq": 501])
    try drainFocusChecks(phone, env, seq: 501)
    let raises = env.lock.withLock { env.forwarded }
    phone.send(["t": "quality", "mode": "data_saver"])
    let updated = phone.expect("stream", 2)
    try require(updated?["quality"] as? String == "data_saver" && updated?["req"] as? Int == 220, "same watch after quality")
    try require(env.lock.withLock { env.forwarded } == raises, "a quality change cannot raise the window again")
    let before = env.lock.withLock { env.focus[42] = away; return env.focusProbes }
    var skipped: [(UInt8, Data)] = []
    let other = phone.expect("focus", 1, skipped: &skipped)
    try require(other?["rect"] != nil && other?["seq"] == nil && env.lock.withLock { env.focusProbes > before }
        && !skipped.contains(where: { Client.json($0)?["t"] as? String == "click_focus" }),
        "a confirmed but unrelated late field cannot summon the keyboard")
    env.lock.withLock { env.focus[42] = here }
    let late = phone.expect("click_focus", 1.2)
    try require(late?["seq"] as? Int == 501 && late?["state"] as? String == "editable" && late?["rect"] != nil,
                "the actual field confirmed at the tap: \(String(describing: late))")
    let report = phone.expect("focus", 1)
    try require(report?["seq"] as? Int == 501 && report?["req"] as? Int == 220, "the same click and watch")
    try require(phone.expect("click_focus", 0.35) == nil, "only once")

    env.lock.withLock { env.focus[42] = nil }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "seq": 502])
    try require(phone.expect("click_focus", 1)?["seq"] as? Int == 502, "fresh click")
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "req": 221])
    try require(phone.expect("stream", 3)?["req"] as? Int == 221, "actually reopened")
    let rechecked = env.lock.withLock { env.focus[42] = here; return env.focusProbes }
    try require(phone.expect("click_focus", 0.55) == nil && env.lock.withLock { env.focusProbes > rechecked },
                "a reopened window is a different watch")
}

test("延迟焦点：输入、换窗、过期不会借用旧的光标位置") {
    for action in ["key", "text", "paste", "scroll", "switch", "expired"] {
        let env = FakeEnvironment()
        let (service, phone) = watched(env)
        _ = service
        let started = desktopHostMicros()
        phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "seq": 710])
        try drainFocusChecks(phone, env, seq: 710)
        switch action {
        case "key":
            phone.send(["t": "input", "kind": "key", "key_code": 48, "modifiers": []])
            for _ in 0..<100 {
                if env.lock.withLock({ env.posted.last?.0 == .key(code: 48, modifiers: []) }) { break }
                usleep(5_000)
            }
            try require(env.lock.withLock { env.posted.last?.0 == .key(code: 48, modifiers: []) }, "Tab actually reached the window")
        case "text":
            phone.send(["t": "text", "text": "a", "id": 1])
            try require(phone.expect("text_done", 1)?["ok"] as? Bool == true, "text posted")
        case "paste":
            phone.send(["t": "paste", "string": "a"])
            try require(phone.expect("pasted", 1) != nil, "paste posted")
        case "scroll":
            phone.send(["t": "input", "kind": "scroll", "dx": 0, "dy": 18, "x": 0.5, "y": 0.5])
            for _ in 0..<100 {
                if env.lock.withLock({ env.posted.last?.0 == .scroll(dx: 0, dy: 18) }) { break }
                usleep(5_000)
            }
            try require(env.lock.withLock { env.posted.last?.0 == .scroll(dx: 0, dy: 18) }, "scroll delivered")
        case "switch":
            phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556, "req": 711])
            try require(phone.expect("stream", 1)?["req"] as? Int == 711, "watch moved")
        default: Thread.sleep(forTimeInterval: 1.65)
        }
        let elapsed = desktopHostMicros() - started
        try require(action == "expired" ? elapsed > 2_400_000 : elapsed < 2_050_000, "exercise the intended deadline, \(action) \(elapsed)")
        let before = env.lock.withLock {
            env.focus[42] = CGRect(x: 380, y: 330, width: 240, height: 40)
            env.focus[43] = env.focus[42]
            return env.focusProbes
        }
        try require(phone.expect("click_focus", 0.60) == nil && env.lock.withLock { env.focusProbes > before }, action)
    }
}

test("延迟焦点：连续点按由最后一处决定，密码框迟到也保持掩码") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    for i in 1...5 {
        phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "seq": i])
    }
    // The fake secure probe is at x=110...410, y=610...640 in global points.
    phone.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.96, "seq": 6])
    let start = desktopHostMicros()
    try drainFocusChecks(phone, env, seq: 6, x: 260)
    try require(desktopHostMicros() - start > 800_000, "rapid earlier taps do not spend the last tap's timer")
    env.lock.withLock { env.focus[42] = CGRect(x: 380, y: 330, width: 240, height: 40) }
    var skipped: [(UInt8, Data)] = []
    try require(phone.expect("focus", 1, skipped: &skipped)?["rect"] != nil
        && !skipped.contains(where: { Client.json($0)?["t"] as? String == "click_focus" }), "earlier tap is not eligible")
    env.lock.withLock { env.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true) }
    let a = phone.expect("click_focus", 1)
    try require(a?["seq"] as? Int == 6 && a?["secure"] as? Bool == true && a?["state"] as? String == "editable",
                "only the last tap, secure")
}

test("b107 Astra r1：旧手机（无编号）的 click_focus 照旧：editable 只看 AX，回答次数不缩短") {
    let env = FakeEnvironment()
    env.lock.withLock { env.shape = .iBeam }
    let (service, phone) = watched(env)
    _ = service
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    var answers: [[String: Any]] = []
    while let o = phone.expect("click_focus", 1.2) { answers.append(o) }
    try require(!answers.isEmpty && answers.allSatisfy { $0["editable"] as? Bool == false && $0["seq"] == nil }, "editable as before: \(answers)")
    try require(answers.count > 1, "not cut short by the cursor: \(answers.count)")
    // A focused password field is flagged on the plain focus update too (Tab moves it).
    let env2 = FakeEnvironment()
    env2.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true)
    let (service2, phone2, _) = watching(env2)
    _ = service2
    let f = phone2.firstFocusAndPicture()
    try require(f?["secure"] as? Bool == true && f?["rect"] != nil, "focus: \(String(describing: f))")
}

test("b107 Astra r2：换走观看时排队的文字也不打；同一窗口重新观看（转屏、调整）不打断正在打的字；心跳不排队") {
    let saved = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": String(repeating: "a", count: 300), "id": 1])
    phone.send(["t": "text", "text": "bbb", "id": 2])
    phone.send(["t": "ping", "n": 9])
    var skipped: [(UInt8, Data)] = []
    try require(phone.expect("pong", 1, skipped: &skipped) != nil, "the ping answered while the text types")
    phone.send(["t": "unwatch"])
    var dones: [Int: String] = [:]
    for _ in 0..<2 { if let d = phone.expect("text_done", 2) { dones[d["id"] as? Int ?? -1] = d["reason"] as? String } }
    try require(dones[1] == "superseded" && dones[2] == "superseded", "both stopped: \(dones)")
    usleep(200_000)
    let codes = env.lock.withLock { env.keyed.flatMap { $0 }.map(\.code) }
    try require(!codes.contains(1) && codes.count < 150, "nothing of the queued text typed: \(codes.count) keys")
    // The same window watched again (a turned phone): the typing goes on to the end.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    phone2.send(["t": "text", "text": String(repeating: "c", count: 60), "id": 3])
    usleep(100_000)
    phone2.send(["t": "watch", "window_id": 60, "width": 2556, "height": 1179])
    let done = phone2.expect("text_done", 4)
    try require(done?["ok"] as? Bool == true && env2.lock.withLock { env2.keyed.count } == 60, "not interrupted: \(String(describing: done))")
}

test("b107 首帧和焦点：两种先后都保留，任意一个缺失不能通过") {
    let focus = DesktopWire.control(["t": "focus", "window_id": 42, "secure": true])
    let video = DesktopWire.video(key: true, timestampMicros: 1, bitstream: Data([9]))
    for (bytes, complete) in [(focus + video, true), (video + focus, true), (focus, false), (video, false)] {
        let (a, b) = socketPair()
        let phone = Client(b)
        let sent = bytes.withUnsafeBytes { write(a, $0.baseAddress, $0.count) }
        close(a)
        try require(sent == bytes.count, "incomplete fixture")
        let result = phone.firstFocusAndPicture(0.3)
        try require(complete ? result?["secure"] as? Bool == true : result == nil, "requires both frames, in either order")
    }
}

test("b107 Astra r2：重新打开同一窗口时再告诉一次焦点（含密码框）；点击后旧焦点框不当作这次点击的答案；focus 带最近的点击编号") {
    let env = FakeEnvironment()
    env.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true)
    let (service, phone, _) = watching(env, 42, ["req": 17])
    _ = service
    let initial = phone.firstFocusAndPicture()
    try require(initial?["secure"] as? Bool == true && initial?["req"] as? Int == 17, "first watch")
    phone.send(["t": "unwatch"])
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "req": 18])
    try require(phone.expect("stream")?["req"] as? Int == 18, "new stream after reopening")
    let reopened = phone.firstFocusAndPicture()
    try require(reopened?["secure"] as? Bool == true && reopened?["req"] as? Int == 18, "told again after reopening")
    // A field already focused (bottom left); a numbered click far from it: not this click's field.
    let env2 = FakeEnvironment()
    env2.probe = DesktopFocusProbe(role: "AXTextField", subrole: nil, web: false, focused: true)
    let (service2, phone2, _) = watching(env2)
    _ = service2
    try require(phone2.firstFocusAndPicture()?["rect"] != nil, "the field is focused")
    phone2.send(["t": "input", "kind": "click", "x": 0.9, "y": 0.1, "seq": 5])
    let a = phone2.expect("click_focus", 2)
    try require(a?["seq"] as? Int == 5 && a?["state"] as? String == "unknown" && a?["rect"] == nil && a?["editable"] as? Bool == true,
                "stale field: unknown, no rect (editable keeps its old meaning): \(String(describing: a))")
    // At the field itself: editable with its rect.
    phone2.send(["t": "input", "kind": "click", "x": 0.2, "y": 0.97, "seq": 6])
    var b: [String: Any]?
    for _ in 0..<8 { if let o = phone2.expect("click_focus", 1), o["seq"] as? Int == 6 { b = o; break } }
    try require(b?["state"] as? String == "editable" && b?["rect"] != nil, "the field clicked: \(String(describing: b))")
    env2.lock.withLock { env2.probe = DesktopFocusProbe(role: "AXTextField", subrole: "AXSecureTextField", web: false, focused: true) }
    var f: [String: Any]?
    for _ in 0..<8 { if let o = phone2.expect("focus", 1) { f = o; break } }
    try require(f?["secure"] as? Bool == true && f?["seq"] as? Int == 6, "focus carries the latest click's number: \(String(describing: f))")
}

test("b107 Astra r3：停下的文字后面排着的回车不发；按排队后的目标判断换窗口；远程文字不在会话队列上等输入锁") {
    let saved = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": String(repeating: "a", count: 300), "id": 1])
    phone.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5])
    phone.send(["t": "input", "kind": "up", "x": 0.5, "y": 0.5])
    phone.send(["t": "unwatch"])
    try require(phone.expect("text_done", 2)?["reason"] as? String == "superseded", "stopped")
    usleep(300_000)
    let returns = env.lock.withLock { env.posted.filter { $0.0 == .key(code: 36, modifiers: []) } }
    try require(returns.isEmpty, "the queued Return is not sent: \(returns.count)")
    // Watch 60 → (queued) watch 42 → text for 42 → watch 60 again: the text was for 42, not typed.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    phone2.send(["t": "text", "text": String(repeating: "b", count: 200), "id": 2])
    phone2.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    phone2.send(["t": "text", "text": "ccc", "id": 3])
    phone2.send(["t": "watch", "window_id": 60, "width": 1179, "height": 2556])
    var dones: [Int: String] = [:]
    for _ in 0..<2 { if let d = phone2.expect("text_done", 3) { dones[d["id"] as? Int ?? -1] = d["reason"] as? String } }
    try require(dones[2] == "superseded" && dones[3] == "superseded", "both superseded: \(dones)")
    // Another stream holds the focus lock for 0.6 s: the session queue still answers at once.
    let env3 = FakeEnvironment()
    addRemoteClient(env3)
    let (service3, phone3, _) = watching(env3, 60)
    _ = service3
    let held = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { DesktopSession.focusLock.withLock { held.signal(); usleep(600_000) } }
    held.wait()
    let t0 = Date()
    phone3.send(["t": "text", "text": "xy", "id": 4])
    phone3.send(["t": "ping", "n": 1])
    var sk: [(UInt8, Data)] = []
    try require(phone3.expect("pong", 1, skipped: &sk) != nil && Date().timeIntervalSince(t0) < 0.4, "ping answered while the lock is held: \(Date().timeIntervalSince(t0))")
    let d4 = phone3.expect("text_done", 3)
    try require(d4?["ok"] as? Bool == true && Date().timeIntervalSince(t0) >= 0.5, "typed once the lock was free: \(String(describing: d4))")
}

test("b107 Astra r3：手机粘贴先等远程文字放回主人的剪贴板再拍快照；放弃时回到主人的；服务停止时立即放回") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteClipboardRestore = 5
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    phone.send(["t": "text", "text": "中", "id": 1])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "pasted")
    // Right after the ⌘V (within its read): the phone pastes, and the window then refuses it.
    env.lock.withLock { env.recipient = [false]; env.recipientAsked = 0 }
    phone.send(["t": "paste", "string": "from the phone"])
    var skipped: [(UInt8, Data)] = []
    let err = phone.expect("error", 3, skipped: &skipped)
    try require(err?["code"] as? String == "input_target_lost" && err?["clipboard_restored"] == nil, "abandoned, rolled back: \(String(describing: err))")
    try require(env.nsBoard.string(forType: .string) == "owner's", "the owner's original back: \(String(describing: env.nsBoard.string(forType: .string)))")
    // A remote run's text on the board when the service stops: the owner's back at once.
    env.lock.withLock { env.recipient = [] }
    phone.send(["t": "text", "text": "文", "id": 2])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true && env.nsBoard.string(forType: .string) == "文", "held")
    service.stop()
    try require(service.waitForClipboard(), "drained")
    try require(env.nsBoard.string(forType: .string) == "owner's" && !service.clipboard.holding, "put back on stop: \(String(describing: env.nsBoard.string(forType: .string)))")
}


test("b107 Astra r4：手机粘贴是保存里的一个事务：沿用远程文字的保存、放回被拒时保存不丢、清空后写入失败立即放回；进行中别人不写不按") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let savedRetry = DesktopClipboardHold.retryAfter, savedGap = DesktopClipboardHold.rewriteGap
    DesktopClipboardHold.retryAfter = 0.05; DesktopClipboardHold.rewriteGap = 0.2
    defer { DesktopClipboardHold.retryAfter = savedRetry; DesktopClipboardHold.rewriteGap = savedGap }
    func snap(_ b: ContestedBoard) -> (items: [[String: Data]], count: Int) { (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount) }
    // A remote run holds the owner's save; the phone's paste (its snapshot is of the run's text)
    // takes that save over: given up, the owner's original comes back, not the run's text.
    let b1 = ContestedBoard()
    let h1 = DesktopClipboardHold()
    guard case .written = h1.write("中", to: b1, snapshot: snap(b1)) else { throw Failure("run not written") }
    guard case .written(let p1) = h1.beginOutside("phone", to: b1, snapshot: snap(b1)) else { throw Failure("paste not written") }
    // While it is open: no other write, put-back, ⌘C or ⌘V.
    guard case .wait = h1.write("文", to: b1, snapshot: nil) else { throw Failure("a run's write must wait") }
    guard case .wait = h1.clipboardKey(b1, paste: false, check: { nil }, send: { true }) else { throw Failure("⌘C must wait") }
    try require(h1.restoreNow(b1) == false && b1.string() == "phone", "no put-back under it")
    try require(h1.abandonOutside(b1, written: p1) && b1.string() == "owner's" && !h1.holding, "the owner's original back: \(String(describing: b1.string()))")
    // Its put-back refused: the save is kept (and retried); the phone hears false.
    let b2 = ContestedBoard()
    let h2 = DesktopClipboardHold()
    var stuck = 0
    h2.onStuck = { stuck += 1 }
    guard case .written(let p2) = h2.beginOutside("phone", to: b2, snapshot: snap(b2)) else { throw Failure("not written") }
    b2.refuseRestores = true
    try require(h2.abandonOutside(b2, written: p2) == false && h2.holding, "kept after a refused put-back")
    usleep(300_000)
    try require(h2.holding && stuck == 1, "kept through the retries (\(stuck))")
    b2.refuseRestores = false
    try require(h2.restoreNow(b2) && b2.string() == "owner's", "put back at the next chance")
    // The board cleared and the write refused: the owner's original goes straight back.
    let b3 = ContestedBoard()
    let h3 = DesktopClipboardHold()
    b3.refuseWrites = true
    try require(h3.beginOutside("phone", to: b3, snapshot: snap(b3)) == .refused, "refused")
    try require(b3.string() == "owner's" && !h3.holding, "the original back after the failed write: \(String(describing: b3.string()))")
    // Posted: the pasted text stays (as ever), nothing held; the ⌘V's read is waited out by a ⌘C.
    let b4 = ContestedBoard()
    let h4 = DesktopClipboardHold()
    guard case .written(let p4) = h4.beginOutside("phone", to: b4, snapshot: snap(b4)) else { throw Failure("not written") }
    var sent = 0
    try require(h4.pasteOutside(b4, written: p4, check: { nil }, send: { sent += 1; return true }) == nil && sent == 1, "⌘V")
    try require(b4.string() == "phone" && !h4.holding, "the pasted text stays")
    guard case .wait = h4.clipboardKey(b4, paste: false, check: { nil }, send: { true }) else { throw Failure("⌘C within the read must wait") }
    // A ⌘V that could not be made: not posted, the transaction still open for its rollback.
    let b5 = ContestedBoard()
    let h5 = DesktopClipboardHold()
    guard case .written(let p5) = h5.beginOutside("phone", to: b5, snapshot: snap(b5)) else { throw Failure("not written") }
    try require(h5.pasteOutside(b5, written: p5, check: { nil }, send: { false }) == "post_failed", "not posted")
    try require(h5.abandonOutside(b5, written: p5) && b5.string() == "owner's", "rolled back")
}

test("b107 Astra r4：退出时等已发 ⌘V 读完再放回，放回暂时被拒会重试，最后失败才记一次") {
    let savedRetry = DesktopClipboardHold.retryAfter, savedGap = DesktopClipboardHold.rewriteGap
    DesktopClipboardHold.retryAfter = 0.05; DesktopClipboardHold.rewriteGap = 0.3
    defer { DesktopClipboardHold.retryAfter = savedRetry; DesktopClipboardHold.rewriteGap = savedGap }
    let board = ContestedBoard()
    let hold = DesktopClipboardHold()
    guard case .written(let w) = hold.write("中", to: board, snapshot: (board.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, board.changeCount)) else { throw Failure("not written") }
    try require(hold.paste(board, written: w, restoreAfter: 5, check: { nil }, send: { true }) == nil, "⌘V")
    board.setRefuseRestores(true)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.45) { board.setRefuseRestores(false) }
    let t0 = Date()
    let seen = NSLock()
    var seenDuringRead: String?
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { let v = board.string(); seen.withLock { seenDuringRead = v } }
    try require(hold.finish(board, within: 2), "put back")
    let during = seen.withLock { seenDuringRead }
    try require(during == "中" && Date().timeIntervalSince(t0) >= 0.3, "the ⌘V's read waited out (\(String(describing: during)))")
    try require(board.string() == "owner's" && !hold.holding, "the owner's back after the refusals")
    // Never put back in time: false, reported once.
    let b2 = ContestedBoard()
    let h2 = DesktopClipboardHold()
    var stuck = 0
    h2.onStuck = { stuck += 1 }
    guard case .written = h2.write("中", to: b2, snapshot: (b2.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b2.changeCount)) else { throw Failure("not written") }
    b2.refuseRestores = true
    try require(h2.finish(b2, within: 0.3) == false && stuck == 1 && h2.holding, "given up, reported once (\(stuck))")
}

test("b107 Astra r4：等剪贴板的复制换窗口后作废、不对新窗口按 ⌘C；普通 ⌘V 等读完并先放回主人的；远程文字失败后排着的回车不发") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteClipboardRestore, DesktopClipboardHold.rewriteGap)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteClipboardRestore = 5; DesktopClipboardHold.rewriteGap = 0.5
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteClipboardRestore = saved.1; DesktopClipboardHold.rewriteGap = saved.2 }
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": "中", "id": 1])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "pasted")
    // Within the ⌘V's read: a copy for 60, then the phone moves to 42.
    phone.send(["t": "copy", "id": 7])
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    var skipped: [(UInt8, Data)] = []
    let c = phone.expect("clipboard", 3, skipped: &skipped)
    try require(c?["changed"] as? Bool == false && c?["reason"] as? String == "superseded" && c?["id"] as? Int == 7, "the copy is given up: \(String(describing: c))")
    usleep(700_000)
    let cmdC = env.lock.withLock { env.posted.filter { $0.0 == .key(code: 8, modifiers: ["cmd"]) } }
    try require(cmdC.isEmpty, "no ⌘C for either window: \(cmdC.count)")
    // An ordinary ⌘V while a run's save is held: after the read, with the owner's own clipboard.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    env2.nsBoard.clearContents(); env2.nsBoard.setString("owner's", forType: .string)
    let (service2, phone2, _) = watching(env2, 60)
    phone2.send(["t": "text", "text": "文", "id": 2])
    try require(phone2.expect("text_done", 2)?["ok"] as? Bool == true, "pasted")
    let t0 = Date()
    phone2.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    var at: [String?] = []
    for _ in 0..<40 { usleep(25_000); at = env2.lock.withLock { zip(env2.posted, env2.boardAtPost).filter { $0.0.0 == .key(code: 9, modifiers: ["cmd"]) }.map(\.1) }; if !at.isEmpty { break } }
    try require(at == ["owner's"] && Date().timeIntervalSince(t0) >= 0.3 && !service2.clipboard.holding, "the owner's pasted, after the read: \(at)")
    // A remote text that does not arrive whole: the Return queued after it is not sent.
    let env3 = FakeEnvironment()
    addRemoteClient(env3)
    env3.nsBoard.clearContents(); env3.nsBoard.setString("owner's", forType: .string)
    DesktopSession.remotePasteSettle = 0.3
    let (service3, phone3, _) = watching(env3, 60)
    _ = service3
    phone3.send(["t": "text", "text": "a中", "id": 3])
    phone3.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5])
    usleep(150_000)
    env3.nsBoard.clearContents(); env3.nsBoard.setString("owner copied", forType: .string)
    try require(phone3.expect("text_done", 3)?["reason"] as? String == "clipboard_changed", "failed")
    usleep(300_000)
    let returns = env3.lock.withLock { env3.posted.filter { $0.0 == .key(code: 36, modifiers: []) } }
    try require(returns.isEmpty, "no Return after a partial text: \(returns.count)")
}

test("b107 Astra r4：最后检查途中流关闭：远程按键、远程 ⌘V、手机粘贴的 ⌘V 都不发") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteKeyGap)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteKeyGap = saved.1 }
    for (text, label) in [("ab", "stroke"), ("中", "remote ⌘V")] {
        let env = FakeEnvironment()
        addRemoteClient(env)
        env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
        let (service, phone, _) = watching(env, 60)
        env.lock.withLock { env.onStillFront = { env.lock.withLock { env.onStillFront = nil }; DispatchQueue.global().async { service.disconnectAll() }; usleep(150_000) } }
        phone.send(["t": "text", "text": text, "id": 1])
        usleep(600_000)
        let keyed = env.lock.withLock { env.keyed.count }
        try require(keyed == 0, "\(label): nothing after the close (\(keyed))")
    }
    let env = FakeEnvironment()
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 42)
    env.lock.withLock { env.onStillFront = { env.lock.withLock { env.onStillFront = nil }; DispatchQueue.global().async { service.disconnectAll() }; usleep(150_000) } }
    phone.send(["t": "paste", "string": "from the phone"])
    usleep(900_000)
    let cmdV = env.lock.withLock { env.posted.filter { $0.0 == .key(code: 9, modifiers: ["cmd"]) } }
    try require(cmdV.isEmpty && env.nsBoard.string(forType: .string) == "owner's", "paste: no ⌘V, the owner's back: \(cmdV.count) \(String(describing: env.nsBoard.string(forType: .string)))")
}

test("b107 Astra r5：过期快照不清空剪贴板；放回被拒时再要求放回不打断自动重试；放回卡住时手机粘贴不写") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let savedRetry = DesktopClipboardHold.retryAfter, savedGap = DesktopClipboardHold.rewriteGap
    DesktopClipboardHold.retryAfter = 0.05; DesktopClipboardHold.rewriteGap = 0.05
    defer { DesktopClipboardHold.retryAfter = savedRetry; DesktopClipboardHold.rewriteGap = savedGap }
    func snap(_ b: ContestedBoard) -> (items: [[String: Data]], count: Int) { (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount) }
    // Two phones snapshot the owner's clipboard; the first pastes, gives up, puts it back; the
    // second's snapshot is stale now: nothing is cleared, the owner's stays.
    let b1 = ContestedBoard()
    let h1 = DesktopClipboardHold()
    let s1 = snap(b1), s2 = snap(b1)
    guard case .written(let p1) = h1.beginOutside("phone A", to: b1, snapshot: s1) else { throw Failure("A not written") }
    try require(h1.abandonOutside(b1, written: p1) && b1.string() == "owner's", "A rolled back")
    try require(h1.beginOutside("phone B", to: b1, snapshot: s2) == .changed && b1.string() == "owner's" && !h1.holding, "B's stale snapshot: nothing cleared")
    // A refused put-back starts the retries; another request, refused too, leaves them running.
    let b2 = ContestedBoard()
    let h2 = DesktopClipboardHold()
    guard case .written(let w2) = h2.write("中", to: b2, snapshot: snap(b2)) else { throw Failure("not written") }
    _ = w2
    b2.setRefuseRestores(true)
    try require(h2.restoreNow(b2) == false, "refused")
    usleep(30_000)
    try require(h2.restoreNow(b2) == false, "refused again")
    b2.setRefuseRestores(false)
    usleep(300_000)
    try require(!h2.holding && b2.string() == "owner's", "the retries put it back: \(String(describing: b2.string()))")
    // Stuck for good: the phone's paste is refused, the save stays.
    let b3 = ContestedBoard()
    let h3 = DesktopClipboardHold()
    guard case .written = h3.write("中", to: b3, snapshot: snap(b3)) else { throw Failure("not written") }
    b3.setRefuseRestores(true)
    _ = h3.restoreNow(b3)
    usleep(300_000)
    try require(h3.beginOutside("phone", to: b3, snapshot: nil) == .refused && h3.holding, "never written over a stuck save")
    // A write that clears and fails with its put-back refused too: reported as lost.
    let b4 = ContestedBoard()
    let h4 = DesktopClipboardHold()
    b4.refuseWrites = true; b4.setRefuseRestores(true)
    try require(h4.beginOutside("phone", to: b4, snapshot: snap(b4)) == .lost && h4.holding, "lost, the save kept for the retries")
    // An AX subrole that could not be read: never told as an ordinary field.
    var probe = DesktopFocusProbe(role: "AXTextField", subrole: nil)
    try require(!probe.maybeSecure, "a plain field")
    probe.subroleUnknown = true
    try require(probe.maybeSecure, "unknown subrole: as a password field")
}

test("b107 Astra r5：普通 ⌘V 在最后检查时 Mac 锁了不发；最后检查途中收到的回车在文字失败后不发；换窗口后的新文字照常打") {
    let saved = (DesktopSession.remotePasteSettle, DesktopSession.remoteKeyGap)
    DesktopSession.remotePasteSettle = 0.05; DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remotePasteSettle = saved.0; DesktopSession.remoteKeyGap = saved.1 }
    let env = FakeEnvironment()
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.onStillFront = { env.lock.withLock { env.mac = lockedState; env.onStillFront = nil } } }
    phone.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    usleep(400_000)
    let cmdV = env.lock.withLock { env.posted.filter { $0.0 == .key(code: 9, modifiers: ["cmd"]) } }
    try require(cmdV.isEmpty, "no ⌘V once locked: \(cmdV.count)")
    // A Return received while the text's key is being checked (that check then fails).
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    env2.lock.withLock {
        env2.recipient = [false]
        env2.onRecipient = { phone2.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5]); usleep(150_000) }
    }
    phone2.send(["t": "text", "text": "ab", "id": 1])
    let d = phone2.expect("text_done", 3)
    try require(d?["ok"] as? Bool == false, "failed: \(String(describing: d))")
    usleep(300_000)
    let returns = env2.lock.withLock { env2.posted.filter { $0.0 == .key(code: 36, modifiers: []) } }
    try require(returns.isEmpty, "the Return received meanwhile is not sent: \(returns.count)")
    // Text for 60 stopped by a watch of 42: the text that follows, for 42, is typed.
    let env3 = FakeEnvironment()
    addRemoteClient(env3)
    let (service3, phone3, _) = watching(env3, 60)
    _ = service3
    phone3.send(["t": "text", "text": String(repeating: "a", count: 200), "id": 2])
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    phone3.send(["t": "text", "text": "fresh", "id": 3])
    var dones: [Int: Bool] = [:]
    for _ in 0..<2 { if let x = phone3.expect("text_done", 3) { dones[x["id"] as? Int ?? -1] = x["ok"] as? Bool } }
    try require(dones[2] == false && dones[3] == true, "the first stopped, the second typed: \(dones)")
    try require(env3.lock.withLock { env3.typed.joined() }.contains("fresh"), "typed into 42")
}

/// Every control message for `seconds` (Astra r6 tests: several replies in any order).
func collect(_ c: Client, _ seconds: Double) -> [[String: Any]] {
    var out: [[String: Any]] = []
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline, let f = c.next(max(0.01, deadline.timeIntervalSinceNow)) { if let o = Client.json(f) { out.append(o) } }
    return out
}

test("b107 Astra r6：打不开的新窗口不把它的输入送进旧窗口；排队的拷贝在离开时作废；正在准备的远程文字被取代时马上回答") {
    let saved = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved }
    // Text for 60, then a watch of a window that is not there, its text and a Return.
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    phone.send(["t": "text", "text": String(repeating: "a", count: 120), "id": 1])
    phone.send(["t": "watch", "window_id": 999, "width": 1179, "height": 2556])
    phone.send(["t": "text", "text": "zz", "id": 2])
    phone.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5])
    let got = collect(phone, 2)
    let doneList = got.filter { $0["t"] as? String == "text_done" }
    try require(doneList.count == 2 && Set(doneList.compactMap { $0["id"] as? Int }) == [1, 2], "each text answered once: \(doneList)")
    let dones = Dictionary(doneList.map { ($0["id"] as? Int ?? -1, $0) }, uniquingKeysWith: { a, _ in a })
    try require(got.contains { $0["t"] as? String == "error" && $0["code"] as? String == "window_not_found" }, "the watch refused")
    try require(dones[1]?["ok"] as? Bool == false && dones[2]?["ok"] as? Bool == false && dones[2]?["reason"] as? String == "superseded", "both answered, the second superseded: \(dones)")
    let typed = env.lock.withLock { env.keyed.flatMap { $0 }.map(\.character).joined() }, returns = env.lock.withLock { env.posted.filter { $0.0 == .key(code: 36, modifiers: []) } }
    try require(!typed.contains("z") && returns.isEmpty, "nothing of the new window's typed into the old one: \(typed.suffix(8)) returns \(returns.count)")
    // A copy queued behind a remote text, then unwatch: answered superseded, no ⌘C.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    phone2.send(["t": "text", "text": String(repeating: "b", count: 120), "id": 3])
    phone2.send(["t": "copy", "id": "c1"])
    phone2.send(["t": "unwatch"])
    let reply = phone2.expect("clipboard", 3)
    try require(reply?["changed"] as? Bool == false && reply?["reason"] as? String == "superseded", "copy superseded: \(String(describing: reply))")
    usleep(200_000)
    try require(env2.lock.withLock { env2.posted.filter { $0.0 == .key(code: 8, modifiers: ["cmd"]) } }.isEmpty, "no ⌘C to the window left")
    // A remote text still being made the recipient (slow) when the phone moves on: answered now.
    let env3 = FakeEnvironment()
    addRemoteClient(env3)
    let (service3, phone3, _) = watching(env3, 60)
    _ = service3
    env3.lock.withLock { env3.prepareDelay = 900 }
    phone3.send(["t": "text", "text": "late", "id": 4])
    usleep(100_000)
    let t0 = Date()
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    let d = phone3.expect("text_done", 3)
    try require(d?["ok"] as? Bool == false && d?["reason"] as? String == "superseded" && Date().timeIntervalSince(t0) < 0.6, "answered at once: \(String(describing: d)) \(Date().timeIntervalSince(t0))")
    usleep(1_000_000)
    try require(env3.lock.withLock { env3.keyed.isEmpty && env3.typed.isEmpty }, "never typed")
    // The phone's number for its watch comes back on the stream.
    let env4 = FakeEnvironment()
    let (service4, _, stream) = watching(env4, 42, ["req": 7])
    _ = service4
    try require(stream?["req"] as? Int == 7, "req echoed: \(String(describing: stream))")
}

test("b107 Astra r6：最后一次放回成功后手机粘贴先重拍快照；Mac 已锁（通知未到）时不写剪贴板；剪贴板工作之后再核对接收窗口；按键盘布局的 ⌘C ⌘V") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let savedRetry = DesktopClipboardHold.retryAfter
    DesktopClipboardHold.retryAfter = 0.05
    defer { DesktopClipboardHold.retryAfter = savedRetry }
    func snap(_ b: ContestedBoard) -> (items: [[String: Data]], count: Int) { (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount) }
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    guard case .written = h.write("中", to: b, snapshot: snap(b)) else { throw Failure("not written") }
    b.setRefuseRestores(true)
    _ = h.restoreNow(b)
    usleep(300_000)
    b.setRefuseRestores(false)
    try require(h.beginOutside("phone", to: b, snapshot: nil) == .changed && b.string() == "owner's" && !h.holding, "put back, nothing written: \(String(describing: b.string()))")
    // Locked on the Mac, its notice not yet handled: the phone's paste writes nothing.
    let env = FakeEnvironment()
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.mac = lockedState }
    phone.send(["t": "paste", "string": "secret"])
    usleep(900_000)
    try require(env.nsBoard.string(forType: .string) == "owner's", "board untouched: \(String(describing: env.nsBoard.string(forType: .string)))")
    try require(env.lock.withLock { env.posted.filter { $0.0 == .key(code: 9, modifiers: ["cmd"]) } }.isEmpty, "no ⌘V")
    // The recipient changed during the clipboard work: no ordinary ⌘V.
    let env2 = FakeEnvironment()
    let (service2, phone2, _) = watching(env2, 42)
    _ = service2
    env2.lock.withLock { env2.recipient = [false]; env2.recipientAsked = 0 }
    phone2.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    usleep(400_000)
    try require(env2.lock.withLock { env2.posted.filter { $0.0 == .key(code: 9, modifiers: ["cmd"]) } }.isEmpty, "no ⌘V to another window")
    // A layout whose Command layer has C and V swapped: the phone's copy and paste use its keys.
    let env3 = FakeEnvironment()
    env3.lock.withLock {
        env3.layout = DesktopKeyLayout.build(id: "swapped", translate: { code, _, _ in code < 26 ? (String(UnicodeScalar(UInt8(97 + code))), false) : (nil, false) },
                                             command: { $0 == 9 ? "c" : $0 == 8 ? "v" : nil })
    }
    let (service3, phone3, _) = watching(env3, 42)
    _ = service3
    phone3.send(["t": "copy", "id": "k"])
    _ = phone3.expect("clipboard", 3)
    try require(env3.lock.withLock { env3.posted.contains { $0.0 == .key(code: 9, modifiers: ["cmd"]) } }, "copy posts the layout's C")
    phone3.send(["t": "paste", "string": "x"])
    _ = phone3.expect("pasted", 3)
    try require(env3.lock.withLock { env3.posted.last?.0 } == .key(code: 8, modifiers: ["cmd"]), "paste posts the layout's V")
}

test("b107 Astra r7：另一目标的失败不抹掉这一目标的；普通 ⌘V 被拒之后同时收到的回车不发；放回期间拿不到锁/核对过期就重来；取消在收到时就生效") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let saved = (DesktopSession.remoteKeyGap, DesktopClipboardHold.exactFreshness)
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved.0; DesktopClipboardHold.exactFreshness = saved.1 }
    // An ordinary ⌘V refused at the exact check; a Return received while it was handled.
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.recipient = [false]; env.recipientAsked = 0; env.prepareDelay = 200 }
    phone.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    usleep(50_000)
    phone.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5])
    usleep(900_000)
    let posted = env.lock.withLock { env.posted.map(\.0) }
    try require(!posted.contains(.key(code: 9, modifiers: ["cmd"])) && !posted.contains(.key(code: 36, modifiers: [])), "neither the ⌘V nor the Return: \(posted)")
    // An unwatch received while the first remote key is being checked: that key is not posted.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    env2.lock.withLock { env2.onRecipient = { phone2.send(["t": "unwatch"]); usleep(150_000) } }
    phone2.send(["t": "text", "text": "ab", "id": 1])
    let d = phone2.expect("text_done", 3)
    try require(d?["ok"] as? Bool == false, "stopped: \(String(describing: d))")
    try require(env2.lock.withLock { env2.keyed.isEmpty }, "no key after the unwatch was received: \(env2.lock.withLock { env2.keyed.count })")
    // The exact check before a clipboard key goes stale while the board is read: asked again.
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    DesktopClipboardHold.exactFreshness = 0.05
    var sent = 0
    b.setCountDelay(80_000)
    let r = h.clipboardKey(b, paste: true, prepare: { nil }, check: { nil }, send: { sent += 1; return true })
    b.setCountDelay(0)
    try require(r == .wait(0) && sent == 0, "a stale check never posts: \(r)")
    try require(h.clipboardKey(b, paste: true, prepare: { nil }, check: { nil }, send: { sent += 1; return true }) == .posted(b.changeCount) && sent == 1, "a fresh one does")
    // The stream closed (or the Mac locked) while waiting for the hold: nothing is written.
    let b2 = ContestedBoard()
    let h2 = DesktopClipboardHold()
    let before = b2.changeCount
    try require(h2.beginOutside("x", to: b2, snapshot: (b2.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, before), check: { false }) == .refused
                && b2.changeCount == before && b2.string() == "owner's", "nothing written")
    try require(h2.write("x", to: b2, snapshot: (b2.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, before), check: { false }) == .refused
                && b2.changeCount == before, "nor by a remote run")
    // A drain of the service that stopped never restores a later transaction (a save reused by it).
    let b3 = ContestedBoard()
    let h3 = DesktopClipboardHold()
    guard case .written = h3.write("one", to: b3, snapshot: (b3.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b3.changeCount)) else { throw Failure("one") }
    let token = h3.transactionToken
    guard case .written(let two) = h3.write("two", to: b3, snapshot: nil) else { throw Failure("two reuses the save") }
    try require(h3.finish(b3, within: 0.3, token: token) && h3.owns(b3, written: two) && b3.string() == "two", "the later transaction keeps the board")
}

test("b107 Astra r8/r9：排队过久的 ⌘V 之后的回车不发；写剪贴板前最后才核对（写入器里再核对一次）；最后的核对慢了也要重来；放回请求只对当时的那一笔") {
    // (Astra r10: these single-hold scenarios predate the in-flight rule, which has its own test;
    // the hold here plays both runs.)
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let saved = (DesktopSession.staleInputMicros, DesktopClipboardHold.exactFreshness)
    defer { DesktopSession.staleInputMicros = saved.0; DesktopClipboardHold.exactFreshness = saved.1 }
    // A ⌘V that waited too long on the session queue; a Return received while it waited (fresh).
    // (Astra r9 P2: seeded by a remote text, whose recipient check runs the hook; the hook's run
    // and the remote key typed are asserted, so the two keys under test were really sent.)
    DesktopSession.staleInputMicros = 150_000
    let savedGap = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = savedGap }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    var hookRan = false
    env.lock.withLock {
        env.onRecipient = {
            phone.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
            usleep(250_000)
            phone.send(["t": "input", "kind": "key", "key_code": 36, "x": 0.5, "y": 0.5])
            usleep(50_000)
            hookRan = true
        }
    }
    phone.send(["t": "text", "text": "a", "id": 1])
    let done = phone.expect("text_done", 3)
    usleep(600_000)
    DesktopSession.staleInputMicros = saved.0
    let posted = env.lock.withLock { env.posted.map(\.0) }
    try require(hookRan && done?["ok"] as? Bool == true && env.lock.withLock { !env.keyed.isEmpty }, "the seed typed and both keys sent: \(String(describing: done))")
    try require(!posted.contains(.key(code: 9, modifiers: ["cmd"])) && !posted.contains(.key(code: 36, modifiers: [])), "neither the stale ⌘V nor the Return after it: \(posted)")
    // The eligibility check runs after the board's count is read (a slow read), right before the write.
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    let snap = (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount)
    b.setCountDelay(80_000)
    let t0 = desktopHostMicros()
    var checkedAfter: UInt64 = 0
    _ = h.beginOutside("x", to: b, snapshot: snap, check: { checkedAfter = desktopHostMicros() &- t0; return false })
    b.setCountDelay(0)
    try require(checkedAfter >= 80_000 && b.string() == "owner's" && !h.holding, "checked after the read, nothing kept: \(checkedAfter)")
    // The final checks themselves slow: the exact recipient is checked again, nothing posted.
    DesktopClipboardHold.exactFreshness = 0.05
    var sent = 0
    let r = h.clipboardKey(b, paste: true, prepare: { nil }, check: { usleep(80_000); return nil }, send: { sent += 1; return true })
    try require(r == .wait(0) && sent == 0, "stale after the final checks: \(r)")
    guard case .written(let c) = h.write("p", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount)) else { throw Failure("p") }
    let why = h.paste(b, written: c, restoreAfter: 0.05, checkedAt: desktopHostMicros(), check: { usleep(80_000); return nil }, send: { sent += 1; return true })
    try require(why == DesktopClipboardHold.staleCheck && sent == 0, "remote ⌘V: \(String(describing: why))")
    DesktopClipboardHold.exactFreshness = saved.1
    _ = h.restoreNow(b)
    // Astra r9 #3: the writer's own last count read, then the check (a lock arriving then): nothing
    // cleared, nothing held.
    let b4 = ContestedBoard()
    let h4 = DesktopClipboardHold()
    var calls = 0
    let before4 = b4.changeCount
    try require(h4.beginOutside("x", to: b4, snapshot: (b4.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, before4), check: { calls += 1; return calls < 2 }) == .refused
                && b4.changeCount == before4 && b4.string() == "owner's" && !h4.holding && calls == 2, "refused inside the writer: \(calls)")
    calls = 0
    try require(h4.write("x", to: b4, snapshot: (b4.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, before4), check: { calls += 1; return calls < 2 }) == .refused
                && b4.changeCount == before4 && !h4.holding, "nor by a remote run")
    // A put-back asked for one transaction never undoes a later write (a reused save included).
    let b3 = ContestedBoard()
    let h3 = DesktopClipboardHold()
    guard case .written = h3.write("one", to: b3, snapshot: (b3.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b3.changeCount)) else { throw Failure("one") }
    let token = h3.transactionToken
    guard case .written(let two) = h3.write("two", to: b3, snapshot: nil) else { throw Failure("two") }
    h3.scheduleRestore(b3, after: 0, token: token)
    usleep(300_000)
    try require(h3.owns(b3, written: two) && b3.string() == "two", "the later write keeps the board: \(String(describing: b3.string()))")
}

test("b107 Astra r10：远程写入等 ⌘V 时别人不放回、不写；写入器里被拒时保存、计时与事务都不动") {
    func snap(_ b: ContestedBoard) -> (items: [[String: Data]], count: Int) { (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount) }
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    var tokenA: Int?
    guard case .written(let a) = h.write("A", to: b, snapshot: snap(b), onToken: { tokenA = $0 }) else { throw Failure("A") }
    // Another stream's paste and put-back requests wait while A's write waits for its ⌘V.
    guard case .wait = h.beginOutside("B", to: b, snapshot: snap(b)) else { throw Failure("B should wait") }
    try require(!h.restoreNow(b) && b.string() == "A", "nobody else puts it back: \(String(describing: b.string()))")
    guard case .wait = h.clipboardKey(b, paste: false, check: { nil }, send: { true }) else { throw Failure("a ⌘C waits too") }
    // A's ⌘V; then B adopts the save but is refused inside the writer: nothing of the hold moves.
    try require(h.paste(b, written: a, restoreAfter: 5, check: { nil }, send: { true }) == nil, "A pasted")
    usleep(350_000)   // past the quiet gap
    let token = h.transactionToken
    var calls = 0
    try require(h.beginOutside("B", to: b, snapshot: nil, check: { calls += 1; return calls < 2 }) == .refused, "B refused in the writer")
    try require(h.transactionToken == token && h.holding && b.string() == "A" && h.owns(b, written: a), "state unchanged: token \(h.transactionToken) vs \(token)")
    // A's own run may put it back (its token).
    try require(h.restoreNow(b, token: tokenA) && b.string() == "owner's", "A's own put-back: \(String(describing: b.string()))")
}

test("b107 Astra r11：text_done 带打字那一刻的输入框（plain / secure / remote）；ANSI ⌥⇧⌘V 也走剪贴板闸") {
    let saved = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = saved }
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.field = "plain" }
    phone.send(["t": "text", "text": "ab", "id": 1])
    let d1 = phone.expect("text_done", 3)
    try require(d1?["ok"] as? Bool == true && d1?["field"] as? String == "plain", "plain: \(String(describing: d1))")
    env.lock.withLock { env.field = "secure" }
    phone.send(["t": "text", "text": "pw", "id": 2])
    let d2 = phone.expect("text_done", 3)
    try require(d2?["field"] as? String == "secure", "secure: \(String(describing: d2))")
    // A remote client: "remote", or "secure" while secure keyboard entry is on.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    phone2.send(["t": "text", "text": "x", "id": 3])
    let d3 = phone2.expect("text_done", 3)
    try require(d3?["field"] as? String == "remote", "remote: \(String(describing: d3))")
    env2.lock.withLock { env2.secureInput = true }
    phone2.send(["t": "text", "text": "y", "id": 4])
    let d4 = phone2.expect("text_done", 3)
    try require(d4?["field"] as? String == "secure", "remote, secure input: \(String(describing: d4))")
    try require(DesktopSession.weaker("plain", "unknown") == "unknown" && DesktopSession.weaker("remote", "secure") == "secure", "weaker")
    // A whole display: "unverified", "secure" while secure keyboard entry is on.
    let env3 = FakeEnvironment()
    let (service3, _, phone3) = session3(env3)
    _ = service3
    phone3.send(["t": "watch", "display_id": 1, "width": 2000, "height": 2000]); _ = phone3.expect("stream")
    phone3.send(["t": "text", "text": "d", "id": 5])
    let d5 = phone3.expect("text_done", 3)
    try require(d5?["field"] as? String == "unverified", "display: \(String(describing: d5))")
    env3.lock.withLock { env3.secureInput = true }
    phone3.send(["t": "text", "text": "e", "id": 6])
    let d6 = phone3.expect("text_done", 3)
    try require(d6?["field"] as? String == "secure", "display, secure input: \(String(describing: d6))")
}

test("b107 Astra r11：会话队列被慢准备占着时断开：按下的键由断开的线程松开，且只松开一次") {
    let savedWait = DesktopSession.revokeWait
    DesktopSession.revokeWait = 0.3
    defer { DesktopSession.revokeWait = savedWait }
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    phone.send(["t": "input", "kind": "down", "x": 0.1, "y": 0.1, "button": "left"])
    usleep(300_000)
    func ups() -> Int { env.lock.withLock { env.posted.filter { if case .up = $0.0 { return true }; return false }.count } }
    let downs = env.lock.withLock { env.posted.filter { if case .down = $0.0 { return true }; return false }.count }
    try require(downs == 1, "the press was posted: \(downs)")
    env.lock.withLock { env.prepareDelay = 1500 }
    phone.send(["t": "text", "text": "x"])              // its preparation holds the session queue
    usleep(150_000)
    let t0 = Date()
    service.disconnectAll()
    let took = Date().timeIntervalSince(t0)
    try require(took < 1.0 && ups() == 1, "released by the time the disconnect returned (\(took) s): ups \(ups())")
    usleep(1_800_000)
    env.lock.withLock { env.prepareDelay = 0 }
    try require(ups() == 1, "and never again by the queue: \(ups())")
}

test("b107 Astra r11：放回只对自己仍是当前的那一笔；⌥⇧⌘V（粘贴并匹配样式）也等别人的读取窗口") {
    let savedFlight = DesktopClipboardHold.inFlightLimit
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = savedFlight }
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    var t1: Int?
    guard case .written = h.write("one", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount), onToken: { t1 = $0 }) else { throw Failure("one") }
    guard case .written(let two) = h.write("two", to: b, snapshot: nil) else { throw Failure("two") }
    try require(t1 != nil && t1 != h.transactionToken, "a new transaction")
    try require(!h.restoreNow(b, token: t1) && h.owns(b, written: two) && b.string() == "two", "a stale token puts nothing back: \(String(describing: b.string()))")
    DesktopClipboardHold.inFlightLimit = savedFlight
    // ⌥⇧⌘V while a remote run's save is held: after the read, with the owner's own clipboard.
    let env = FakeEnvironment()
    addRemoteClient(env)
    env.nsBoard.clearContents(); env.nsBoard.setString("owner's", forType: .string)
    let (service, phone, _) = watching(env, 60)
    phone.send(["t": "text", "text": "文", "id": 2])
    try require(phone.expect("text_done", 2)?["ok"] as? Bool == true, "pasted")
    let t0 = Date()
    let style: DesktopInputEvent = .key(code: 9, modifiers: ["alt", "shift", "cmd"])
    phone.send(["t": "input", "kind": "key", "key_code": 9, "modifiers": ["alt", "shift", "cmd"], "x": 0.5, "y": 0.5])
    var at: [String?] = []
    for _ in 0..<40 { usleep(25_000); at = env.lock.withLock { zip(env.posted, env.boardAtPost).filter { $0.0.0 == style }.map(\.1) }; if !at.isEmpty { break } }
    try require(at == ["owner's"] && Date().timeIntervalSince(t0) >= 0.3 && !service.clipboard.holding, "after the read, the owner's: \(at)")
}

test("b107 Astra r12：读输入框之后再核对锁屏与接收者；没 id 的文字不读；远程 ⌘V 前一刻的安全输入；布局变了 ⌘ 键不发；锁屏中的观看不开抓屏") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.field = "plain"; env.typed = [] }
    // The Mac locks during the field query: nothing typed, not acknowledged as delivered.
    env.lock.withLock { env.onField = { env.lock.withLock { env.mac = lockedState } } }
    phone.send(["t": "text", "text": "ab", "id": 1])
    let d1 = phone.expect("text_done", 3)
    try require(d1?["ok"] as? Bool == false && env.lock.withLock { env.typed.isEmpty }, "locked during the query: \(String(describing: d1)) typed \(env.lock.withLock { env.typed })")
    env.lock.withLock { env.mac = .unlocked }
    usleep(200_000)
    // Text without an id: no query (nobody to tell).
    let before = env.lock.withLock { env.fieldCalls }
    phone.send(["t": "text", "text": "cd"])
    usleep(300_000)
    try require(env.lock.withLock { env.fieldCalls } == before, "no query without id")
    // A ⌘C whose input source changes during its checks: not posted.
    env.lock.withLock { env.posted = []; env.onRecipient = { env.lock.withLock { env.layoutGen += 1 } } }
    phone.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    usleep(500_000)
    let cmdC = env.lock.withLock { env.posted.filter { if case .key(_, let m) = $0.0 { return m.contains("cmd") }; return false } }
    try require(cmdC.isEmpty, "no ⌘ key after a layout change: \(cmdC.map(\.0))")
    // Remote ⌘V: secure keyboard entry turned on during the recipient check → "secure".
    let savedGap = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = savedGap }
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    env2.nsBoard.clearContents(); env2.nsBoard.setString("owner's", forType: .string)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    DesktopSession.remotePasteSettle = 0.05
    defer { DesktopSession.remotePasteSettle = 0.25 }
    // (In the ⌘V's last check, after every earlier sample of the run: only the send's own sees it.)
    env2.lock.withLock { env2.onStillFront = { env2.lock.withLock { env2.onStillFront = nil; env2.secureInput = true } } }
    phone2.send(["t": "text", "text": "中", "id": 2])
    let d2 = phone2.expect("text_done", 3)
    try require(d2?["ok"] as? Bool == true && d2?["field"] as? String == "secure", "secure at the ⌘V: \(String(describing: d2))")
    // A watch whose Mac locks during its checks: refused, no capture.
    let env3 = FakeEnvironment()
    let (service3, _, phone3) = session3(env3)
    _ = service3
    env3.lock.withLock { env3.onAllowsWatch = { env3.lock.withLock { env3.mac = lockedState } } }
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    let e3 = phone3.expect("error", 2)
    try require(e3?["code"] as? String == "mac_locked", "refused: \(String(describing: e3))")
    try require(env3.lock.withLock { env3.sources.isEmpty && env3.forwarded.isEmpty }, "no capture, nothing raised: \(env3.lock.withLock { env3.sources.count })")
    // The hold knows its own put-back from someone else's change.
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    guard case .written = h.write("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount)) else { throw Failure("x") }
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = 3 }
    try require(h.restoreNow(b) && h.showsOwnRestore(b), "own put-back")
    b.setString("owner copied")
    try require(!h.showsOwnRestore(b), "someone else's change")
}

test("b107 Astra r13：本地文字发出前一刻的安全输入；读输入框有预算；排队的 ⌘C 保留归类时的布局；布局不明不粘贴；取消最小化时锁屏不开抓屏") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.field = "plain" }
    // Secure keyboard entry comes on during the recipient check (after the field read).
    env.lock.withLock { env.onRecipient = { env.lock.withLock { env.secureInput = true } } }
    phone.send(["t": "text", "text": "ab", "id": 1])
    let d1 = phone.expect("text_done", 3)
    try require(d1?["ok"] as? Bool == true && d1?["field"] as? String == "secure", "secure at the post: \(String(describing: d1))")
    env.lock.withLock { env.secureInput = false; env.fieldCalls = 0 }
    // A long text: at most `fieldReads` reads, the rest "unknown".
    phone.send(["t": "text", "text": String(repeating: "abcdefgh", count: 20), "id": 2])
    let d2 = phone.expect("text_done", 5)
    let calls = env.lock.withLock { env.fieldCalls }
    try require(d2?["field"] as? String == "unknown" && calls <= DesktopSession.fieldReads, "budget: \(String(describing: d2)) reads \(calls)")
    // No layout known: an explicit paste writes nothing.
    env.lock.withLock { env.layout = nil }
    let before = env.nsBoard.changeCount
    phone.send(["t": "paste", "string": "x"])
    usleep(600_000)
    try require(env.nsBoard.changeCount == before && env.nsBoard.string(forType: .string) != "x", "nothing written without a layout")
    env.lock.withLock { env.layout = fakeLayout() }
    // A ⌘C waiting out another run's read keeps the layout it was classified under.
    let savedGap = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = savedGap }
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    env2.nsBoard.clearContents(); env2.nsBoard.setString("owner's", forType: .string)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    phone2.send(["t": "text", "text": "中", "id": 3])
    try require(phone2.expect("text_done", 3)?["ok"] as? Bool == true, "pasted")
    env2.lock.withLock { env2.posted = [] }
    phone2.send(["t": "input", "kind": "key", "key_code": 8, "modifiers": ["cmd"], "x": 0.5, "y": 0.5])
    usleep(60_000)
    env2.lock.withLock { env2.layoutGen += 1 }   // during its wait
    usleep(900_000)
    let cmdC = env2.lock.withLock { env2.posted.filter { if case .key(_, let m) = $0.0 { return m.contains("cmd") }; return false } }
    try require(cmdC.isEmpty, "no ⌘C under the new layout: \(cmdC.map(\.0))")
    // Locked while the window is un-minimized: no capture.
    let env3 = FakeEnvironment()
    let (service3, _, phone3) = session3(env3)
    _ = service3
    env3.lock.withLock {
        if let i = env3.list.firstIndex(where: { $0.id == 42 }) { env3.list[i].minimized = true }
        env3.onUnminimize = { env3.lock.withLock { env3.mac = lockedState } }
    }
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "raise": false])
    let e3 = phone3.expect("error", 2)
    try require(e3?["code"] as? String == "mac_locked" && env3.lock.withLock { env3.sources.isEmpty }, "refused, no capture: \(String(describing: e3))")
    // The put-back's own count.
    let b = ContestedBoard()
    let h = DesktopClipboardHold()
    guard case .written = h.write("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount)) else { throw Failure("x") }
    let save = h.heldSave(b)
    DesktopClipboardHold.inFlightLimit = 0
    defer { DesktopClipboardHold.inFlightLimit = 3 }
    try require(save != nil && h.restoreNow(b) && h.ownRestoreCount(b, save: save!) == b.changeCount, "own count")
    // Astra r14: another save's put-back is not that save's.
    try require(h.ownRestoreCount(b, save: save! + 1) == nil, "another save's put-back")
    // Astra r15 (P1 #1): a borrower reuses only the save it borrowed; a retake never adopts one.
    let b2 = ContestedBoard()
    let h2 = DesktopClipboardHold()
    guard case .written = h2.write("x", to: b2, snapshot: (b2.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b2.changeCount)) else { throw Failure("x2") }
    let held = h2.heldSave(b2)!
    DesktopClipboardHold.inFlightLimit = 0
    let other = h2.write("y", to: b2, snapshot: nil, save: held + 1)
    let retake = h2.write("y", to: b2, snapshot: (b2.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b2.changeCount), fresh: true)
    let same = h2.write("y", to: b2, snapshot: nil, save: held)
    func isChanged(_ w: DesktopClipboardHold.Write) -> Bool { if case .changed = w { return true }; return false }
    func isWritten(_ w: DesktopClipboardHold.Write) -> Bool { if case .written = w { return true }; return false }
    try require(isChanged(other) && isChanged(retake), "another save / a retake: \(other) \(retake)")
    try require(isWritten(same) || { if case .wait = same { return true }; return false }(), "its own save: \(same)")
}

test("b107 Astra r14：同一窗口里焦点换成密码框；读输入框的截止时间；布局缓存的发布顺序；远程文字写剪贴板前的布局；抓屏准备好时已锁屏；粘贴的 layout_changed") {
    // A slow recipient check during which the field became a password field (same window).
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.field = "plain"; env.onRecipient = { env.lock.withLock { env.field = "secure" }; usleep(40_000) } }
    phone.send(["t": "text", "text": "pw", "id": 1])
    let d1 = phone.expect("text_done", 3)
    // Astra r15: never read again after the recipient check; a slow check makes the read stale.
    try require(d1?["ok"] as? Bool == true && d1?["field"] as? String == "unknown", "stale after the slow check: \(String(describing: d1))")
    try require(env.lock.withLock { env.fieldCalls } == 1, "one read, before the recipient check: \(env.lock.withLock { env.fieldCalls })")
    // One read answering after the budget: unknown, never plain.
    env.lock.withLock { env.field = "plain"; env.fieldDelay = 300 }
    phone.send(["t": "text", "text": "x", "id": 2])
    let d2 = phone.expect("text_done", 3)
    try require(d2?["field"] as? String == "unknown", "late answer: \(String(describing: d2))")
    env.lock.withLock { env.fieldDelay = 0 }
    // Explicit paste with no layout known: nothing written, the reason given.
    env.lock.withLock { env.layout = nil }
    phone.send(["t": "paste", "string": "y"])
    let e = phone.expect("error", 2)
    try require(e?["code"] as? String == "input_target_lost" && e?["reason"] as? String == "layout_changed", "paste reason: \(String(describing: e))")
    env.lock.withLock { env.layout = fakeLayout() }
    // The cache's publication order (pure).
    typealias P = DesktopKeyLayout.Publication
    try require(DesktopKeyLayout.publication(liveEpoch: 1, startEpoch: 0, cached: nil, seq: 1, newest: 1, id: "us") == P.refuse, "invalidated during the read")
    try require(DesktopKeyLayout.publication(liveEpoch: 1, startEpoch: 1, cached: (5, "tr"), seq: 4, newest: 5, id: "us") == P.keepCached, "an older read never replaces the newest")
    try require(DesktopKeyLayout.publication(liveEpoch: 1, startEpoch: 1, cached: (3, "us"), seq: 4, newest: 5, id: "us") == P.refuse, "nor stands in for a newest not yet published")
    try require(DesktopKeyLayout.publication(liveEpoch: 1, startEpoch: 1, cached: (4, "us"), seq: 5, newest: 5, id: "tr") == P.publish(bump: true), "another layout advances the generation")
    try require(DesktopKeyLayout.publication(liveEpoch: 1, startEpoch: 1, cached: (4, "us"), seq: 5, newest: 5, id: "us") == P.publish(bump: false), "the same layout does not")
    // Astra r15/r16 #4: an expired cache A, overlapping reads sampled B (seq 2) then C (seq 3), both
    // orders (and C's caller having stopped waiting: it is published all the same): C ends in the cache,
    // B is never used once C was sampled.
    var cache: (seq: Int, id: String)? = (1, "A")
    var used: [String] = []
    func finish(_ seq: Int, _ id: String) {
        switch DesktopKeyLayout.publication(liveEpoch: 0, startEpoch: 0, cached: cache, seq: seq, newest: 3, id: id) {
        case .publish: cache = (seq, id); used.append(id)
        case .keepCached: used.append(cache!.id)
        case .refuse: break
        }
    }
    finish(2, "B"); finish(3, "C")
    try require(cache?.id == "C" && !used.contains("B"), "older first: \(String(describing: cache)) \(used)")
    cache = (1, "A"); used = []; finish(3, "C"); finish(2, "B")
    try require(cache?.id == "C" && !used.contains("B"), "newer first: \(String(describing: cache)) \(used)")
    // Remote text: the layout changed while it was looked up: nothing written to the clipboard.
    let env2 = FakeEnvironment()
    addRemoteClient(env2)
    env2.nsBoard.clearContents(); env2.nsBoard.setString("owner's", forType: .string)
    let (service2, phone2, _) = watching(env2, 60)
    _ = service2
    let count0 = env2.nsBoard.changeCount
    env2.lock.withLock { env2.onKeyLayout = { env2.lock.withLock { env2.layoutGen += 1 } } }
    phone2.send(["t": "text", "text": "中", "id": 3])
    let d3 = phone2.expect("text_done", 3)
    try require(d3?["ok"] as? Bool == false && d3?["reason"] as? String == "layout_changed" && env2.nsBoard.changeCount == count0,
                "no write: \(String(describing: d3)) count \(env2.nsBoard.changeCount - count0)")
    // Locked while the capture was being prepared: it never starts.
    let env3 = FakeEnvironment()
    env3.lock.withLock { env3.startDelay = 300 }
    let (service3, _, phone3) = session3(env3)
    _ = service3
    phone3.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556])
    usleep(120_000)
    env3.lock.withLock { env3.mac = lockedState }
    usleep(600_000)
    try require(env3.lock.withLock { env3.starts } == 0, "started after the lock: \(env3.lock.withLock { env3.starts })")
}

test("b107 Astra r16：接收者核对过期就整套重来；读取到发出超过 30 毫秒算 unknown；写入器核对途中主人复制了不覆盖") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env, 42)
    _ = service
    env.lock.withLock { env.field = "plain" }
    // The live query right after the recipient check is slow: the authorization is done again.
    env.lock.withLock { env.recipientAsked = 0; env.onRecipient = { env.lock.withLock { env.macStateDelays = [60_000] } } }
    phone.send(["t": "text", "text": "a", "id": 1])
    let d1 = phone.expect("text_done", 3)
    let asked = env.lock.withLock { env.recipientAsked }
    let typed1 = env.lock.withLock { env.typed }
    try require(d1?["ok"] as? Bool == true && asked == 2 && typed1 == ["a"], "retried once, posted once: \(String(describing: d1)) recipient asked \(asked) typed \(typed1)")
    // A 25 ms read and a 10 ms secure-input sample at the post: the field evidence is over 30 ms old
    // at the post (the recipient check is not): "unknown".
    env.lock.withLock { env.fieldDelay = 25; env.secureDelay = 10_000 }
    phone.send(["t": "text", "text": "b", "id": 2])
    let d2 = phone.expect("text_done", 3)
    try require(d2?["ok"] as? Bool == true && d2?["field"] as? String == "unknown", "stale evidence: \(String(describing: d2))")
    // A secure-input sample so slow that the recipient check goes stale every time: nothing posted.
    env.lock.withLock { env.fieldDelay = 0; env.secureDelay = 40_000; env.recipientAsked = 0 }
    phone.send(["t": "text", "text": "c", "id": 3])
    let d3 = phone.expect("text_done", 3)
    let (asked3, typed3) = env.lock.withLock { (env.recipientAsked, env.typed) }
    try require(d3?["ok"] as? Bool == false && d3?["reason"] as? String == "not_ready" && asked3 == 3 && !typed3.contains("c"),
                "three tries, never posted: \(String(describing: d3)) asked \(asked3) typed \(typed3)")
    env.lock.withLock { env.secureDelay = 0 }
    // The owner copies during the writer's own checks: nothing is cleared, their copy stays.
    // (Astra r17 P2: on the check's second call, the one inside the board's writer.)
    func isChanged(_ w: DesktopClipboardHold.Write) -> Bool { if case .changed = w { return true }; return false }
    do {
        let b = ContestedBoard(), h = DesktopClipboardHold()
        var calls = 0
        let w = h.write("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount), check: {
            calls += 1; if calls == 2 { b.setString("owner's newer") }; return true
        })
        try require(calls == 2 && isChanged(w) && b.string() == "owner's newer" && !h.holding, "write: \(calls) \(w) \(String(describing: b.string()))")
    }
    do {
        let b = ContestedBoard(), h = DesktopClipboardHold()
        var calls = 0
        let w = h.beginOutside("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount), check: {
            calls += 1; if calls == 2 { b.setString("owner's newer") }; return true
        })
        try require(calls == 2 && isChanged(w) && b.string() == "owner's newer" && !h.holding, "beginOutside: \(calls) \(w) \(String(describing: b.string()))")
    }
    do {
        // No snapshot (it could not be taken): an owner copy during the first check is not the baseline.
        let b = ContestedBoard(), h = DesktopClipboardHold()
        var calls = 0
        let w = h.beginOutside("x", to: b, snapshot: nil, check: {
            calls += 1; if calls == 1 { b.setString("owner's newer") }; return true
        })
        try require(isChanged(w) && b.string() == "owner's newer", "no snapshot: \(calls) \(w) \(String(describing: b.string()))")
    }
    do {
        // Slow final checks: nothing written.
        let b = ContestedBoard(), h = DesktopClipboardHold()
        var calls = 0
        let w = h.write("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount), check: {
            calls += 1; if calls == 2 { usleep(40_000) }; return true
        })
        // (Astra r19: slow only: asked again shortly, nothing written; refused after three in a row.)
        try require({ if case .wait = w { return true }; return false }() && b.string() == "owner's" && !h.holding, "slow checks: \(w) \(String(describing: b.string()))")
        var last = w
        for _ in 0..<3 { calls = 0; last = h.write("x", to: b, snapshot: (b.saveItems(maxBytes: 1, maxTypes: 1, deadline: 0)!, b.changeCount), check: { calls += 1; if calls == 2 { usleep(40_000) }; return true }) }
        try require({ if case .refused = last { return true }; return false }() && b.string() == "owner's", "refused after three slow: \(last)")
    }
}

test("b107 Astra r17：远程按键的接收者核对过期就重来；超长的单个字符拒收") {
    let savedGap = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = savedGap }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    // Astra r18 (P2): slow right after the exact check (the next live query): checked again, one key.
    env.lock.withLock { env.recipientAsked = 0; env.onRecipient = nil; env.afterEveryRecipient = nil }
    var once = true
    env.lock.withLock { env.afterEveryRecipient = { env.lock.withLock { if once { once = false; env.macStateDelays = [60_000] } } } }
    phone.send(["t": "text", "text": "a", "id": 1])
    let d1 = phone.expect("text_done", 3)
    let (keyed, asked) = env.lock.withLock { (env.keyed, env.recipientAsked) }
    try require(d1?["ok"] as? Bool == true && keyed.count == 1 && asked == 2, "one key after a stale check: \(String(describing: d1)) keys \(keyed.count) asked \(asked)")
    // Always slow: three tries, nothing posted, not_ready.
    env.lock.withLock { env.recipientAsked = 0; env.afterEveryRecipient = { env.lock.withLock { env.macStateDelays = [60_000] } } }
    phone.send(["t": "text", "text": "b", "id": 3])
    let d3 = phone.expect("text_done", 3)
    let (keyed3, asked3) = env.lock.withLock { (env.keyed, env.recipientAsked) }
    try require(d3?["ok"] as? Bool == false && d3?["reason"] as? String == "not_ready" && keyed3.count == 1 && asked3 == 3,
                "exhausted: \(String(describing: d3)) keys \(keyed3.count) asked \(asked3)")
    env.lock.withLock { env.afterEveryRecipient = nil }
    // One character of 100 code points: refused before anything is made.
    phone.send(["t": "text", "text": "e" + String(repeating: "\u{301}", count: 99), "id": 2])
    let d2 = phone.expect("text_done", 3)
    try require(d2?["ok"] as? Bool == false && d2?["reason"] as? String == "bad_request", "long character: \(String(describing: d2))")
    // Without an id: the stream's bad_request error (Astra r18 P2).
    phone.send(["t": "text", "text": "e" + String(repeating: "\u{301}", count: 99)])
    try require(phone.expect("error", 3)?["code"] as? String == "bad_request", "id-less long character answered")
}

test("b107 Astra r18：拍不到快照时主人新复制的不被清掉；剪贴板锁被占时不阻塞；看到锁屏缩略图当场作废") {
    // Explicit paste, the original unsaveable; the owner copies during the layout lookup; the
    // recipient then fails: the owner's newer copy is never cleared for good.
    do {
        let env = FakeEnvironment()
        let b = ContestedBoard()
        b.setUnsaveable(true)
        env.lock.withLock { env.boardOverride = b }
        let (service, phone, _) = watching(env, 42)
        _ = service
        env.lock.withLock {
            env.onKeyLayout = { b.ownerCopies("owner's newer") }
            env.inputTargetOK = true
            env.recipient = [false]
        }
        phone.send(["t": "paste", "string": "from the phone"])
        let e = phone.expect("error", 3)
        usleep(300_000)
        let (hooked, asked) = env.lock.withLock { (env.onKeyLayout == nil, env.recipientAsked) }
        try require(hooked && asked > 0, "the owner copied during the lookup and the recipient was checked: \(hooked) \(asked) \(String(describing: e))")
        try require(b.string() == "owner's newer", "owner's newer copy kept: \(String(describing: b.string())) \(String(describing: e))")
    }
    // The hold busy: a clipboard key does not wait for it (`.wait`).
    do {
        let h = DesktopClipboardHold(), b = ContestedBoard()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = h.clipboardKey(b, paste: false, check: { entered.signal(); release.wait(); return nil }, send: { true })
        }
        entered.wait()
        let t0 = desktopHostMicros()
        let r = h.clipboardKey(b, paste: false, check: { nil }, send: { true })
        let took = desktopHostMicros() - t0
        release.signal()
        try require({ if case .wait = r { return true }; return false }() && took < 20_000, "busy hold: \(r) after \(took) µs")
    }
    // Two thumbnail batches; the second sees the Mac locked (no notice yet): the first's picture is dropped.
    do {
        // The session queue is held meanwhile (a slow watch check), so only a latch can stop it.
        let env = FakeEnvironment()
        let (service, phone, _) = watching(env, 42)
        _ = service
        env.lock.withLock { env.thumbCapturing = 300 }
        phone.send(["t": "thumbs", "ids": [50], "width": 200])
        usleep(100_000)
        env.lock.withLock {
            env.mac = DesktopMacState(locked: true, reason: "screen_locked"); env.thumbCapturing = 0
            env.onAllowsWatch = { usleep(700_000) }
        }
        phone.send(["t": "thumbs", "ids": [42], "width": 200])
        phone.send(["t": "watch", "window_id": 42])
        var thumbs = 0
        let end = desktopHostMicros() + 1_200_000
        while desktopHostMicros() < end { if let f = phone.next(0.1), Client.json(f)?["t"] as? String == "thumb" { thumbs += 1 } }
        try require(thumbs == 0, "no thumbnail after the lock was seen: \(thumbs)")
    }
}

test("b107 Astra r19：远程客户端自己的密码框按 secure；同一布局的较早读取可用；慢的写入重试") {
    // The client app's own password box (its login window), secure keyboard entry off: `secure`.
    let savedGap = DesktopSession.remoteKeyGap
    DesktopSession.remoteKeyGap = 0.01
    defer { DesktopSession.remoteKeyGap = savedGap }
    let env = FakeEnvironment()
    addRemoteClient(env)
    let (service, phone, _) = watching(env, 60)
    _ = service
    env.lock.withLock { env.field = "secure" }
    phone.send(["t": "text", "text": "ab", "id": 1])
    let d1 = phone.expect("text_done", 3)
    try require(d1?["ok"] as? Bool == true && d1?["field"] as? String == "secure", "remote client password box: \(String(describing: d1))")
    env.lock.withLock { env.field = "plain" }
    phone.send(["t": "text", "text": "c", "id": 2])
    let d2 = phone.expect("text_done", 3)
    try require(d2?["field"] as? String == "remote", "remote screen: \(String(describing: d2))")
    // An older read of the same layout as the newest sample: usable (not refused).
    try require(DesktopKeyLayout.publication(liveEpoch: 0, startEpoch: 0, cached: nil, seq: 1, newest: 2, id: "A", newestID: "A") == .publish(bump: false), "same layout")
    try require(DesktopKeyLayout.publication(liveEpoch: 0, startEpoch: 0, cached: nil, seq: 1, newest: 2, id: "A", newestID: "B") == .refuse, "other layout")
}


// MARK: build 108 (R2-A, R2-B)

test("b108 R2-B：点击的快速判断（WindowServer 命中被看的窗口才算；别的 App 在前台不算）") {
    let w = DesktopWindows.Info(id: 42, pid: 7, app: "A", bundleID: "a", title: nil, frame: CGRect(x: 0, y: 0, width: 100, height: 100), onScreen: true)
    try require(DesktopWindows.quick(w, frontPID: 7, hit: 42) == .yes, "front app, the window itself")
    try require(DesktopWindows.quick(w, frontPID: 8, hit: 42) == .no, "another app in front")
    try require(DesktopWindows.quick(w, frontPID: nil, hit: 42) == .no, "no app in front")
    try require(DesktopWindows.quick(w, frontPID: 7, hit: 43) == .unsure, "another window (a sheet?): the full check")
    try require(DesktopWindows.quick(w, frontPID: 7, hit: nil) == .unsure, "no hit test: the full check")
    // The last-moment check (Astra b108 r1 #1): only the watched window or the one its check authorized.
    func still(front: pid_t?, hit: CGWindowID?, authorized: CGWindowID?, available: Bool = true) -> Bool {
        DesktopWindows.stillReceives(w, frontPID: front, hit: hit, authorized: authorized, hitTestAvailable: available)
    }
    try require(still(front: 7, hit: 42, authorized: 42), "the window")
    try require(still(front: 7, hit: 42, authorized: 43), "the window (its sheet authorized, now gone)")
    try require(still(front: 7, hit: 43, authorized: 43), "its sheet, as authorized")
    try require(!still(front: 7, hit: 44, authorized: 43), "a sibling window or panel of the same app moved over the point")
    try require(!still(front: 7, hit: 43, authorized: 42), "a window of the same app the check did not authorize")
    try require(!still(front: 7, hit: nil, authorized: 42), "no answer from WindowServer: refused")
    try require(still(front: 7, hit: nil, authorized: 42, available: false), "no hit test on this Mac: the earlier check stands")
    try require(!still(front: 7, hit: 50, authorized: 42), "another app's window at the point")
    try require(!still(front: 9, hit: 42, authorized: 42), "another app in front")
}

test("b108 R2-B：激活循环有界、快速轮询、完整检查最多每 40 ms 一次") {
    let on = DesktopWindows.Info(id: 42, pid: 7, app: "A", bundleID: "a", title: nil, frame: .zero, onScreen: true)
    let off = DesktopWindows.Info(id: 42, pid: 7, app: "A", bundleID: "a", title: nil, frame: .zero, onScreen: false)
    var clock: UInt64 = 0
    var brought = 0, fulls = 0, checks = 0
    func run(_ w: DesktopWindows.Info, readyAt: UInt64?, quickSays: DesktopWindows.QuickVerdict = .no) -> Bool {
        clock = 0; brought = 0; fulls = 0; checks = 0
        return DesktopWindows.ensureFront(w, check: {
            checks += 1
            if let r = readyAt, clock >= r, brought > 0 { return .yes }
            return brought > 0 ? quickSays : .no
        }, full: { fulls += 1; return nil }, bring: { _ in brought += 1 }, now: { clock }, sleep: { clock += UInt64($0) })
    }
    // Ready at once: nothing brought forward.
    clock = 0; brought = 0
    try require(DesktopWindows.ensureFront(on, check: { .yes }, full: { nil }, bring: { _ in brought += 1 }, now: { clock }, sleep: { clock += UInt64($0) }) && brought == 0, "ready: no activation")
    try require(DesktopWindows.takePrepare() == .fast && DesktopWindows.takeAuthorized() == 42, "fast, the window authorized")
    // The full check says yes (a sheet): no activation either.
    try require(DesktopWindows.ensureFront(on, check: { .unsure }, full: { 77 }, bring: { _ in brought += 1 }, now: { clock }, sleep: { clock += UInt64($0) }) && brought == 0, "sheet: no activation")
    try require(DesktopWindows.takePrepare() == .full && DesktopWindows.takeAuthorized() == 77, "full, the sheet authorized")
    // Astra b108 r1 #9: a full check that ends past the limit is not a success.
    clock = 0; brought = 0
    let late = DesktopWindows.ensureFront(on, check: { .unsure }, full: {
        if brought == 0 { return nil }
        clock += 180_000; return clock > DesktopWindows.activationLimit ? 77 : nil
    }, bring: { _ in brought += 1 }, now: { clock }, sleep: { clock += UInt64($0) })
    try require(!late && DesktopWindows.takeAuthorized() == nil, "slow full check past the limit: refused (\(clock))")
    _ = DesktopWindows.takePrepare()
    // Comes forward after 60 ms: found within one poll of it.
    try require(run(on, readyAt: 60_000), "came forward")
    try require(brought == 1 && clock >= 60_000 && clock < 60_000 + UInt64(DesktopWindows.activationPoll) + 1, "one poll late at most: \(clock)")
    try require(DesktopWindows.takePrepare() == .activated, "activated")
    // Never: given up at 0.5 s on screen, 0.8 s off screen.
    try require(!run(on, readyAt: nil), "never ready")
    try require(clock >= DesktopWindows.activationLimit && clock < DesktopWindows.activationLimit + 10_000, "on screen bound: \(clock)")
    try require(!run(off, readyAt: nil), "never ready (minimized)")
    try require(clock >= DesktopWindows.hiddenActivationLimit && clock < DesktopWindows.hiddenActivationLimit + 10_000, "off screen bound: \(clock)")
    // Unsure all along: the full check (with its AX reads) at most every 40 ms.
    _ = run(on, readyAt: nil, quickSays: .unsure)
    try require(fulls >= 10 && fulls <= Int(DesktopWindows.activationLimit / 40_000) + 2, "full checks bounded: \(fulls) of \(checks)")
}

test("b108 R2-A：input{tid} 得到 input_timing（阶段、投递时间），之后的第一张新画面得到 input_frame") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env)
    _ = service
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 7])
    guard let t = phone.expect("input_timing") else { throw Failure("no input_timing") }
    try require(t["tid"] as? Int == 7 && t["ok"] as? Bool == true, "answered: \(t)")
    guard let posted = (t["posted_us"] as? NSNumber)?.uint64Value else { throw Failure("no posted_us: \(t)") }
    let total = (t["total_us"] as? NSNumber)?.intValue ?? -1, queue = (t["queue_us"] as? NSNumber)?.intValue ?? -1
    try require(total >= 0 && queue >= 0 && total < 1_000_000, "stages: \(t)")
    // The next new picture after the press: its capture time, once.
    guard let source = env.lock.withLock({ env.sources.last }) else { throw Failure("no source") }
    source.emit(shade: 0x20)
    guard let f = phone.expect("input_frame") else { throw Failure("no input_frame") }
    let ts = (f["ts"] as? NSNumber)?.uint64Value ?? 0
    try require(f["tid"] as? Int == 7 && ts >= posted && ts == source.lastMicros, "marked: \(f) posted \(posted)")
    source.emit(shade: 0x30)
    var skipped: [(UInt8, Data)] = []
    try require(phone.expect("input_frame", 0.5, skipped: &skipped) == nil, "only the first picture")
    // Not numbered: no answer. Refused: answered with the reason, no frame mark.
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    try require(phone.expect("input_timing", 0.5, skipped: &skipped) == nil, "no tid, no answer")
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 8])
    let r = phone.expect("input_timing")
    try require(r?["tid"] as? Int == 8 && r?["ok"] as? Bool == false && r?["reason"] is String && r?["posted_us"] == nil, "refused: \(String(describing: r))")
    // A Boolean is never a number.
    env.lock.withLock { env.inputTargetOK = true }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": true])
    try require(phone.expect("input_timing", 0.5, skipped: &skipped) == nil, "tid true ignored")
}

test("b108 Astra r1 #6/#7：带 tid 的按压恰好回一次（锁屏、拒收也回）；换窗口后旧按压不等画面") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env)
    var skipped: [(UInt8, Data)] = []
    // Refused inside input: one answer, never two.
    env.lock.withLock { env.inputTargetOK = false }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 21])
    try require(phone.expect("input_timing")?["tid"] as? Int == 21, "refused, answered")
    try require(phone.expect("input_timing", 0.4, skipped: &skipped) == nil, "exactly once")
    env.lock.withLock { env.inputTargetOK = true }
    // Posted, then another watch before any new picture: no input_frame for it.
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 22])
    try require(phone.expect("input_timing")?["ok"] as? Bool == true, "posted")
    phone.send(["t": "watch", "window_id": 43, "width": 1179, "height": 2556]); _ = phone.expect("stream")
    guard let source = env.lock.withLock({ env.sources.last }) else { throw Failure("no source") }
    source.emit(shade: 0x40)
    try require(phone.expect("input_frame", 0.5, skipped: &skipped) == nil, "the next watch's picture answers nothing")
    // Locked: refused before input runs, still answered with the reason.
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: "screen_locked") }
    service.macStateChanged()
    _ = phone.expect("mac_state")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 23])
    let l = phone.expect("input_timing")
    try require(l?["tid"] as? Int == 23 && l?["ok"] as? Bool == false && l?["reason"] as? String == "locked", "locked: \(String(describing: l))")
    try require(phone.expect("input_timing", 0.4, skipped: &skipped) == nil, "exactly once (locked)")
    env.lock.withLock { env.mac = .unlocked }
}

test("b108 R2-B：投递前最后一刻的核对失败就不投（moved_away），从不投到别的窗口") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env)
    _ = service
    env.lock.withLock { env.posted = []; env.pressStill = false }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 1])
    let r = phone.expect("input_timing")
    try require(r?["ok"] as? Bool == false && r?["reason"] as? String == "moved_away", "refused at the post: \(String(describing: r))")
    try require(env.lock.withLock { env.posted.isEmpty && env.pressStillAsked == 1 }, "nothing posted")
    // A drag's press likewise; its release is never sent for a press not posted.
    phone.send(["t": "input", "kind": "down", "x": 0.5, "y": 0.5])
    phone.send(["t": "input", "kind": "up", "x": 0.5, "y": 0.5]); usleep(300_000)
    try require(env.lock.withLock { env.posted.isEmpty }, "no press, no release: \(env.lock.withLock { env.posted.map(\.0) })")
    // Keys are not presses at a point: not asked.
    env.lock.withLock { env.pressStill = true; env.pressStillAsked = 0 }
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(300_000)
    try require(env.lock.withLock { env.posted.count == 1 && env.pressStillAsked == 1 }, "posted when it still holds")
}

test("b108 R2-B：打开系统设置后它一到前台就放行输入（不再整整等 1.5 s）") {
    let env = FakeEnvironment()
    let (service, phone) = watched(env)
    _ = service
    env.lock.withLock { env.frontBundle = "com.other"; env.posted = [] }
    phone.send(["t": "open_settings", "pane": DesktopSettingsPane.allCases.first!.rawValue])
    try require(phone.expect("settings_opened", 2) != nil, "opened")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(200_000)
    try require(env.lock.withLock { env.posted.isEmpty }, "held while Settings is not in front")
    env.lock.withLock { env.frontBundle = DesktopSettingsPane.settingsBundleID }
    usleep(UInt32(DesktopSession.settingsReadyGrace * 1_000_000) + 100_000)
    let t0 = Date()
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5]); usleep(200_000)
    try require(env.lock.withLock { env.posted.contains { if case .click = $0.0 { return true }; return false } }, "a click once Settings is in front")
    try require(Date().timeIntervalSince(t0) < DesktopSession.settingsSettleSeconds, "well inside the old 1.5 s")
}

test("b108 R2-A：按下路径的 5 秒统计行（p50/p90/p99，激活另列）") {
    let samples = (0..<100).map { (i: Int) -> DesktopInputTimings.Sample in DesktopInputTimings.Sample(queue: 100, lock: 10, check: UInt64(i * 10), post: 500, total: UInt64(1000 + i * 100), activated: i >= 95) }
    let line = DesktopInputTimings.summary(samples) ?? ""
    try require(line.hasPrefix("desktop: input ms p50/p90/p99 (n=100): total 6.0/9.9/10.8"), line)
    try require(line.contains("activated (n=5): total 10.7/10.9/10.9"), line)
    let t = DesktopInputTimings()
    try require(t.line(now: desktopHostMicros(), force: true) == nil, "nothing yet")
    let at = desktopHostMicros()
    t.add(samples[0], at: at)
    try require(t.line(now: at) == nil, "not 5 s yet")
    try require(t.line(now: at &- 1) == nil, "a reading before the period began (Astra b108 r1 #5): not a wrap to 5 s")
    try require(t.line(now: at + 6_000_000) != nil, "after 5 s")
    try require(t.line(now: desktopHostMicros() + 12_000_000, force: true) == nil, "cleared")
}

test("b108 R2-A：手机的点击统计（diag tap）只收数字") {
    let line = DesktopSession.diagLine(["t": "diag", "kind": "tap", "n": 12, "changed": 10, "touch_sent_ms": [3.2, 9.8, 15.1], "enqueued_ms": [120, 180, 240],
                                        "rtt_ms": [40.5, 60, 90], "host_ms": [1.2, 2, 3], "tap_sent_ms": [0.4, 0.9, 1.1], "text": "secret", "touch_sent": "x"]) ?? ""
    try require(line == "diag tap changed=10 enqueued_ms=120,180,240 host_ms=1.2,2,3 n=12 rtt_ms=40.5,60,90 tap_sent_ms=0.4,0.9,1.1 touch_sent_ms=3.2,9.8,15.1", line)
    let strings = DesktopSession.diagLine(["t": "diag", "kind": "tap", "n": "12", "enqueued_ms": ["a"]]) ?? ""
    try require(strings == "diag tap ", "strings dropped: \(strings)")
    // A crash report's frames stay strings (the numeric names are per kind's own fields).
    let crash = DesktopSession.diagLine(["t": "diag", "kind": "crash", "frames": ["0x1a2b"]]) ?? ""
    try require(crash.contains("frames=0x1a2b"), crash)
}

// KITE_BENCH=1 only: 200 numbered clicks through a session (fake Mac: the session's own path,
// queue → focus lock → checks → post, without the system calls), their host stages printed.
test("b108 bench：200 次点按的主机自身开销（假环境）") {
    guard ProcessInfo.processInfo.environment["KITE_BENCH"] == "1" else { return }
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env)
    _ = service
    var total: [Int] = [], queue: [Int] = [], check: [Int] = []
    for i in 0..<200 {
        phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5, "tid": 1000 + i])
        guard let t = phone.expect("input_timing"), t["ok"] as? Bool == true else { throw Failure("click \(i) not answered ok") }
        total.append((t["total_us"] as? NSNumber)?.intValue ?? -1); queue.append((t["queue_us"] as? NSNumber)?.intValue ?? -1)
        check.append((t["check_us"] as? NSNumber)?.intValue ?? -1)
        usleep(20_000)
    }
    func q(_ v: [Int]) -> String { let s = v.sorted(); return "p50 \(Double(s[100]) / 1000) p90 \(Double(s[180]) / 1000) p95 \(Double(s[190]) / 1000) p99 \(Double(s[198]) / 1000) max \(Double(s[199]) / 1000) ms" }
    print("BENCH fake-env received→posted: total \(q(total)); queue \(q(queue)); check \(q(check))")
}

test("b108 R2-A：特性 input_timing 已宣告") {
    try require(DesktopSession.features.contains("input_timing"), "feature")
}


// MARK: round 3 (remote isolated from the terminal; resources released on exit)

/// Resident memory of this process (bytes).
func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? info.resident_size : 0
}

test("R3-B：观看结束后焦点检查停止（不再每秒 4 次）；再观看又恢复") {
    let env = FakeEnvironment()
    let (service, phone, _) = watching(env)
    _ = service
    usleep(600_000)
    let watchingProbes = env.lock.withLock { env.focusProbes }
    try require(watchingProbes >= 1, "focus checked while watching: \(watchingProbes)")
    try require(service.focusTimersRunning == 1, "focus timer while watching")
    phone.send(["t": "unwatch"])
    usleep(400_000)
    // Astra r3-1 T1: the timer itself is gone (not only its checks skipped).
    try require(service.focusTimersRunning == 0, "focus timer cancelled after unwatch")
    let after = env.lock.withLock { env.focusProbes }
    usleep(1_000_000)
    let later = env.lock.withLock { env.focusProbes }
    try require(later == after, "no focus checks after unwatch: \(later - after) in 1 s")
    phone.send(["t": "watch", "window_id": 42])
    _ = phone.expect("stream")
    usleep(600_000)
    try require(service.focusTimersRunning == 1, "focus timer again for the next watch")
    try require(env.lock.withLock { env.focusProbes } > later, "checks again for the next watch")
}

test("R3-B：100 次打开/关闭远程，每次关闭后 2 秒内会话资源归零（抓取、编码、计时器、App Nap、常亮、终端采样）") {
    let env = FakeEnvironment()
    let service = DesktopService(socketPath: scratch() + "/unused.sock", environment: env)
    service.log = { _ in }
    service.windowPollInterval = 0.2
    var worst: Double = 0, rss: [UInt64] = []
    var times: [Double] = []
    for cycle in 0..<100 {
        weak var weakSession: DesktopSession?
        let startsBefore = env.lock.withLock { env.starts }
        do {
            let (a, b) = socketPair()
            let connection = DesktopConnection(fd: a)
            weakSession = service.adopt(connection)
            connection.start()
            let phone = Client(b)
            phone.send(["t": "hello", "v": 1, "codecs": ["h264"], "accept": ["video_parts"]])
            guard phone.expect("ready") != nil else { throw Failure("cycle \(cycle): ready") }
            // Build 108: the App Nap guard belongs to listening (DesktopService.start), not to a stream.
            phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "quality": "balanced"])
            guard phone.expect("stream") != nil else { throw Failure("cycle \(cycle): stream") }
            phone.send(["t": "ping", "n": 1])
            _ = phone.expect("pong")
            try require(service.holdsDisplayAwake && service.terminalActivity.watchCount == 1, "cycle \(cycle): watching")
        }   // the phone's end closes here (the screen left)
        let closedAt = Date()
        var released = false
        while Date().timeIntervalSince(closedAt) < 2 {
            let stops = env.lock.withLock { env.stops }
            if weakSession == nil, service.viewerCount == 0, !service.holdsDisplayAwake,
               service.terminalActivity.watchCount == 0, stops >= startsBefore + 1 { released = true; break }
            usleep(10_000)
        }
        let took = Date().timeIntervalSince(closedAt)
        worst = max(worst, took); times.append(took)
        try require(released, "cycle \(cycle): not released within 2 s (session \(weakSession == nil ? "freed" : "alive"), viewers \(service.viewerCount), nap \(service.holdsNapGuard), awake \(service.holdsDisplayAwake), sampling \(service.terminalActivity.watchCount))")
        let focus = env.lock.withLock { env.focusWatches }
        try require(focus.filter { $0.hasPrefix("began") }.count == focus.filter { $0.hasPrefix("ended") }.count, "cycle \(cycle): focus watch ended: \(focus.suffix(2))")
        if cycle == 9 || cycle == 99 { rss.append(residentBytes()) }
    }
    let sorted = times.sorted()
    print(String(format: "  R3-B cycles: release p50 %.0f ms, p90 %.0f ms, max %.0f ms; RSS after 10 %.1f MB, after 100 %.1f MB",
                 sorted[50] * 1000, sorted[90] * 1000, worst * 1000, Double(rss[0]) / 1e6, Double(rss[1]) / 1e6))
    try require(rss[1] < rss[0] + 40_000_000, "memory grows over cycles: \(rss)")
}

test("R3-C：大视频单元分片写出，期间输入回答（pong、click_focus）插在分片之间；不插队的消息保持顺序；旧手机照旧整帧") {
    func run(parts: Bool, speedUp: Bool = false) throws -> (pongBeforeLast: Bool, bytes: Data, streamAfter: Bool, partFrames: Int, clickMillis: Int, clickAfterFirstPart: Bool, restMillis: Int) {
        let (a, b) = socketPair()
        let c = DesktopConnection(fd: a)
        c.start()
        defer { c.close() }
        let phone = Client(b)
        if parts { c.acceptVideoParts() }
        c.paceBitsPerSecond = 2_000_000   // 200 KB: about 0.8 s on the wire
        c.beginVideoEpoch(1)
        var unit = DesktopWire.parameterSets(.h264, [Data([1, 2, 3]), Data([4, 5])])
        unit.append(DesktopWire.video(key: true, timestampMicros: 7, bitstream: Data((0..<200_000).map { UInt8($0 & 0xff) })))
        try require(c.offerVideo(unit, key: true, epoch: 1), "offered")
        usleep(100_000)
        let clickSent = Date()
        c.send(["t": "click_focus", "window_id": 9, "editable": true])   // urgent: between parts
        var clickMillis = -1
        c.send(["t": "stream", "window_id": 9])   // not urgent: after the unit
        c.send(["t": "pong", "n": 1])             // urgent, but queued behind `stream`: after it
        var assembled = Data(), whole = Data()
        var pongAt = -1, streamAt = -1, clickAt = -1, lastPartAt = -1, firstPartAt = -1, index = 0, partFrames = 0
        var spedUpAt: Date?, restMillis = -1
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, (pongAt < 0 || clickAt < 0 || (parts ? lastPartAt < 0 : whole.isEmpty)) {
            guard let f = phone.next(1) else { continue }
            index += 1
            switch f.type {
            case DesktopWire.videoPart:
                partFrames += 1
                if firstPartAt < 0 { firstPartAt = index }
                assembled.append(f.payload.dropFirst())
                if f.payload.first! & 1 == 1 {
                    lastPartAt = index
                    if let spedUpAt { restMillis = Int(Date().timeIntervalSince(spedUpAt) * 1000) }
                }
            case DesktopWire.parameterSets, DesktopWire.video:
                whole.append(DesktopWire.frame(f.type, f.payload)); if f.type == DesktopWire.video { lastPartAt = index }
            default:
                let t = Client.json(f)?["t"] as? String
                if t == "pong" { pongAt = index } else if t == "stream" { streamAt = index } else if t == "click_focus" {
                    clickAt = index; clickMillis = Int(Date().timeIntervalSince(clickSent) * 1000)
                    // Astra r3-1 R3: a pace change in the middle of the unit applies to its remaining parts.
                    if speedUp { c.paceBitsPerSecond = 0; spedUpAt = Date() }
                }
            }
        }
        try require(pongAt > 0 && clickAt > 0 && lastPartAt > 0, "all came: pong \(pongAt) click \(clickAt) last \(lastPartAt)")
        return (clickAt < lastPartAt, parts ? assembled : whole, streamAt > lastPartAt && pongAt > streamAt, partFrames, clickMillis,
                parts ? clickAt > firstPartAt && firstPartAt > 0 : false, restMillis)
    }
    var unit = DesktopWire.parameterSets(.h264, [Data([1, 2, 3]), Data([4, 5])])
    unit.append(DesktopWire.video(key: true, timestampMicros: 7, bitstream: Data((0..<200_000).map { UInt8($0 & 0xff) })))
    let p = try run(parts: true)
    try require(p.pongBeforeLast && p.clickAfterFirstPart && p.bytes == unit && p.streamAfter && p.partFrames >= 20,
                "parts: click between the parts \(p.clickAfterFirstPart) \(p.pongBeforeLast), same bytes \(p.bytes == unit), stream kept its place \(p.streamAfter), parts \(p.partFrames)")
    // The rest of the unit at 2 Mbit/s is ~0.7 s; unpaced from the click on, it is out at once.
    let fast = try run(parts: true, speedUp: true)
    print("  R3-C pace lifted mid-unit: the remaining parts out in \(fast.restMillis) ms")
    try require(fast.bytes == unit && fast.restMillis >= 0 && fast.restMillis < 350, "pace read per part: rest \(fast.restMillis) ms")
    let old = try run(parts: false)
    print("  R3-C click_focus behind a 200 KB key frame paced at 2 Mbit/s: \(p.clickMillis) ms with parts, \(old.clickMillis) ms whole")
    try require(!old.pongBeforeLast && old.bytes == unit && old.partFrames == 0, "an older phone: the unit whole, answers after it")
}

test("R3-C（Astra r3-2 N1）：分片写到一半 Mac 上按「断开」：剩下的分片丢掉，stopped_on_mac 在收尾时限内送到") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    defer { c.close() }
    let phone = Client(b)
    c.acceptVideoParts()
    c.paceBitsPerSecond = 600_000   // 200 KB: about 2.7 s on the wire
    c.beginVideoEpoch(1)
    var unit = DesktopWire.parameterSets(.h264, [Data([1, 2, 3]), Data([4, 5])])
    unit.append(DesktopWire.video(key: true, timestampMicros: 7, bitstream: Data(repeating: 0x5a, count: 200_000)))
    try require(c.offerVideo(unit, key: true, epoch: 1), "offered")
    var parts = 0
    let first = Date().addingTimeInterval(2)
    while parts == 0, Date() < first { if let f = phone.next(1), f.type == DesktopWire.videoPart { parts += 1 } }
    try require(parts == 1, "a part is out")
    let finished = Date()
    c.finish(with: ["t": "error", "code": "stopped_on_mac", "message": "x"])
    var code: String?, last = false
    let deadline = Date().addingTimeInterval(1.5)
    while code == nil, Date() < deadline {
        guard let f = phone.next(1) else { continue }
        if f.type == DesktopWire.videoPart { if f.payload.first! & 1 == 1 { last = true } }
        else if let m = Client.json(f), m["t"] as? String == "error" { code = m["code"] as? String }
    }
    let ms = Int(Date().timeIntervalSince(finished) * 1000)
    print("  R3-C stopped_on_mac mid-unit: \(ms) ms after Disconnect")
    try require(code == "stopped_on_mac" && !last && ms < 1000, "stopped_on_mac within the drain: \(String(describing: code)) last part \(last) \(ms) ms")
}

test("b108 终审 #1：点按的计时回答（input_timing、input_frame）也插在分片之间，不把 click_focus 挡在视频后面") {
    try require(DesktopConnection.urgentKinds.isSuperset(of: ["input_timing", "input_frame", "click_focus", "pong"]), "urgent kinds")
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    defer { c.close() }
    let phone = Client(b)
    c.acceptVideoParts()
    c.paceBitsPerSecond = 600_000   // 200 KB: about 2.7 s on the wire
    c.beginVideoEpoch(1)
    var unit = DesktopWire.parameterSets(.h264, [Data([1, 2, 3]), Data([4, 5])])
    unit.append(DesktopWire.video(key: true, timestampMicros: 7, bitstream: Data(repeating: 0x5a, count: 200_000)))
    try require(c.offerVideo(unit, key: true, epoch: 1), "offered")
    usleep(100_000)
    let sent = Date()
    // As a numbered click answers: its timing first, then the focus answer.
    c.send(["t": "input_timing", "tid": 5, "ok": true])
    c.send(["t": "click_focus", "window_id": 9, "editable": true])
    var timingAt = -1.0, focusAt = -1.0, last = false
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline, focusAt < 0 {
        guard let f = phone.next(1) else { continue }
        if f.type == DesktopWire.videoPart { if f.payload.first! & 1 == 1 { last = true } ; continue }
        let t = Client.json(f)?["t"] as? String
        if t == "input_timing" { timingAt = Date().timeIntervalSince(sent) } else if t == "click_focus" { focusAt = Date().timeIntervalSince(sent) }
    }
    print("  b108 #1 input_timing \(Int(timingAt * 1000)) ms, click_focus \(Int(focusAt * 1000)) ms behind a paced 200 KB unit")
    try require(timingAt >= 0 && focusAt >= 0 && !last && focusAt < 1.0, "answers between the parts: timing \(timingAt) focus \(focusAt) last part first \(last)")
}

test("b108 终审 #5：旧手机（整帧）在限速写到一半时 Mac 上按「断开」：剩下的不再限速，stopped_on_mac 在收尾时限内送到") {
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    defer { c.close() }
    let phone = Client(b)
    c.paceBitsPerSecond = 600_000   // 200 KB: about 2.7 s on the wire
    c.beginVideoEpoch(1)
    var unit = DesktopWire.parameterSets(.h264, [Data([1, 2, 3]), Data([4, 5])])
    unit.append(DesktopWire.video(key: true, timestampMicros: 7, bitstream: Data(repeating: 0x5a, count: 200_000)))
    try require(c.offerVideo(unit, key: true, epoch: 1), "offered")
    usleep(300_000)   // the unit is being written, paced
    let finished = Date()
    c.finish(with: ["t": "error", "code": "stopped_on_mac", "message": "x"])
    var code: String?, video = false
    let deadline = Date().addingTimeInterval(1.5)
    while code == nil, Date() < deadline {
        guard let f = phone.next(1) else { continue }
        if f.type == DesktopWire.video { video = true }
        else if let m = Client.json(f), m["t"] as? String == "error" { code = m["code"] as? String }
    }
    let ms = Int(Date().timeIntervalSince(finished) * 1000)
    print("  b108 #5 legacy stopped_on_mac mid-unit: \(ms) ms after Disconnect")
    try require(code == "stopped_on_mac" && video && ms < 1000, "whole unit then stopped_on_mac within the drain: \(String(describing: code)) video \(video) \(ms) ms")
}

test("R3-C：自适应恢复中途再次转忙；分别核对原地调速和重开采集，回到全速后稳定") {
    let saved = DesktopSession.busyRampStepMicros
    DesktopSession.busyRampStepMicros = 500_000
    defer { DesktopSession.busyRampStepMicros = saved }
    for adjustable in [true, false] {
        let env = FakeEnvironment()
        env.canAdjustFPS = adjustable
        let (service, c, phone) = session3(env)
        defer { withExtendedLifetime(service) {} }
        service.terminalActivity.override = true
        phone.send(["t": "watch", "window_id": 42, "fps": 60, "quality": "sharp"])
        try require(phone.expect("stream")?["fps"] as? Int == 15, "watch starts busy")
        func reach(_ fps: Int) throws {
            if adjustable {
                let until = Date().addingTimeInterval(1.5)
                while env.lock.withLock({ env.rateChanges.last != fps }) && Date() < until { usleep(5_000) }
            } else {
                let answer = phone.expect("stream", 1.5)
                try require(answer?["fps"] as? Int == fps, "restart at \(fps): \(String(describing: answer))")
            }
            try require(c.videoFPS == fps, "connection pacing at \(fps)")
        }
        service.terminalActivity.override = false
        try reach(24)
        service.terminalActivity.override = true
        try reach(15)
        service.terminalActivity.override = false
        try reach(24); try reach(40); try reach(60)
        try require(phone.expect("stream", 0.55) == nil, "no extra stream after the last transition")
        let (starts, changes) = env.lock.withLock { (env.starts + env.retargets, env.rateChanges) }
        try require(starts == (adjustable ? 1 : 6) && changes == [24, 15, 24, 40, 60],
                    "no extra captures: \(starts), rates \(changes)")
    }
}

test("R3-C：终端忙→立即降档（≤0.5 s）；终端安静后逐级恢复（一半、四分之三、全速），不一下跳回") {
    // The steps themselves.
    let s = DesktopAdaptive.Step(bitrate: 6_000_000, fps: 60, scale: 1)
    let b0 = DesktopSession.effective(s, stage: 0), b1 = DesktopSession.effective(s, stage: 1)
    let b2 = DesktopSession.effective(s, stage: 2), b3 = DesktopSession.effective(s, stage: 3), bn = DesktopSession.effective(s, stage: nil)
    try require(b0.bitrate == 2_000_000 && b0.fps == 15, "busy: \(b0)")
    try require(b1.bitrate == 3_000_000 && b1.fps == 24 && b2.bitrate == 4_500_000 && b2.fps == 40, "ramp: \(b1) \(b2)")
    try require(b3.bitrate == 6_000_000 && b3.fps == 60 && bn.bitrate == 6_000_000, "full: \(b3) \(bn)")
    let low = DesktopAdaptive.Step(bitrate: 200_000, fps: 10, scale: 1)
    try require(DesktopSession.effective(low, stage: 1).bitrate == 200_000 && DesktopSession.effective(low, stage: 1).fps == 10, "never above the step")
    // On a live watch: the pace follows within a few ticks, and comes back in stages.
    let savedStep = DesktopSession.busyRampStepMicros
    DesktopSession.busyRampStepMicros = 400_000
    defer { DesktopSession.busyRampStepMicros = savedStep }
    let env = FakeEnvironment()
    let (service, c, phone) = session3(env)
    phone.send(["t": "watch", "window_id": 42, "width": 1179, "height": 2556, "fps": 60, "bitrate": 6_000_000])
    _ = phone.expect("stream")
    usleep(300_000)
    let calm = c.paceBitsPerSecond
    service.terminalActivity.override = true
    let t0 = Date()
    while c.paceBitsPerSecond == calm && Date().timeIntervalSince(t0) < 2 { usleep(5_000) }
    let reaction = Date().timeIntervalSince(t0)
    let busyPace = c.paceBitsPerSecond
    try require(busyPace < calm && reaction < 0.5, "busy step-down in \(Int(reaction * 1000)) ms: \(calm) → \(busyPace)")
    service.terminalActivity.override = false
    var seen: [Int] = [busyPace]
    let t1 = Date()
    while Date().timeIntervalSince(t1) < 2.5 {
        let p = c.paceBitsPerSecond
        if p != seen.last { seen.append(p) }
        if p == calm { break }
        usleep(5_000)
    }
    print("  R3-C busy reaction \(Int(reaction * 1000)) ms; pace steps \(seen) → calm \(calm)")
    try require(seen.last == calm && seen.count >= 4, "back in stages: \(seen) (calm \(calm))")
    var reopened = 0
    while reopened < 6, phone.expect("stream", 0.5) != nil { reopened += 1 }
    let starts = env.lock.withLock { env.starts + env.retargets }
    try require(reopened <= 4 && starts <= 5 && c.videoFPS == 60, "one restart per transition at most: \(starts) / \(reopened)")
    try require(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }, "only up on the way back: \(seen)")
}

test("b110 macOS 27：每次按下一个新的鼠标事件编号（大于系统已有的），拖动与松开沿用同一个") {
    let savedCount = DesktopMouseNumber.systemCount
    defer { DesktopMouseNumber.systemCount = savedCount }
    var system: Int64 = 500
    DesktopMouseNumber.systemCount = { system }
    let a = DesktopMouseNumber.press()
    try require(a > 500, "above the system's presses: \(a)")
    try require(DesktopMouseNumber.current(.left) == a, "the drag and release reuse the press's number")
    let b = DesktopMouseNumber.press()
    try require(b == a + 1, "the next press: a new number: \(a) → \(b)")
    system = 10_000   // the owner clicked with the real mouse meanwhile
    let c = DesktopMouseNumber.press()
    try require(c > 10_000, "past the system's count again: \(c)")
    system = 0
    try require(DesktopMouseNumber.press() == c + 1, "never back down")
    // Review: a right click during a held left press leaves the left press's number alone.
    let left = DesktopMouseNumber.press(.left)
    let right = DesktopMouseNumber.press(.right)
    try require(right > left && DesktopMouseNumber.current(.left) == left && DesktopMouseNumber.current(.right) == right, "per button")
}

test("b110 挡住被看窗口的同 App 窗口：浮层或明显更小才算（同样大的文稿窗口不算，免得来回切）") {
    let watched = CGRect(x: 0, y: 0, width: 1200, height: 800)
    try require(DesktopWindows.isCover(layer: 0, frame: CGRect(x: 300, y: 150, width: 500, height: 600), over: watched), "a sign-in popup")
    try require(DesktopWindows.isCover(layer: 3, frame: nil, over: watched), "a floating panel or bubble")
    try require(!DesktopWindows.isCover(layer: 0, frame: CGRect(x: 40, y: 40, width: 1180, height: 760), over: watched), "a sibling document window")
    try require(!DesktopWindows.isCover(layer: 0, frame: nil, over: watched), "no frame: not counted")
}

// MARK: Build 112 — 画质自适应 reads congestion from sustained evidence (docs/DESKTOP.md §4.5)

/// T1/T2 traffic: base 15 ms, jitter with p90 ≈ 60 ms, a 120 ms ack hiccup every ~2 s.
func jitterySecond(fps: Int, _ rng: inout SplitMix64) -> SimTick {
    linkSecond(fps: fps, base: 15_000, jitter: 19_000, hiccups: hiccupsAt(2, size: 115_000...125_000, &rng), &rng)
}

test("b112 adaptive T1：60 fps、充足链路上每 2 秒一次 120 ms 的 ack 停顿不降档") {
    for seed: UInt64 in [1, 2, 3] {
        let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
        let run = simulate(a, seconds: 60, seed: seed) { _, _, step, rng in jitterySecond(fps: step.fps, &rng) }
        try require(run.levels.allSatisfy { $0 == 0 }, "seed \(seed): stays at 0: \(run.levels) \(run.events)")
    }
    // The same traffic read the old way (each skip fed in as a drop) steps down: the cause of the log's 42 %.
    let old = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    var rng = SplitMix64(1)
    var drops = 0, now: UInt64 = 1_000_000
    for _ in 0..<60 {
        let t = jitterySecond(fps: old.step.fps, &rng)
        for r in t.rtts { old.roundTrip(UInt64(r)) }
        drops += t.skipped; now += 1_000_000
        _ = old.tick(dropped: drops, now: now)
    }
    try require(old.level > 0, "skips read as drops step down: \(old.level)")
}

test("b112 adaptive T2：打字（15–25 fps、跟着变化出帧），同样的停顿不降档") {
    for seed: UInt64 in [4, 5, 6] {
        let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
        let run = simulate(a, seconds: 60, seed: seed) { _, _, _, rng in jitterySecond(fps: 15 + Int(rng.next() % 11), &rng) }
        try require(run.levels.allSatisfy { $0 == 0 }, "seed \(seed): stays at 0: \(run.levels) \(run.events)")
    }
}

/// The 12-19 13:57Z example: rtt 42–50 ms, ack p90 315 ms, 0 dropped, these skips a 5 s line.
/// The log has only 5-second totals: `split` assumes how a line's skips fall on its 5 seconds.
func example1219(_ a: DesktopAdaptive, skipsAsDrops: Bool = false, split: @escaping (Int) -> [Int]) -> SimRun {
    let lines = [6, 48, 31, 12, 20, 44, 9, 27, 38, 15, 6, 48]
    return simulate(a, seconds: lines.count * 5 + 20, seed: 8, skipsAsDrops: skipsAsDrops) { tick, _, step, rng in
        let skips = tick / 5 < lines.count ? split(lines[tick / 5])[tick % 5] : 0
        var t = SimTick()
        t.captured = step.fps; t.skipped = min(skips, step.fps - 1)
        for _ in 0..<(step.fps - t.skipped) {
            t.rtts.append(rng.unit() < 0.85 ? rng.range(32_000, 52_000) : rng.range(200_000, 420_000))
        }
        return t
    }
}

test("b112 adaptive T3：desktop.log 的两个真实例子（每 5 秒的总数；每秒怎么分是假设）") {
    // 12-20 00:27Z: 71 skips in the first 5 s of a watch (the key frame being decoded); assumed
    // distribution: most of them in the first two seconds.
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let first: [Int] = [40, 25, 4, 1, 1]
    let run = simulate(a, seconds: 30, seed: 7) { tick, _, step, rng in
        var t = linkSecond(fps: step.fps, base: 20_000, jitter: 10_000, &rng)
        if tick < first.count { t.skipped = first[tick]; t.rtts.removeLast(min(t.rtts.count - 1, first[tick])) }
        return t
    }
    try require(run.levels.allSatisfy { $0 == 0 }, "a watch's first seconds (assumed split): \(run.levels) \(run.events)")
    // 12-19, assumed even split over each line's 5 seconds (at most 10 a second): stays at 0.
    let even = { (n: Int) in (0..<5).map { n / 5 + ($0 < n % 5 ? 1 : 0) } }
    let evenRun = example1219(DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000), split: even)
    try require(evenRun.levels.allSatisfy { $0 == 0 }, "12-19, even split: \(evenRun.levels) \(evenRun.events)")
    // 12-19, the same totals in the first two seconds of each line (48 → 24, 24, 0, 0, 0): the
    // lines with 31–48 skips are 26–40 % of two seconds in a row, sustained by the rule; it steps
    // down there, stays shallow and comes back once the bursts end.
    let bursts = { (n: Int) in [n - n / 2, n / 2, 0, 0, 0] }
    let burstRun = example1219(DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000), split: bursts)
    let old = example1219(DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000), skipsAsDrops: true, split: bursts)
    let lastBurst = 11 * 5 + 2
    let backAt = burstRun.levels.indices.first { $0 >= lastBurst && burstRun.levels[$0...].allSatisfy { $0 == 0 } }
    let summary = "new max \(burstRun.levels.max() ?? -1) \(burstRun.levels); old wiring (skips as drops) max \(old.levels.max() ?? -1), end \(old.levels.last ?? -1) \(old.levels)"
    print("T3 12-19 bursts: " + summary)
    try require((burstRun.levels.max() ?? 0) <= 2, "12-19, bursts: never deeper than level 2: " + summary)
    try require(backAt.map { $0 - lastBurst <= 12 } == true, "12-19, bursts: back at 0 within 12 s of the last burst: " + summary + " \(burstRun.events)")
    try require((old.levels.max() ?? 0) > (burstRun.levels.max() ?? 0) && old.levels[lastBurst] > burstRun.levels[lastBurst],
                "the old wiring goes deeper (and is deeper at the last burst): " + summary)
}

test("b112 adaptive T4/T10：真的带宽不够（只送得出 40 %）3 秒内降档，降到装得下为止；恢复按原来的节奏升回") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let capacity = 0.4 * Double(a.step.bitrate)
    let fit = fitting(a, capacity: capacity)
    try require(fit == 3, "the 1.3 Mbps step fits 1.4 Mbps: \(fit)")
    // 0.28.0: with the queue a full link has (without one, a third skipped is no evidence any more).
    let link = capacityLink(capacity, base: 15_000, jitter: 5_000)
    // Ample for the first 5 s (past the warm-up), then 40 % until 30 s.
    let onset = 5, congested = 30
    let run = simulate(a, seconds: congested + 20, seed: 9) { tick, level, step, rng in
        tick >= onset && tick < congested ? link(tick, level, step, &rng) : linkSecond(fps: step.fps, base: 15_000, jitter: 5_000, &rng)
    }
    try require(run.levels.prefix(onset).allSatisfy { $0 == 0 }, "ample first: \(run.levels)")
    try require(run.levels[onset..<(onset + 3)].contains { $0 > 0 }, "down within 3 s: \(run.levels.prefix(onset + 5))")
    let reached = run.levels.firstIndex(of: fit) ?? Int.max
    try require(reached < onset + 10, "at the fitting step within 10 s: \(run.levels) \(run.events)")
    try require(run.levels.prefix(congested).allSatisfy { $0 <= fit }, "never below the fitting step: \(run.levels)")
    let atFit = run.levels[reached..<congested].filter { $0 == fit }.count
    try require(Double(atFit) >= 0.5 * Double(congested - reached), "stays there (a probe up now and then): \(run.levels)")
    // T10: congestion over; the calm LAN timing (2 s a level) leads back.
    let after = Array(run.levels[congested...])
    try require(after.first.map { $0 >= fit - 1 } == true, "no jump up at once: \(after)")
    try require(after.firstIndex(of: 0).map { $0 < 4 * fit } == true, "back at 0 at about 2 s a level: \(after) \(run.events)")
    try require(run.events.contains { $0.contains("starved") } && run.events.contains { $0.contains("calm") }, "logged: \(run.events)")
}

test("0.28.0 adaptive：Wi-Fi 确认不匀（跳帧两到四成、几乎不排队）不降档；跳帧过半或真排队照降") {
    // The owner's desktop, 2026-12-24 01:56–01:57 and 02:08: skipped/captured, median queue (ms).
    let seen: [(Int, Int, Double)] = [(16, 60, 29), (18, 61, 36), (16, 55, 36), (26, 61, 35), (10, 32, 45), (15, 60, 17), (38, 90, 6), (16, 61, 4)]
    let run = { (ticks: [(Int, Int, Double)]) -> SimRun in
        let a = DesktopAdaptive(mode: .balanced, pixels: 2_000_000, maxFPS: 60, now: 1_000_000)
        return simulate(a, seconds: 5 + ticks.count, seed: 31) { tick, _, step, rng in
            guard tick >= 5 else { return linkSecond(fps: 60, base: 30_000, jitter: 2_000, &rng) }
            let f = ticks[tick - 5]
            var t = SimTick(); t.captured = f.1; t.skipped = f.0
            for _ in 0..<(f.1 - f.0) { t.rtts.append(30_000 + f.2 * 1000 + rng.range(0, 1_000)) }
            return t
        }
    }
    let calm = run(seen)
    try require(calm.levels.allSatisfy { $0 == 0 }, "stays at the top: \(calm.levels) \(calm.events)")
    let queued = run(seen.map { ($0.0, $0.1, 70) })
    try require((queued.levels.max() ?? 0) > 0, "with a queue: down: \(queued.levels)")
    let half = run(seen.map { _ in (36, 60, 10) })
    try require((half.levels.max() ?? 0) > 0, "more than half skipped: down: \(half.levels)")
}

test("0.28.0 声音：一秒正弦约 47 个 AAC 包、码率合理；静音不发；中途不排长队") {
    guard let e = DesktopAudioEncoder(), let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false) else { throw Failure("encoder") }
    func tone(_ level: Float, _ i: Int) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 960)!; b.frameLength = 960
        for c in 0..<2 { for n in 0..<960 { b.floatChannelData![c][n] = level * sinf(Float(i * 960 + n) * 2 * .pi * 440 / 48_000) } }
        return b
    }
    let packets = (0..<50).flatMap { e.encode(tone(0.4, $0), at: UInt64($0) * 20_000) }
    let bytes = packets.reduce(0) { $0 + $1.count }
    try require((43...48).contains(packets.count) && bytes > 2_000 && bytes < 20_000, "\(packets.count) packets, \(bytes) bytes")
    let quiet = (50..<150).map { e.encode(tone(0, $0), at: UInt64($0) * 20_000).count }
    try require(quiet.suffix(75).allSatisfy { $0 == 0 }, "silence is not sent: \(quiet)")
    try require((150..<160).contains { !e.encode(tone(0.4, $0), at: UInt64($0) * 20_000).isEmpty }, "and it comes back")
    // Late sound goes: a writer that is not running keeps the newest only.
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    for i in 1...40 { c.sendAudio(Data([UInt8(i)]), timestampMicros: UInt64(i)) }
    c.start()
    let client = Client(b)
    var got: [Int] = []
    while let x = client.next(0.4) { if x.type == DesktopWire.audio { got.append(Int([UInt8](x.payload)[9])) } }
    try require(got == Array(29...40), "the newest 12: \(got)")
    c.close()
}

test("0.28.0 光标图：锁定时只撤回等待写出的图，解锁后补发；已送达的形状不重发") {
    let env = FakeEnvironment()
    func shape(_ id: String) -> DesktopCursorImage {
        DesktopCursorImage(id: id, png: Data([1]), width: 16, height: 16, hotX: 2, hotY: 3)
    }
    env.cursorPicture = shape("first")
    let (service, c, phone) = session3(env)
    defer { c.close(); service.stop() }
    func queued(_ id: String) -> Bool {
        var found = false
        _ = c.discardQueued { key in
            if key == "cursor_image:" + id { found = true }
            return false
        }
        return found
    }
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("cursor_image")?["id"] as? String == "first", "received initial shape")
    stall(c)
    env.lock.withLock { env.cursorPicture = shape("waiting") }
    let until = Date().addingTimeInterval(1.5)
    while !queued("waiting"), Date() < until { usleep(5_000) }
    try require(queued("waiting"), "shape was not in the blocked queue")
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged()
    try require(!queued("waiting"), "shape still queued after lock")
    var before: [(UInt8, Data)] = []
    let locked = phone.expect("mac_state", 2, skipped: &before)
    try require(locked?["locked"] as? Bool == true && !before.contains { Client.json(($0.0, $0.1))?["t"] as? String == "cursor_image" },
                "a queued shape cannot escape")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged()
    try require(phone.expect("mac_state")?["locked"] as? Bool == false, "unlock")
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("cursor_image")?["id"] as? String == "waiting", "discarded shape resent")
    env.lock.withLock { env.cursorPicture = shape("first") }
    var extra: [(UInt8, Data)] = []
    var shown = false
    let end = Date().addingTimeInterval(2)
    while !shown && Date() < end, let next = phone.expect("cursor", end.timeIntervalSinceNow, skipped: &extra) {
        shown = next["image"] as? String == "first"
    }
    try require(shown && !extra.contains { Client.json(($0.0, $0.1))?["t"] as? String == "cursor_image" },
                "previously delivered shape still cached")
}

test("0.28.0 光标图：跨窗口的迟到回调不占用新窗口的请求，锁屏后不发，解锁可恢复") {
    let env = FakeEnvironment()
    env.holdCursorImages = true
    let (service, c, phone) = session3(env)
    defer { c.close(); service.stop() }
    func image(_ id: String) -> DesktopCursorImage {
        DesktopCursorImage(id: id, png: Data([1]), width: 16, height: 16, hotX: 2, hotY: 3)
    }
    func held() throws -> (@Sendable (DesktopCursorImage?) -> Void) {
        try require(env.cursorRequested.wait(timeout: .now() + 2) == .success, "cursor not requested")
        return env.lock.withLock { env.cursorReplies.removeFirst() }
    }
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("stream") != nil, "first watch")
    let old = try held()
    phone.send(["t": "watch", "display_id": 1])
    try require(phone.expect("stream") != nil, "next watch")
    let next = try held()
    old(image("old"))
    next(image("new"))
    try require(phone.expect("cursor_image")?["id"] as? String == "new", "the old cursor cannot precede or replace the new one")
    let delayed = try held()
    env.lock.withLock { env.mac = lockedState }
    service.macStateChanged()
    delayed(image("held"))
    try require(phone.expect("mac_state")?["locked"] as? Bool == true && phone.expect("cursor_image", 0.25) == nil,
                "no late image while locked")
    env.lock.withLock { env.mac = .unlocked }
    service.macStateChanged()
    try require(phone.expect("mac_state")?["locked"] as? Bool == false, "unlock")
    phone.send(["t": "watch", "window_id": 42])
    try require(phone.expect("stream") != nil, "watch again")
    try held()(image("held"))
    try require(phone.expect("cursor_image")?["id"] as? String == "held", "discarded images are not marked as sent")
}

test("0.28.0 声音、桌面动作、光标图：要了才发，离开就停；只在整桌面执行；光标图每样只发一次") {
    final class Source: DesktopAudioSource {
        var onPacket: ((Data, UInt64) -> Void)?, onStopped: ((Error) -> Void)?
        var started = 0, stopped = 0
        func start() async throws { started += 1 }
        func stop() async { stopped += 1 }
    }
    let env = FakeEnvironment(), source = Source()
    env.audio = source
    let (_, _, phone) = session3(env)
    phone.send(["t": "audio", "on": true])                       // nothing watched yet
    phone.send(["t": "watch", "window_id": 42, "width": 400, "height": 400, "fps": 30])
    _ = phone.expect("stream")
    try require(source.started == 0, "no sound without a watch")
    phone.send(["t": "audio", "on": true])
    try require(phone.expect("audio_state")?["on"] as? Bool == true, "on")
    phone.send(["t": "audio", "on": true, "n": 7])               // twice: still one capture, answered
    try require(phone.expect("audio_state")?["n"] as? Int == 7, "with the request's number")
    source.onPacket?(Data([7]), 5)
    var heard = false
    let until = Date().addingTimeInterval(2)
    while !heard, Date() < until, let f = phone.next(0.5) { heard = f.type == DesktopWire.audio && f.payload.last == 7 }
    try require(heard && source.started == 1, "a packet, one capture")
    phone.send(["t": "system", "action": "show_desktop"])        // a window is watched: not done
    phone.send(["t": "unwatch"])
    usleep(200_000)
    try require(source.stopped == 1 && env.actions.isEmpty, "off with the watch; no gesture on a window")
    env.cursorPicture = DesktopCursorImage(id: "hand", png: Data([1]), width: 16, height: 16, hotX: 5, hotY: 1)
    phone.send(["t": "watch", "display_id": 1, "width": 800, "height": 800, "fps": 30])
    _ = phone.expect("stream")
    // The picture and the cursor that names it may come in either order.
    var image: [String: Any]?, named: [String: Any]?
    let limit = Date().addingTimeInterval(4)
    while image == nil || named == nil, Date() < limit, let f = phone.next(0.5) {
        guard let o = Client.json(f) else { continue }
        if o["t"] as? String == "cursor_image" { image = o }
        if o["t"] as? String == "cursor", o["image"] as? String == "hand" { named = o }
    }
    try require(image?["id"] as? String == "hand" && image?["hot_x"] as? Double == 5, "the picture: \(image ?? [:])")
    try require(named != nil, "the cursor names it")
    // Another shape and back: the first picture is not sent again.
    env.cursorPicture = DesktopCursorImage(id: "beam", png: Data([2]), width: 16, height: 16, hotX: 8, hotY: 8)
    try require(phone.expect("cursor_image")?["id"] as? String == "beam", "the other shape")
    env.cursorPicture = DesktopCursorImage(id: "hand", png: Data([1]), width: 16, height: 16, hotX: 5, hotY: 1)
    usleep(400_000)
    phone.send(["t": "system", "action": "show_desktop"]); phone.send(["t": "system", "action": "format_disk"])
    var skipped: [(UInt8, Data)] = []
    let done = phone.expect("system_done", 3, skipped: &skipped)
    try require(done?["ok"] as? Bool == true && env.actions == [.showDesktop], "done once: \(env.actions)")
    try require(!skipped.contains { Client.json(($0.0, $0.1))?["t"] as? String == "cursor_image" }, "each picture once")
    try require(phone.expect("error")?["code"] as? String == "bad_request", "an unknown gesture is refused")
}

test("0.28.0 声音：锁屏、断开、关掉时立即不再发，排队的也丢掉；旧的来源再送也不收") {
    var fds: [Int32] = [0, 0]
    try require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "socketpair")
    defer { close(fds[1]) }
    let c = DesktopConnection(fd: fds[0])                       // not started: what is queued stays
    let first = c.openAudio()
    c.sendAudio(Data([1]), timestampMicros: 1, epoch: first); c.sendAudio(Data([2]), timestampMicros: 2, epoch: first)
    try require(c.queuedControls == 2, "queued")
    c.closeAudio()
    try require(c.queuedControls == 0, "what is queued goes")
    c.sendAudio(Data([3]), timestampMicros: 3, epoch: first)
    let second = c.openAudio()
    c.sendAudio(Data([4]), timestampMicros: 4, epoch: first)
    try require(c.queuedControls == 0, "an earlier capture is not heard again")
    c.sendAudio(Data([5]), timestampMicros: 5, epoch: second)
    try require(c.queuedControls == 1, "the current one is")
    c.close()
}

test("0.28.0 桌面动作：锁屏时不做；手机已换目标的不做；做完片刻内别的输入不落到新画面上") {
    let env = FakeEnvironment()
    let (_, _, phone) = session3(env)
    phone.send(["t": "watch", "display_id": 1, "width": 800, "height": 800, "fps": 30])
    _ = phone.expect("stream")
    phone.send(["t": "system", "action": "switch_app"])
    try require(phone.expect("system_done", 2)?["ok"] as? Bool == true, "done")
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(120_000)
    try require(env.lock.withLock { env.posted }.isEmpty, "a tap right behind it does not land in what it brings")
    usleep(300_000)
    phone.send(["t": "input", "kind": "click", "x": 0.5, "y": 0.5])
    usleep(150_000)
    try require(!env.lock.withLock { env.posted }.isEmpty, "then taps go again")
    env.lock.withLock { env.mac = DesktopMacState(locked: true, reason: nil) }   // seen only by the live check
    phone.send(["t": "system", "action": "switch_app"])
    usleep(200_000)
    try require(env.actions == [.switchApp], "nothing on a locked Mac: \(env.actions)")
}

test("0.28.0 桌面动作：自己正按着时不做；另一台手机也在看时不做，退出后就做；每一次都有回答") {
    let env = FakeEnvironment()
    let (service, _, one) = session3(env)
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a); service.adopt(c); c.start()
    let two = Client(b)
    two.send(["t": "hello", "v": 1, "codecs": ["h264"]]); _ = two.expect("ready")
    one.send(["t": "watch", "display_id": 1, "width": 800, "height": 800, "fps": 30, "quality": "balanced"]); _ = one.expect("stream")
    one.send(["t": "input", "kind": "down", "x": 0.5, "y": 0.5])
    one.send(["t": "system", "action": "switch_app"])
    try require(one.expect("system_done", 2)?["ok"] as? Bool == false, "not under a held press")
    one.send(["t": "input", "kind": "up", "x": 0.5, "y": 0.5])
    two.send(["t": "watch", "window_id": 42, "width": 400, "height": 400, "fps": 30]); _ = two.expect("stream")
    one.send(["t": "system", "action": "switch_app"])
    let refused = one.expect("system_done", 2)
    try require(refused?["ok"] as? Bool == false && refused?["reason"] as? String == "other_watching" && env.actions.isEmpty, "another phone watches: \(refused ?? [:])")
    two.send(["t": "unwatch"]); usleep(200_000)
    one.send(["t": "system", "action": "switch_app"])
    let done = one.expect("system_done", 2)
    try require(done?["ok"] as? Bool == true && env.actions == [.switchApp], "then it is done")
    // Nothing moves on the Mac: no picture taken before counts, only a screenshot taken after.
    let from = (done?["ts"] as? NSNumber)?.uint64Value ?? .max
    env.lock.withLock { env.snapshotShade = 0x55; env.snapshotMicros = from - 1 }
    try require(one.expect("front_shown", 0.8) == nil, "an earlier picture confirms nothing")
    env.lock.withLock { env.snapshotMicros = from + 1 }
    let shown = one.expect("front_shown", 2)
    try require((shown?["for"] as? NSNumber)?.uint64Value == from && shown?["ts"] != nil, "confirmed: \(shown ?? [:])")
    // And a picture that comes by itself does.
    env.lock.withLock { env.snapshotShade = nil }
    one.send(["t": "system", "action": "switch_app"])
    try require(one.expect("system_done", 2)?["ok"] as? Bool == true, "again"); usleep(350_000)
    let source = env.lock.withLock { env.sources.last(where: { !$0.stopped })! }
    source.emit(shade: 0x60)
    try require((one.expect("front_shown", 2)?["ts"] as? NSNumber)?.uint64Value == source.lastMicros, "its own stamp")
    // The screenshot takes its time: the picture from before is not sent under a time after the
    // gesture meanwhile, not even as the key frame the phone asks for.
    usleep(300_000); while one.video(0.2) != nil {}
    // Moving until now: its refinement falls due while the gesture's picture is waited for.
    for i in 0..<8 { source.emit(shade: i % 2 == 0 ? 0x61 : 0x60); usleep(80_000) }
    while one.video(0.05) != nil {}
    one.send(["t": "system", "action": "switch_app"])
    let third = (one.expect("system_done", 2)?["ts"] as? NSNumber)?.uint64Value ?? .max
    usleep(300_000)
    one.send(["t": "key_frame"])
    let until = Date().addingTimeInterval(1.5)
    while Date() < until {
        guard let v = one.video(0.2) else { continue }
        let ts = v.payload.dropFirst().prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        try require(ts < third, "an old picture under a new time")
    }
    // Confirmed by an identical screenshot: one captured before it, delivered late, does not replace it.
    env.lock.withLock { env.snapshotShade = 0x60; env.snapshotMicros = third + 1000 }
    try require(one.expect("front_shown", 2) != nil, "the same picture confirms")
    env.lock.withLock { env.snapshotShade = nil }
    while one.video(0.8) != nil {}
    source.onFrame?(FakeSource.pixels(0x33, source.pixelSize)!, third - 1000, .display(1))
    try require(one.video(0.12) == nil, "a late one is not sent")
    one.send(["t": "unwatch"]); one.send(["t": "system", "action": "switch_app"])
    try require(one.expect("system_done", 2)?["ok"] as? Bool == false, "nothing watched: answered too")
}

test("0.28.0 adaptive（Codex r1）：来回样本少但很快，不算没有回应；跳帧多时不升档，免得来回跳") {
    let warm = { () -> DesktopAdaptive in
        let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
        for t in 1...6 {
            for _ in 0..<20 { a.roundTrip(15_000) }
            _ = a.tick(dropped: 0, skipped: 0, captured: 60 * t, now: 1_000_000 + UInt64(t) * 1_000_000)
        }
        return a
    }
    let a = warm(); var skipped = 0, captured = 360
    for t in 7...16 {
        for _ in 0..<(t % 2 == 0 ? 6 : 4) { a.roundTrip(15_000) }
        skipped += 3; captured += 8
        _ = a.tick(dropped: 0, skipped: skipped, captured: captured, now: 1_000_000 + UInt64(t) * 1_000_000)
    }
    try require(a.level == 0, "few but fast answers: no step down (level \(a.level))")
    // Over half skipped: down. Then 26 of 60 without a queue: neither further down nor up again.
    let b = warm(); skipped = 0; captured = 360
    for t in 7...10 {
        for _ in 0..<20 { b.roundTrip(15_000) }
        skipped += 36; captured += 60
        _ = b.tick(dropped: 0, skipped: skipped, captured: captured, now: 1_000_000 + UInt64(t) * 1_000_000)
    }
    let reached = b.level
    try require(reached > 0, "down when over half is skipped")
    var levels: [Int] = []
    for t in 11...40 {
        for _ in 0..<20 { b.roundTrip(15_000) }
        skipped += 26; captured += 60
        _ = b.tick(dropped: 0, skipped: skipped, captured: captured, now: 1_000_000 + UInt64(t) * 1_000_000)
        levels.append(b.level)
    }
    try require(levels.allSatisfy { $0 == reached }, "holds: \(levels)")
}

test("0.28.0 桌面动作的按键：⌃← 带方向键的标志；修饰键单独按下、松开；调度中心不走按键") {
    let e = DesktopSystemAction.spaceLeft.events() ?? []
    try require(e.count == 4 && e.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [59, 123, 123, 59], "keys")
    try require(e[1].flags.isSuperset(of: [.maskControl, .maskSecondaryFn, .maskNumericPad]) && !e[3].flags.contains(.maskControl), "flags")
    try require(DesktopSystemAction.missionControl.events() == nil && DesktopSystemAction.showDesktop.missionControlArgument == ["1"], "Mission Control")
}

test("0.28.0 flow：小帧（移动光标、打字）不因确认晚到而停；有分量的帧仍按原来的帧数") {
    typealias C = DesktopConnection
    try require(C.frameWindow(limit: 4, bytes: 3_000, byteLimit: 512 * 1024, fps: 60, cap: 30) == 13, "small: 150 ms more")
    try require(C.frameWindow(limit: 4, bytes: 3_000, byteLimit: 512 * 1024, fps: 15, cap: 30) == 6, "at 15 fps")
    try require(C.frameWindow(limit: 4, bytes: 200_000, byteLimit: 512 * 1024, fps: 60, cap: 30) == 4, "heavy: as before")
    try require(C.frameWindow(limit: 28, bytes: 0, byteLimit: 512 * 1024, fps: 60, cap: 30) == 30, "capped")
    let (a, b) = socketPair()
    let c = DesktopConnection(fd: a)
    c.start()
    let client = Client(b)
    client.send(["t": "ack", "n": 0])
    usleep(100_000)
    for i in 1...20 { c.offerVideo(DesktopWire.video(key: false, timestampMicros: UInt64(i), bitstream: Data([UInt8(i)])), key: false); usleep(5_000) }
    var seen: [Int] = []
    while let f = client.next(0.5) { if f.type == 3 { seen.append(Int([UInt8](f.payload)[8])) } }
    try require(seen == Array(1...13), "13 small frames without an ack, not without end: \(seen)")
    c.close()
}

test("0.28.0 capture：启动卡住时先用截图顶上；按时启动不截图；失败照报；没有截图就照旧等") {
    final class Box: @unchecked Sendable {
        let lock = NSLock(); var stills = 0, ended = 0, failed = 0, waiting: [Bool] = []
        func add(_ f: (Box) -> Void) { lock.withLock { f(self) } }
    }
    func run(start seconds: Double, fails: Bool = false, still: DesktopSlowStart.Still) -> (result: Result<Bool, Error>, took: Double, box: Box) {
        let box = Box(), done = DispatchSemaphore(value: 0), t0 = Date()
        nonisolated(unsafe) var out: Result<Bool, Error> = .success(false)
        nonisolated(unsafe) var took = 0.0
        Task {
            do {
                out = .success(try await DesktopSlowStart.run(after: 0.1, start: {
                    try await Task.sleep(for: .seconds(seconds))
                    if fails { throw Failure("start") }
                }, still: { box.add { $0.stills += 1 }; return still },
                ended: { e in box.add { $0.ended += 1; if e != nil { $0.failed += 1 } } }, waiting: { on in box.add { $0.waiting.append(on) } }))
            } catch { out = .failure(error) }
            took = Date().timeIntervalSince(t0); done.signal()
        }
        done.wait()
        Thread.sleep(forTimeInterval: max(0, seconds - took) + 0.3)
        return (out, took, box)
    }
    let quick = run(start: 0.02, still: .taken)
    try require((try? quick.result.get()) == false && quick.box.stills == 0 && quick.box.ended == 0, "in time: no screenshots")
    let slow = run(start: 0.8, still: .taken)
    try require((try? slow.result.get()) == true && slow.took < 0.5, "slow: begins with a screenshot after \(slow.took) s")
    let n = slow.box.lock.withLock { slow.box.stills }
    try require(n >= 3 && n <= 9 && slow.box.ended == 1 && slow.box.failed == 0 && slow.box.waiting == [true, false], "until the stream is up: \(n) \(slow.box.waiting)")
    Thread.sleep(forTimeInterval: 0.3)
    try require(slow.box.lock.withLock { slow.box.stills } == n, "and none after it")
    let late = run(start: 0.5, fails: true, still: .taken)
    try require((try? late.result.get()) == true && late.box.failed == 1, "a late failure is told")
    let failed = run(start: 0.02, fails: true, still: .taken)
    if case .success = failed.result { throw Failure("a failed start throws") }
    // The watch is over while the start hangs: it ends without waiting for the start.
    let stopped = run(start: 1.0, still: .stop)
    if case .success = stopped.result { throw Failure("stopped: no capture") }
    try require(stopped.took < 0.5 && stopped.box.failed == 0, "stopped at once, not a failure: \(stopped.took)")
    // Screenshots that stop coming while the start still hangs are told, once.
    DesktopSlowStart.stallSeconds = 0.3
    defer { DesktopSlowStart.stallSeconds = 3 }
    final class First: @unchecked Sendable { let lock = NSLock(); var n = 0; func next() -> Int { lock.withLock { n += 1; return n } } }
    let count = First(), stallBox = Box()
    let began = DispatchSemaphore(value: 0)
    Task {
        _ = try? await DesktopSlowStart.run(after: 0.05, start: { try await Task.sleep(for: .seconds(1.5)) },
                                            still: { count.next() == 1 ? .taken : .none },
                                            ended: { e in stallBox.add { $0.ended += 1; if case DesktopCaptureError.stalled? = e { $0.failed += 1 } } }, waiting: { _ in })
        began.signal()
    }
    began.wait()
    Thread.sleep(forTimeInterval: 0.9)
    try require(stallBox.lock.withLock { stallBox.failed } == 1, "a picture that stands still is told")
    Thread.sleep(forTimeInterval: 1)
    try require(stallBox.lock.withLock { stallBox.ended } == 1, "once, also when the start comes back after all")
    let none = run(start: 0.4, still: .none)
    try require((try? none.result.get()) == false && none.took >= 0.39, "no screenshot either: waits as before (\(none.took) s)")
}

test("b112 adaptive T5：排队（中位比基准高 150 ms，降档就缩短）降到 80 ms 以下为止，不当成换路") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let queueAt = [150_000.0, 100_000, 50_000, 20_000, 0, 0, 0]
    // 32 s: past 35 s the base window (30 ticks) no longer holds a tick without the queue (as before).
    let run = simulate(a, seconds: 32, seed: 10) { tick, level, step, rng in
        linkSecond(fps: step.fps, base: 15_000, jitter: 5_000, queue: tick < 5 ? 0 : queueAt[level], &rng)
    }
    try require(run.levels.last == 2, "down until the queue is under 80 ms: \(run.levels) \(run.events)")
    try require(run.levels.max() == 2, "and no further: \(run.levels)")
    try require(!run.events.contains { $0.contains("rebase") }, "a queue that shrinks is not a route change: \(run.events)")
    try require((run.bases.last ?? nil).map { $0 < 20_000 } == true, "the base stays the link's: \(String(describing: run.bases.last))")
}

test("b112 adaptive T6：换路（20 ms → 稳定 200 ms，不跳帧）最多降一档，12 秒内回到 0") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let change = 20
    let run = simulate(a, seconds: change + 30, seed: 11) { tick, _, step, rng in
        var t = SimTick()
        t.captured = step.fps
        for _ in 0..<step.fps { t.rtts.append(tick < change ? 20_000 + rng.range(0, 5_000) : rng.range(195_000, 205_000)) }
        return t
    }
    let after = Array(run.levels[change...])
    try require(after.max() ?? 0 <= 1, "at most one level lost: \(after) \(run.events)")
    try require(after.dropFirst(12).allSatisfy { $0 == 0 }, "back at 0 within 12 s: \(after) \(run.events)")
    try require(run.events.contains { $0.contains("rebase") }, "the new route is the base: \(run.events)")
    try require((run.bases.last ?? nil).map { $0 > 190_000 } == true, "base \(String(describing: run.bases.last))")
    // The route changes within a tick (a quarter, half, three quarters into it): the same.
    for share in [0.25, 0.5, 0.75] {
        let b = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
        let run = simulate(b, seconds: change + 30, seed: 11) { tick, _, step, rng in
            var t = SimTick()
            t.captured = step.fps
            for i in 0..<step.fps {
                let moved = tick > change || (tick == change && Double(i) >= share * Double(step.fps))
                t.rtts.append(moved ? rng.range(195_000, 205_000) : 20_000 + rng.range(0, 5_000))
            }
            return t
        }
        let after = Array(run.levels[change...])
        try require(after.max() ?? 0 <= 1 && after.dropFirst(12).allSatisfy { $0 == 0 }, "changed \(share) into a tick: \(after) \(run.events)")
    }
}

test("b112 adaptive T7：几乎不出帧（每秒不到 5 个 ack，有的 400 ms）不变档") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let run = simulate(a, seconds: 30, seed: 12) { tick, _, _, rng in
        var t = SimTick()
        t.captured = 1 + Int(rng.next() % 4)
        for i in 0..<t.captured { t.rtts.append(i == 0 && tick % 2 == 0 ? 400_000 : 20_000 + rng.range(0, 10_000)) }
        return t
    }
    try require(run.levels.allSatisfy { $0 == 0 }, "no evidence, no change: \(run.levels) \(run.events)")
    // Codex b112 r1 #2: with the evidence carried across ticks, the same over 120 s.
    let b = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let long = simulate(b, seconds: 120, seed: 16) { tick, _, _, rng in
        var t = SimTick()
        t.captured = 1 + Int(rng.next() % 4)
        for i in 0..<t.captured { t.rtts.append(i == 0 && tick % 2 == 0 ? 400_000 : 20_000 + rng.range(0, 10_000)) }
        return t
    }
    try require(long.levels.allSatisfy { $0 == 0 }, "120 s idle: \(long.levels) \(long.events)")
}

/// Codex b112 r1 #2: every tick `captured` frames, `skipped` of them skipped, the rest acked at `rtt`.
func sparse(_ a: DesktopAdaptive, seconds: Int, seed: UInt64, rtt: Double, _ frames: @escaping (Int) -> (captured: Int, skipped: Int)) -> SimRun {
    simulate(a, seconds: seconds, seed: seed) { tick, _, _, rng in
        let f = frames(tick)
        var t = SimTick()
        t.captured = f.captured; t.skipped = f.skipped
        for _ in 0..<max(0, f.captured - f.skipped) { t.rtts.append(rtt + rng.range(0, 10_000)) }
        return t
    }
}

test("b112 adaptive 低帧率的证据跨秒累积（Codex r1 #2）：7 抓 5 跳 2 个慢 ack 会降；空闲、偶尔一帧不降") {
    // (a) 7 captured, 5 skipped, 2 acks of 400 ms a second: down within about 6 s, and on while it lasts.
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let ra = sparse(a, seconds: 30, seed: 17, rtt: 400_000) { _ in (7, 5) }
    let firstDown = ra.levels.firstIndex { $0 > 0 } ?? Int.max
    try require(firstDown < 6, "7/5/2: down by 6 s: \(ra.levels) \(ra.events)")
    try require((ra.levels.last ?? 0) >= 3 && ra.events.allSatisfy { $0.contains("starved") }, "and on while it lasts: \(ra.levels) \(ra.events)")
    // (c) 3 captured, 2 skipped a second for 30 s: down.
    let c = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let rc = sparse(c, seconds: 30, seed: 18, rtt: 30_000) { _ in (3, 2) }
    try require((rc.levels.max() ?? 0) > 0, "3/2 a second for 30 s: down: \(rc.levels) \(rc.events)")
    // (d) 1 captured a second, 1 skipped every third second, for 60 s: no (8 frames take longer than the 5 s carried).
    let d = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let rd = sparse(d, seconds: 60, seed: 19, rtt: 30_000) { tick in (1, tick % 3 == 2 ? 1 : 0) }
    try require(rd.levels.allSatisfy { $0 == 0 }, "1 a second, a skip every third: no change: \(rd.levels) \(rd.events)")
    // Two starved evaluations 8 s or more apart are not sustained.
    let e = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let re = sparse(e, seconds: 40, seed: 20, rtt: 30_000) { tick in tick % 9 == 4 ? (10, 6) : (0, 0) }
    try require(re.levels.allSatisfy { $0 == 0 }, "starved once every 9 s: no change: \(re.levels) \(re.events)")
}

test("b112 adaptive 高基准上降档缩短的排队不当成换路（Codex r1 #1）") {
    // Base 200 ms; a queue of 150 ms that each level given up shortens by about 25–30 %.
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let queueAt = [150_000.0, 110_000, 75_000, 50_000, 30_000, 20_000, 10_000]
    let run = simulate(a, seconds: 32, seed: 21) { tick, level, step, rng in
        linkSecond(fps: step.fps, base: 200_000, jitter: 3_000, queue: tick < 5 ? 0 : queueAt[level], &rng)
    }
    try require(!run.events.contains { $0.contains("rebase") }, "a shortening queue is not a route change: \(run.events)")
    try require(run.levels.last == 2 && run.levels.max() == 2, "down until under 80 ms: \(run.levels) \(run.events)")
    try require((run.bases.last ?? nil).map { $0 < 215_000 } == true, "the base stays about 200 ms: \(String(describing: run.bases.last))")
}

test("b112 adaptive 审核 r2 #1：证据稀疏时，等下一次评估期间不算平稳") {
    // 3 captured, 2 skipped, 1 ack of 35 ms a second on a link that never gets better: starvation
    // is evaluated every 3 s, a calm LAN would step up after 2 s. Down to the bottom and stays.
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let ra = sparse(a, seconds: 120, seed: 22, rtt: 35_000) { _ in (3, 2) }
    let bottom = a.levelCount - 1
    try require(zip(ra.levels, ra.levels.dropFirst()).allSatisfy { $0 <= $1 }, "never up while it lasts: \(ra.levels) \(ra.events)")
    let reached = ra.levels.firstIndex(of: bottom) ?? Int.max
    print("B112 R2#1 bottom (level \(bottom)) at t=\(reached + 1)")
    try require(reached < 60 && ra.levels.last == bottom, "down to the bottom and stays: \(ra.levels) \(ra.events)")
    // The same for 40 s, then 3 captured and none skipped: back at 0 at the usual pace.
    let b = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let rb = sparse(b, seconds: 80, seed: 23, rtt: 35_000) { tick in tick < 40 ? (3, 2) : (3, 0) }
    let worst = rb.levels[39]
    let back = (40..<rb.levels.count).first { rb.levels[$0] == 0 }.map { $0 - 39 } ?? Int.max
    // Measured (seed 23): level 6 at t=40, back at 0 after 15 s (the first calm evaluation 3 s after, then a step every 2 s).
    print("B112 R2#1 recovery: level \(worst) at t=40, back at 0 after \(back) s")
    try require(worst == bottom && back <= 3 + 2 * worst, "level \(worst) back at 0 in \(back) s (first calm evaluation within 3 s, then a step every 2 s): \(rb.levels) \(rb.events)")
}

/// 审核 r2 #2: `n` frames a second, all acked, 20 ms until `change`, then a steady 200 ms.
func routeChange(acks n: Int, change: Int, seconds: Int, seed: UInt64) -> SimRun {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    return simulate(a, seconds: seconds, seed: seed) { tick, _, _, rng in
        var t = SimTick()
        t.captured = n
        for _ in 0..<n { t.rtts.append(tick < change ? 20_000 + rng.range(0, 5_000) : rng.range(195_000, 205_000)) }
        return t
    }
}

test("b112 adaptive 审核 r2 #2：每秒 1–4 个 ack 时换路仍只降一档并重定基准；高基准缩短的排队仍不当成换路") {
    for n in 1...4 {
        let change = 20
        let run = routeChange(acks: n, change: change, seconds: change + 60, seed: 24 + UInt64(n))
        let after = Array(run.levels[change...])
        let back = (after.firstIndex { $0 > 0 }).flatMap { first in after[first...].firstIndex(of: 0) } ?? Int.max
        print("B112 R2#2 \(n) acks/s: max \(after.max() ?? 0), back at 0 \(back) s after the change; \(run.events)")
        try require(after.max() ?? 0 <= 1, "\(n) acks/s: at most one level lost: \(after) \(run.events)")
        try require(run.events.contains { $0.contains("rebase") }, "\(n) acks/s: rebased: \(run.events)")
        // Measured (seeds 25-28): back at 0 27, 18, 12, 12 s after the change for 1, 2, 3, 4 acks a second.
        let bound = n == 1 ? 30 : n == 2 ? 20 : 12
        try require(back <= bound && after.dropFirst(bound).allSatisfy { $0 == 0 }, "\(n) acks/s: back at 0 within \(bound) s (\(back) s): \(after) \(run.events)")
        try require((run.bases.last ?? nil).map { $0 > 190_000 } == true, "\(n) acks/s: base \(String(describing: run.bases.last))")
    }
    // The round-1 counter-example with 2 acks a second: base 200 ms, a queue each level shortens by about 30 %.
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let queueAt = [150_000.0, 105_000, 75_000, 52_000, 36_000, 25_000, 18_000]
    // 34 s: past 35 s the base window no longer holds a tick without the queue (as in T5).
    let run = simulate(a, seconds: 34, seed: 29) { tick, level, _, rng in
        var t = SimTick()
        t.captured = 2
        for _ in 0..<2 { t.rtts.append(200_000 + (tick < 5 ? 0 : queueAt[level]) + rng.range(0, 3_000)) }
        return t
    }
    print("B112 R2#2 sparse high base: \(run.levels) \(run.events)")
    try require(!run.events.contains { $0.contains("rebase") }, "a shortening queue is not a route change: \(run.events)")
    try require(run.levels.last == 2 && run.levels.max() == 2, "down until under 80 ms: \(run.levels) \(run.events)")
}

test("b112 adaptive T8：CPU 超预算（每秒 +1 丢帧）降档节奏与之前完全一样") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let run = simulate(a, seconds: 14, seed: 13) { _, _, step, rng in
        var t = linkSecond(fps: step.fps, base: 15_000, jitter: 5_000, &rng)
        t.dropped = 1
        return t
    }
    // Measured on the build 111 controller with the same input: a level every 2 s to the bottom.
    try require(run.levels == [0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 6], "as before: \(run.levels)")
    try require(run.events.first?.contains("0→1 drops") == true, "logged as drops: \(run.events)")
}

test("b112 adaptive T9：开始观看的预热（首个往返后 2 秒内 70 次跳帧不算），之后持续跳帧才降") {
    let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let skips: [Int: Int] = [0: 40, 1: 30, 6: 40, 7: 30]
    let run = simulate(a, seconds: 10, seed: 14) { tick, _, step, rng in
        var t = linkSecond(fps: step.fps, base: 15_000, jitter: 5_000, &rng)
        if let s = skips[tick] { t.skipped = s; t.rtts.removeLast(s) }
        return t
    }
    try require(run.levels.prefix(7).allSatisfy { $0 == 0 }, "the warm-up: \(run.levels) \(run.events)")
    try require(run.levels[7] == 1, "the same later, sustained: down: \(run.levels) \(run.events)")
    // Drops are not delayed by the warm-up.
    let b = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
    let run2 = simulate(b, seconds: 3, seed: 15) { _, _, step, rng in
        var t = linkSecond(fps: step.fps, base: 15_000, jitter: 5_000, &rng); t.dropped = 3; return t
    }
    try require(run2.levels[1] == 1, "drops: at once: \(run2.levels)")
}

test("b112 adaptive T11：100 个种子 × 60 秒：充足链路偶有停顿留在 0；带宽不够 10 秒内到装得下的档") {
    for seed: UInt64 in 100..<200 {
        var setup = SplitMix64(seed &* 7919)
        let share = setup.range(0.05, 0.2), jitter = setup.range(8_000, 20_000)
        let a = DesktopAdaptive(mode: .balanced, pixels: 1_000_000, maxFPS: 60, now: 1_000_000)
        let run = simulate(a, seconds: 60, seed: seed) { _, _, step, rng in
            let h = rng.unit() < share ? [rng.range(30_000, 300_000)] : []
            return linkSecond(fps: step.fps, base: 15_000, jitter: jitter, hiccups: h, &rng)
        }
        let atZero = run.levels.filter { $0 == 0 }.count
        try require(atZero >= 54 && (run.levels.max() ?? 0) <= 1, "ample, seed \(seed): \(atZero)/60 at 0, max \(run.levels.max() ?? -1) \(run.events)")
    }
    for seed: UInt64 in 200..<300 {
        var setup = SplitMix64(seed &* 7919)
        let pixels = [1_000_000, 2_000_000, 3_500_000][Int(setup.next() % 3)]
        let a = DesktopAdaptive(mode: .balanced, pixels: pixels, maxFPS: 60, now: 1_000_000)
        let capacity = setup.range(0.25, 0.9) * Double(a.step.bitrate)
        // `fit`: clearly no evidence there (queue under 60 ms); `enough`: none of the rules' (under
        // 80 ms; in between the jitter decides either way).
        let fit = fitting(a, capacity: capacity), enough = fitting(a, capacity: capacity, under: 80_000)
        // The link is ample for the first 3 s (the base is learnt), then limited.
        let base = setup.range(10_000, 60_000), onset = 3
        let link = capacityLink(capacity, base: base, jitter: 8_000)
        let run = simulate(a, seconds: 60, seed: seed) { tick, level, step, rng in
            tick < onset ? linkSecond(fps: step.fps, base: base, jitter: 8_000, &rng) : link(tick, level, step, &rng)
        }
        let reached = run.levels.firstIndex { $0 >= enough } ?? Int.max
        try require(reached < onset + 10 && run.levels.allSatisfy { $0 <= fit }, "limited, seed \(seed): fit \(enough)–\(fit) reached at \(reached): \(run.levels) \(run.events)")
    }
}

print("RESULT PASS=\(passed) FAIL=\(failed)")
exit(failed == 0 ? 0 : 1)
