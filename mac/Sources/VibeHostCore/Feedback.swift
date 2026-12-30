import Darwin
import Foundation

/// Feedback the phone sends to its own Mac (0.10.7+, feature "feedback"): what the user wrote,
/// the App's versions and, if they chose, its diagnostic journal (event codes and timings only).
/// One private file each under the state directory, read with `vibeterm feedback` or by the
/// user's agents; nothing leaves the Mac.
enum FeedbackStore {
    static let categories: Set<String> = ["bug", "idea", "other"]
    static let maxText = 5000
    static let maxEvents = 500
    static let keep = 200
    static let contextKeys: Set<String> = ["app_version", "build", "os", "device", "helper", "locale", "screen"]
    static func root(_ paths: Paths) -> String { paths.state + "/feedback" }

    /// A code as the App writes it ([a-z0-9_.:-], at most 60): anything else is not a code.
    static func validCode(_ value: Any?) -> String? {
        guard let s = value as? String, (1...60).contains(s.utf8.count),
              s.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || "_.:-".unicodeScalars.contains($0) }) else { return nil }
        return s
    }

    static func save(_ params: [String: Any], paths: Paths, now: Date = Date()) throws -> [String: Any] {
        let category = params["category"] as? String ?? "other"
        guard categories.contains(category) else { throw HostError("bad_request", "category 只能是 bug、idea 或 other") }
        guard let text = params["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HostError("bad_request", "缺少反馈内容")
        }
        guard text.count <= maxText else { throw HostError("bad_request", "反馈内容超过 \(maxText) 字") }
        var record: [String: Any] = ["v": 1, "category": category, "text": text, "received": ISO8601DateFormatter().string(from: now),
                                     "helper": helperVersion]
        if let raw = params["context"] {
            guard let context = raw as? [String: Any] else { throw HostError("bad_request", "context 须为对象") }
            var kept: [String: String] = [:]
            for (key, value) in context where contextKeys.contains(key) {
                guard let s = value as? String, s.count <= 80 else { throw HostError("bad_request", "context.\(key) 须为 80 字以内的字符串") }
                kept[key] = s
            }
            record["context"] = kept
        }
        if let raw = params["session"] {
            guard let id = raw as? String, validUUID(id) else { throw HostError("bad_request", "session 须为会话 UUID") }
            record["session"] = id.lowercased()
        }
        if let raw = params["events"] {
            guard let events = raw as? [Any], events.count <= maxEvents else { throw HostError("bad_request", "events 须为不超过 \(maxEvents) 条的数组") }
            record["events"] = try events.map { item -> [String: Any] in
                guard let e = item as? [String: Any], let t = jsonInteger(e["t"]), let kind = validCode(e["kind"]), let code = validCode(e["code"]) else {
                    throw HostError("bad_request", "events 每条须有 t、kind、code")
                }
                var out: [String: Any] = ["t": t, "kind": kind, "code": code]
                if e["ms"] != nil {
                    guard let ms = jsonInteger(e["ms"]), ms >= 0 else { throw HostError("bad_request", "events.ms 须为非负整数") }
                    out["ms"] = ms
                }
                return out
            }
        }
        let dir = root(paths)
        try makeDir(paths.state); try makeDir(dir)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let id = formatter.string(from: now) + "-" + String(UUID().uuidString.lowercased().prefix(6))
        record["id"] = id
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let path = dir + "/" + id + ".json", tmp = path + ".tmp-\(getpid())"
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else { throw HostError("internal", "无法写入反馈") }
        guard rename(tmp, path) == 0 else { unlink(tmp); throw HostError("internal", "无法保存反馈") }
        prune(dir)
        return ["id": id]
    }

    /// The newest first.
    static func ids(_ paths: Paths) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root(paths))) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted(by: >)
    }
    static func load(_ paths: Paths, _ id: String) -> [String: Any]? {
        guard ids(paths).contains(id), let data = FileManager.default.contents(atPath: root(paths) + "/" + id + ".json") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    private static func prune(_ dir: String) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.sorted(by: >)
        for name in names.dropFirst(keep) { unlink(dir + "/" + name) }
    }
}

extension HostService {
    func feedbackCommand(_ args: [String]) throws -> Int32 {
        let l = HostLanguage.current
        switch args.count == 1 ? "list" : args[1] {
        case "list" where args.count <= 2:
            let ids = FeedbackStore.ids(paths)
            if ids.isEmpty {
                stdout(l.pick("还没有反馈（手机：设置 › 反馈与诊断 › 反馈问题或建议）",
                              "No feedback yet (on the phone: Settings › Feedback & diagnostics › Report a Problem or Suggest)",
                              "Aún no hay comentarios (en el teléfono: Ajustes › Comentarios y diagnóstico › Informar de un problema o sugerir)"))
                return 0
            }
            for id in ids.prefix(20) {
                guard let record = FeedbackStore.load(paths, id) else { continue }
                let words: String
                switch record["category"] as? String ?? "" {
                case "bug": words = l.pick("问题", "problem", "problema")
                case "idea": words = l.pick("建议", "idea", "idea")
                default: words = l.pick("其他", "other", "otro")
                }
                let line = (record["text"] as? String ?? "").split(separator: "\n").first.map { String($0.prefix(40)) } ?? ""
                let events = (record["events"] as? [Any])?.count ?? 0
                let attached = events == 0 ? ""
                    : l.pick("（附 \(events) 条诊断）",
                             events == 1 ? " (1 diagnostic event attached)" : " (\(events) diagnostic events attached)",
                             events == 1 ? " (1 evento de diagnóstico adjunto)" : " (\(events) eventos de diagnóstico adjuntos)")
                stdout("\(id)  \(words)  \(line)\(attached)")
            }
            let dir = FeedbackStore.root(paths)
            stdout(l.pick("目录：\(dir)；查看一条：vibeterm feedback show <编号>", "Folder: \(dir); to read one: vibeterm feedback show <ID>",
                          "Carpeta: \(dir); para ver uno: vibeterm feedback show <ID>"))
            return 0
        case "show" where args.count == 3:
            guard let record = FeedbackStore.load(paths, args[2]),
                  let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
                throw HostError("not_found", "没有这条反馈：\(args[2])", "host")
            }
            stdout(String(decoding: data, as: UTF8.self))
            return 0
        case "path" where args.count == 2:
            stdout(FeedbackStore.root(paths)); return 0
        default: throw HostError("bad_request", "用法：vibeterm feedback [list | show <编号> | path]")
        }
    }
}
