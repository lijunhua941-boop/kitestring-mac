import Darwin
import Foundation

/// Kimi Code's record (measured with 2.11.0, protocol 1.5):
/// `<home>/sessions/<folder>/session_<uuid>/agents/main/wire.jsonl`, append-only, written live.
/// `<session>/presence/<pid>-<uuid>.json` names the process that has the conversation open.
extension Transcript {
    static func milliseconds(_ value: Any?) -> String? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue > 0, n.doubleValue < 1e14 else { return nil }
        return Date(timeIntervalSince1970: n.doubleValue / 1000).ISO8601Format()
    }
    /// The text of a list of `{type: text, text}` parts; a picture is named.
    static func partsText(_ raw: Any?) -> String {
        if let text = raw as? String { return text }
        return (raw as? [[String: Any]] ?? []).compactMap { part -> String? in
            if let text = part["text"] as? String { return text }
            return (part["type"] as? String)?.lowercased().contains("image") == true ? say("[图片]", "[Image]", "[Imagen]") : nil
        }.joined(separator: "\n")
    }
    /// One tool call of Kimi Code or MiniMax Code, with what it was given.
    static func agentCall(_ rawName: String, _ args: [String: Any], call: String?, detail: Bool, time: String?, id: String) -> TranscriptMessage {
        let name = ident(rawName, 100) ?? "tool"
        var summary = name
        for key in ["command", "path", "file_path", "pattern", "query", "url", "description", "prompt", "name"] {
            if let value = string(args[key]) { summary = "\(name)：\(oneLine(value))"; break }
        }
        var m = TranscriptMessage(role: "tool", text: summary, time: time, id: id)
        guard detail else { return m }
        m.tool = name; m.call = ident(call, 200)
        if ["read", "write", "edit", "readmediafile"].contains(name.lowercased()) { m.files = boundedFiles([args["path"], args["file_path"]]) }
        if let code = string(args["code"]) { m.detail = clipDetail(code, 2_000) }
        else if !args.isEmpty, let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) {
            m.detail = clipDetail(String(decoding: data, as: UTF8.self), 2_000)
        }
        return m
    }
    static func agentQuestion(_ questions: [[String: Any]], tool: String, call: String?, detail: Bool, time: String?, id: String, who: String) -> TranscriptMessage {
        var m = TranscriptMessage(role: "question", text: say("\(who) 提出了问题", "\(who) asked a question", "\(who) hizo una pregunta"), time: time, id: id)
        let list = boundedQuestions(questions)
        m.questions = list
        let heads = list.compactMap { string($0["question"]) }
        if !heads.isEmpty { m.text = heads.map { oneLine($0, 200) }.joined(separator: "\n") }
        if detail { m.tool = tool; m.call = ident(call, 200) }
        return m
    }

    static func parseKimi(_ lines: [TranscriptLine], detail: Bool = false) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = []
        for line in lines {
            // Most of the file is state the phone does not show (tool lists, snapshots): not decoded.
            guard line.text.contains("\"context.") || line.text.contains("\"turn.ended\""),
                  let d = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any],
                  (d["agentId"] as? String ?? "main") == "main" else { continue }
            let time = milliseconds(d["time"]), id = "\(line.offset)-0"
            switch d["type"] as? String {
            case "context.append_message":
                guard let message = d["message"] as? [String: Any], message["role"] as? String == "user",
                      (message["origin"] as? [String: Any])?["kind"] as? String == "user" else { continue }
                let text = clip(partsText(message["content"]))
                if !text.isEmpty { out.append(TranscriptMessage(role: "user", text: text, time: time, id: id)) }
            case "context.append_loop_event":
                guard let event = d["event"] as? [String: Any] else { continue }
                switch event["type"] as? String {
                case "content.part":
                    guard let part = event["part"] as? [String: Any] else { continue }
                    if part["type"] as? String == "text", let text = string(part["text"]) {
                        let shown = clip(text)
                        if !shown.isEmpty { out.append(TranscriptMessage(role: "assistant", text: shown, time: time, id: id)) }
                    } else if detail, part["type"] as? String == "think", let text = string(part["think"]) {
                        out.append(TranscriptMessage(role: "thinking", text: clipDetail(text, maxThinking), time: time, id: id))
                    }
                case "tool.call":
                    guard let name = event["name"] as? String else { continue }
                    let args = event["args"] as? [String: Any] ?? [:], call = event["toolCallId"] as? String
                    if name == "AskUserQuestion" {
                        let questions = (args["questions"] as? [[String: Any]] ?? []).map { q in
                            q.merging(["multiSelect": q["multi_select"] as? Bool == true]) { $1 }
                        }
                        out.append(agentQuestion(questions, tool: name, call: call, detail: detail, time: time, id: id, who: "Kimi"))
                    } else {
                        out.append(agentCall(name, args, call: call, detail: detail, time: time, id: id))
                    }
                case "tool.result":
                    guard detail, let call = ident(event["toolCallId"] as? String, 200), let result = event["result"] as? [String: Any] else { continue }
                    var m = TranscriptMessage(role: "result", text: clipDetail(partsText(result["output"])), time: time, id: id)
                    m.call = call
                    if result["isError"] as? Bool == true { m.error = true }
                    out.append(m)
                default: continue
                }
            case "context.apply_compaction":
                out.append(TranscriptMessage(role: "note", text: compacted, time: time, id: id))
            case "turn.ended":
                // An interruption was the user's own; a failure explains why nothing more comes.
                guard d["reason"] as? String == "failed", let error = d["error"] as? [String: Any], let text = string(error["message"]) else { continue }
                let shown = oneLine(text, 300)
                out.append(TranscriptMessage(role: "note", text: say("这一轮出错了：\(shown)", "This turn failed: \(shown)", "Este turno falló: \(shown)"), time: time, id: id))
            default: continue
            }
        }
        return out
    }
}

enum KimiFiles {
    static func validID(_ id: String) -> Bool { id.hasPrefix("session_") && ConversationRecord.validUUIDText(String(id.dropFirst(8))) }
    static func sessionDirectories(config: String) -> [String] {
        let root = config + "/sessions", fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: root)) ?? []).filter { !$0.hasPrefix(".") }.flatMap { folder in
            ((try? fm.contentsOfDirectory(atPath: root + "/" + folder)) ?? []).filter(validID).map { root + "/" + folder + "/" + $0 }
        }
    }
    static func transcript(_ directory: String) -> String { directory + "/agents/main/wire.jsonl" }
    static func conversation(path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 4, Array(parts.suffix(3)) == ["agents", "main", "wire.jsonl"], validID(parts[parts.count - 4]) else { return nil }
        return parts[parts.count - 4]
    }
    static func locate(_ id: String, config: String) -> String? {
        guard validID(id) else { return nil }
        let root = config + "/sessions"
        return ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).lazy.filter { !$0.hasPrefix(".") }.map { root + "/" + $0 + "/" + id }
            .first { access($0, F_OK) == 0 }.map(transcript)
    }
    static func holder(_ directory: String, pid: Int32) -> String? {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory + "/presence")) ?? []).first { $0.hasPrefix("\(pid)-") }.map { directory + "/presence/" + $0 }
    }
    static func holds(_ directory: String, pid: Int32) -> Bool { holder(directory, pid: pid) != nil }
    /// The conversation `pid` has open; the presence file outlives a crash, so its start must fit.
    /// `noted`, the one its hooks named last, is looked at first: a long history is not searched each time.
    static func open(pid: Int32, config: String, noted: String?) -> String? {
        guard let started = TranscriptProcess.read(pid)?.seconds else { return nil }
        if let file = noted.flatMap({ locate($0, config: config) }), TranscriptStamp.read(file) != nil,
           let holder = holder(String(file.dropLast("/agents/main/wire.jsonl".count)), pid: pid),
           Transcript.modified(holder).timeIntervalSince1970 + 2 >= Double(started) { return file }
        // The record itself may be older than the process: a conversation gone on with, nothing said yet.
        return sessionDirectories(config: config).compactMap { directory -> (file: String, since: Date)? in
            guard let holder = holder(directory, pid: pid), TranscriptStamp.read(transcript(directory)) != nil else { return nil }
            let since = Transcript.modified(holder)
            return since.timeIntervalSince1970 + 2 >= Double(started) ? (transcript(directory), since) : nil
        }.max { $0.since < $1.since }?.file
    }
}
