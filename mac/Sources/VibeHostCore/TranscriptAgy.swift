import Foundation

/// Google Antigravity CLI (`agy`, helper 0.18.0). One JSON "step" per line, append-only, in
/// `brain/<conversation>/.system_generated/logs/transcript_full.jsonl` (`TranscriptLocation`).
///
/// The shape (agy 1.1–1.5, from real captures published by open-source integrations, MIT:
/// entireio/cli `agent/antigravity/testdata`, autonomous-ai/openharness `engines/agy`):
///
///     USER_INPUT        source USER_EXPLICIT; content wraps the prompt in <USER_REQUEST>…
///     PLANNER_RESPONSE  the model: `thinking`, `content` (its text), `tool_calls: [{name, args}]`
///     <RESULT>          one step per call, in call order; its type is the tool's own step type
///                       (RUN_COMMAND, LIST_DIRECTORY, ASK_QUESTION…) or ERROR_MESSAGE
///     CHECKPOINT        `{{ CHECKPOINT N }}`; 0 is written into every conversation near its start,
///                       a higher N is a compaction
///     CONVERSATION_HISTORY / SYSTEM_MESSAGE  agy's own context records (subagent reports)
///
/// Results carry no call id, so they are paired with the calls by position. The compact file
/// re-quotes argument values (`"\"pwd\""`); both spellings are read.
extension Transcript {
    /// Step types that are never a tool's result.
    static let agyNonResults: Set<String> = ["USER_INPUT", "PLANNER_RESPONSE", "CHECKPOINT", "CONVERSATION_HISTORY", "SYSTEM_MESSAGE", "EPHEMERAL_MESSAGE"]

    /// The prompt the user typed: inside `<USER_REQUEST>`, else the content without agy's
    /// metadata blocks. nil when nothing is left.
    static func agyUserText(_ content: String) -> String? {
        var body = content
        if let open = content.range(of: "<USER_REQUEST>"), let close = content.range(of: "</USER_REQUEST>", range: open.upperBound..<content.endIndex) {
            body = String(content[open.upperBound..<close.lowerBound])
        } else {
            for tag in ["ADDITIONAL_METADATA", "USER_SETTINGS_CHANGE"] {
                while let open = body.range(of: "<\(tag)>"), let close = body.range(of: "</\(tag)>", range: open.upperBound..<body.endIndex) {
                    body.removeSubrange(open.lowerBound..<close.upperBound)
                }
            }
        }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// An argument value as the tool got it: the compact file's `"\"pwd\""` is `pwd`.
    static func agyValue(_ value: Any?) -> Any? {
        guard let s = value as? String, s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2, s.utf8.count <= 1_000_000,
              let decoded = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed) as? String else { return value }
        return decoded
    }
    static func agyArgs(_ raw: Any?) -> [String: Any] {
        var object = raw as? [String: Any]
        if object == nil, let s = raw as? String, s.utf8.count <= 1_000_000 {
            object = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
        }
        return (object ?? [:]).mapValues { agyValue($0) ?? NSNull() }
    }

    /// The tool names agy's model calls (from real sessions), shown the way Claude Code's are.
    static let agyToolNames: [String: String] = [
        "run_command": "Bash", "view_file": "Read", "view_file_outline": "Read", "list_dir": "ListDir",
        "grep_search": "Grep", "codebase_search": "Grep", "find_by_name": "Glob", "search_web": "WebSearch",
        "read_url_content": "WebFetch", "write_to_file": "Write", "replace_file_content": "Edit",
        "multi_replace_file_content": "Edit", "edit_file": "Edit", "invoke_subagent": "Task",
        "manage_subagents": "Task", "send_message": "SendMessage", "schedule": "Schedule",
        "browser_subagent": "Browser", "open_browser_url": "Browser", "generate_image": "Image",
    ]
    /// The argument that says what the call does, per tool; `toolAction` ("Listing the scratch
    /// directory", agy's own one-line description) when none is known.
    static let agySummaryKeys = ["CommandLine", "AbsolutePath", "TargetFile", "FilePath", "DirectoryPath", "Query", "Pattern",
                                 "SearchPath", "Url", "query", "url", "Prompt", "prompt"]
    static func agySummary(_ name: String, _ args: [String: Any]) -> String {
        let shown = agyToolNames[name] ?? name
        for key in agySummaryKeys {
            if let value = args[key] as? String, !value.isEmpty { return "\(shown)：\(oneLine(value))" }
        }
        if let action = args["toolAction"] as? String, !action.isEmpty { return "\(shown)：\(oneLine(action))" }
        return shown
    }
    /// The files a call read or wrote, as the model named them.
    static func agyFiles(_ name: String, _ args: [String: Any]) -> [String]? {
        guard ["view_file", "view_file_outline", "write_to_file", "replace_file_content", "multi_replace_file_content", "edit_file"].contains(name) else { return nil }
        return boundedFiles(["AbsolutePath", "TargetFile", "FilePath"].map { args[$0] })
    }
    /// `ask_question`'s `questions: [{question, options: [String], is_multi_select}]`, in the
    /// structure Claude's AskUserQuestion entries have (`question`, `options: [{label}]`, `multiSelect`).
    static func agyQuestions(_ raw: Any?) -> [[String: Any]] {
        let list = (raw as? [[String: Any]] ?? []).map { q -> [String: Any] in
            var out: [String: Any] = ["question": string(q["question"]) ?? ""]
            if q["is_multi_select"] as? Bool == true { out["multiSelect"] = true }
            out["options"] = (q["options"] as? [Any] ?? []).compactMap { option -> [String: Any]? in
                if let label = option as? String { return ["label": label] }
                if let object = option as? [String: Any], let label = string(object["label"]) { return ["label": label] }
                return nil
            }
            return out
        }
        return boundedQuestions(list)
    }
    /// A result step's text without the "Created At: … / Completed At: …" lines agy opens it with.
    static func agyResultText(_ content: String) -> String {
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        while let first = lines.first, first.hasPrefix("Created At:") || first.hasPrefix("Completed At:") { lines.removeFirst() }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// How far before a read agy's lines are looked at to pair its first results (0.18.1).
    static let agyLookback = 256 * 1024

    /// `from` (0.18.1): lines before this offset only pair results (their own entries are left out).
    static func parseAgy(_ lines: [TranscriptLine], detail: Bool = false, from: Int = 0) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = []
        // Calls still waiting for their result step, oldest first (their synthetic call ids).
        var pending: [String] = []
        for line in lines {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any],
                  let type = d["type"] as? String else { continue }
            let time = ident(d["created_at"] as? String, 64)
            let content = d["content"] as? String ?? ""
            // Fixed block slots, the same with and without `detail`: 0 thinking or the step's own
            // entry, 1 the model's text, 2… its calls.
            func slot(_ n: Int) -> String { "\(line.offset)-\(n)" }
            switch type {
            case "USER_INPUT":
                pending.removeAll()
                guard d["source"] as? String != "SYSTEM", let text = agyUserText(content) else { continue }
                out.append(TranscriptMessage(role: "user", text: clip(text), time: time, id: slot(0)))
            case "PLANNER_RESPONSE":
                if detail, let thinking = (d["thinking"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !thinking.isEmpty {
                    out.append(TranscriptMessage(role: "thinking", text: clipDetail(thinking, maxThinking), time: time, id: slot(0)))
                }
                let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { out.append(TranscriptMessage(role: "assistant", text: clip(text), time: time, id: slot(1))) }
                pending.removeAll()
                for (index, raw) in (d["tool_calls"] as? [[String: Any]] ?? []).prefix(200).enumerated() {
                    guard let rawName = raw["name"] as? String else { continue }
                    let name = ident(rawName, 100) ?? "tool"
                    let args = agyArgs(raw["args"])
                    let id = slot(2 + index)
                    let call = "agy-" + id
                    pending.append(call)
                    if name == "ask_question" {
                        var m = TranscriptMessage(role: "question", text: say("Antigravity 提出了问题", "Antigravity asked a question", "Antigravity hizo una pregunta"), time: time, id: id)
                        m.questions = agyQuestions(args["questions"])
                        let heads = (m.questions ?? []).compactMap { string($0["question"]) }
                        if !heads.isEmpty { m.text = heads.map { oneLine($0, 200) }.joined(separator: "\n") }
                        if detail { m.tool = name; m.call = call }
                        // Without `detail` a question still shows as what was asked.
                        out.append(m); continue
                    }
                    var m = TranscriptMessage(role: "tool", text: agySummary(name, args), time: time, id: id)
                    if detail {
                        m.tool = name; m.call = call; m.files = agyFiles(name, args)
                        var shown = args; shown.removeValue(forKey: "toolAction"); shown.removeValue(forKey: "toolSummary")
                        if let data = try? JSONSerialization.data(withJSONObject: shown, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) {
                            m.detail = clipDetail(String(decoding: data, as: UTF8.self), 2_000)
                        }
                    }
                    out.append(m)
                }
            case "CHECKPOINT":
                // `{{ CHECKPOINT 0 }}` opens every conversation; a later one is a compaction.
                if let r = content.range(of: #"\{\{ CHECKPOINT (\d+) \}\}"#, options: .regularExpression),
                   let n = Int(content[r].filter(\.isNumber)), n > 0 {
                    out.append(TranscriptMessage(role: "note", text: compacted, time: time, id: slot(0)))
                }
            case _ where agyNonResults.contains(type):
                continue
            default:
                // A tool's result: it answers the oldest call still open (a RUNNING status means
                // the work continues in the background; the file is never rewritten, so it closes the call).
                let call = pending.isEmpty ? nil : pending.removeFirst()
                guard detail, let call else { continue }
                var m = TranscriptMessage(role: "result", text: clipDetail(agyResultText(content)), time: time, id: slot(0))
                m.call = call
                if type == "ERROR_MESSAGE" || d["status"] as? String == "ERROR" { m.error = true }
                out.append(m)
            }
        }
        guard from > 0 else { return out }
        return out.filter { m in (m.id?.split(separator: "-").first.flatMap { Int($0) } ?? from) >= from }
    }

    /// The parser for a transcript of `agent` (an unknown one has no messages: never read as another agent's).
    static func parse(agent: String, lines: [TranscriptLine], detail: Bool = false) -> [TranscriptMessage] {
        switch agent {
        case "codex": return parseCodex(lines, detail: detail)
        case "agy": return parseAgy(lines, detail: detail)
        case "kimi": return parseKimi(lines, detail: detail)
        case "minimax": return parseMiniMax(lines, detail: detail)
        case "claude": return parseClaude(lines, detail: detail)
        default: return []
        }
    }
}
