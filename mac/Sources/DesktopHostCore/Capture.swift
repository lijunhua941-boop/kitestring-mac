// Adapted from OpenUU (MIT, https://github.com/onekb/OpenUU, v0.8.0):
// apps/macos/Sources/OpenUUApp/Host/ScreenCaptureEngine.swift — single-window capture with
// SCContentFilter(desktopIndependentWindow:), the stream configuration for screen content, the
// "complete frames only" status check, and the SCScreenshotManager first frame for a window that
// is static (or on another Space) and would otherwise send nothing until it changes.
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// What a watch captures from: ScreenCaptureKit, or (dev host and tests) a source that renders
/// its own pictures without Screen Recording.
public protocol DesktopFrameSource: AnyObject {
    /// Pixels (of `pixelSize`), the capture's host-clock time in µs, and the target the pixels were
    /// captured from, on any thread. A source labels a picture with a target only when it is sure
    /// the picture is of it (review 2 B1): during a retarget, pictures that may still be of the old
    /// target never carry the new one.
    var onFrame: ((CVPixelBuffer, UInt64, DesktopTarget) -> Void)? { get set }
    /// The capture stopped on its own (ScreenCaptureKit gave up): the watch ends (review M10).
    var onStopped: ((Error) -> Void)? { get set }
    /// The size of the frames it delivers for its current target.
    var pixelSize: (width: Int, height: Int) { get }
    /// Points → pixels of the current target.
    var scale: Double { get }
    func start() async throws
    func stop() async
    /// 0.28.0: the capture is not wanted any more, said at once from any thread: a start that hangs
    /// lets go of the lane its `stop` waits on.
    func abandon()
    /// Switches the live capture to another target (docs/DESKTOP.md §4.2: same stream, another
    /// filter). False: this source cannot, the caller stops it and starts a new one.
    func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) async throws -> Bool
    /// A3 (build 97): a fresh picture of the current target taken now (a screenshot with the
    /// capture's own filter, not the last stream sample), labelled like `onFrame`'s; nil when it
    /// cannot be taken or the target changed meanwhile. The session decides whether it is new.
    func snapshot() async -> (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget)?
    /// B6 (build 97): the capture's frame rate changed in place (same target, same size, no new
    /// key frame). False: this source cannot; the caller re-applies the watch instead.
    func setFrameRate(_ fps: Int) async -> Bool
    /// Astra r14 (P1 #2): `start` / `retarget` asking `proceed()` once the capture is prepared,
    /// immediately before it starts or switches (false: nothing starts, `DesktopCaptureError.cancelled`).
    func start(proceed: @escaping @Sendable () -> Bool) async throws
    func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int, proceed: @escaping @Sendable () -> Bool) async throws -> Bool
}

public extension DesktopFrameSource {
    func abandon() {}
    func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) async throws -> Bool { false }
    func snapshot() async -> (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget)? { nil }
    func setFrameRate(_ fps: Int) async -> Bool { false }
    func start(proceed: @escaping @Sendable () -> Bool) async throws {
        guard proceed() else { throw DesktopCaptureError.cancelled }
        try await start()
    }
    func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int, proceed: @escaping @Sendable () -> Bool) async throws -> Bool {
        guard proceed() else { throw DesktopCaptureError.cancelled }
        return try await retarget(target, boxWidth: boxWidth, boxHeight: boxHeight, fps: fps)
    }
}

public enum DesktopTarget: Equatable, Sendable {
    case window(CGWindowID)
    case display(CGDirectDisplayID)
}

/// Host-clock microseconds, the clock every frame timestamp uses.
public func desktopHostMicros(_ time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> UInt64 {
    UInt64(max(0, CMTimeConvertScale(time, timescale: 1_000_000, method: .default).value))
}

/// Fits `size` (points × scale = pixels) into the box, never larger than its own pixels, even sizes.
public func desktopFit(width: Double, height: Double, boxWidth: Int, boxHeight: Int) -> (Int, Int) {
    guard width > 0, height > 0, boxWidth > 0, boxHeight > 0 else { return (2, 2) }
    let k = min(1, min(Double(boxWidth) / width, Double(boxHeight) / height))
    let w = max(2, Int((width * k).rounded()) & ~1), h = max(2, Int((height * k).rounded()) & ~1)
    return (w, h)
}

public final class SCKFrameSource: NSObject, DesktopFrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Codex b102 r2 #2: set on the session queue, read on ScreenCaptureKit's: under `callbackLock`.
    public var onFrame: ((CVPixelBuffer, UInt64, DesktopTarget) -> Void)? {
        get { callbackLock.withLock { frameCallback } }
        set { callbackLock.withLock { frameCallback = newValue } }
    }
    public var onStopped: ((Error) -> Void)? {
        get { callbackLock.withLock { stopCallback } }
        set { callbackLock.withLock { stopCallback = newValue } }
    }
    private let callbackLock = NSLock()
    private var frameCallback: ((CVPixelBuffer, UInt64, DesktopTarget) -> Void)?
    private var stopCallback: ((Error) -> Void)?
    public var pixelSize: (width: Int, height: Int) { lock.lock(); defer { lock.unlock() }; return size }
    public var scale: Double { lock.lock(); defer { lock.unlock() }; return pointScale }
    public var target: DesktopTarget { lock.withLock { labelled } }
    /// The target stream samples are labelled with, and the host time (µs) from which a sample is
    /// known to come from the current filter: `updateContentFilter` returned before it was captured
    /// (review 2 B1). An earlier sample may still be of the previous target and is dropped.
    private var labelled: DesktopTarget
    private var since: UInt64 = 0
    private var box: (Int, Int)
    private var fps: Int
    /// The running stream, published before its startup (review 3 #9): a stop the delegate reports
    /// between a successful start and the end of `start()` is matched, never lost.
    private let current = DesktopCurrentStream<SCStream>()
    private var stream: SCStream? { current.value }
    private let queue = DispatchQueue(label: "desktop.capture", qos: .utility)   // build 104: below the terminal
    private let lock = NSLock()
    private var size = (width: 2, height: 2)
    private var pointScale = 1.0
    private var delivered = 0
    /// Bumped on every (re)target: the first-frame screenshot of an older target is dropped.
    private var epoch = 0
    /// The filter and configuration of the current target (A3 `snapshot`, B6 `setFrameRate`).
    private var current_: (filter: SCContentFilter, config: SCStreamConfiguration, target: DesktopTarget)?

    public init(target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) {
        labelled = target; self.box = (boxWidth, boxHeight); self.fps = max(1, min(fps, 60))
    }

    private func setup(_ target: DesktopTarget) async throws -> (SCContentFilter, SCStreamConfiguration) {
        // onScreenWindowsOnly false: minimized windows and windows on another Space are listed too.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        let points: CGSize
        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw DesktopCaptureError.notFound("window_not_found")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            points = window.frame.size
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw DesktopCaptureError.notFound("display_not_found")
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            points = display.frame.size
        }
        let scale = Double(filter.pointPixelScale)
        let (w, h) = desktopFit(width: points.width * scale, height: points.height * scale, boxWidth: box.0, boxHeight: box.1)
        let config = Self.configuration(width: w, height: h, fps: fps)
        lock.withLock { size = (w, h); pointScale = scale; delivered = 0; epoch += 1 }
        return (filter, config)
    }

    static func configuration(width w: Int, height h: Int, fps: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = w; config.height = h
        // Item 3 (build 100): 0.9/fps, not exactly 1/fps, which beats against WindowServer's own
        // delivery clock and drops every other frame at times (Sunshine's setting).
        config.minimumFrameInterval = CMTime(value: 9, timescale: CMTimeScale(max(1, min(fps, 60)) * 10))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false
        config.queueDepth = 3
        config.scalesToFit = true
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        return config
    }

    public func start() async throws { try await start(proceed: { true }) }

    public func start(proceed: @escaping @Sendable () -> Bool) async throws {
        let target = self.target
        let (filter, config) = try await setup(target)
        // Astra r14 (P1 #2): after the shareable-content wait, right before the capture starts.
        guard proceed() else { throw DesktopCaptureError.cancelled }
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // Astra r15 (P1 #2): asked once more inside the start itself, immediately before startCapture.
        // 0.28.0: the system's capture service can sit on a start for a minute (a Mac under load,
        // 2026-12-24: replayd waited 64 s in its own audio check while every reconnect of the phone
        // queued another start behind it). Past `slowStartSeconds` the picture comes from
        // screenshots until the stream is up.
        let mine = lock.withLock { () -> Int in current_ = (filter, config, target); wantedFPS = fps; return epoch }
        let gate = lock.withLock { () -> DesktopSlowStart.Handle in let g = DesktopSlowStart.Handle(); handle = g; return g }
        if lock.withLock({ abandoned }) { gate.cancel() }
        let slow = try await DesktopSlowStart.run(gate, after: Self.slowStartSeconds, start: { [current] in
            try await current.start(stream) { s in
                guard proceed() else { throw DesktopCaptureError.cancelled }
                try await s.startCapture()
                // Stopped while it was still starting (the stop could not reach it then).
                guard current.matches(s) else { try? await s.stopCapture(); throw DesktopCaptureError.cancelled }
            }
        }, still: { [weak self] in await self?.still(filter, config, target, epoch: mine, proceed: proceed) ?? .stop },
        ended: { [weak self] error in self?.slowStartEnded(error) }, waiting: { [weak self] on in
            self?.lock.withLock { self?.starting = on }
        })
        if slow {
            FileHandle.standardError.write(Data("desktop: capture start is slow; screenshots meanwhile\n".utf8))
        } else {
            firstFrame(filter, config, target, proceed: proceed)
        }
    }

    public static var slowStartSeconds: Double = 1.2
    /// The stream's start has not come back yet (screenshots serve the picture): nothing may be
    /// asked of the stream, it would wait behind the start.
    private var starting = false
    public var servingStills: Bool { lock.withLock { starting } }
    /// The rate last asked for (a change while screenshots serve is made once the stream is up), and
    /// how many samples the stream itself delivered (a screenshot asked for before one is older).
    private var wantedFPS = 0
    private var handle: DesktopSlowStart.Handle?, abandoned = false
    public func abandon() { lock.withLock { () -> DesktopSlowStart.Handle? in abandoned = true; return handle }?.cancel() }
    private var streamed = 0

    private func still(_ filter: SCContentFilter, _ config: SCStreamConfiguration, _ target: DesktopTarget, epoch mine: Int,
                       proceed: @escaping @Sendable () -> Bool) async -> DesktopSlowStart.Still {
        guard stream != nil, proceed(), lock.withLock({ epoch == mine }) else { return .stop }
        let seen = lock.withLock { streamed }, asked = desktopHostMicros()
        guard let shot = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              let pixels = CMSampleBufferGetImageBuffer(shot) else { return .none }
        guard stream != nil, proceed() else { return .stop }
        // Its time: when it was asked for (never later than what it shows).
        // Taken when it was accepted: one that is refused does not count as a picture that moves.
        let accepted = await withCheckedContinuation { c in
            queue.async { c.resume(returning: self.deliver(pixels, asked, epoch: mine, label: target, unlessStreamedSince: seen)) }
        }
        return accepted ? .taken : .none
    }
    private func slowStartEnded(_ error: Error?) {
        guard let error else {
            // The rate may have changed meanwhile.
            let (changed, mine) = lock.withLock { (wantedFPS != fps, epoch) }
            if changed { Task { [weak self] in
                if await self?.applyRate(epoch: mine) == false {
                    try? await Task.sleep(for: .seconds(1))
                    _ = await self?.applyRate(epoch: mine)
                }
            } }
            return
        }
        if case DesktopCaptureError.cancelled = error { return }
        onStopped?(DesktopLateStart(error: error))
    }

    public func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) async throws -> Bool {
        try await retarget(target, boxWidth: boxWidth, boxHeight: boxHeight, fps: fps, proceed: { true })
    }

    public func retarget(_ target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int, proceed: @escaping @Sendable () -> Bool) async throws -> Bool {
        guard let stream, !servingStills else { return false }
        box = (boxWidth, boxHeight); lock.withLock { self.fps = max(1, min(fps, 60)); wantedFPS = self.fps }
        // While the filter changes, a sample may be of either target: none is delivered. Astra r15:
        // and any first-frame screenshot of the old target still pending stands down now.
        lock.withLock { since = .max; epoch += 1 }
        let (filter, config) = try await setup(target)
        // Astra r14 (P1 #2): right before the filter changes (and again before the configuration).
        guard proceed() else { throw DesktopCaptureError.cancelled }
        try await stream.updateContentFilter(filter)
        guard proceed() else { throw DesktopCaptureError.cancelled }
        try await stream.updateConfiguration(config)
        // From here on a sample is of the new target; one captured before may not be.
        lock.withLock { labelled = target; since = desktopHostMicros(); delivered = 0; current_ = (filter, config, target) }
        firstFrame(filter, config, target, proceed: proceed)
        return true
    }

    public func snapshot() async -> (pixels: CVPixelBuffer, micros: UInt64, target: DesktopTarget)? {
        guard stream != nil, let (filter, config, target, mine) = lock.withLock({ current_.map { ($0.filter, $0.config, $0.target, epoch) } }) else { return nil }
        // Admission (review r3): a retired request (its watch gone, the capture stopping) is not issued.
        // …nor one whose capture moved on (retarget under way or done) since it was asked (review r4).
        guard !Task.isCancelled, lock.withLock({ epoch == mine && since != .max }) else { return nil }
        let micros = desktopHostMicros()   // when it is asked for: never later than what it shows
        guard let shot = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              let pixels = CMSampleBufferGetImageBuffer(shot) else { return nil }
        // Still this target, at this size (no retarget meanwhile): otherwise not its picture.
        let fits = lock.withLock { epoch == mine && CVPixelBufferGetWidth(pixels) == size.width && CVPixelBufferGetHeight(pixels) == size.height }
        guard fits, stream != nil else { return nil }
        return (pixels, micros, target)
    }

    public func setFrameRate(_ fps: Int) async -> Bool {
        // The screenshots keep their own pace meanwhile; the stream takes the rate when it is up.
        if lock.withLock({ () -> Bool in wantedFPS = max(1, min(fps, 60)); return starting }) { return true }
        return await applyRate()
    }
    @discardableResult
    private func applyRate(epoch mine: Int? = nil) async -> Bool {
        // `mine`: only for the target it was asked for (a switch brings its own rate and size).
        let (fps, ours) = lock.withLock { (wantedFPS, mine == nil || mine == epoch) }
        guard ours else { return true }
        guard let stream, let (filter, target, w, h) = lock.withLock({ current_.map { ($0.filter, $0.target, size.width, size.height) } }) else { return false }
        let config = Self.configuration(width: w, height: h, fps: fps)
        do { try await stream.updateConfiguration(config) } catch { return false }
        let again = lock.withLock { () -> Bool in
            self.fps = fps
            if current_?.target == target { current_ = (filter, config, target) }
            return wantedFPS != fps
        }
        return again ? await applyRate(epoch: mine) : true
    }

    /// A static window (or one on another Space) may send nothing until it changes.
    /// Astra r15 (P1 #2): `proceed()` (the watch still wanted, unlocked) asked after each delay,
    /// immediately before a screenshot is requested.
    private func firstFrame(_ filter: SCContentFilter, _ config: SCStreamConfiguration, _ target: DesktopTarget, proceed: @escaping @Sendable () -> Bool) {
        lock.lock(); let mine = epoch; lock.unlock()
        Task { [weak self] in
            for delay in [150, 500] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, self.stream != nil else { return }
                let (current, none, seen) = self.lock.withLock { (self.epoch == mine, self.delivered == 0, self.streamed) }
                let asked = desktopHostMicros()
                guard current, proceed() else { return }
                guard none, let shot = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
                      let pixels = CMSampleBufferGetImageBuffer(shot) else { continue }
                // Captured with this target's own filter: labelled with it.
                self.queue.async { self.deliver(pixels, asked, epoch: mine, label: target, unlessStreamedSince: seen) }
            }
        }
    }

    public func stop() async {
        let s = current.take()
        try? await s?.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        // Only complete frames: idle / blank / suspended ones carry no new picture.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete { return }
        deliver(pixels, desktopHostMicros(CMSampleBufferGetPresentationTimeStamp(sample)), epoch: nil, label: nil)
    }

    /// `label`: the target a screenshot was taken of; nil for a stream sample, which is labelled
    /// with the current target only when it was captured after the filter took effect.
    @discardableResult
    private func deliver(_ pixels: CVPixelBuffer, _ micros: UInt64, epoch: Int?, label: DesktopTarget?, unlessStreamedSince seen: Int? = nil) -> Bool {
        lock.lock()
        // The stream delivered meanwhile: this screenshot is the older picture.
        if let seen, seen != streamed { lock.unlock(); return true }
        // A picture of the previous target, still in flight after a retarget: not this size.
        let fits = CVPixelBufferGetWidth(pixels) == size.width && CVPixelBufferGetHeight(pixels) == size.height
        let current = epoch.map { $0 == self.epoch } ?? (micros >= since)
        let target = label ?? labelled
        if fits && current { delivered += 1; if epoch == nil { streamed += 1 } }
        lock.unlock()
        guard fits && current, let deliver = onFrame else { return false }
        deliver(pixels, micros, target)
        return true
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write(Data("desktop: capture stopped: \((error as NSError).code)\n".utf8))
        guard current.matches(stream), let stopped = onStopped else { return }
        stopped(error)
    }
}

/// Review 3 (#9): the stream a capture's stop is matched against, published before its startup
/// (a stop that arrives while or right after it starts is not dropped) and withdrawn when the
/// startup fails or the capture is stopped.
public final class DesktopCurrentStream<S: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: S?
    public init() {}
    public var value: S? { lock.withLock { current } }
    public func matches(_ s: S) -> Bool { lock.withLock { current === s } }
    /// The stream, no longer current.
    public func take() -> S? { lock.withLock { defer { current = nil }; return current } }
    /// Publishes `s`, then runs its startup; a failed startup withdraws it.
    public func start(_ s: S, _ startup: (S) async throws -> Void) async throws {
        lock.withLock { current = s }
        do { try await startup(s) } catch {
            lock.withLock { if current === s { current = nil } }
            throw error
        }
    }
}

public enum DesktopCaptureError: Error, Equatable {
    /// `window_not_found` / `display_not_found`.
    case notFound(String)
    /// Astra r14: the watch was no longer wanted when the capture was ready to start (nothing started).
    case cancelled
    /// 0.28.0: the start hangs and the screenshots that stood in for it stopped coming.
    case stalled
}

/// 0.28.0: a capture start raced against screenshots. `run` returns false when the start came back
/// in time, true when it had not after `after` seconds but a screenshot was taken (the watch
/// begins with it; more follow, at most `stillsPerSecond`, until the start comes back), and throws
/// the start's own failure. No screenshot either: it waits for the start as before. `still` says
/// `.stop` when the watch is over: `run` ends then (cancelled), whatever the start does. Screenshots
/// that stop coming for `stallSeconds` while the start still hangs are a failure (`ended`): the
/// phone would act on a picture that no longer moves.
public enum DesktopSlowStart {
    public enum Still: Sendable { case taken, none, stop }
    public static var stillsPerSecond: Double = 10
    public static var stallSeconds: Double = 3

    /// One start: waiting for it, serving screenshots, or done. Every change is one step under the lock.
    public final class Handle: @unchecked Sendable {
        private enum State { case waiting, serving, done }
        private let lock = NSLock()
        private var state = State.waiting
        private var waiter: CheckedContinuation<Bool, Error>?
        private var result: Result<Bool, Error>?
        private var lastStill = Date()
        public init() {}
        private func leaveWaiting(_ next: State, _ r: Result<Bool, Error>) -> Bool {
            lock.lock()
            guard state == .waiting else { lock.unlock(); return false }
            state = next; result = r; let w = waiter; waiter = nil
            lock.unlock()
            w?.resume(with: r)
            return true
        }
        /// The watch is over, from any thread: `run` ends, whatever the start and the screenshots do.
        public func cancel() {
            if !leaveWaiting(.done, .failure(DesktopCaptureError.cancelled)) { lock.withLock { state = .done } }
        }
        /// The start came back; true when screenshots had stood in for it (its end is told apart).
        fileprivate func startEnded(_ r: Result<Bool, Error>) -> Bool {
            if leaveWaiting(.done, r) { return false }
            return lock.withLock { () -> Bool in guard state == .serving else { return false }; state = .done; return true }
        }
        /// A screenshot is on its way to the phone; true for the first one.
        fileprivate func took() -> Bool {
            lock.withLock { lastStill = Date() }
            return leaveWaiting(.serving, .success(true))
        }
        fileprivate var active: Bool { lock.withLock { state != .done } }
        fileprivate var serving: Bool { lock.withLock { state == .serving } }
        /// Screenshots stopped coming: true once.
        fileprivate func stall() -> Bool {
            lock.withLock { () -> Bool in
                guard state == .serving, Date().timeIntervalSince(lastStill) > stallSeconds else { return false }
                state = .done; return true
            }
        }
        fileprivate func wait() async throws -> Bool {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                if let result { lock.unlock(); c.resume(with: result) } else { waiter = c; lock.unlock() }
            }
        }
    }

    public static func run(_ gate: Handle = Handle(), after: Double, start: @escaping @Sendable () async throws -> Void, still: @escaping @Sendable () async -> Still,
                           ended: @escaping @Sendable (Error?) -> Void, waiting: @escaping @Sendable (Bool) -> Void) async throws -> Bool {
        waiting(true)
        Task {
            var failure: Error?
            do { try await start() } catch { failure = error }
            waiting(false)
            if gate.startEnded(failure.map { .failure($0) } ?? .success(false)) { ended(failure) }
        }
        Task {
            try? await Task.sleep(for: .seconds(after))
            while gate.active {
                switch await still() {
                case .stop: gate.cancel(); return
                case .taken:
                    if gate.took() {
                        // On its own: a screenshot that never comes back would hold up this loop.
                        Task {
                            while gate.serving {
                                if gate.stall() { ended(DesktopCaptureError.stalled); return }
                                try? await Task.sleep(for: .seconds(min(0.5, stallSeconds / 4)))
                            }
                        }
                    }
                case .none: break
                }
                try? await Task.sleep(for: .seconds(1 / stillsPerSecond))
            }
        }
        return try await gate.wait()
    }
}

/// 0.28.0: a start that screenshots had stood in for failed (or they stopped coming). Not the end of
/// a stream that ran: a watch that is switching to another target makes a capture of its own.
struct DesktopLateStart: Error { let error: Error }
