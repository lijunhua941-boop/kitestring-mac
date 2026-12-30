import Foundation

/// Local recovery store for dictations whose recognition failed (network/service errors).
/// Failed audio remains until explicit retry/cleanup. Successful audio moves to the
/// separately bounded RecordingHistory store; private user audio, directory mode 0700.
public enum PendingRecordings {
    public static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DictationMenu/Pending", isDirectory: true)
    public static let maxCount = 20
    public static let maxAge: TimeInterval = 7 * 24 * 3600

    /// Reserve the durable recording identity before opening the microphone. The recorder
    /// writes here directly; an app crash cannot strand its only copy in a temporary folder.
    public static func prepare(lang: String, translate: String? = nil, in directory: URL = defaultDirectory) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = directory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString + ".wav")
        try Data((lang + (translate.map { "\ntranslate=\($0)" } ?? "")).utf8)
            .write(to: destination.appendingPathExtension("lang"), options: .atomic)
        return destination
    }

    private struct PCMLayout {
        let fileBytes: Int
        let sizeOffset: Int
        let dataOffset: Int
        let declaredBytes: Int
        let declaredRIFF: Int
        var capturedBytes: Int { max(0, fileBytes - dataOffset) }
    }

    /// AVAudioFile WAV headers can contain 4 KB of JUNK/FLLR; never assume 44 bytes.
    /// This deliberately accepts only our own mono 16 kHz PCM16 format and bounded headers.
    private static func pcmLayout(_ file: URL) throws -> PCMLayout? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        let head = try handle.read(upToCount: 65_536) ?? Data()
        guard head.count >= 12, head.prefix(4) == Data("RIFF".utf8), head[8..<12] == Data("WAVE".utf8) else { return nil }
        func u16(_ at: Int) -> Int { Int(head[at]) | Int(head[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        var offset = 12, validFormat = false
        while offset + 8 <= head.count {
            let tag = head[offset..<(offset + 4)]
            let length = u32(offset + 4)
            if tag == Data("data".utf8) {
                guard validFormat else { return nil }
                return PCMLayout(fileBytes: bytes, sizeOffset: offset + 4, dataOffset: offset + 8,
                                 declaredBytes: length, declaredRIFF: u32(4))
            }
            guard length <= head.count - offset - 8 else { return nil }
            if tag == Data("fmt ".utf8), length >= 16 {
                let body = offset + 8
                validFormat = u16(body) == 1 && u16(body + 2) == 1 && u32(body + 4) == 16000
                    && u16(body + 12) == 2 && u16(body + 14) == 16
            }
            offset += 8 + length + length % 2
        }
        return nil
    }

    /// Repair only size fields after an interrupted AVAudioFile recording. Audio bytes
    /// remain untouched, including an incomplete last sample that cannot be decoded.
    public static func repairInterruptedWav(_ file: URL) throws {
        guard let layout = try pcmLayout(file) else { return } // unknown files stay intact
        // A finalized RIFF may have LIST/bext chunks after data. Never reinterpret
        // those metadata bytes as samples; recovery is only for an unfinished file.
        guard layout.declaredRIFF != layout.fileBytes - 8 else { return }
        let pcmBytes = layout.capturedBytes / 2 * 2
        guard layout.declaredBytes != pcmBytes || layout.declaredRIFF != layout.fileBytes - 8 else { return }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        func writeSize(_ size: Int, at offset: Int) throws {
            var value = UInt32(clamping: size).littleEndian
            try handle.seek(toOffset: UInt64(offset))
            try withUnsafeBytes(of: &value) { try handle.write(contentsOf: Data($0)) }
        }
        try writeSize(pcmBytes, at: layout.sizeOffset)
        // Commit RIFF last, so a failed repair can safely be retried.
        try writeSize(layout.fileBytes - 8, at: 4)
        try handle.synchronize()
    }

    /// Startup failures remove only a provably empty recording; unknown/corrupt files
    /// may still contain captured samples and must remain visible for recovery.
    @discardableResult
    public static func removeIfEmpty(_ file: URL) -> Bool {
        let fm = FileManager.default
        let missing = !fm.fileExists(atPath: file.path)
        let zero = ((try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue == 0)
        let noSamples = (try? pcmLayout(file))?.capturedBytes == 0
        guard missing || zero || noSamples else { return false }
        if !missing { try? fm.removeItem(at: file) }
        try? fm.removeItem(at: file.appendingPathExtension("lang"))
        return true
    }

    /// Copies `source` into the store. The language sidecar is written first so a half-failed
    /// save never leaves a wav that looks complete; on any failure nothing is left behind.
    /// `translate` ("en"/"es") is remembered so a retry inserts a translation again.
    /// Sidecar format: first line the language, then optional `translate=<code>` (older files have only the language).
    public static func save(_ source: URL, lang: String, translate: String? = nil, in directory: URL = defaultDirectory) throws -> URL {
        if source.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath() { return source }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent(UUID().uuidString + ".wav")
        let sidecar = destination.appendingPathExtension("lang")
        let temporary = destination.appendingPathExtension("tmp")
        do {
            try Data((lang + (translate.map { "\ntranslate=\($0)" } ?? "")).utf8).write(to: sidecar, options: .atomic)
            try fm.copyItem(at: source, to: temporary)
            try fm.moveItem(at: temporary, to: destination)
        } catch {
            for leftover in [temporary, destination, sidecar] { try? fm.removeItem(at: leftover) }
            throw error
        }
        return destination
    }

    private static func sidecarLines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url.appendingPathExtension("lang"), encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    public static func language(_ url: URL) -> String {
        sidecarLines(url).first.flatMap { $0.isEmpty || $0.contains("=") ? nil : $0 } ?? "zh"
    }

    /// The translation target the recording was made with, if any.
    public static func translateTarget(_ url: URL) -> String? {
        sidecarLines(url).first { $0.hasPrefix("translate=") }.map { String($0.dropFirst("translate=".count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Recordings, oldest first.
    public static func list(in directory: URL = defaultDirectory) -> [URL] {
        entries(in: directory).sorted { $0.created < $1.created }.map(\.url)
    }

    /// The most recent recording not currently being processed (retry picks this one).
    public static func newest(excluding busy: Set<URL> = [], in directory: URL = defaultDirectory) -> URL? {
        list(in: directory).last { !busy.contains($0.standardizedFileURL) }
    }

    public static func remove(_ url: URL) throws {
        let fm = FileManager.default
        try fm.removeItem(at: url)
        let metadata = url.appendingPathExtension("lang")
        if fm.fileExists(atPath: metadata.path) { try fm.removeItem(at: metadata) }
    }

    /// Deletes every recording except those in `busy`; returns how many were removed.
    @discardableResult
    public static func removeAll(excluding busy: Set<URL> = [], in directory: URL = defaultDirectory) -> Int {
        var removed = 0
        for url in list(in: directory) where !busy.contains(url.standardizedFileURL) {
            if (try? remove(url)) != nil { removed += 1 }
        }
        return removed
    }

    /// Which files to drop: beyond the newest `maxCount`, or older than `maxAge`.
    public static func expired(_ items: [(url: URL, created: Date)], now: Date,
                               maxCount: Int = maxCount, maxAge: TimeInterval = maxAge) -> [URL] {
        items.sorted { $0.created > $1.created }.enumerated()
            .filter { $0.offset >= maxCount || now.timeIntervalSince($0.element.created) > maxAge }
            .map(\.element.url)
    }

    /// Removes leftovers of interrupted saves, without expiring failed recordings
    /// (`.tmp` files, `.lang` sidecars without audio). Returns how many recordings were removed.
    @discardableResult
    public static func prune(now: Date = Date(), excluding busy: Set<URL> = [], in directory: URL = defaultDirectory) -> Int {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files {
            switch url.pathExtension {
            case "tmp":
                try? fm.removeItem(at: url)
            case "lang" where !fm.fileExists(atPath: url.deletingPathExtension().path):
                // The WAV does not exist yet, so resolve its existing parent rather
                // than the missing file (Foundation otherwise preserves /private aliases).
                let audio = url.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(url.deletingPathExtension().lastPathComponent)
                guard !busy.contains(audio) else { continue }
                // A sidecar written moments ago may belong to a save in progress.
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                if now.timeIntervalSince(created) > 60 { try? fm.removeItem(at: url) }
            default: break
            }
        }
        return 0
    }

    private static func entries(in directory: URL) -> [(url: URL, created: Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "wav" }.map {
            ($0.resolvingSymlinksInPath(), (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }
    }
}
