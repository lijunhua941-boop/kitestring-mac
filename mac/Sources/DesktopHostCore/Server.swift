import Darwin
import Foundation

/// The Unix socket DesktopService listens on (docs/DESKTOP.md §3, §6): `<state>/desktop/desktop.sock`,
/// the directory 0700 and the socket 0600; only a peer of this same user is served. `vibe-host
/// desktop` (started by sshd's ssh-gate) connects to it and relays the phone's stream.
public final class DesktopListener: @unchecked Sendable {
    public let path: String
    private var fd: Int32 = -1
    /// Set by `stop()`: a connection accepted after it (an accept already under way) is closed,
    /// never handed on (review: no stream may outlive turning the service off).
    private let stateLock = NSLock()
    private var stopped = false
    /// Written to by `stop()` to wake the accept loop (closing a listening socket does not).
    private var wake: [Int32] = [-1, -1]
    private let onConnection: (DesktopConnection) -> Void

    /// The default path: the helper's state directory (VIBETERM_STATE_DIR or ~/.local/state/vibeterm).
    public static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let home = environment["HOME"] ?? NSHomeDirectory()
        return (environment["VIBETERM_STATE_DIR"] ?? home + "/.local/state/vibeterm") + "/desktop/desktop.sock"
    }

    public init(path: String, onConnection: @escaping (DesktopConnection) -> Void) {
        self.path = path
        self.onConnection = onConnection
    }

    public func start() throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        // A socket left by an earlier run that is not answering: replace it. One that answers is
        // another live service; refuse to steal it.
        if FileManager.default.fileExists(atPath: path) {
            if let probe = Self.connect(path) { close(probe); throw NSError(domain: "DesktopListener", code: 1, userInfo: [NSLocalizedDescriptionKey: "another DesktopService is listening on \(path)"]) }
            unlink(path)
        }
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw NSError(domain: "DesktopListener", code: 2, userInfo: [NSLocalizedDescriptionKey: "socket path too long"])
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // Created 0600 from the start (no window where the socket is wider).
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard bound == 0, listen(s, 8) == 0 else { let e = errno; close(s); throw POSIXError(.init(rawValue: e) ?? .EIO) }
        chmod(path, 0o600)
        fd = s
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { let e = errno; Darwin.close(s); unlink(path); throw POSIXError(.init(rawValue: e) ?? .EIO) }
        // `stop()` writes here; should the accept loop have ended (and closed the read end) first,
        // the write fails with EPIPE instead of killing the App with SIGPIPE.
        _ = fcntl(pipeFDs[1], F_SETNOSIGPIPE, 1)
        wake = pipeFDs
        let wakeRead = pipeFDs[0]
        let thread = Thread { [weak self] in self?.acceptLoop(s, wakeRead) }
        thread.name = "desktop.accept"
        thread.start()
    }

    /// Stops accepting and removes the socket file (streams already open are not touched).
    public func stop() {
        guard fd >= 0 else { return }
        fd = -1
        stateLock.withLock { stopped = true }
        if wake[1] >= 0 { var one: UInt8 = 1; _ = write(wake[1], &one, 1) }
        unlink(path)
    }

    private func acceptLoop(_ s: Int32, _ wakeRead: Int32) {
        defer {
            Darwin.close(s); Darwin.close(wakeRead)
            if wake[1] >= 0 { Darwin.close(wake[1]); wake[1] = -1 }
        }
        while true {
            var fds = [pollfd(fd: s, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, -1)
            if ready < 0 { if errno == EINTR { continue }; return }
            if fds[1].revents != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let c = accept(s, nil, nil)
            if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { close(c); continue }
            guard !stateLock.withLock({ stopped }) else { close(c); return }
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let connection = DesktopConnection(fd: c)
            onConnection(connection)
            connection.start()
        }
    }

    /// A connected client socket (SO_NOSIGPIPE: writing after the service closed never raises
    /// SIGPIPE), or nil.
    public static func connect(_ path: String) -> Int32? {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r != 0 { close(s); return nil }
        return s
    }
}

/// One phone's stream. Reads control frames on a thread of its own; writes on another with the
/// §4.5 rule: control messages first, at most ONE video unit pending; a non-key frame that finds
/// the slot taken (the socket is not draining) is dropped, every later non-key frame too, and the
/// encoder is asked for a key frame, which takes the slot (replacing an older pending one).
public final class DesktopConnection: @unchecked Sendable {
    public let fd: Int32
    /// Item 4 (build 100): the video path's per-stage times (desktop.log every 5 s, content-free).
    public let timings = DesktopTimings()
    /// Called on the reader thread for every control message (`t` present), in order.
    public var onControl: (([String: Any]) -> Void)?
    /// Called once after the stream ended (either side).
    public var onClose: (() -> Void)?
    /// Called (on the caller's thread of `offerVideo`) when a drop needs a key frame to recover.
    public var onNeedKeyFrame: (() -> Void)?

    private let lock = NSCondition()
    /// Queued control messages; `key`: a replaceable update (the latest `cursor`, `windows`, one
    /// window's `thumb` …): a newer one takes the older one's place instead of queueing behind it.
    /// `urgent` (round 3): an answer to the phone's input (`urgentKinds`), which may go out between
    /// the parts of a video unit being written (phones that take parts, `acceptVideoParts`).
    private var controls: [(data: Data, key: String?, urgent: Bool)] = []
    /// Round 3 (R3-C): answers to the phone's input and its liveness. None of them refers to the
    /// picture, so one may overtake the rest of a video unit (a key frame paced over a second on a
    /// slow link no longer holds back the keyboard's answer or a pong). Everything else keeps its
    /// place relative to video (`stream` before its key frame, errors, lock state, lists).
    /// Build 108 (final review #1): the click's own timing answers (`input_timing`, `input_frame`)
    /// too: queued before `click_focus`, a non-urgent one would hold every answer behind it. The
    /// phone matches `input_frame` with its frame in either order.
    public static let urgentKinds: Set<String> = ["pong", "click_focus", "focus", "text_done", "pasted", "clipboard", "cursor", "input_timing", "input_frame",
                                                   "audio_state", "system_done"]
    /// Round 3 (R3-C): the phone reassembles `0x04` parts (its `hello` said so): a video unit larger
    /// than `partBytes` is written as parts, and urgent controls go between them.
    private var videoParts = false
    public var partBytes = 8 * 1024
    public func acceptVideoParts() { lock.withLock { videoParts = true } }
    public var takesVideoParts: Bool { lock.withLock { videoParts } }
    /// Urgent controls written between the parts of a video unit (checks, the stats).
    public private(set) var controlsBetweenParts = 0
    private var queuedBytes = 0
    /// Droppable messages (thumbnails, icons) are not queued past this many bytes: on a link that
    /// does not drain, control output stays bounded like video (review M7).
    public var maxQueuedControlBytes = 4 << 20
    /// Past this many queued bytes even a necessary message cannot queue: the phone has stopped
    /// reading for good and the stream is ended (review 2, M7).
    public var maxQueuedControlBytesHard = 16 << 20
    private var pending: Data?
    private var awaitingKey = false
    private var closed = false
    /// `finish(with:)`: the last control messages go out, then the stream ends.
    private var finishing = false
    /// §4.3 `ack{n}` = video frames the phone has received so far. The one-pending-frame rule alone
    /// cannot see the SSH channel window (8 MiB in swift-nio-ssh) and the pipes in between, where
    /// seconds of video can queue. Once the phone has acked at least once, at most `maxInFlight`
    /// frames are written and not yet acked; the pending slot then stays taken, and the usual drop
    /// rule applies. A phone that never acks gets the one-pending-frame behaviour alone.
    public var maxInFlight = 4
    /// Build 102 (P0-3): the window grows with the link: about one round trip of frames at the
    /// watch's rate (`videoFPS`), from the smallest round trip of the last 32 acks (the queue's own
    /// delay does not feed back into it), never below `maxInFlight` nor above `maxInFlightCap`.
    /// Four frames over a 200 ms round trip (Tailscale) capped the picture near 20 fps. The byte
    /// cap below still holds.
    public var maxInFlightCap = 30
    /// Set by the session (any queue); read under `lock` (Codex b102 r1 #3).
    public var videoFPS: Int {
        get { lock.withLock { fpsValue } }
        set { lock.withLock { fpsValue = newValue } }
    }
    private var fpsValue = 60
    private var recentRoundTrips: [UInt64] = []
    public static func inFlightFrames(baseRoundTripMicros rtt: UInt64?, fps: Int, floor: Int, cap: Int) -> Int {
        guard let rtt, fps > 0 else { return floor }
        let frames = Int((Double(rtt) / 1_000_000 * Double(fps) * 1.25).rounded(.up)) + 1
        return max(floor, min(cap, frames))
    }
    /// Caller holds `lock`.
    private var inFlightLimit: Int {
        Self.inFlightFrames(baseRoundTripMicros: recentRoundTrips.min(), fps: fpsValue, floor: maxInFlight, cap: maxInFlightCap)
    }
    /// The current window, in frames (the stats line).
    public var inFlightWindow: Int { lock.withLock { inFlightLimit } }
    /// The window as it is applied now, `frameWindow`'s allowance for light frames included.
    public var effectiveWindow: Int {
        lock.withLock { Self.frameWindow(limit: inFlightLimit, bytes: inFlightBytes + (pending?.count ?? 0), byteLimit: inFlightByteLimit, fps: fpsValue, cap: maxInFlightCap) }
    }
    /// Item 6 (build 100): …and at most this many bytes written and not yet acknowledged (one
    /// frame always may go, whatever its size). The SSH channel's own receive window (8 MiB in
    /// swift-nio-ssh 0.15, not settable per channel) holds whatever is written past what the phone
    /// took, and all of it is picture shown late; 512 KiB is Marionette's tunnel window.
    public var maxInFlightBytes = 512 * 1024
    /// Build 104 (P0-B): the terminal's link comes first. The phone's terminal connection crosses the
    /// same bottleneck (Wi-Fi, cellular, a Tailscale relay) as this stream: whatever video waits in
    /// that queue delays every keystroke's echo behind it. So video is paced, not dumped: written at
    /// most at `paceBitsPerSecond` (set by the session from the stream's bitrate; 0: unpaced) with a
    /// burst of `paceBurstBytes`, in slices, so a key frame spreads over several frame times instead
    /// of filling the queue at once; and the bytes in flight are held to about a round trip at that
    /// rate (never under `minInFlightBytes`, never over `maxInFlightBytes`).
    public var paceBitsPerSecond: Int {
        get { lock.withLock { paceRate } }
        // Broadcast: a writer waiting out the pace between parts looks at the new rate at once.
        set { lock.withLock { paceRate = max(0, newValue); lock.broadcast() } }
    }
    private var paceRate = 0
    public var paceBurstBytes = 48 * 1024
    public var minInFlightBytes = 64 * 1024
    private var paceTokens = Double(48 * 1024)
    private var paceAt: UInt64 = 0
    /// Caller holds `lock`.
    private var inFlightByteLimit: Int {
        guard paceRate > 0, let rtt = recentRoundTrips.min() else { return maxInFlightBytes }
        let bytes = Double(paceRate) / 8 * (Double(rtt) / 1e6 + 0.1)
        return max(minInFlightBytes, min(maxInFlightBytes, Int(bytes)))
    }
    private var inFlightBytes = 0
    private var writtenBytes: [Int: Int] = [:]
    private var acked: Int?
    private var videoWritten = 0
    /// When the pending unit was offered (µs), for its time in the queue.
    private var pendingAt: UInt64 = 0
    /// When each recent video frame was written (µs), for the round trip its `ack` closes.
    private var writtenAt: [Int: UInt64] = [:]
    /// Called on the reader thread with a video frame's round trip (write → ack), µs.
    public var onRoundTrip: ((UInt64) -> Void)?
    /// B5 (build 97): called (writer or reader thread, no lock held) when the connection can take
    /// a video unit again (`videoReady`): the session then encodes the latest picture it skipped.
    public var onVideoReady: (() -> Void)?
    /// Diagnostics (build 97): called once per video epoch, on the reader thread, with the epoch,
    /// when the phone acknowledged the first frame written for it.
    public var onFirstAck: ((Int) -> Void)?
    private var epochBase = 0
    private var epochAcked = true
    /// Times the writer had a unit ready but the ack window was full (diagnostics).
    public private(set) var windowStalls = 0

    // Counters for the stats line (bytes and frames, never the content).
    public private(set) var bytesSent: Int = 0
    public private(set) var videoSent: Int = 0
    public private(set) var videoDropped: Int = 0

    /// SO_NOSIGPIPE on `fd` (also for sockets that did not come from the listener, e.g. a
    /// socketpair): a phone gone mid-write is EPIPE for the writer, never SIGPIPE for the process.
    public init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public func start() {
        // The threads hold the connection until the stream ended.
        // Build 104: moving bytes costs little and the phone waits on it; the video they carry is
        // paced to the link (`paceBitsPerSecond`), which is what protects the terminal's echo;
        // capture and encoding run below the terminal. Round 3 (R3-B): both at the helper's own
        // QoS (default), never above the terminal's work (they were user-interactive).
        let reader = Thread { self.readLoop() }
        reader.name = "desktop.read"
        reader.qualityOfService = DesktopQoS.thread
        reader.start()
        let writer = Thread { self.writeLoop() }
        writer.name = "desktop.write"
        writer.qualityOfService = DesktopQoS.thread
        writer.start()
    }

    /// `replacing`: a key for a replaceable update (see `controls`). `droppable`: may be dropped
    /// when the queue is over `maxQueuedControlBytes`. Answers whether it was queued.
    @discardableResult
    public func send(_ object: [String: Any], replacing key: String? = nil, droppable: Bool = false) -> Bool {
        let data = DesktopWire.control(object)
        let urgent = (object["t"] as? String).map(Self.urgentKinds.contains) ?? false
        lock.lock()
        guard !closed, !finishing else { lock.unlock(); return false }
        if let key, let i = controls.firstIndex(where: { $0.key == key }) {
            let grown = queuedBytes + data.count - controls[i].data.count
            // A replacement is bounded like an append (review 2, M7): a bigger droppable update
            // that would pass the limit is dropped and the older one stays.
            if droppable, data.count > controls[i].data.count, grown > maxQueuedControlBytes { controlsDropped += 1; lock.unlock(); return false }
            // A necessary replacement that grows the queue is held to the hard limit too (review 3 #7).
            if data.count > controls[i].data.count, grown > maxQueuedControlBytesHard {
                controlsDropped += 1
                lock.unlock()
                close()
                return false
            }
            queuedBytes = grown
            controls[i] = (data, key, urgent)
            // A writer waiting out the pace between parts takes an urgent replacement at once.
            if urgent { lock.signal() }
            lock.unlock()
            return true
        }
        if droppable, queuedBytes + data.count > maxQueuedControlBytes { controlsDropped += 1; lock.unlock(); return false }
        // Necessary messages always queue, but a phone that sends requests and never reads cannot
        // grow the queue without end (review 2, M7): past the hard limit the stream ends.
        if queuedBytes + data.count > maxQueuedControlBytesHard {
            controlsDropped += 1
            lock.unlock()
            close()
            return false
        }
        controls.append((data, key, urgent))
        queuedBytes += data.count
        // `broadcast`: the writer may be waiting out the pace between two parts (as well as idle).
        lock.broadcast()
        lock.unlock()
        return true
    }

    /// 0.28.0: a packet of sound (`0x05`). Urgent, so it goes between the parts of a key frame; what
    /// is queued beyond `DesktopAudio.maxQueued` is late already and the oldest goes.
    /// `epoch`: from `openAudio()`; refused once `closeAudio()` was called.
    public func sendAudio(_ packet: Data, timestampMicros: UInt64, epoch: Int? = nil) {
        let data = DesktopWire.audio(packet, timestampMicros: timestampMicros)
        lock.lock(); defer { lock.unlock() }
        guard !closed, !finishing, epoch == nil || epoch == audioEpoch else { return }
        if controls.reduce(0, { $0 + ($1.key == Self.audioKey ? 1 : 0) }) >= DesktopAudio.maxQueued, let i = controls.firstIndex(where: { $0.key == Self.audioKey }) {
            queuedBytes -= controls.remove(at: i).data.count
        }
        controls.append((data, Self.audioKey, true))
        queuedBytes += data.count
        lock.broadcast()
    }
    static let audioKey = "audio"
    private var audioEpoch: Int?, audioSerial = 0
    /// Sound of one capture is let through until `closeAudio()`, which also drops what is queued:
    /// at once and from any thread (the Mac locked, the stream revoked, the sound turned off).
    public func openAudio() -> Int { lock.withLock { audioSerial += 1; audioEpoch = audioSerial; return audioSerial } }
    public func closeAudio() {
        lock.withLock {
            audioEpoch = nil
            controls.removeAll { c in
                guard c.key == Self.audioKey else { return false }
                queuedBytes -= c.data.count; return true
            }
        }
    }

    /// Review 3 (#1): drops queued, not yet written replaceable messages whose key matches (the
    /// Mac locked: no thumbnail captured before goes out after). Answers how many.
    @discardableResult
    public func discardQueued(where matches: (String) -> Bool) -> Int {
        lock.lock(); defer { lock.unlock() }
        let before = controls.count
        controls.removeAll { item in
            guard let key = item.key, matches(key) else { return false }
            queuedBytes -= item.data.count
            return true
        }
        return before - controls.count
    }

    /// Control messages waiting to be written (checks).
    public var queuedControls: Int { lock.lock(); defer { lock.unlock() }; return controls.count }
    public private(set) var controlsDropped = 0

    /// A new watch target (review M6): video still pending from the previous one is dropped, and
    /// nothing but a key frame (of the new target, announced by its `stream`) is accepted next.
    public func beginVideoEpoch() {
        lock.lock()
        pending = nil
        awaitingKey = true
        lock.unlock()
    }

    /// As `beginVideoEpoch()`, and from now on only video offered with this `epoch` is accepted;
    /// nil: none at all until the next call (review 2 B1: a unit the encoder produces late for the
    /// previous target can never go out under the new target's `stream`).
    public func beginVideoEpoch(_ epoch: Int?) {
        lock.lock()
        pending = nil
        awaitingKey = true
        videoEpoch = epoch
        epochBase = videoWritten
        epochAcked = epoch == nil
        lock.unlock()
    }

    /// B5 (build 97): a unit offered now would be written without waiting (nothing pending, the
    /// ack window open). The session skips encoding a picture otherwise.
    public var videoReady: Bool { lock.withLock { !closed && !finishing && pending == nil && !windowFull } }
    private var videoEpoch: Int? = 0

    /// `unit`: the frame bytes (for a key frame, its parameter sets frame first). `epoch`: the
    /// watch it was encoded for (see `beginVideoEpoch(_:)`); nil: not checked. False: dropped.
    @discardableResult
    public func offerVideo(_ unit: Data, key: Bool, epoch: Int? = nil) -> Bool {
        lock.lock()
        guard !closed, !finishing else { lock.unlock(); return false }
        if let epoch, epoch != videoEpoch { lock.unlock(); return false }
        if key {
            pending = unit; awaitingKey = false; pendingAt = desktopHostMicros()
            lock.signal(); lock.unlock(); return true
        }
        if pending == nil, !awaitingKey {
            pending = unit; pendingAt = desktopHostMicros()
            lock.signal(); lock.unlock(); return true
        }
        let ask = !awaitingKey
        awaitingKey = true
        videoDropped += 1
        let needKey = onNeedKeyFrame
        lock.unlock()
        if ask { needKey?() }
        return false
    }

    public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    /// Sets `onClose` unless the stream already ended; false then (the caller cleans up itself):
    /// a close that came first can never leave the callback uncalled (review 2, M9).
    public func installOnClose(_ callback: @escaping () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        onClose = callback
        return true
    }

    /// Sends `object` (e.g. `error{stopped_on_mac}`) after the control messages already queued,
    /// drops pending video, then ends the stream.
    /// The stream ends within `drain` seconds even when the phone stopped reading (review H1).
    public func finish(with object: [String: Any], drain: TimeInterval = 1) {
        lock.lock()
        guard !closed, !finishing else { lock.unlock(); return }
        let data = DesktopWire.control(object)
        controls.append((data, nil, false)); queuedBytes += data.count
        pending = nil
        finishing = true
        lock.signal()
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + drain) { [weak self] in self?.close() }
    }

    public func close() {
        lock.lock()
        let first = !closed
        closed = true
        lock.broadcast()
        lock.unlock()
        if first {
            shutdown(fd, SHUT_RDWR)
            // Taken and cleared: the callbacks hold the session, which holds this connection (review M9).
            lock.lock()
            let done = onClose
            onClose = nil; onControl = nil; onNeedKeyFrame = nil; onRoundTrip = nil; onVideoReady = nil; onFirstAck = nil
            lock.unlock()
            done?()
        }
    }

    /// 0.28.0: the frame limit alone is for frames that weigh something. Moving the pointer or
    /// scrolling text makes frames of a few hundred bytes; on Wi-Fi an ack late by 50 to 100 ms
    /// (power saving) then stopped the picture although nothing queued. While what is in flight stays
    /// under a quarter of the byte limit, `jitterMicros` more of frames may go out.
    public static let jitterMicros: UInt64 = 150_000
    public static func frameWindow(limit: Int, bytes: Int, byteLimit: Int, fps: Int, cap: Int) -> Int {
        guard bytes <= byteLimit / 4 else { return limit }
        return max(limit, min(cap, limit + Int(Double(jitterMicros) / 1_000_000 * Double(max(1, fps)))))
    }
    /// Caller holds `lock`.
    private var windowFull: Bool {
        // The pending frame's own size counts (Codex b100 r1): it is what would go out next.
        acked.map { videoWritten - $0 >= Self.frameWindow(limit: inFlightLimit, bytes: inFlightBytes + (pending?.count ?? 0), byteLimit: inFlightByteLimit,
                                                          fps: fpsValue, cap: maxInFlightCap) || (videoWritten - $0 >= 1 && inFlightBytes + (pending?.count ?? 0) > inFlightByteLimit) } ?? false
    }

    private func ack(_ n: Int) {
        lock.lock()
        acked = max(acked ?? 0, min(n, videoWritten))
        let sent = writtenAt[n]
        if let sent {
            recentRoundTrips.append(desktopHostMicros() &- sent)
            if recentRoundTrips.count > 32 { recentRoundTrips.removeFirst(recentRoundTrips.count - 32) }
        }
        writtenAt = writtenAt.filter { $0.key > n }
        for (k, v) in writtenBytes where k <= n { inFlightBytes -= v; writtenBytes[k] = nil }
        if inFlightBytes < 0 { inFlightBytes = 0 }
        let report = onRoundTrip
        var first: (Int, ((Int) -> Void)?)?
        if !epochAcked, n > epochBase, let epoch = videoEpoch { epochAcked = true; first = (epoch, onFirstAck) }
        let ready = pending == nil && !windowFull && !closed ? onVideoReady : nil
        lock.signal()
        lock.unlock()
        if let sent { let rtt = desktopHostMicros() &- sent; timings.add(.ack, rtt); report?(rtt) }
        if let first { first.1?(first.0) }
        ready?()
    }

    /// Build 104: when the phone was last heard from (µs, host clock; any bytes, acks included).
    public var lastReadMicros: UInt64 { lock.withLock { lastRead } }
    private var lastRead = desktopHostMicros()

    private func readLoop() {
        var reader = DesktopWire.Reader()
        var buffer = [UInt8](repeating: 0, count: 65536)
        outer: while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { if n < 0 && errno == EINTR { continue }; break }
            lock.withLock { lastRead = desktopHostMicros() }
            buffer.withUnsafeBytes { reader.feed(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            do {
                while let frame = try reader.next() {
                    guard frame.type == DesktopWire.control else { continue }   // unknown types: ignored
                    guard frame.payload.count <= DesktopWire.maxControl else { break outer }
                    guard let object = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                          let t = object["t"] as? String else { continue }
                    if t == "ack", let n = (object["n"] as? NSNumber)?.intValue { ack(n); continue }
                    lock.lock(); let handler = onControl; lock.unlock()
                    handler?(object)
                }
            } catch { break }
        }
        close()
        threadDone()
    }

    /// B7 (build 97): bulk deck artwork (thumbnails, icons, the app list) never goes before video.
    static func isBulk(_ key: String?) -> Bool {
        guard let key else { return false }
        return key.hasPrefix("thumb:") || key.hasPrefix("icon:") || key.hasPrefix("cursor_image:") || key == "apps"
    }

    private func writeLoop() {
        var wroteVideo = false
        while true {
            lock.lock()
            while !closed && controls.isEmpty && !finishing && (pending == nil || windowFull) {
                if pending != nil && windowFull { windowStalls += 1 }
                lock.wait()
            }
            if closed || (finishing && controls.isEmpty) { lock.unlock(); break }
            // Order (B7, build 97): state and stream controls (lock, error, `stream`, input
            // answers) first, in the order queued; then the pending video unit (so a key frame is
            // not held behind a burst of thumbnails); bulk artwork last. `stream` still precedes
            // its key frame: the key is offered only after the `stream` was queued.
            let next: Data
            var isVideo = false
            if let i = controls.firstIndex(where: { !Self.isBulk($0.key) }) {
                next = controls.remove(at: i).data; queuedBytes -= next.count
            } else if wroteVideo, let i = controls.firstIndex(where: { $0.key?.hasPrefix("cursor_image:") == true }) {
                // The cursor's picture is small and on the screen now: after one unit it has its turn.
                next = controls.remove(at: i).data; queuedBytes -= next.count
            } else if let unit = pending, !windowFull {
                next = unit; pending = nil; isVideo = true; videoWritten += 1
                timings.add(.queue, desktopHostMicros() &- pendingAt)
            } else if !controls.isEmpty {
                next = controls.removeFirst().data; queuedBytes -= next.count
            } else { lock.unlock(); continue }
            wroteVideo = isVideo
            let rate = isVideo ? paceRate : 0
            let parts = isVideo && videoParts && next.count > partBytes
            lock.unlock()
            let ok: Bool
            if parts { ok = writeParts(next) } else { ok = rate > 0 ? writePaced(next) : writeAll(next) }
            guard ok else { break }
            lock.lock()
            bytesSent += next.count
            var ready: (() -> Void)?
            if isVideo {
                videoSent += 1
                writtenAt[videoWritten] = desktopHostMicros()
                if writtenAt.count > 64, let oldest = writtenAt.keys.min() { writtenAt[oldest] = nil }
                // Counted only once the phone acks (a phone that never does keeps the frame rule).
                if acked != nil { writtenBytes[videoWritten] = next.count; inFlightBytes += next.count }
                if writtenBytes.count > 64, let oldest = writtenBytes.keys.min() { inFlightBytes -= writtenBytes[oldest] ?? 0; writtenBytes[oldest] = nil }
                if pending == nil && !windowFull { ready = onVideoReady }
            }
            lock.unlock()
            ready?()
        }
        close()
        threadDone()
    }

    /// The descriptor is closed only after both threads stopped using it (never reused under one).
    private var threadsLeft = 2
    private func threadDone() {
        lock.lock(); threadsLeft -= 1; let last = threadsLeft == 0; lock.unlock()
        if last { Darwin.close(fd) }
    }

    /// A video unit in slices of at most 16 KiB, each once the token bucket (`paceRate` bits/s,
    /// `paceBurstBytes` deep) holds it. The unit is one wire frame, so nothing else goes between its
    /// slices; a stream that closes stops the wait.
    private func writePaced(_ data: Data) -> Bool {
        let slice = 16 * 1024
        var offset = 0
        while offset < data.count {
            let n = min(slice, data.count - offset)
            lock.lock()
            // Astra r3-2 R3: the pace as it is now, per slice (a busy terminal's step-down applies
            // within the unit; lifted to 0 the rest goes unpaced). Build 108 (final review #5): a
            // finishing stream (Disconnect on the Mac) sends the rest of a started unit unpaced, so
            // a phone without parts gets `stopped_on_mac` within the drain time (a stalled phone
            // is still cut off by it).
            let rate = finishing ? 0 : paceRate
            if rate <= 0 {
                let dead = closed
                lock.unlock()
                if dead { return false }
                guard writeAll(data.subdata(in: offset..<data.count)) else { return false }
                return true
            }
            let now = desktopHostMicros()
            let depth = Double(max(paceBurstBytes, n))
            if paceAt != 0 { paceTokens = min(depth, paceTokens + Double(now &- paceAt) / 1e6 * Double(rate) / 8) } else { paceTokens = depth }
            paceAt = now
            let short = Double(n) - paceTokens
            let dead = closed
            lock.unlock()
            if dead { return false }
            if short > 0 {
                // Woken early by a pace change (or the close); the bucket is looked at again.
                lock.lock()
                if !closed { _ = lock.wait(until: Date().addingTimeInterval(min(0.2, short * 8 / Double(rate)))) }
                lock.unlock()
                continue
            }
            lock.lock(); paceTokens -= Double(n); lock.unlock()
            guard writeAll(data.subdata(in: offset..<(offset + n))) else { return false }
            offset += n
        }
        return true
    }

    /// Round 3 (R3-C): a video unit as `0x04` parts of at most `partBytes`, paced like
    /// `writePaced` while `paceRate` > 0 (read again for every part). Before each part, every urgent control queued meanwhile is
    /// written (in the order queued); while waiting for the pace the writer wakes for one. The
    /// phone puts the parts back together into the unit's own frames, so nothing about the video
    /// changes; only answers to input no longer wait behind the rest of a large unit.
    private func writeParts(_ data: Data) -> Bool {
        let slice = max(1024, partBytes)
        var offset = 0
        while offset < data.count {
            let n = min(slice, data.count - offset)
            lock.lock()
            if closed { lock.unlock(); return false }
            // Astra r3-2 N1: the stream is finishing (Disconnect on the Mac): the rest of this unit
            // is dropped at a part boundary so `stopped_on_mac` goes out within the drain time (the
            // phone discards an unfinished unit; nothing after it is video).
            if finishing { lock.unlock(); return true }
            // The urgent controls at the head of the queue (bulk artwork aside): one never overtakes
            // a non-urgent control queued before it (a `stream`, an error), only the video unit.
            var urgent: [Data] = []
            var i = 0
            while i < controls.count {
                if Self.isBulk(controls[i].key) { i += 1; continue }
                guard controls[i].urgent else { break }
                let c = controls.remove(at: i); queuedBytes -= c.data.count; urgent.append(c.data)
                // One at a time: what is taken out here is past `closeAudio()`.
                break
            }
            var wait: Double = 0
            // Astra r3-1 R3: the pace as it is now, per part: a step-down for a busy terminal
            // (`setPace`) takes effect within the unit, not after it.
            let rate = paceRate
            if urgent.isEmpty, rate > 0 {
                let now = desktopHostMicros()
                let depth = Double(max(paceBurstBytes, n))
                if paceAt != 0 { paceTokens = min(depth, paceTokens + Double(now &- paceAt) / 1e6 * Double(rate) / 8) } else { paceTokens = depth }
                paceAt = now
                let short = Double(n) - paceTokens
                if short > 0 { wait = min(0.2, short * 8 / Double(rate)) } else { paceTokens -= Double(n) }
            }
            if wait > 0 {
                // Woken early by an urgent control (or the close); the bucket is looked at again.
                _ = lock.wait(until: Date().addingTimeInterval(wait))
                lock.unlock()
                continue
            }
            controlsBetweenParts += urgent.count
            lock.unlock()
            for c in urgent {
                guard writeAll(c) else { return false }
                lock.withLock { bytesSent += c.count }
            }
            if !urgent.isEmpty { continue }   // the bucket is looked at again for this part
            guard writeAll(DesktopWire.videoPart(data.subdata(in: offset..<(offset + n)), last: offset + n == data.count)) else { return false }
            offset += n
        }
        return true
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let w = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if w < 0 { if errno == EINTR { continue }; return false }
                offset += w
            }
            return true
        }
    }
}

/// Item 4 (build 100): the video path's latency, per stage, from the samples of the last few
/// seconds (µs in, medians and 90th percentiles in ms out). Stages: `capture` (ScreenCaptureKit's
/// presentation time to the frame reaching the session), `wait` (to its submission: the encoder
/// or the phone's window busy), `encode` (submission to the unit), `queue` (the unit offered to
/// written to the stream), `ack` (written to the phone's `ack`: the link, the phone's receive and
/// the way back), `key` (a key frame asked for, by the phone or a drop, to the key unit offered).
/// Times only, never content. Any thread.
public final class DesktopTimings: @unchecked Sendable {
    public enum Stage: String, CaseIterable { case capture, wait, encode, queue, ack, key }
    private let lock = NSLock()
    private var samples: [Stage: [UInt64]] = [:]
    public init() {}
    public func add(_ stage: Stage, _ micros: UInt64) {
        lock.withLock {
            var list = samples[stage] ?? []
            if list.count < 2048 { list.append(micros) }
            samples[stage] = list
        }
    }
    /// The samples so far, cleared.
    public func take() -> [Stage: [UInt64]] { lock.withLock { defer { samples = [:] }; return samples } }
    /// One line: `capture 3.1/5.0 ms, …` (stages without samples left out); nil when none had any.
    public static func summary(_ samples: [Stage: [UInt64]]) -> String? {
        let parts = Stage.allCases.compactMap { stage -> String? in
            guard let list = samples[stage], !list.isEmpty else { return nil }
            let sorted = list.sorted()
            func at(_ q: Double) -> Double { Double(sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q + 0.5))]) / 1000 }
            return String(format: "%@ %.1f/%.1f", stage.rawValue, at(0.5), at(0.9))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// Build 108 (R2-A): a press's path on the Mac, per press, from the samples of the last 5 s:
/// `queue` (received to taken up by the session queue), `lock` (to the focus lock), `check` (the
/// window found ready: the hit test, or bringing it forward), `post` (the events posted), `total`
/// (received to posted); p50/p90/p99 in ms. Presses that needed their window brought forward
/// (`activated`) also on their own. Times only. Any thread.
public final class DesktopInputTimings: @unchecked Sendable {
    public struct Sample: Sendable {
        public let queue, lock, check, post, total: UInt64
        public let activated: Bool
        public init(queue: UInt64, lock: UInt64, check: UInt64, post: UInt64, total: UInt64, activated: Bool) {
            self.queue = queue; self.lock = lock; self.check = check; self.post = post; self.total = total; self.activated = activated
        }
    }
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var since: UInt64?
    public static var interval: UInt64 = 5_000_000
    public init() {}
    /// `at`: the host time of the sample (Astra b108 r1 #5: the same clock reading the caller then
    /// passes to `line`, so a period never starts after the moment it is checked).
    public func add(_ s: Sample, at: UInt64) { lock.withLock { if samples.count < 4096 { samples.append(s) }; if since == nil { since = at } } }
    /// The line once `interval` passed since the first sample of the period (or `force`), the
    /// samples cleared; nil when there are none or it is not time yet.
    public func line(now: UInt64, force: Bool = false) -> String? {
        let taken: [Sample]? = lock.withLock {
            guard let since, !samples.isEmpty, force || (now >= since && now - since >= Self.interval) else { return nil }
            defer { samples = []; self.since = nil }
            return samples
        }
        guard let taken else { return nil }
        return Self.summary(taken)
    }
    public static func summary(_ samples: [Sample]) -> String? {
        guard !samples.isEmpty else { return nil }
        func q(_ values: [UInt64]) -> String {
            let sorted = values.sorted()
            func at(_ p: Double) -> Double { Double(sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p + 0.5))]) / 1000 }
            return String(format: "%.1f/%.1f/%.1f", at(0.5), at(0.9), at(0.99))
        }
        var line = "desktop: input ms p50/p90/p99 (n=\(samples.count)): total \(q(samples.map(\.total))), queue \(q(samples.map(\.queue))), lock \(q(samples.map(\.lock))), check \(q(samples.map(\.check))), post \(q(samples.map(\.post)))"
        let activated = samples.filter(\.activated)
        if !activated.isEmpty { line += "; activated (n=\(activated.count)): total \(q(activated.map(\.total)))" }
        return line
    }
}
