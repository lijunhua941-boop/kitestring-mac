import Foundation

/// Desktop stream protocol v1 (docs/DESKTOP.md §4), host side. One exec stream, both directions;
/// every frame is `[1 byte type][4 bytes big-endian length][payload]`.
///
/// - `0x01` JSON control message (both directions), with a `t` field. Unknown `t`: ignored.
/// - `0x02` video parameter sets (host → phone): `[1 byte codec: 1 HEVC, 2 H.264][1 byte count]`
///   then `count` × `[4 bytes BE length][parameter set]` (HEVC: VPS, SPS, PPS; H.264: SPS, PPS).
///   Sent right before every key frame.
/// - `0x03` video frame (host → phone): `[1 byte flags, bit 0 = key frame][8 bytes BE timestamp,
///   µs of the host's CMClockGetHostTimeClock at capture][4 bytes BE length][bitstream]`. The
///   bitstream is as VideoToolbox writes it: NAL units with 4-byte big-endian length prefixes.
///
/// - `0x04` video part (host → phone, round 3; only to a phone whose `hello` has `accept`
///   containing `video_parts`): `[1 byte flags, bit 0 = last part][bytes]`. The parts of one unit
///   come in order; their bytes put together are the unit's own frames (`0x02` and `0x03` above),
///   which the phone then reads as if they had come whole. Control frames may come between two
///   parts (answers to input); nothing else does.
///
/// The phone's side is ios/VibeTermKit/Sources/VibeTermKit/DesktopProtocol.swift; the two are
/// kept apart on purpose (different packages), the bytes above are the contract.
public enum DesktopWire {
    public static let version = 1
    public static let control: UInt8 = 0x01
    public static let parameterSets: UInt8 = 0x02
    public static let video: UInt8 = 0x03
    public static let videoPart: UInt8 = 0x04
    /// 0.28.0: a packet of the Mac's sound (host → phone, only after the phone's `audio{on: true}`):
    /// `[1 byte codec: 1 = AAC-LC, 48 kHz, stereo, 1024 frames][8 bytes BE capture time, µs][packet]`.
    public static let audio: UInt8 = 0x05
    /// A frame larger than this ends the stream (a corrupt or hostile peer).
    public static let maxPayload = 32 << 20
    /// Control messages from the phone are small; larger ones are refused.
    public static let maxControl = 1 << 20

    public enum Codec: UInt8, Sendable { case hevc = 1, h264 = 2
        public var name: String { self == .hevc ? "hevc" : "h264" }
    }

    public static func frame(_ type: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 5)
        out.append(type)
        appendU32(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    public static func control(_ object: [String: Any]) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return frame(control, payload)
    }

    public static func parameterSets(_ codec: Codec, _ sets: [Data]) -> Data {
        var payload = Data([codec.rawValue, UInt8(sets.count)])
        for set in sets { appendU32(&payload, UInt32(set.count)); payload.append(set) }
        return frame(parameterSets, payload)
    }

    public static func video(key: Bool, timestampMicros: UInt64, bitstream: Data) -> Data {
        var payload = Data(capacity: bitstream.count + 13)
        payload.append(key ? 1 : 0)
        withUnsafeBytes(of: timestampMicros.bigEndian) { payload.append(contentsOf: $0) }
        appendU32(&payload, UInt32(bitstream.count))
        payload.append(bitstream)
        return frame(video, payload)
    }

    /// Round 3: one part of a video unit (see `0x04` above).
    public static func videoPart(_ bytes: Data, last: Bool) -> Data {
        var payload = Data(capacity: bytes.count + 1)
        payload.append(last ? 1 : 0)
        payload.append(bytes)
        return frame(videoPart, payload)
    }

    public static func audio(_ packet: Data, timestampMicros: UInt64) -> Data {
        var payload = Data(capacity: packet.count + 9)
        payload.append(1)
        withUnsafeBytes(of: timestampMicros.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(packet)
        return frame(audio, payload)
    }

    static func appendU32(_ data: inout Data, _ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// Incremental reader: feed bytes as they come, take whole frames out.
    public struct Reader {
        private var buffer = [UInt8]()
        private var start = 0
        public init() {}
        public enum Failure: Error { case oversized(Int) }
        public mutating func feed(_ bytes: UnsafeRawBufferPointer) { buffer.append(contentsOf: bytes) }
        public mutating func feed(_ data: Data) { buffer.append(contentsOf: data) }
        public mutating func next() throws -> (type: UInt8, payload: Data)? {
            guard buffer.count - start >= 5 else { compact(); return nil }
            let n = Int(UInt32(buffer[start + 1]) << 24 | UInt32(buffer[start + 2]) << 16 | UInt32(buffer[start + 3]) << 8 | UInt32(buffer[start + 4]))
            guard n <= DesktopWire.maxPayload else { throw Failure.oversized(n) }
            guard buffer.count - start >= 5 + n else { compact(); return nil }
            let type = buffer[start]
            let payload = Data(buffer[(start + 5)..<(start + 5 + n)])
            start += 5 + n
            return (type, payload)
        }
        private mutating func compact() {
            if start > 0 { buffer.removeFirst(start); start = 0 }
        }
    }
}
