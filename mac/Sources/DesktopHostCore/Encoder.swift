// Adapted from OpenUU (MIT, https://github.com/onekb/OpenUU, v0.8.0):
// apps/macos/Sources/OpenUUApp/Host/ScreenCaptureEngine.swift — the VideoToolbox session settings
// for low-latency screen content (hardware HEVC with H.264 fallback, no reordering, real time,
// key frames on demand) and the parameter-set extraction. Rewritten for Kitestring's protocol v1.
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The first codec session and its first submission can both take hundreds
/// of milliseconds. Do the cold work once while the window picker is open.
/// A direct watch wins if preparation has not started. No caller waits.
package final class DesktopEncoderPrimer: @unchecked Sendable {
    static let shared = DesktopEncoderPrimer()
    private let lock = NSLock()
    private var scheduled = false, used = false
    package init() {}

    package func prepare(_ prime: @escaping @Sendable () -> Void) {
        let start = lock.withLock {
            guard !scheduled, !used else { return false }
            scheduled = true
            return true
        }
        guard start else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            if !lock.withLock({ used }) { prime() }
        }
    }

    package var hasStarted: Bool { lock.withLock { scheduled } }
    package var watchingStarted: Bool { lock.withLock { used } }
    package func beganWatch() { lock.withLock { used = true } }
}

/// Creation and preparation can block in the same video service as a
/// submission. Never queue an unbounded backlog of work behind a hung
/// driver. A session without a slot retries only its current request.
package final class DesktopEncoderStarts: @unchecked Sendable {
    package static let shared = DesktopEncoderStarts()
    private let capacity: Int
    private let lock = NSLock()
    private var active: [UUID: Bool] = [:]
    private let beforeCreate: @Sendable (Bool) throws -> Void

    package init(capacity: Int = 6, beforeCreate: @escaping @Sendable (Bool) throws -> Void = { _ in }) {
        self.capacity = capacity
        self.beforeCreate = beforeCreate
    }

    package var occupied: Int { lock.withLock { active.count } }

    /// The process-wide HEVC health check outlives the watch that started
    /// it. Limit HEVC itself as well, so even rapid retargets during a driver
    /// outage leave room for other sessions and for H.264 recovery.
    func begin(hevc: Bool, acceptsAVC: Bool, timeout: Double,
               make: @escaping @Sendable (Bool) -> DesktopEncoder?,
               finish: @escaping @Sendable (DesktopEncoder?) -> Void) -> Bool {
        let id = UUID()
        let choice = lock.withLock { () -> Bool? in
            guard active.count < capacity else { return nil }
            let room = active.values.filter { $0 }.count < min(2, max(1, capacity - 1))
            guard !hevc || room || acceptsAVC else { return nil }
            let chosen = hevc && room
            active[id] = chosen
            return chosen
        }
        guard let choice else { return false }
        let worker = DispatchQueue.global(qos: .userInitiated)
        worker.async { [self] in
            if choice {
                worker.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, self.lock.withLock({ self.active[id] == true }) else { return }
                    DesktopEncoder.avoidHEVC = true
                }
            }
            let result: DesktopEncoder?
            do {
                try beforeCreate(choice)
                result = make(choice)
            } catch { result = nil }
            _ = lock.withLock { active.removeValue(forKey: id) }
            finish(result)
        }
        return true
    }
}

/// One compression session: pixel buffers in, protocol-v1 video units out (a key frame carries
/// its parameter sets frame in front).
public final class DesktopEncoder: @unchecked Sendable {
    public let codec: DesktopWire.Codec
    public let width: Int32, height: Int32
    private var session: VTCompressionSession?
    private let lock = NSLock()
    /// Build 102 (P0-2): every VideoToolbox call after creation (submissions, property changes,
    /// completion, invalidation) runs here, in order, never on the caller's queue. The hardware
    /// HEVC encoder was seen to hang for 120 s (AppleVideoEncoder `AVE_USL_Drv_Complete` failed
    /// after its driver timeout, 2026-12-07 22:42/22:47 and 12-08 03:01); a synchronous call into
    /// the encoder service then held the session queue, and with it every later message, for those
    /// 120 s. A hang now holds this queue only; the session sees it (`stuckMicros`) and replaces the encoder.
    private let work = DispatchQueue(label: "sh.kitestring.desktop.encoder", qos: .utility)   // build 104: below the terminal
    /// Submission times (µs) of the pictures in flight, oldest first.
    private var submittedAt: [UInt64] = []
    /// Codex b102 r1 #1: a refinement counts as in flight until its `done` (its frame may be out
    /// while the completion or the bitrate restore still hangs).
    private var refiningSince: UInt64?
    /// Checks only: the next refinement waits this long (s) after its frame, before completing.
    nonisolated(unsafe) public static var testRefineHang: Double?
    /// Checks only: the `n`th submission (counted from when this is set) to an encoder of `codec`
    /// (nil: any) waits `seconds` on the encoder's queue before it reaches VideoToolbox, as the
    /// hung hardware did. The host tests and the e2e harness (`DIR/encoder-hang`) set it.
    nonisolated(unsafe) public static var testHang: (codec: DesktopWire.Codec?, nth: Int, seconds: Double)? {
        didSet { testSubmissions = 0 }
    }
    nonisolated(unsafe) private static var testSubmissions = 0
    /// Build 102 (P0-2): HEVC hung on this Mac once; every later encoder of this process is H.264
    /// (for a phone that takes H.264; the session decides).
    private static let preferenceLock = NSLock()
    nonisolated(unsafe) private static var hevcHung = false
    public static var avoidHEVC: Bool {
        get { preferenceLock.withLock { hevcHung } }
        set { preferenceLock.withLock { hevcHung = newValue } }
    }
    private var forceKey = true
    /// (unit bytes, key frame, capture timestamp µs, the `tag` its picture was encoded with), on
    /// VideoToolbox's thread. The session tags each picture with its watch's video epoch, so a unit
    /// that comes out after a switch is known to be of the previous target (review 2 B1).
    public var onUnit: ((Data, Bool, UInt64, Int) -> Void)?

    /// HEVC when the hardware encoder takes it (and the phone said it can decode it), else H.264.
    public init(width: Int32, height: Int32, fps: Int, bitrate: Int, preferHEVC: Bool = true) throws {
        self.width = width; self.height = height
        var made: VTCompressionSession?
        var chosen = DesktopWire.Codec.h264
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        if preferHEVC, VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_HEVC,
                                                  encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                                  compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                  compressionSessionOut: &made) == noErr, made != nil {
            chosen = .hevc
        } else {
            made = nil
            var lowLatency = spec
            lowLatency[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
                                                    encoderSpecification: lowLatency as CFDictionary, imageBufferAttributes: nil,
                                                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                    compressionSessionOut: &made)
            guard status == noErr, made != nil else { throw NSError(domain: "DesktopEncoder", code: Int(status)) }
        }
        codec = chosen
        lowLatency = chosen == .h264
        session = made
        guard let session else { return }
        // B8 (build 97): every property's answer is kept (names and OSStatus only), so a setting the
        // encoder does not take shows in the service log once instead of being silently ignored.
        var refused: [String] = []
        func set(_ name: String, _ key: CFString, _ value: CFTypeRef) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { refused.append("\(name)(\(status))") }
        }
        set("RealTime", kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set("AllowFrameReordering", kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set("MaxFrameDelayCount", kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
        set("ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set("AverageBitRate", kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        self.bitrate = bitrate
        // Item 3 (build 100): the H.264 low-latency rate control takes the average bitrate only
        // (WWDC21 10158); HEVC keeps a burst limit of 1.5× the average over one second.
        if !lowLatency {
            set("DataRateLimits", kVTCompressionPropertyKey_DataRateLimits, [Double(bitrate) * 1.5 / 8, 1.0] as CFArray)
        }
        if lowLatency {
            // Item 3: key frames only on demand (a new viewer, a decoder failure, a drop): an
            // infinite GOP (0 = no limit). The phone asks again until it has one (build 100, item 2).
            set("MaxKeyFrameInterval", kVTCompressionPropertyKey_MaxKeyFrameInterval, 0 as CFNumber)
            set("MaxKeyFrameIntervalDuration", kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 0 as CFNumber)
        } else {
            // HEVC as in build 99: on demand, a long interval otherwise (an explicit "no limit" made
            // the simulator's HEVC decoder drop every delta of a busy window, build 100 e2e).
            set("MaxKeyFrameIntervalDuration", kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 60.0 as CFNumber)
        }
        if lowLatency {
            // No long-term references: recovery is a key frame on request (some decoders freeze on LTR).
            set("EnableLTR", kVTCompressionPropertyKey_EnableLTR, kCFBooleanFalse)
        } else {
            set("PrioritizeEncodingSpeedOverQuality", kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        }
        set("ProfileLevel", kVTCompressionPropertyKey_ProfileLevel,
            chosen == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set("ColorPrimaries", kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set("TransferFunction", kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set("YCbCrMatrix", kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        refusedProperties = refused
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// An isolated, blank, disposable frame. The scratch session has no
    /// connection or picture callbacks, never uses a real screen and never
    /// consumes the fault injection reserved for the first live submission.
    static func prepareForFirstWatch(_ primer: DesktopEncoderPrimer, preferHEVC: Bool, report: @escaping @Sendable (String) -> Void) {
        primer.prepare {
            let start = desktopHostMicros()
            guard let scratch = try? DesktopEncoder(width: 320, height: 240, fps: 30, bitrate: 1_500_000, preferHEVC: preferHEVC) else {
                report("creation failed"); return
            }
            scratch.work.async {
                defer { scratch.invalidate() }
                guard !primer.watchingStarted else { report("skipped after creation"); return }
                guard let session = scratch.session else { return }
                var pixels: CVPixelBuffer?
                let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
                guard CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixels) == kCVReturnSuccess,
                      let pixels, CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { report("buffer failed"); return }
                let base = CVPixelBufferGetBaseAddress(pixels)
                if let base { memset(base, 0, CVPixelBufferGetBytesPerRow(pixels) * 240) }
                guard CVPixelBufferUnlockBaseAddress(pixels, []) == kCVReturnSuccess, base != nil else { report("buffer failed"); return }
                guard !primer.watchingStarted else { report("skipped before submission"); return }
                let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: .zero,
                                                             duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
                    let ms = (desktopHostMicros() &- start) / 1000
                    report(status == noErr && sample != nil ? "ready in \(ms) ms" : "encode failed")
                }
                if status != noErr { report("submission failed") }
            }
        }
    }

    /// Item 3 (build 100): an H.264 session with the low-latency rate control (average bitrate only).
    public let lowLatency: Bool

    /// B8 (build 97): the properties this session did not take, as `Name(OSStatus)`; empty when all did.
    public private(set) var refusedProperties: [String] = []

    public func requestKeyFrame() { lock.lock(); forceKey = true; lock.unlock() }

    /// Pictures handed to VideoToolbox whose unit (or failure) has not come back yet. The session
    /// encodes a new picture only when this is 0 and the connection can take video (B5, build 97):
    /// under backpressure a stale capture is skipped before encoding, so later deltas stay valid.
    public var inFlight: Int { lock.withLock { pendingFrames } }
    private var pendingFrames = 0
    /// Submissions or encodes that failed (A4, build 97): the forced key frame is re-armed.
    public private(set) var failures = 0
    /// Called (any thread) with the OSStatus of a failed submission or encode; content-free.
    public var onFailure: ((OSStatus) -> Void)?
    /// Item 4 (build 100): called (VideoToolbox's thread) with a unit's encode time (submission to
    /// output, µs) and whether it was a re-encode of a still picture.
    public var onEncoded: ((UInt64, Bool) -> Void)?
    /// Called (VideoToolbox's thread) after each picture's unit or failure: `inFlight` went down.
    public var onSettled: (() -> Void)?

    /// B6 (build 97): the frame rate the rate control plans for, changed in place (no new session).
    public func setFrameRate(_ fps: Int) {
        work.async { [self] in
            guard let s = lock.withLock({ session }) else { return }
            checked(s, "ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, max(1, min(fps, 60)) as CFNumber)
        }
    }

    /// B8: a runtime property change; a refusal is passed to `onRefused` once per name and status.
    private var refusedSeen: Set<String> = []
    public var onRefused: ((String) -> Void)?
    private func checked(_ s: VTCompressionSession, _ name: String, _ key: CFString, _ value: CFTypeRef) {
        let status = VTSessionSetProperty(s, key: key, value: value)
        guard status != noErr else { return }
        let entry = "\(name)(\(status))"
        let new = lock.withLock { refusedSeen.insert(entry).inserted }
        if new { onRefused?(entry) }
    }

    public private(set) var bitrate = 0

    /// A new average bitrate for the next frames (画质自适应), with the same burst limit.
    public func setBitrate(_ bps: Int) {
        lock.withLock { bitrate = bps }
        work.async { [self] in applyBitrate(bps) }
    }

    /// On `work`.
    private func applyBitrate(_ bps: Int) {
        guard let s = lock.withLock({ session }) else { return }
        checked(s, "AverageBitRate", kVTCompressionPropertyKey_AverageBitRate, bps as CFNumber)
        if !lowLatency { checked(s, "DataRateLimits", kVTCompressionPropertyKey_DataRateLimits, [Double(bps) * 1.5 / 8, 1.0] as CFArray) }
    }

    /// A refinement (sharp text once motion stopped): `pixels` once more as a key frame with
    /// `factor` × the bitrate, then the bitrate as it was; `done` (on the encoder's queue) once the
    /// frame is out and the bitrate restored. Build 102: asynchronous (it waited for the frame on
    /// the session queue). False: no session (`done` is not called).
    @discardableResult
    public func refine(_ pixels: CVPixelBuffer, timestampMicros: UInt64, factor: Double, tag: Int = 0, key: Bool = true,
                       done: @escaping () -> Void = {}) -> Bool {
        lock.lock(); let s = session; let base = bitrate; lock.unlock()
        guard s != nil, base > 0 else { return false }
        if key { requestKeyFrame() }
        let pending = begin()
        lock.withLock { refiningSince = pending.at }
        let finish = { [self] in lock.withLock { refiningSince = nil }; done() }
        work.async { [self] in
            guard let s = lock.withLock({ session }) else { settleUnsubmitted(); finish(); return }
            applyBitrate(Int(Double(base) * factor))
            if !lowLatency { checked(s, "DataRateLimits", kVTCompressionPropertyKey_DataRateLimits, [Double(base) * factor / 4, 1.0] as CFArray) }
            submit(s, pixels, timestampMicros: timestampMicros, tag: tag, reencode: true, key: pending.key, submitted: pending.at)
            if let hang = Self.testRefineHang { Self.testRefineHang = nil; Thread.sleep(forTimeInterval: hang) }
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            applyBitrate(lock.withLock { bitrate })
            finish()
        }
        return true
    }

    /// `timestampMicros`: the capture's host-clock time; it travels in the frame header.
    /// False: there is no session (nothing submitted, `onSettled` not called); true: `onSettled`
    /// follows once (the unit, a failed encode or a refused submission).
    @discardableResult
    public func encode(_ pixels: CVPixelBuffer, timestampMicros: UInt64, tag: Int = 0, reencode: Bool = false) -> Bool {
        guard lock.withLock({ session }) != nil else { return false }
        let pending = begin()
        work.async { [self] in
            guard let s = lock.withLock({ session }) else { settleUnsubmitted(); return }
            submit(s, pixels, timestampMicros: timestampMicros, tag: tag, reencode: reencode, key: pending.key, submitted: pending.at)
        }
        return true
    }

    /// A picture counts as in flight from here (the caller's thread), so the slot rules hold
    /// before the encoder's queue gets to it.
    private func begin() -> (key: Bool, at: UInt64) {
        let at = desktopHostMicros()
        return lock.withLock { () -> (Bool, UInt64) in
            let key = forceKey; forceKey = false; pendingFrames += 1; submittedAt.append(at); return (key, at)
        }
    }

    /// The session went before the picture reached it (invalidated): it settles as not encoded.
    private func settleUnsubmitted() {
        lock.withLock { pendingFrames = max(0, pendingFrames - 1); if !submittedAt.isEmpty { submittedAt.removeFirst() } }
        onSettled?()
    }

    /// How long the oldest picture in flight has been waiting for its unit (µs); 0 when none is.
    public func stuckMicros(now: UInt64 = desktopHostMicros()) -> UInt64 {
        lock.withLock { [submittedAt.first, refiningSince].compactMap { $0 }.min().map { now &- min($0, now) } ?? 0 }
    }

    /// On `work`.
    private func submit(_ session: VTCompressionSession, _ pixels: CVPixelBuffer, timestampMicros: UInt64, tag: Int, reencode: Bool,
                        key: Bool, submitted: UInt64) {
        if let hang = Self.testHang, hang.codec == nil || hang.codec == codec {
            Self.testSubmissions += 1
            if Self.testSubmissions == hang.nth { Self.testHang = nil; Thread.sleep(forTimeInterval: hang.seconds) }
        }
        let pts = CMTime(value: CMTimeValue(timestampMicros), timescale: 1_000_000)
        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let result = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts, duration: .invalid,
                                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            // The slot stays taken until the unit was offered (review r1: no second picture in between).
            if status == noErr, let sample, self.emit(sample, tag: tag) { self.onEncoded?(desktopHostMicros() &- submitted, reencode) }
            // A4: a picture that never came out (key or delta: later deltas would refer to it) is
            // replaced by a key frame.
            else { self.failed(status == noErr ? -1 : status) }
            self.lock.withLock { self.pendingFrames = max(0, self.pendingFrames - 1); if !self.submittedAt.isEmpty { self.submittedAt.removeFirst() } }
            self.onSettled?()
        }
        if result != noErr {
            failed(result)
            lock.withLock { pendingFrames = max(0, pendingFrames - 1); if !submittedAt.isEmpty { submittedAt.removeFirst() } }
            onSettled?()
        }
    }

    private func failed(_ status: OSStatus) {
        lock.lock(); failures += 1; forceKey = true; lock.unlock()
        onFailure?(status)
    }

    /// Build 102: returns at once; the session completes and goes on the encoder's queue (behind a
    /// hung call, if any: nothing else waits for it).
    public func invalidate() {
        lock.lock(); let s = session; session = nil; lock.unlock()
        if let s { work.async { VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(s) } }
    }

    deinit {
        // Not `invalidate()`: `self` is going; the queue and the session are captured on their own.
        if let s = session { work.async { VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(s) } }
    }

    /// False: the output was not usable (counted as a failure by the caller).
    private func emit(_ sample: CMSampleBuffer, tag: Int) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(sample), CMBlockBufferGetDataLength(block) > 0 else { return false }
        let key = Self.isKeyFrame(sample)
        let length = CMBlockBufferGetDataLength(block)
        var bitstream = Data(count: length)
        let copied = bitstream.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard copied == kCMBlockBufferNoErr, length > 0 else { return false }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let micros = UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value))
        var unit = Data()
        if key {
            // A key frame only with its parameter sets (review r2): otherwise unusable for a viewer.
            guard let format = CMSampleBufferGetFormatDescription(sample) else { return false }
            // Every parameter set readable and non-empty (H.264: SPS + PPS; HEVC: VPS + SPS + PPS).
            guard let sets = Self.completeParameterSets(format, codec: codec) else { return false }
            unit.append(DesktopWire.parameterSets(codec, sets))
        }
        unit.append(DesktopWire.video(key: key, timestampMicros: micros, bitstream: bitstream))
        onUnit?(unit, key, micros, tag)
        return true
    }

    static func isKeyFrame(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    /// All of the format's parameter sets, or nil when one is missing, unreadable or empty, or there
    /// are fewer than the codec needs.
    static func completeParameterSets(_ format: CMFormatDescription, codec: DesktopWire.Codec) -> [Data]? {
        var count = 0
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        func get(_ i: Int) -> OSStatus {
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        guard get(0) == noErr, count >= (codec == .hevc ? 3 : 2) else { return nil }
        var sets: [Data] = []
        for i in 0..<count {
            guard get(i) == noErr, let pointer, size > 0 else { return nil }
            sets.append(Data(bytes: pointer, count: size))
        }
        // The NAL types a decoder needs (review r4): H.264 SPS 7 + PPS 8; HEVC VPS 32 + SPS 33 + PPS 34.
        let types = Set(sets.map { codec == .hevc ? Int(($0[0] >> 1) & 0x3F) : Int($0[0] & 0x1F) })
        guard (codec == .hevc ? [32, 33, 34] : [7, 8]).allSatisfy(types.contains) else { return nil }
        return sets
    }

    static func parameterSets(_ format: CMFormatDescription, codec: DesktopWire.Codec) -> [Data] {
        var count = 0
        var sets: [Data] = []
        func get(_ i: Int, _ pointer: inout UnsafePointer<UInt8>?, _ size: inout Int) -> OSStatus {
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        guard get(0, &pointer, &size) == noErr else { return [] }
        for i in 0..<count {
            if get(i, &pointer, &size) == noErr, let pointer { sets.append(Data(bytes: pointer, count: size)) }
        }
        return sets
    }
}
