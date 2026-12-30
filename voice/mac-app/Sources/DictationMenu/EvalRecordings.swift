import Foundation

/// Keeps the most recent recordings on this Mac so recognition engines can be
/// compared on the user's real voice. Local only: at most `maxCount` clips, none
/// older than `maxAge`; each clip sits next to a JSON with the recognised text.
/// Turn off with `defaults write org.kitestring.dictationmenu keepEvalRecordings -bool NO`.
enum EvalRecordings {
    static let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("sample-stack/dictate/data/eval-audio")
    static let maxCount = 50
    static let maxAge: TimeInterval = 7 * 24 * 3600

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "keepEvalRecordings") as? Bool ?? true
    }

    static func keep(_ audioURL: URL, text: String, id: String?, app: String?, duration: TimeInterval) {
        guard enabled else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let name = "\(stamp)-\(id ?? UUID().uuidString)"
        let wav = dir.appendingPathComponent(name + ".wav")
        guard (try? fm.copyItem(at: audioURL, to: wav)) != nil else { return }
        let meta: [String: Any] = ["id": id ?? NSNull(), "text": text, "app": app ?? NSNull(), "duration": duration,
                                   "at": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent(name + ".json"))
        }
        prune()
    }

    static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let wavs = files.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        let now = Date()
        for (i, url) in wavs.enumerated() {
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            if i >= maxCount || now.timeIntervalSince(created) > maxAge {
                do {
                    try fm.removeItem(at: url)
                    let meta = url.deletingPathExtension().appendingPathExtension("json")
                    if fm.fileExists(atPath: meta.path) { try fm.removeItem(at: meta) }
                } catch { log("evaluation retention cleanup failed") }
            }
        }
        // Metadata whose clip is gone (e.g. a clip deleted by hand or a half-failed cleanup).
        for meta in files where meta.pathExtension == "json" {
            let clip = meta.deletingPathExtension().appendingPathExtension("wav")
            if !fm.fileExists(atPath: clip.path) { try? fm.removeItem(at: meta) }
        }
    }
}

import AVFoundation
extension AVAudioFile {
    var duration: TimeInterval { Double(length) / fileFormat.sampleRate }
}
