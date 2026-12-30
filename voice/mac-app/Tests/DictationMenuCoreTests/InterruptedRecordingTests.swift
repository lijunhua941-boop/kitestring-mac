import Foundation
import Testing
@testable import DictationMenuCore

@Suite struct InterruptedRecordingTests {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("capture-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func size(_ value: UInt32) -> Data {
        var value = value.littleEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    @Test func durableIdentitySidecarAndBusyCleanup() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = try PendingRecordings.prepare(lang: "es", translate: "en", in: root)
        #expect(UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
        #expect(PendingRecordings.language(url) == "es")
        #expect(PendingRecordings.translateTarget(url) == "en")
        _ = PendingRecordings.prune(now: Date().addingTimeInterval(120), excluding: [url], in: root)
        #expect(PendingRecordings.language(url) == "es")
        try WAV.encode(Array(repeating: Int16(2), count: 1600)[...]).write(to: url)
        #expect(PendingRecordings.list(in: root) == [url])
        #expect(PendingRecordings.newest(excluding: [url], in: root) == nil)
        #expect(try PendingRecordings.save(url, lang: "es", in: root) == url)
        #expect(!PendingRecordings.removeIfEmpty(url))
        try PendingRecordings.remove(url)
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("lang").path))
    }

    @Test func incompleteHeaderRepairPreservesAudioAndFinalizedMetadata() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = try PendingRecordings.prepare(lang: "en", in: root)
        let normal = WAV.encode(Array(repeating: Int16(1234), count: 1600)[...])
        // Match AVAudioFile's 4096-byte data offset (fmt then a padding chunk).
        var interrupted = normal.prefix(36)
        interrupted.append(Data("FLLR".utf8)); interrupted.append(size(4044))
        interrupted.append(Data(repeating: 0, count: 4044))
        interrupted.append(Data("data".utf8)); interrupted.append(size(0))
        interrupted.replaceSubrange(4..<8, with: size(4088))
        interrupted.append(normal.dropFirst(44))
        try interrupted.write(to: url)
        #expect(!PendingRecordings.removeIfEmpty(url))
        try PendingRecordings.repairInterruptedWav(url)
        let repaired = try Data(contentsOf: url)
        #expect(repaired.suffix(3200) == normal.suffix(3200))
        #expect(repaired[4092..<4096] == size(3200))
        #expect(repaired[4..<8] == size(UInt32(repaired.count - 8)))
        try PendingRecordings.repairInterruptedWav(url)
        #expect(try Data(contentsOf: url) == repaired)
        var metadata = normal
        metadata.append(Data("LIST".utf8)); metadata.append(size(4)); metadata.append(Data("INFO".utf8))
        metadata.replaceSubrange(4..<8, with: size(UInt32(metadata.count - 8)))
        try metadata.write(to: url)
        try PendingRecordings.repairInterruptedWav(url)
        #expect(try Data(contentsOf: url) == metadata)
    }

    @Test func startupFailureDeletesOnlyProvablyEmptyFiles() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let missing = try PendingRecordings.prepare(lang: "en", in: root)
        #expect(PendingRecordings.removeIfEmpty(missing))
        #expect(!FileManager.default.fileExists(atPath: missing.appendingPathExtension("lang").path))
        let empty = try PendingRecordings.prepare(lang: "en", in: root)
        try WAV.encode([Int16]()[...]).write(to: empty)
        #expect(PendingRecordings.removeIfEmpty(empty))
        let unknown = try PendingRecordings.prepare(lang: "en", in: root)
        try Data([1, 2, 3]).write(to: unknown)
        #expect(!PendingRecordings.removeIfEmpty(unknown))
        try PendingRecordings.repairInterruptedWav(unknown)
        #expect(try Data(contentsOf: unknown) == Data([1, 2, 3]))
    }
}
