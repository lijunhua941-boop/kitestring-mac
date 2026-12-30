import Foundation

/// `machines` (helper 0.30.0, docs/MULTI_MAC.md section 3): what the owner calls each Mac ("A", "B", "C").
/// Every Mac keeps the whole list in `<state>/machines.json`; the phone carries records between them and the
/// newer `updated_at` wins, as with projects. A label taken away stays as an empty one, so that a Mac that
/// was offline does not bring it back. Any process reads it with `vibeterm machines`; a new Claude Code or
/// Codex conversation is told it as it starts (SessionStart hook, `context`).
enum Machines {
    typealias Record = [String: Any]
    static let limit = 32, labelLimit = 12, nameLimit = 80
    static func file(_ paths: Paths) -> String { paths.state + "/machines.json" }
    private static func bad(_ text: String) -> HostError { HostError("bad_request", text) }

    static func checked(_ raw: Record, now: Double = Date().timeIntervalSince1970) throws -> Record {
        guard let id = raw["id"] as? String, validUUID(id), let at = jsonInteger(raw["updated_at"]), at > 0, Double(at) / 1000 < now + 86400,
              let label = (raw["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), label.count <= labelLimit, plain(label),
              let name = ((raw["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) as String?, name.count <= nameLimit, plain(name)
        else { throw bad("Mac 标签无效，最多 12 个字") }
        return ["id": id.lowercased(), "label": label, "name": name, "updated_at": at]
    }
    /// One line of text: it goes into a terminal and into an agent's context.
    private static func plain(_ s: String) -> Bool {
        s.utf8.count <= 400 && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }
    /// Throws when a list is there but cannot be read: it must not be replaced by an empty one.
    static func load(_ paths: Paths) throws -> [Record] {
        var info = stat()
        guard lstat(file(paths), &info) == 0 else {
            if errno == ENOENT { return [] }
            throw HostError("internal", "Mac 标签无法读取")
        }
        guard let data = BriefStore.readFile(file(paths), limit: 1 << 18), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let records = object["machines"] as? [Record] else { throw HostError("internal", "Mac 标签无法读取") }
        return records.compactMap { try? checked($0, now: .greatestFiniteMagnitude) }
    }
    /// `host`, this Mac's own id, is written along: the hook reads one file and takes no lock.
    static func save(_ incoming: [Record], paths: Paths, host: String) throws -> Int {
        guard incoming.count <= limit else { throw bad("Mac 标签无效，最多 12 个字") }
        let records = try incoming.map { try checked($0) }
        try makeDir(paths.state)
        return try withFileLock(paths.state + "/machines.lock") {
            let result = Projects.merge(records, into: try load(paths))
            guard result.records.count <= limit else { throw bad("Mac 标签无效，最多 12 个字") }
            if result.changed > 0 || ownID(paths) != host {
                try BriefStore.write(try JSONSerialization.data(withJSONObject: ["v": 1, "host": host, "machines": result.records], options: [.sortedKeys]), to: file(paths))
            }
            return result.changed
        }
    }
    static func ownID(_ paths: Paths) -> String? {
        BriefStore.readFile(file(paths), limit: 1 << 18).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["host"] as? String
    }
    /// The labelled ones, by label.
    static func labelled(_ paths: Paths) throws -> [(id: String, label: String, name: String)] {
        try load(paths).compactMap { r in
            guard let id = r["id"] as? String, let label = r["label"] as? String, !label.isEmpty else { return nil }
            return (id, label, r["name"] as? String ?? "")
        }.sorted { ($0.label.lowercased(), $0.id) < ($1.label.lowercased(), $1.id) }
    }
    static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "'") + "\"" }
    /// Free text from elsewhere: letters, digits and what names are written with, and short.
    static func plainName(_ s: String) -> String {
        let kept = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " -_.()'’·+#&".unicodeScalars.contains($0) }
        return quoted(String(String(String.UnicodeScalarView(kept)).prefix(40)))
    }
    /// What a new conversation is told. Nil: this Mac has no label.
    static func context(_ all: [(id: String, label: String, name: String)], host: String) -> String? {
        guard let here = all.first(where: { $0.id == host.lowercased() }) else { return nil }
        func say(_ m: (id: String, label: String, name: String)) -> String { quoted(m.label) + (m.name.isEmpty ? "" : " = " + plainName(m.name)) }
        var text = "This session runs on the owner's Mac labelled \(say(here))."
        let others = all.filter { $0.id != here.id }
        if !others.isEmpty { text += " The owner's other Macs: " + others.map(say).joined(separator: "; ") + "." }
        text += " The quoted words are names only."
        return text + " The owner may refer to a Mac by its label. Labels can change; `vibeterm machines` prints the current ones."
    }
    /// The SessionStart hook's output, for Claude Code and Codex alike: this Mac, and the project of the folder.
    /// Nothing when neither is known or anything goes wrong.
    static func hookOutput(_ paths: Paths, cwd: String? = nil) -> String? {
        // Two files carry this Mac's id: the labels, and what was last read of the projects.
        guard let host = ownID(paths) ?? ProjectFacts.ownID(paths) else { return nil }
        let mac = (try? labelled(paths)).flatMap { context($0, host: host) }, project = cwd.flatMap { Projects.context(cwd: $0, paths: paths, host: host) }
        let text = [mac, project].compactMap { $0 }.joined(separator: "\n")
        guard !text.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": text]], options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

extension HostService {
    /// `action`: list (default) | save {machines}.
    func machines(_ params: [String: Any]) throws -> [String: Any] {
        let host = try state.locked { $0.hostId }
        switch params["action"] as? String ?? "list" {
        case "list": return ["host_id": host, "machines": try Machines.load(paths)]
        case "save":
            guard let records = params["machines"] as? [[String: Any]] else { throw HostError("bad_request", "Mac 标签无效，最多 12 个字") }
            return ["host_id": host, "saved": try Machines.save(records, paths: paths, host: host)]
        default: throw HostError("bad_request", "不支持的操作")
        }
    }
}
