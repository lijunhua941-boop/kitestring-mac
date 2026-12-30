import Foundation

/// 16 kHz mono 16-bit PCM WAV encoding for in-memory audio snapshots.
public enum WAV {
    public static let sampleRate = 16000

    public static func encode(_ samples: ArraySlice<Int16>) -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        // One append of the sample memory: Int16 is little-endian on every Apple platform, so the
        // bytes are exactly the per-sample little-endian encoding (ten minutes in a few ms, not ~0.5 s).
        samples.withUnsafeBufferPointer { d.append($0) }
        return d
    }

    public static func sampleIndex(ms: Int) -> Int { max(0, ms) * sampleRate / 1000 }
}

/// Text recognised while the user is still speaking. The service decides what
/// is final ("committed"); the open last segment is shown but not kept.
public struct LiveTranscript: Sendable, Equatable {
    /// Audio re-decoded in front of the committed boundary, for decoder context.
    public static let overlapMs = 2500

    public private(set) var committed = ""
    public private(set) var committedMs = 0
    public private(set) var live = ""

    public init() {}

    /// Where the next snapshot should start (overlap included).
    public var snapshotStartMs: Int { committedMs > 0 ? max(0, committedMs - Self.overlapMs) : 0 }

    /// Last characters of the committed text, sent so the service can remove
    /// the words the overlap repeats.
    public var committedTail: String { String(committed.suffix(300)) }

    public mutating func apply(commitText: String, commitEndMs: Int, live newLive: String) {
        if !commitText.isEmpty, commitEndMs > committedMs {
            committed = Self.join(committed, commitText)
            committedMs = commitEndMs
        }
        live = newLive.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One line for the HUD: the end of committed + live text.
    public func caption(maxChars: Int = 34) -> String {
        let all = Self.join(committed, live)
        guard all.count > maxChars else { return all }
        return "…" + String(all.suffix(maxChars))
    }

    /// Joins two transcript pieces; a space only between Latin words/digits.
    public static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let latinEnd = a.last.map { $0.isASCII && ($0.isLetter || $0.isNumber || ".,!?".contains($0)) } ?? false
        let latinStart = b.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        return a + (latinEnd && latinStart ? " " : "") + b
    }
}
