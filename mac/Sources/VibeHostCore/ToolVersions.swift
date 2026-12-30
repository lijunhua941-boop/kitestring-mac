import Darwin
import Foundation

/// What the owner's toolbox (`kite versions`, tools/README.md) last found on each Mac, as `projects` hands it to the
/// phone (helper 0.34.0, `tools`): coding tools first, then the owner's other tools. The Mac the versions are managed
/// from asks about once an hour and gives every Mac the same file. Without that toolbox there is none, and no `tools`.
public enum ToolVersions {
    static let states = ["missing", "changed", "behind", "unknown", "builds", "ahead", "ok", "none"]
    static let most = 1 << 18
    static func file(_ home: String) -> String { home + "/.local/state/kite-tools/components.json" }
    static func privateFile(_ path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(),
              s.st_mode & 0o077 == 0, s.st_size > 0, s.st_size < most,
              let bytes = try? handle.read(upToCount: most), bytes.count == s.st_size else { return nil }
        return bytes
    }

    /// A cached "ok" belongs to one particular reference and set of tools.
    private static func matches(_ raw: [String: Any], coverage: [String: Set<String>], home: String) -> Bool {
        guard let build = raw["build"] as? String, !build.isEmpty,
              let data = privateFile(home + "/.local/share/kite-toolbox/current/release.json"),
              let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              release["id"] as? String == build, let list = release["components"] as? [[String: Any]] else { return false }
        let listed = Set(list.compactMap { $0["id"] as? String })
        guard listed.count == list.count, Set(coverage.keys) == listed.union(["toolbox", "machines"]),
              let hosts = coverage["machines"], hosts.count == 3, coverage["toolbox"] == hosts else { return false }
        for item in list {
            guard let id = item["id"] as? String else { return false }
            let expected = (item["only"] as? String).map { Set($0.map(String.init)) } ?? hosts
            if expected.isEmpty || coverage[id] != expected { return false }
        }
        return true
    }

    static func exists(_ home: String) -> Bool {
        var info = stat()
        return lstat(file(home), &info) == 0 || errno != ENOENT
    }

    public static func reportFile(_ path: String, home: String) -> [String: Any]? {
        privateFile(path).flatMap { checked($0, home: home) }
    }

    static func read(_ home: String) -> [String: Any]? {
        guard let report = reportFile(file(home), home: home), let stamp = report["at"] as? String,
              let at = ISO8601DateFormatter().date(from: stamp), let rows = report["rows"] else { return nil }
        // The phone only gets comparison results, never the reference ID or file names.
        return ["at": Int(at.timeIntervalSince1970), "rows": rows, "verified": report["verified"] as? Bool == true,
                "reference_matched": report["reference_matched"] as? Bool == true]
    }

    /// Both the Mac window and the phone use the same comparisons, including older reports
    /// which called "all newer than the list" a match. Only pass known, bounded fields.
    public static func checked(_ data: Data, home: String) -> [String: Any]? {
        guard data.count < most, let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              raw["schema"] as? String == "kite.components/1", let stamp = raw["at"] as? String, stamp.count <= 48,
              let at = ISO8601DateFormatter().date(from: stamp), at.timeIntervalSince1970 > 0,
              let all = raw["rows"] as? [[String: Any]], (1...60).contains(all.count) else { return nil }
        func word(_ value: Any?, _ length: Int) -> String? {
            guard let s = value as? String, !s.isEmpty, s.count <= length, s.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return s
        }
        func state(_ value: Any?) -> String { (value as? String).flatMap { states.contains($0) ? $0 : nil } ?? "unknown" }
        let missing = raw["unreachable"] as? [String]
        var complete = missing?.isEmpty == true
        var seen: Set<String> = [], rows: [[String: Any]] = []
        var coverage: [String: Set<String>] = [:], hosts: Set<String> = []
        for r in all {
            guard let id = word(r["id"], 40), let name = word(r["name"], 60),
                  let on = r["on"] as? [String: [String: Any]], (1...8).contains(on.count) else { complete = false; continue }
            guard seen.insert(id).inserted else { return nil }
            if hosts.isEmpty { hosts = Set(on.keys) }
            if Set(on.keys) != hosts { complete = false }
            var out: [String: Any] = ["id": id, "name": name]
            var cells: [String: [String: Any]] = [:]
            for key in ["version", "build", "kind"] where r[key] != nil {
                if let value = word(r[key], 80) { out[key] = value } else { complete = false }
            }
            for (mac, c) in on {
                guard let mac = word(mac, 12) else { complete = false; continue }
                var cell: [String: Any] = ["state": state(c["state"])]
                for key in ["version", "build"] where c[key] != nil {
                    if let value = word(c[key], 80) { cell[key] = value } else { cell["state"] = "unknown" }
                }
                cells[mac] = cell
            }
            guard !cells.isEmpty else { complete = false; continue }
            coverage[id] = Set(cells.keys.filter { cells[$0]?["state"] as? String != "none" })
            let statuses = Set(cells.values.compactMap { $0["state"] as? String })
            var overall = state(r["state"])
            if overall == "ok" || overall == "none" { overall = states.first(where: statuses.contains) ?? "unknown" }
            if overall == "none" || statuses.contains("unknown") || overall == "unknown" { complete = false }
            out["on"] = cells
            out["state"] = overall
            rows.append(out)
        }
        guard !rows.isEmpty else { return nil }
        let odd = rows.contains { $0["state"] as? String != "ok" }
        let claimed = raw["state"] as? String
        let consistent = claimed == "ok" || (claimed == "attention" && odd)
        let result = complete && consistent ? (odd ? "attention" : "ok") : "unknown"
        // One unreachable Mac leaves the report incomplete, but does not invalidate
        // a difference already measured on another Mac against the same reference.
        let reference = rows.count == all.count && matches(raw, coverage: coverage, home: home)
        return ["schema":"kite.components/1", "at":stamp, "state":result, "rows":rows,
                "verified":result != "unknown" && reference, "reference_matched":reference,
                "unreachable": (missing ?? []).filter { hosts.contains($0) && word($0, 12) != nil }.prefix(8).map { $0 }]
    }
}
