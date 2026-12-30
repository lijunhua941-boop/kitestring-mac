import Foundation

/// Successful recordings stay separate from the pending retry queue: reopening history
/// never automatically pastes previously inserted text. Failed audio has no automatic expiry.
public enum RecordingHistory {
    public static let defaultDirectory = PendingRecordings.defaultDirectory.deletingLastPathComponent()
        .appendingPathComponent("History", isDirectory: true)
    public enum Failure: Error { case emptyText }
    public static let maxBytes = 200 * 1024 * 1024

    public static func usableText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns only after both audio and text are saved. A caller must keep its source
    /// unless this succeeds; a failed archive never removes the pending/original audio.
    public static func save(_ source: URL, text: String, lang: String, translate: String? = nil,
                            in directory: URL = defaultDirectory,
                            writeText: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) throws -> URL {
        guard let text = usableText(text) else { throw Failure.emptyText }
        let destination = try PendingRecordings.save(source, lang: lang, translate: translate, in: directory)
        do {
            try writeText(Data(text.utf8), destination.appendingPathExtension("txt"))
            // copyItem can preserve the source's old creation time. History retention starts
            // now, when recovery/recognition succeeded, not when the audio was recorded.
            try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: destination.path)
        } catch {
            if destination != source {
                try? FileManager.default.removeItem(at: destination.appendingPathExtension("txt"))
                try? PendingRecordings.remove(destination)
            }
            throw error
        }
        return destination
    }

    public static func list(in directory: URL = defaultDirectory) -> [URL] { PendingRecordings.list(in: directory) }

    @discardableResult
    public static func prune(now: Date = Date(), excluding busy: Set<URL> = [], in directory: URL = defaultDirectory,
                             maxCount: Int = PendingRecordings.maxCount, maxAge: TimeInterval = PendingRecordings.maxAge,
                             maxBytes: Int = maxBytes) -> Int {
        _ = PendingRecordings.prune(now: now, excluding: busy, in: directory)
        let fm = FileManager.default
        var removed = 0, count = 0, bytes = 0
        for url in list(in: directory).reversed() {
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            let created = attributes?[.creationDate] as? Date ?? .distantPast
            let size = [url, url.appendingPathExtension("lang"), url.appendingPathExtension("txt")].reduce(0) {
                $0 + ((try? fm.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.intValue ?? 0)
            }
            count += 1; bytes += size
            if !busy.contains(url.standardizedFileURL),
               count > maxCount || bytes > maxBytes || now.timeIntervalSince(created) > maxAge {
                if (try? PendingRecordings.remove(url)) != nil { removed += 1 }
            }
        }
        for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "txt" && !fm.fileExists(atPath: url.deletingPathExtension().path) {
            try? fm.removeItem(at: url)
        }
        return removed
    }
}
