import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// 0.28.0 (docs/DESKTOP.md §4.1 `0x05`, §4.3 `audio`): the Mac's sound for the phone. A capture of
/// its own, never part of the picture's: the picture starts, stops and recovers without it, and a
/// sound that cannot start only says so. AAC-LC, 48 kHz stereo, one packet of 1024 frames (21 ms)
/// a wire frame; nothing is sent while the Mac is silent.
public protocol DesktopAudioSource: AnyObject {
    /// One encoded packet and its capture time (host clock, µs), on any thread.
    var onPacket: ((Data, UInt64) -> Void)? { get set }
    /// The capture ended by itself.
    var onStopped: ((Error) -> Void)? { get set }
    func start() async throws
    func stop() async
}

public enum DesktopAudio {
    public static let sampleRate = 48_000.0, channels: AVAudioChannelCount = 2, bitrate = 96_000
    /// Sound queued beyond this many packets (about a quarter second) is late already: the oldest goes.
    public static let maxQueued = 12
    /// The peak (linear) under which a buffer is silent, and how long silence is still sent, so a
    /// fade is not cut and the phone's player drains.
    static let silence: Float = 0.000_1
    static let silentTail = 0.4
}

/// PCM in, AAC-LC packets out. Used on one queue.
public final class DesktopAudioEncoder {
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: DesktopAudio.sampleRate, channels: DesktopAudio.channels, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let aac: AVAudioFormat
    private var quietSince: UInt64?
    public init?() {
        var d = AudioStreamBasicDescription(mSampleRate: DesktopAudio.sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: DesktopAudio.channels, mBitsPerChannel: 0, mReserved: 0)
        guard let f = AVAudioFormat(streamDescription: &d) else { return nil }
        aac = f
    }

    /// The packets `buffer` completes (none while silent).
    public func encode(_ buffer: AVAudioPCMBuffer, at micros: UInt64) -> [Data] {
        guard buffer.frameLength > 0 else { return [] }
        if Self.peak(buffer) < DesktopAudio.silence {
            let since = quietSince ?? micros
            quietSince = since
            if Double(micros &- since) > DesktopAudio.silentTail * 1_000_000 { return [] }
        } else { quietSince = nil }
        if converter == nil || inputFormat != buffer.format {
            inputFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: aac)
            converter?.bitRate = DesktopAudio.bitrate
        }
        guard let converter else { return [] }
        var fed = false, out: [Data] = []
        while true {
            let packets = AVAudioCompressedBuffer(format: aac, packetCapacity: 8, maximumPacketSize: max(1024, converter.maximumOutputPacketSize))
            var failure: NSError?
            let status = converter.convert(to: packets, error: &failure) { _, state in
                if fed { state.pointee = .noDataNow; return nil }
                fed = true; state.pointee = .haveData
                return buffer
            }
            guard failure == nil, status != .error else { self.converter = nil; return out }
            for i in 0..<Int(packets.packetCount) {
                guard let d = packets.packetDescriptions?[i], d.mDataByteSize > 0 else { continue }
                out.append(Data(bytes: packets.data.advanced(by: Int(d.mStartOffset)), count: Int(d.mDataByteSize)))
            }
            if status != .haveData || packets.packetCount == 0 { return out }
        }
    }

    static func peak(_ b: AVAudioPCMBuffer) -> Float {
        guard let data = b.floatChannelData else { return 1 }
        let planes = b.format.isInterleaved ? 1 : Int(b.format.channelCount)
        let n = Int(b.frameLength) * (b.format.isInterleaved ? Int(b.format.channelCount) : 1)
        var top: Float = 0
        for c in 0..<planes { for i in 0..<n { top = max(top, abs(data[c][i])) } }
        return top
    }
}

/// The system's sound through ScreenCaptureKit (the Screen Recording grant the picture has; no
/// microphone, no driver). The smallest picture it allows, once a second, is thrown away.
final class SCKAudioSource: NSObject, DesktopAudioSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "desktop.audio", qos: .userInitiated)
    private let lock = NSLock()
    // Set and cleared on the session's queue, read on ScreenCaptureKit's.
    private var packet_: ((Data, UInt64) -> Void)?, stopped_: ((Error) -> Void)?
    var onPacket: ((Data, UInt64) -> Void)? { get { lock.withLock { packet_ } } set { lock.withLock { packet_ = newValue } } }
    var onStopped: ((Error) -> Void)? { get { lock.withLock { stopped_ } } set { lock.withLock { stopped_ = newValue } } }
    private var stream: SCStream?
    private var stopped = false
    private let encoder = DesktopAudioEncoder()

    func start() async throws {
        guard encoder != nil else { throw DesktopCaptureError.notFound("audio_encoder") }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw DesktopCaptureError.notFound("display_not_found") }
        let config = SCStreamConfiguration()
        config.width = 2; config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(DesktopAudio.sampleRate); config.channelCount = Int(DesktopAudio.channels)
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        guard lock.withLock({ () -> Bool in guard !stopped else { return false }; stream = s; return true }) else { throw DesktopCaptureError.cancelled }
        try await s.startCapture()
        // Stopped while it was starting: a capture that came up late is taken down again.
        if lock.withLock({ stopped }) { try? await s.stopCapture(); throw DesktopCaptureError.cancelled }
    }

    func stop() async {
        let s = lock.withLock { () -> SCStream? in stopped = true; defer { stream = nil }; return stream }
        try? await s?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, let encoder, let d = sample.formatDescription?.audioStreamBasicDescription else { return }
        let at = desktopHostMicros(sample.presentationTimeStamp)
        try? sample.withAudioBufferList { list, _ in
            var d = d
            guard let format = AVAudioFormat(streamDescription: &d), let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) else { return }
            for p in encoder.encode(pcm, at: at) { onPacket?(p, at) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard lock.withLock({ !stopped }) else { return }
        onStopped?(error)
    }
}

/// 0.28.0: the desktop's own gestures, for a phone that has no Mac trackpad (`system{action}`). A
/// fixed list; nothing of the phone's goes into it.
public enum DesktopSystemAction: String, CaseIterable, Sendable {
    case missionControl = "mission_control", showDesktop = "show_desktop", appWindows = "app_windows"
    case spaceLeft = "space_left", spaceRight = "space_right"
    case switchApp = "switch_app", spotlight

    /// Mission Control's own app opens all three views whatever the owner's shortcuts are.
    public var missionControlArgument: [String]? {
        switch self {
        case .missionControl: return []
        case .showDesktop: return ["1"]
        case .appWindows: return ["2"]
        default: return nil
        }
    }
    /// The system shortcuts of the others: the held modifier's key and flag, then the key. Arrow
    /// keys carry the function and keypad flags a real one has (the system compares them).
    var shortcut: (modifier: CGKeyCode, flag: CGEventFlags, key: CGKeyCode, extra: CGEventFlags)? {
        switch self {
        case .spaceLeft: return (59, .maskControl, 123, [.maskSecondaryFn, .maskNumericPad])
        case .spaceRight: return (59, .maskControl, 124, [.maskSecondaryFn, .maskNumericPad])
        case .switchApp: return (55, .maskCommand, 48, [])
        case .spotlight: return (55, .maskCommand, 49, [])
        default: return nil
        }
    }
    /// Its events, or nil when one cannot be made (then none is posted). The modifier goes down and
    /// up as a key of its own: ⌘Tab switches when ⌘ is released.
    public func events() -> [CGEvent]? {
        guard let s = shortcut else { return nil }
        let source = CGEventSource(stateID: .privateState)
        let steps: [(CGKeyCode, Bool, CGEventFlags)] = [(s.modifier, true, s.flag), (s.key, true, s.flag.union(s.extra)), (s.key, false, s.flag.union(s.extra)), (s.modifier, false, [])]
        var out: [CGEvent] = []
        for (code, down, flags) in steps {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: DesktopInput.keyMarker)
            out.append(e)
        }
        return out
    }
}

/// 0.28.0: the Mac's cursor as it looks now, so the phone draws the I-beam, the hand and the resize
/// arrows instead of one arrow for all. `id`: by its pixels and hot spot; the phone gets each once.
public struct DesktopCursorImage: Equatable, Sendable {
    public let id: String, png: Data, width: Double, height: Double, hotX: Double, hotY: Double
    public init(id: String, png: Data, width: Double, height: Double, hotX: Double, hotY: Double) {
        self.id = id; self.png = png; self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY
    }
    /// Larger than this many bytes or points (an app's own giant cursor): not sent, the arrow stays.
    public static let maxBytes = 48 * 1024, maxPoints = 96.0
}
