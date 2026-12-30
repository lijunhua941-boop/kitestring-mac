import Darwin
import Foundation

/// MiniMax Code's record (measured with 0.9.2):
/// `<data>/v2/sessions/YYYY/MM/DD/<time>-session_<base64 of the id>/messages.jsonl`, append-only,
/// one finished message per line. The id is `mvs_` and 32 hexadecimal digits.
extension Transcript {
    /// The user's own words: the record says where they stand after what the program put in front.
    static func minimaxUserText(_ message: [String: Any]) -> String {
        let text = partsText(message["content"])
        if let range = message["canonicalTextRange"] as? [String: Any], let start = jsonInteger(range["startOffset"]),
           let end = jsonInteger(range["endOffset"]), start >= 0, start < end, end <= text.utf16.count {
            let units = text.utf16
            let from = units.index(units.startIndex, offsetBy: start), to = units.index(units.startIndex, offsetBy: end)
            if let own = String(units[from..<to]) { return own }
        }
        // An answered question has no such range: the program's own form comes first, then "Q: … A: …".
        return removing("questionnaire-response", in: removing("system-reminder", in: text))
    }
    /// `run_code` wraps each tool's answer in one JSON line: its output is what matters.
    static func minimaxResult(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.hasPrefix("{\"status\""), line.utf8.count <= 1_000_000,
                  let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let output = object["output"] as? String else { return String(line) }
            return output
        }.joined(separator: "\n")
    }
    static func parseMiniMax(_ lines: [TranscriptLine], detail: Bool = false) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = []
        for line in lines {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any],
                  let message = d["message"] as? [String: Any] else { continue }
            let time = milliseconds(message["timestamp"])
            switch message["role"] as? String {
            case "user":
                let text = clip(minimaxUserText(message))
                if !text.isEmpty { out.append(TranscriptMessage(role: "user", text: text, time: time, id: "\(line.offset)-0")) }
            case "assistant":
                for (index, block) in (message["content"] as? [[String: Any]] ?? []).prefix(200).enumerated() {
                    let id = "\(line.offset)-\(index)"
                    switch block["type"] as? String {
                    case "text":
                        let text = clip(block["text"] as? String ?? "")
                        if !text.isEmpty { out.append(TranscriptMessage(role: "assistant", text: text, time: time, id: id)) }
                    case "thinking":
                        guard detail, let text = string(block["thinking"]) else { continue }
                        out.append(TranscriptMessage(role: "thinking", text: clipDetail(text, maxThinking), time: time, id: id))
                    case "toolCall":
                        guard let name = block["name"] as? String else { continue }
                        let args = block["arguments"] as? [String: Any] ?? [:], call = block["id"] as? String
                        if name == "ask_user" {
                            let questions = (args["steps"] as? [[String: Any]] ?? []).map { step in
                                step.merging(["multiSelect": (step["type"] as? String)?.contains("multi") == true]) { $1 }
                            }
                            out.append(agentQuestion(questions, tool: name, call: call, detail: detail, time: time, id: id, who: "MiniMax"))
                        } else {
                            out.append(agentCall(name, args, call: call, detail: detail, time: time, id: id))
                        }
                    default: continue
                    }
                }
                if message["stopReason"] as? String == "error", let text = string(message["errorMessage"]) {
                    let shown = oneLine(text, 300)
                    out.append(TranscriptMessage(role: "note", text: say("这一轮出错了：\(shown)", "This turn failed: \(shown)", "Este turno falló: \(shown)"), time: time, id: "\(line.offset)-e"))
                }
            case "toolResult":
                guard detail, let call = ident(message["toolCallId"] as? String, 200) else { continue }
                var m = TranscriptMessage(role: "result", text: clipDetail(minimaxResult(partsText(message["content"]))), time: time, id: "\(line.offset)-0")
                m.call = call
                if message["isError"] as? Bool == true { m.error = true }
                out.append(m)
            default: continue
            }
        }
        return out
    }
}

enum MiniMaxFiles {
    static func validID(_ id: String) -> Bool { id.range(of: #"\Amvs_[0-9a-f]{32}\z"#, options: .regularExpression) != nil }
    static func conversation(path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 2, parts.last == "messages.jsonl", let mark = parts[parts.count - 2].range(of: "-session_"),
              let data = Data(base64Encoded: String(parts[parts.count - 2][mark.upperBound...])),
              let id = String(data: data, encoding: .utf8), validID(id) else { return nil }
        return id
    }
    /// Newest day first; a year of days at most.
    static func locate(_ id: String, config: String) -> String? {
        guard validID(id) else { return nil }
        let suffix = "-session_" + Data(id.utf8).base64EncodedString(), root = config + "/v2/sessions"
        func newest(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >).map { path + "/" + $0 }
        }
        var days = 0
        for year in newest(root) { for month in newest(year) { for day in newest(month) {
            days += 1
            guard days <= 366 else { return nil }
            if let found = newest(day).first(where: { $0.hasSuffix(suffix) }) { return found + "/messages.jsonl" }
        } } }
        return nil
    }
    /// The data folder of a running program: its database stays open.
    static func dataFolder(_ path: String) -> String? {
        path.range(of: "/v2/sqlite/").map { String(path[..<$0.lowerBound]) }
    }
    /// A log the process keeps open in some conversations: `<data>/v2/observability/logs/sessions/<id>/….log` names the
    /// data folder, and the conversation it began with (a later one only shows in the hooks).
    static func opened(_ path: String) -> (config: String, conversation: String)? {
        guard let mark = path.range(of: "/v2/observability/logs/sessions/") else { return nil }
        let id = String(path[mark.upperBound...].prefix { $0 != "/" })
        return validID(id) ? (String(path[..<mark.lowerBound]), id) : nil
    }
}
