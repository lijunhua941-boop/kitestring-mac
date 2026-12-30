import Foundation
import Testing
@testable import DictationMenuCore

@Suite struct RecordingHistoryTests {
    private func fixture() throws -> (root: URL, source: URL, history: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.wav")
        try Data(repeating: 1, count: 128).write(to: source)
        return (root, source, root.appendingPathComponent("History"))
    }

    @Test func emptySuccessCannotArchiveOrRemoveAudio() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(RecordingHistory.usableText(" \n\t ") == nil)
        #expect(throws: RecordingHistory.Failure.self) {
            try RecordingHistory.save(f.source, text: " \n", lang: "en", in: f.history)
        }
        #expect(try Data(contentsOf: f.source).count == 128)
        #expect(RecordingHistory.list(in: f.history).isEmpty)
    }

    @Test func failedArchiveKeepsSourceAndRollsBackIncompleteCopy() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(throws: (any Error).self) {
            try RecordingHistory.save(f.source, text: "synthetic", lang: "en", in: f.history, writeText: { data, url in
                try data.prefix(2).write(to: url)
                throw CocoaError(.fileWriteOutOfSpace)
            })
        }
        #expect(try Data(contentsOf: f.source).count == 128)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.history.path).isEmpty)
    }

    @Test func archiveKeepsAudioTextAndLanguageAndStartsRetentionNow() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let before = Date().addingTimeInterval(-2)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-20 * 86400)], ofItemAtPath: f.source.path)
        let saved = try RecordingHistory.save(f.source, text: " synthetic words \n", lang: "es", translate: "en", in: f.history)
        #expect(try Data(contentsOf: saved) == Data(contentsOf: f.source))
        #expect(try String(contentsOf: saved.appendingPathExtension("txt"), encoding: .utf8) == "synthetic words")
        #expect(PendingRecordings.language(saved) == "es")
        #expect(PendingRecordings.translateTarget(saved) == "en")
        let created = try saved.resourceValues(forKeys: [.creationDateKey]).creationDate!
        #expect(created >= before)
        #expect(RecordingHistory.prune(in: f.history) == 0)
        #expect(PendingRecordings.list(in: f.root.appendingPathComponent("Pending")).isEmpty)
    }

    @Test func historyHasCountByteAndAgeCapsButPendingDoesNot() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date()
        for i in 0..<23 {
            let saved = try RecordingHistory.save(f.source, text: "sample", lang: "en", in: f.history)
            try FileManager.default.setAttributes([.creationDate: now.addingTimeInterval(-Double(i))], ofItemAtPath: saved.path)
        }
        #expect(RecordingHistory.prune(now: now, in: f.history) == 3)
        #expect(RecordingHistory.list(in: f.history).count == 20)
        #expect(RecordingHistory.prune(now: now, in: f.history, maxBytes: 200) == 19)
        let retained = RecordingHistory.list(in: f.history)
        #expect(retained.count == 1)
        #expect(RecordingHistory.prune(now: now.addingTimeInterval(8 * 86400), excluding: Set(retained), in: f.history) == 0)
        #expect(RecordingHistory.prune(now: now.addingTimeInterval(8 * 86400), in: f.history) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.history.path).isEmpty)

        let pending = f.root.appendingPathComponent("Pending")
        for _ in 0..<23 { _ = try PendingRecordings.save(f.source, lang: "en", in: pending) }
        #expect(PendingRecordings.prune(now: now.addingTimeInterval(30 * 86400), in: pending) == 0)
        #expect(PendingRecordings.list(in: pending).count == 23)
    }
}
