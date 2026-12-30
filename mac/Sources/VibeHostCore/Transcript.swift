import Darwin
import Foundation

/// Read-only conversation view for the phone. Claude Code and Codex draw full-screen (alternate
/// screen), so tmux keeps almost no scrollback; the conversation lives in their own JSONL
/// transcripts. This finds the transcript of the agent running in a managed session and returns
/// the readable part: user prompts, assistant text, one line per tool call.
struct TranscriptMessage {
    /// user | assistant | tool | note; with `detail`: also thinking | result | question | plan | todos.
    let role: String
    var text: String
    let time: String?
    /// Stable identity: the byte offset of the record's line in the file plus the block index
    /// (the files are append-only), so a client can key its views on it and append deltas.
    var id: String? = nil
    /// `detail` mode only. A tool call: its name, the agent's call id and what it was given; a
    /// result: the call it answers and whether it failed; a question: its structured questions.
    var tool: String? = nil
    var call: String? = nil
    var detail: String? = nil
    var error: Bool? = nil
    var questions: [[String: Any]]? = nil
    /// `detail` mode only: the files a tool call read or wrote, as the agent named them (absolute
    /// or relative to the session's directory), so the phone can open them. Bounded (`boundedFiles`).
    var files: [String]? = nil
    /// Which model answered and at what effort (helper 0.10.0+): on an assistant entry, what its
    /// record says (Claude: `message.model` + `effort`; Codex: the turn's `turn_context`); on a
    /// note, what the agent announced when the user switched (`/model`, `/effort`). `modelName`
    /// is the agent's own display name when it gave one ("Sonnet 5.5").
    var model: String? = nil
    var effort: String? = nil
    var modelName: String? = nil
    var json: [String: Any] {
        var out: [String: Any] = ["role": role, "text": text, "time": time.map { $0 as Any } ?? NSNull()]
        if let id { out["id"] = id }
        if let model { out["model"] = model }
        if let effort { out["effort"] = effort }
        if let modelName { out["model_name"] = modelName }
        if let tool { out["tool"] = tool }
        if let call { out["call"] = call }
        if let detail { out["detail"] = detail }
        if let error { out["error"] = error }
        if let questions { out["questions"] = questions }
        if let files { out["files"] = files }
        return out
    }
}

/// One complete JSONL line and where it starts in the file.
struct TranscriptLine {
    let offset: Int
    let text: String
}

/// Where a client's copy of the transcript ends: the file's identity, the byte offset after the
/// last complete line it was given, and a checkpoint (hash of the last `Transcript.checkBytes`
/// before that offset) so a file rewritten in place (same inode, at least as long) is noticed.
/// The next request reads only the checked bytes and what follows. A replaced file is a new
/// identity and a truncated one is shorter than the offset: both get a whole window.
struct TranscriptCursor: Equatable {
    let identity: String
    let offset: Int
    /// The checkpoint covers the bytes [checkStart, offset): the end of what the client was shown
    /// (at most `Transcript.checkBytes`; cursors from 0.10.8 and earlier cover up to a tail
    /// window and are still honoured), hashed from the same read that produced the text.
    let checkStart: Int
    let check: String
    var string: String { "\(identity):\(offset):\(checkStart):\(check)" }
    init(identity: String, offset: Int, checkStart: Int, check: String) {
        self.identity = identity; self.offset = offset; self.checkStart = checkStart; self.check = check
    }
    init?(_ string: String) {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, string.count <= 240, let offset = Int(parts[1]), let start = Int(parts[2]),
              offset >= 0, start >= 0, start <= offset, !parts[0].isEmpty, !parts[3].isEmpty else { return nil }
        identity = String(parts[0]); self.offset = offset; checkStart = start; check = String(parts[3])
    }
}

enum Transcript {
    /// The language of the notes and summaries the helper itself writes into a transcript reply
    /// (0.13.0, the request's `lang`): compaction notes, line ranges, truncation marks. Tool
    /// names, the agents' and the user's own text are never translated. Chinese by default.
    @TaskLocal static var language: HostLanguage = .zh
    /// One of the helper's own phrases in `language`.
    static func say(_ zh: String, _ en: String, _ es: String) -> String { language.pick(zh, en, es) }
    static func lineCount(_ n: Int) -> String {
        say("\(n) 行", n == 1 ? "1 line" : "\(n) lines", n == 1 ? "1 línea" : "\(n) líneas")
    }
    static var truncated: String { say("\n…（已截断）", "\n…(truncated)", "\n…(recortado)") }
    static var compacted: String {
        say("对话已压缩（上文仍可查看）", "Conversation compacted (earlier messages are still above)",
            "Conversación compactada (los mensajes anteriores siguen arriba)")
    }
    /// Codex's interrupted turn (0.166, measured: Esc writes `turn_aborted` with reason
    /// "interrupted"); the conversation otherwise just stops mid-step.
    static var interrupted: String { say("已中断（Esc）", "Interrupted (Esc)", "Interrumpido (Esc)") }
    static let tailBytes = 6 * 1024 * 1024
    /// Bytes before a cursor's offset its checkpoint hashes, so a delta poll reads and hashes about
    /// 64 KiB plus what is new instead of the whole 6 MiB window twice. The agents only append
    /// (/clear and compaction start new files); an in-place rewrite that leaves these last bytes
    /// before the cursor intact is no longer noticed. Shorter files and new inodes still are.
    static let checkBytes = 64 * 1024
    /// A safety cap only (a 40k-character reply is a document): the phone folds long entries.
    static let maxText = 40_000
    /// Bytes of message text (with JSON escapes) in one reply: the client's RPC cap is 4 MiB and
    /// a message's envelope and the escaping are counted on top.
    static let maxReplyBytes = 2_500_000
    /// A run of tool calls keeps at most this many lines (the newest), with one line saying how
    /// many were left out: an agent turn can run thousands of calls.
    static let maxToolLines = 300

    /// Walk only this pane's descendants, with no system-wide ps subprocess.
    static func processTree(_ root: Int32) -> [Int32] {
        var result: [Int32] = [], queue = [root], index = 0
        while index < queue.count && result.count < 64 {
            let pid = queue[index]; index += 1
            guard !result.contains(pid) else { continue }
            result.append(pid)
            var children = [Int32](repeating: 0, count: 256)
            let count = children.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
            if count > 0 { queue += children.prefix(Int(count)).filter { $0 > 0 } }
        }
        return result
    }

    /// Stable across processes (Swift's own hashValue is seeded per process).
    static func fnv(_ text: String) -> String { fnv(Data(text.utf8)) }
    static func fnv(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }

    static func modified(_ path: String) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
    }

    /// One read of the file from `from`, at most `maxBytes`, as one snapshot: the file's stamp is
    /// compared before and after (an append meanwhile is harmless and expected while an agent
    /// writes; a rewrite in place during the read is retried, so text and checkpoint never come
    /// from different versions). Returns the bytes and the offset they end at. nil: `from` is past
    /// the end; throws `transcript_busy` when three attempts in a row hit a rewrite.
    static func snapshot(_ path: String, _ handle: FileHandle, from: Int, maxBytes: Int) throws -> (data: Data, end: Int)? {
        for _ in 0..<3 {
            let before = TranscriptStamp.read(path)
            let size = Int((try? handle.seekToEnd()) ?? 0)
            guard from <= size else { return nil }
            let end = min(size, from + maxBytes)   // a hard cap whatever the file grew to meanwhile
            try handle.seek(toOffset: UInt64(from))
            let data = try handle.read(upToCount: end - from) ?? Data()
            let after = TranscriptStamp.read(path)
            if before == after || (before?.inode == after?.inode && (after?.size ?? 0) > (before?.size ?? 0)) { return (data, end) }
        }
        throw HostError("transcript_busy", "对话记录正在被重写，请稍后重试")
    }
    /// Last `tailBytes` of the file as complete lines (a cut first line is dropped), each with its
    /// byte offset; `end` is the offset after the last complete line and the cursor's checkpoint
    /// covers the last `checkBytes` of [start, end) of this same read.
    static func tailLines(_ path: String) throws -> (lines: [TranscriptLine], truncated: Bool, cursor: (end: Int, checkStart: Int, check: String)) {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw HostError("transcript_unavailable", "无法读取对话记录") }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        let start = max(0, size - tailBytes)
        guard let read = try snapshot(path, handle, from: start, maxBytes: tailBytes) else { throw HostError("transcript_unavailable", "无法读取对话记录") }
        let r = completeLines(read.data, from: start, cut: start > 0)
        let checkStart = max(start, r.end - checkBytes)
        return (r.lines, r.truncated, (r.end, checkStart, fnv(read.data.subdata(in: (checkStart - start)..<(r.end - start)))))
    }
    /// 0.17.4 "加载更早的对话": the complete lines in the `tailBytes` that end at `offset` (the start
    /// of the oldest record the client holds). nil when `offset` is no longer a line start of this
    /// file (shorter than it, or the byte before it is not a newline): the client reloads instead.
    /// `truncated`: the file holds more before the first line returned.
    static func linesBefore(_ path: String, offset: Int, window first: Int = tailBytes, grow: Bool = true) throws -> (lines: [TranscriptLine], truncated: Bool)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw HostError("transcript_unavailable", "无法读取对话记录") }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        guard offset > 0, offset <= size else { return nil }
        // One record larger than a window (a pasted image, a huge tool result) leaves no complete
        // line in it: a wider window then, up to 4, so the page is never empty while more exists.
        var window = first
        while true {
            let start = max(0, offset - window)
            guard let read = try snapshot(path, handle, from: start, maxBytes: offset - start),
                  read.data.count == offset - start, read.data.last == 0x0A else { return nil }
            let r = completeLines(read.data, from: start, cut: start > 0)
            if !r.lines.isEmpty || start == 0 || !grow || window >= 4 * tailBytes { return (r.lines, start > 0) }
            window *= 2
        }
    }
    /// Complete lines after the cursor (a delta). nil when the cursor no longer fits the file:
    /// shorter than its offset, the checked bytes before it changed (rewritten in place), or more
    /// than a tail has been added since. A whole window follows then. The new checkpoint comes
    /// from this same read.
    static func linesSince(_ path: String, cursor: TranscriptCursor) throws -> (lines: [TranscriptLine], cursor: (end: Int, checkStart: Int, check: String))? {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw HostError("transcript_unavailable", "无法读取对话记录") }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        let offset = cursor.offset, checkStart = cursor.checkStart
        // The read is the checked part plus at most a tail window of what follows; more than that
        // since the cursor is a whole window instead.
        guard offset <= size, size - offset <= tailBytes, offset - checkStart <= tailBytes,
              let read = try snapshot(path, handle, from: checkStart, maxBytes: offset - checkStart + tailBytes) else { return nil }
        let data = read.data
        guard data.count >= offset - checkStart, fnv(data.prefix(offset - checkStart)) == cursor.check else { return nil }
        guard offset < read.end else { return ([], (offset, checkStart, cursor.check)) }
        let r = completeLines(data.subdata(in: (offset - checkStart)..<data.count), from: offset, cut: false)
        let newStart = max(checkStart, r.end - checkBytes)
        let check = r.end == offset ? cursor.check : fnv(data.subdata(in: (newStart - checkStart)..<(r.end - checkStart)))
        return (r.lines, (r.end, r.end == offset ? checkStart : newStart, check))
    }
    /// Splits bytes starting at file offset `from` into complete lines with their byte offsets. The
    /// split happens on the raw bytes (a tail window can begin inside a multi-byte character; a
    /// decoded replacement character would miscount). A writer may be midway through a JSON
    /// record: only newline-terminated lines are snapshots. `cut`: the first (partial) line is dropped.
    /// Newlines are found with memchr over the contiguous bytes (Data's generic `firstIndex(of:)`
    /// went through its subscript one byte at a time).
    static func completeLines(_ data: Data, from: Int, cut: Bool) -> (lines: [TranscriptLine], truncated: Bool, end: Int) {
        var lines: [TranscriptLine] = []
        var skip = cut, end = from
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var start = 0
            while start < count, let hit = memchr(base + start, 0x0A, count - start) {
                let newline = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                if skip { skip = false }
                else if newline > start { lines.append(TranscriptLine(offset: from + start, text: String(decoding: UnsafeBufferPointer(start: base + start, count: newline - start), as: UTF8.self))) }
                start = newline + 1
                end = from + start
            }
        }
        if cut && skip { return ([], true, from) }
        return (lines, cut, end)
    }

    /// A single entry's bytes in a reply (JSON-escaped): a long grapheme cluster can be many bytes
    /// per character, and control characters cost six.
    static let maxTextBytes = 400_000
    /// What one byte costs in the JSON reply: the escapes JSON adds (quotes, backslashes, control
    /// characters, and "/" which Foundation escapes).
    static func escapedCost(_ byte: UInt8) -> Int { byte < 0x20 ? 6 : (byte == 0x22 || byte == 0x5C || byte == 0x2F) ? 2 : 1 }
    /// The longest prefix of whole characters whose escaped bytes fit `budget` (nil: all of it fits).
    static func prefix(_ text: String, fitting budget: Int) -> String? {
        var total = 0
        for index in text.indices {
            let character = text[index]
            for byte in character.utf8 { total += escapedCost(byte) }
            if total > budget { return String(text[..<index]) }
        }
        return nil
    }
    /// One pass over the text's UTF-8, made native and contiguous first (JSONSerialization hands out
    /// bridged NSStrings, which Swift walks one `characterAtIndex:` at a time): its Unicode scalars,
    /// an upper bound for its characters, and its escaped bytes, exactly what `prefix(_:fitting:)`
    /// adds up over the whole text.
    static func measure(_ text: inout String) -> (scalars: Int, escaped: Int) {
        text.withUTF8 { bytes in
            var scalars = 0, escaped = 0
            for byte in bytes {
                if byte & 0xC0 != 0x80 { scalars += 1 }
                escaped += escapedCost(byte)
            }
            return (scalars, escaped)
        }
    }
    static func clip(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Fast path, same answer: no more scalars than `maxText` means no more characters, and the
        // escaped bytes of the whole text within the budget means `prefix(_:fitting:)` returns nil.
        let size = measure(&t)
        if size.scalars <= maxText && size.escaped <= maxTextBytes { return t }
        var cut = false
        if t.count > maxText { t = String(t.prefix(maxText)); cut = true }
        if let shorter = prefix(t, fitting: maxTextBytes) { t = shorter; cut = true }
        return cut ? t + truncated : t
    }
    static func oneLine(_ text: String, _ limit: Int = 160) -> String {
        let flat = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
    static func removing(_ tag: String, in text: String) -> String {
        text.replacingOccurrences(of: "<\(tag)>[\\s\\S]*?</\(tag)>", with: "", options: .regularExpression)
    }
    static func inner(_ tag: String, in text: String) -> String? {
        guard let r = text.range(of: "<\(tag)>([\\s\\S]*?)</\(tag)>", options: .regularExpression) else { return nil }
        return String(text[r]).replacingOccurrences(of: "<\(tag)>", with: "").replacingOccurrences(of: "</\(tag)>", with: "")
    }

    /// Claude Code 2.1.28x records a pasted message (the phone sends every message as a paste)
    /// between `<pasted_content id="…">` and `</pasted_content id="…">` lines. The wrapper is not
    /// what the user wrote: dropped, the text inside kept.
    static func unwrappingPastes(_ text: String) -> String {
        guard text.contains("pasted_content") else { return text }
        return text.replacingOccurrences(of: #"</?pasted_content(?:\s+id="[^"\n]{0,64}")?>\n?"#, with: "", options: .regularExpression)
    }
    /// A user-typed Claude message, without the wrappers Claude Code adds around commands and notes.
    static func claudeUserText(_ raw: String) -> TranscriptMessage? {
        let text = unwrappingPastes(removing("system-reminder", in: raw)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let name = inner("command-name", in: text) {
            let args = inner("command-args", in: text)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return TranscriptMessage(role: "user", text: clip(args.isEmpty ? name : "\(name) \(args)"), time: nil)
        }
        if let out = inner("local-command-stdout", in: text) {
            let body = out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            var m = TranscriptMessage(role: "note", text: clip(body), time: nil)
            let outcome = claudeSwitchOutcome(body)
            m.modelName = outcome.modelName; m.effort = outcome.effort
            return m
        }
        if text.hasPrefix("<local-command-caveat>") || text.hasPrefix("<command-message>") { return nil }
        if text.hasPrefix("<task-notification>") {
            let summary = inner("summary", in: text) ?? inner("status", in: text) ?? say("后台任务有更新", "A background task has an update", "Una tarea en segundo plano tiene novedades")
            return TranscriptMessage(role: "note", text: oneLine(summary), time: nil)
        }
        return TranscriptMessage(role: "user", text: clip(text), time: nil)
    }

    /// What Claude Code printed for `/model` and `/effort` (2.1.x): "Set model to `Sonnet 5.5` and
    /// saved as your default for new sessions", "Kept model as `Fable 5.1`", "Set effort level to
    /// low (saved as your default for new sessions): …", "Effort set to high", "Effort level set to
    /// auto". Anything else: nothing (the next reply's record is the ground truth anyway).
    private static let modelSwitchQuoted = try! NSRegularExpression(pattern: #"^(?:Set model to|Kept model as) `([^`]{1,64})`"#)
    private static let modelSwitchPlain = try! NSRegularExpression(pattern: #"^(?:Set model to|Kept model as) ([^`]{1,64}?)(?: and saved\b| for this session\b|$)"#)
    private static let effortSwitch = try! NSRegularExpression(pattern: #"^(?:Set effort level to|Effort set to|Effort level set to) ([a-z]{1,10})\b"#)
    static func claudeSwitchOutcome(_ body: String) -> (modelName: String?, effort: String?) {
        let line = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? body
        func capture(_ regex: NSRegularExpression) -> String? {
            guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: line) else { return nil }
            return ident(String(line[range]).trimmingCharacters(in: .whitespaces), 64)
        }
        if let name = capture(modelSwitchQuoted) ?? capture(modelSwitchPlain) {
            return (name, nil)
        }
        if let effort = capture(effortSwitch) { return (nil, effort) }
        return (nil, nil)
    }

    static func toolSummary(_ name: String, _ input: Any?) -> String {
        if let object = input as? [String: Any] {
            for key in ["command", "file_path", "path", "pattern", "url", "query", "description", "prompt"] {
                if let value = object[key] as? String, !value.isEmpty { return "\(name)：\(oneLine(value))" }
            }
            return name
        }
        if let string = input as? String, !string.isEmpty {
            // Codex tool inputs are often JSON strings.
            if let data = string.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) { return toolSummary(name, object) }
            // Codex's code-mode tool wraps shell commands: `tools.exec_command({cmd:"…"})`.
            if let r = string.range(of: #"cmd:\s*"((?:[^"\\]|\\.)*)""#, options: .regularExpression) {
                let literal = String(string[r].drop(while: { $0 != "\"" }))
                if let data = literal.data(using: .utf8), let cmd = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String {
                    return "shell：\(oneLine(cmd))"
                }
            }
            return "\(name)：\(oneLine(string))"
        }
        return name
    }

    /// `detail`: every block the phone can show (thinking folded, tool results, questions, plans,
    /// todo lists) instead of the prompts-replies-and-one-line-per-call digest.
    static func parseClaude(_ lines: [TranscriptLine], detail: Bool = false) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = []
        for line in lines {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any],
                  d["isSidechain"] as? Bool != true, d["isMeta"] as? Bool != true,
                  let type = d["type"] as? String else { continue }
            let time = ident(d["timestamp"] as? String, 64)
            // A message the user sent while Claude was working is not a `user` record: Claude Code
            // feeds it into the running turn and writes it as a `queued_command` attachment
            // (2.1.278+: commandMode "prompt", origin human; peers' messages and task
            // notifications are other origins). Without this it never showed in the conversation.
            if type == "attachment" {
                guard let a = d["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
                      a["commandMode"] as? String == "prompt",
                      ((a["origin"] as? [String: Any])?["kind"] as? String ?? "human") == "human",
                      let prompt = a["prompt"] as? String, let m = claudeUserText(prompt), m.role == "user" else { continue }
                out.append(TranscriptMessage(role: "user", text: m.text, time: time, id: "\(line.offset)-0"))
                continue
            }
            guard type == "user" || type == "assistant", let message = d["message"] as? [String: Any] else { continue }
            // /compact (manual or automatic) writes a long summary of everything above as a user
            // message; the originals are already shown, so it only repeats them.
            if d["isCompactSummary"] as? Bool == true {
                out.append(TranscriptMessage(role: "note", text: compacted, time: time, id: "\(line.offset)-0")); continue
            }
            let blocks: [[String: Any]]
            if let s = message["content"] as? String { blocks = [["type": "text", "text": s]] }
            else { blocks = message["content"] as? [[String: Any]] ?? [] }
            // The record says which model answered and at what effort (2.1.x: `message.model`,
            // top-level `effort`); "<synthetic>" marks a locally generated record, not a model.
            let model = ident(message["model"] as? String, 64).flatMap { $0.hasPrefix("<") ? nil : $0 }
            let effort = ident(d["effort"] as? String, 16).flatMap { $0.range(of: #"^[a-z]+$"#, options: .regularExpression) == nil ? nil : $0 }
            func stamped(_ m: TranscriptMessage) -> TranscriptMessage { var m = m; m.model = model; m.effort = effort; return m }
            for (index, block) in blocks.enumerated() {
                let id = "\(line.offset)-\(index)"
                switch (type, block["type"] as? String) {
                case ("user", "text"):
                    if let m = claudeUserText(block["text"] as? String ?? "") {
                        var copy = TranscriptMessage(role: m.role, text: m.text, time: time, id: id)
                        copy.modelName = m.modelName; copy.effort = m.effort
                        out.append(copy)
                    }
                case ("user", "tool_result"):
                    guard detail, let call = ident(block["tool_use_id"] as? String, 200) else { continue }
                    out.append(claudeResult(block, structured: d["toolUseResult"], call: call, time: time, id: id))
                case ("assistant", "text"):
                    let t = clip(block["text"] as? String ?? "")
                    if !t.isEmpty { out.append(stamped(TranscriptMessage(role: "assistant", text: t, time: time, id: id))) }
                case ("assistant", "thinking"):
                    guard detail else { continue }
                    let t = (block["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { out.append(stamped(TranscriptMessage(role: "thinking", text: clipDetail(t, maxThinking), time: time, id: id))) }
                case ("assistant", "tool_use"):
                    let name = block["name"] as? String ?? "tool"
                    guard detail else { out.append(stamped(TranscriptMessage(role: "tool", text: toolSummary(name, block["input"]), time: time, id: id))); continue }
                    out.append(stamped(claudeCall(name, block["input"], call: block["id"] as? String, time: time, id: id)))
                default: continue // images
                }
            }
        }
        return out
    }

    /// Bytes of one tool's input, result or thinking in `detail` mode (the phone folds them).
    static let maxDetail = 6_000
    static let maxThinking = 4_000
    /// Escaped bytes of one detail/thinking/result string (combining marks and control
    /// characters cost many bytes per character).
    static let maxDetailBytes = 60_000
    static func clipDetail(_ text: String, _ limit: Int = maxDetail) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let size = measure(&t)   // as in clip(): nothing is cut, so the count is never shown
        if size.scalars <= limit && size.escaped <= maxDetailBytes { return t }
        let count = t.count
        var cut = false
        if count > limit { t = String(t.prefix(limit)); cut = true }
        if let shorter = prefix(t, fitting: maxDetailBytes) { t = shorter; cut = true }
        return cut ? t + say("\n…（已截断，共 \(count) 字）", "\n…(truncated; \(count) characters in all)",
                             "\n…(recortado; \(count) caracteres en total)") : t
    }
    static func string(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty ? nil : $0 } }

    /// One tool call with what it was given, as the phone shows it under the one-line summary.
    /// Identity fields are short by nature; anything else is not an identity.
    static func ident(_ s: String?, _ limit: Int) -> String? {
        guard let s, !s.isEmpty, s.count <= limit else { return nil }
        var cost = 0
        for byte in s.utf8 { cost += escapedCost(byte); if cost > limit * 4 { return nil } }   // bytes bounded too (combining marks)
        return s
    }
    static func claudeCall(_ rawName: String, _ input: Any?, call rawCall: String?, time: String?, id: String) -> TranscriptMessage {
        let name = ident(rawName, 100) ?? "tool", call = ident(rawCall, 200)
        let object = input as? [String: Any] ?? [:]
        var m = TranscriptMessage(role: "tool", text: toolSummary(name, input), time: time, id: id)
        m.tool = name; m.call = call
        switch name {
        case "AskUserQuestion":
            m = TranscriptMessage(role: "question", text: say("Claude 提出了问题", "Claude asked a question", "Claude hizo una pregunta"), time: time, id: id)
            m.tool = name; m.call = call; m.questions = boundedQuestions(object["questions"])
            let heads = (m.questions ?? []).compactMap { string($0["question"]) }
            if !heads.isEmpty { m.text = heads.map { oneLine($0, 200) }.joined(separator: "\n") }
        case "ExitPlanMode":
            m = TranscriptMessage(role: "plan", text: clipDetail(string(object["plan"]) ?? say("（计划内容在终端里）", "(The plan is in the terminal.)", "(El plan está en el terminal.)"), 20_000), time: time, id: id)
            m.tool = name; m.call = call
        case "TodoWrite":
            let todos = (object["todos"] as? [[String: Any]] ?? []).prefix(60).map { todo -> String in
                let status = todo["status"] as? String ?? ""
                let mark = status == "completed" ? "☑" : status == "in_progress" ? "▶" : "☐"
                return "\(mark) \(oneLine((status == "in_progress" ? todo["activeForm"] : nil) as? String ?? todo["content"] as? String ?? "", 200))"
            }
            m = TranscriptMessage(role: "todos", text: todos.joined(separator: "\n"), time: time, id: id)
            m.tool = name; m.call = call
        case "Bash":
            var parts: [String] = []
            if let c = string(object["command"]) { parts.append(c) }
            if let d = string(object["description"]) { parts.append("# \(d)") }
            m.detail = clipDetail(parts.joined(separator: "\n"))
        case "Edit", "MultiEdit":
            m.files = boundedFiles([object["file_path"]])
            var parts: [String] = []
            if let old = string(object["old_string"]) { parts.append("− " + old.replacingOccurrences(of: "\n", with: "\n− ")) }
            if let new = string(object["new_string"]) { parts.append("+ " + new.replacingOccurrences(of: "\n", with: "\n+ ")) }
            m.detail = clipDetail(parts.joined(separator: "\n"))
        case "Write", "NotebookEdit":
            m.files = boundedFiles([object["file_path"], object["notebook_path"]])
            m.detail = clipDetail(string(object["content"]) ?? string(object["new_source"]) ?? "", 2_000)
        case "Read":
            m.files = boundedFiles([object["file_path"]])
            var parts: [String] = []
            if let o = jsonInteger(object["offset"]), let l = jsonInteger(object["limit"]), o > 0, l > 0 {
                let (end, overflow) = o.addingReportingOverflow(l - 1)
                if !overflow { parts.append(say("第 \(o)–\(end) 行", "Lines \(o)–\(end)", "Líneas \(o)–\(end)")) }
            } else if object["offset"] == nil, let l = jsonInteger(object["limit"]), l > 0 {
                parts.append(say("前 \(l) 行", l == 1 ? "First line" : "First \(l) lines", l == 1 ? "Primera línea" : "Primeras \(l) líneas"))
            }
            m.detail = parts.isEmpty ? nil : parts.joined(separator: "\n")
        case "Agent", "Task":
            var parts: [String] = []
            if let t = string(object["subagent_type"]) { parts.append(say("类型：\(t)", "Type: \(t)", "Tipo: \(t)")) }
            if let p = string(object["prompt"]) { parts.append(p) }
            m.detail = clipDetail(parts.joined(separator: "\n"), 2_000)
        default:
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]), !object.isEmpty {
                m.detail = clipDetail(String(decoding: data, as: UTF8.self), 2_000)
            }
        }
        return m
    }

    /// File paths for the phone to open: strings only, no NUL or control characters, each at most
    /// 4096 bytes, at most 20, no duplicates; nil when none is left.
    static let maxFiles = 20
    static func boundedFiles(_ raw: [Any?]) -> [String]? {
        var out: [String] = []
        for case let path as String in raw where !path.isEmpty && path.utf8.count <= 4096 && !out.contains(path)
            && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            out.append(path)
            if out.count == maxFiles { break }
        }
        return out.isEmpty ? nil : out
    }
    /// The files an apply_patch names (added, updated, or the target of a move), in order.
    static func patchFiles(_ patch: String) -> [String]? {
        var paths: [Any?] = []
        for line in patch.split(separator: "\n", omittingEmptySubsequences: true).prefix(20_000) {
            for marker in ["*** Add File: ", "*** Update File: ", "*** Move to: "] where line.hasPrefix(marker) {
                paths.append(String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces))
            }
        }
        return boundedFiles(paths)
    }
    /// apply_patch arrives as the raw patch (custom tool), as JSON arguments with `input`, or as
    /// a shell call `["apply_patch", patch]`.
    static func codexPatchFiles(_ name: String, _ input: Any?) -> [String]? {
        guard name == "apply_patch" else { return nil }
        if let s = input as? String {
            if let data = s.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let patch = (o["input"] ?? o["patch"]) as? String { return patchFiles(patch) }
            return patchFiles(s)
        }
        if let o = input as? [String: Any], let patch = (o["input"] ?? o["patch"]) as? String { return patchFiles(patch) }
        return nil
    }

    /// AskUserQuestion's input, passed through with bounds (never unbounded agent data).
    static let maxQuestionBytes = 100_000
    static func boundedQuestions(_ raw: Any?) -> [[String: Any]] {
        var out = questionList(raw)
        // Descriptions first, then the whole structure, when the JSON would still be too large
        // (the question text itself stays in the entry's `text`).
        if jsonBytes(out) > maxQuestionBytes { out = out.map { q in var q = q; q["options"] = (q["options"] as? [[String: Any]] ?? []).map { ["label": $0["label"] ?? ""] }; return q } }
        if jsonBytes(out) > maxQuestionBytes { out = [] }
        return out
    }
    static func jsonBytes(_ object: Any) -> Int { (try? JSONSerialization.data(withJSONObject: object))?.count ?? Int.max }
    static func questionList(_ raw: Any?) -> [[String: Any]] {
        (raw as? [[String: Any]] ?? []).prefix(10).map { q in
            var out: [String: Any] = ["question": clipDetail(string(q["question"]) ?? "", 2_000)]
            if let h = string(q["header"]) { out["header"] = clipDetail(h, 100) }
            if q["multiSelect"] as? Bool == true { out["multiSelect"] = true }
            out["options"] = (q["options"] as? [[String: Any]] ?? []).prefix(20).map { o -> [String: Any] in
                var opt: [String: Any] = ["label": clipDetail(string(o["label"]) ?? "", 300)]
                if let d = string(o["description"]) { opt["description"] = clipDetail(d, 1_000) }
                return opt
            }
            return out
        }
    }

    /// What a tool returned: the text the agent saw (clipped), or a better rendering when the
    /// structured record has one (an edit's patch, a read's line count, a question's answers).
    static func claudeResult(_ block: [String: Any], structured: Any?, call: String, time: String?, id: String) -> TranscriptMessage {
        var text = ""
        if let s = block["content"] as? String { text = s }
        else if let parts = block["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : ($0["type"] as? String == "image" ? say("[图片]", "[Image]", "[Imagen]") : nil) }.joined(separator: "\n")
        }
        var m = TranscriptMessage(role: "result", text: "", time: time, id: id)
        m.call = call
        if block["is_error"] as? Bool == true { m.error = true }
        if let s = structured as? [String: Any] {
            if let answers = s["answers"] as? [String: Any], !answers.isEmpty {
                text = answers.keys.sorted().map { "\(oneLine($0, 120)) → \(oneLine(string(answers[$0]) ?? "", 300))" }.joined(separator: "\n")
            } else if let file = s["file"] as? [String: Any], let n = jsonInteger(file["numLines"]) {
                let total = jsonInteger(file["totalLines"])
                text = say("读取了 \(n) 行" + (total.map { " / 共 \($0) 行" } ?? ""),
                           "Read \(lineCount(n))" + (total.map { " of \($0)" } ?? ""),
                           "Se leyeron \(lineCount(n))" + (total.map { " de \($0)" } ?? ""))
            } else if s["type"] as? String == "create", let path = string(s["filePath"]) {
                let n = (string(s["content"]) ?? "").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
                let name = path.split(separator: "/").last.map(String.init) ?? path
                text = say("已写入 \(name)（\(n) 行）", "Wrote \(name) (\(lineCount(n)))", "Se escribió \(name) (\(lineCount(n)))")
            } else if let patch = s["structuredPatch"] as? [[String: Any]], !patch.isEmpty {
                text = patch.flatMap { ($0["lines"] as? [String] ?? []) }.joined(separator: "\n")
            } else if let stdout = s["stdout"] as? String {
                let stderr = s["stderr"] as? String ?? ""
                text = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                if s["interrupted"] as? Bool == true { text += say("\n（已中断）", "\n(Interrupted)", "\n(Interrumpido)") }
            }
        }
        m.text = clipDetail(text)
        return m
    }

    static func parseCodex(_ lines: [TranscriptLine], detail: Bool = false) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = []
        let injected = ["<environment_context>", "<user_instructions>", "<INSTRUCTIONS>", "# AGENTS.md", "<permissions", "<turn_aborted>", "<skills_instructions>", "<skill>"]
        // 0.166 (measured in real rollouts): more wrappers Codex itself puts in user messages
        // (`<external_codex_apps_open_page…>`, `<send_user_message_question_…>`): any snake_case tag
        // opening the text is Codex's, not something the user typed (`<div>` is not).
        let injectedTag = try! NSRegularExpression(pattern: #"\A<[a-z]+(?:_[a-z0-9]+)+[ >]"#)
        func isInjected(_ t: String) -> Bool {
            injected.contains { t.hasPrefix($0) } || injectedTag.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
        }
        // The turn's model and reasoning effort: `turn_context` opens every turn with them, and
        // `thread_settings_applied` carries them when settings are applied. Entries after them in
        // this read are stamped; a read that starts mid-turn leaves them nil (the phone keeps its last).
        var model: String?, effort: String?
        func settings(_ object: [String: Any]?, modelKey: String, effortKey: String) {
            guard let object else { return }
            if let m = ident(object[modelKey] as? String, 64) { model = m }
            if let e = ident(object[effortKey] as? String, 16), e.range(of: #"^[a-z]+$"#, options: .regularExpression) != nil { effort = e }
        }
        for line in lines {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.text.utf8)) as? [String: Any],
                  let kind = d["type"] as? String, let p = d["payload"] as? [String: Any] else { continue }
            if kind == "turn_context" { settings(p, modelKey: "model", effortKey: "effort"); continue }
            // Compaction (manual /compact or automatic) writes one `compacted` record (0.163; its
            // replacement history is the model's, not the conversation): the same note as Claude's.
            if kind == "compacted" {
                out.append(TranscriptMessage(role: "note", text: compacted, time: ident(d["timestamp"] as? String, 64), id: "\(line.offset)-0"))
                continue
            }
            if kind == "event_msg" {
                if p["type"] as? String == "thread_settings_applied" { settings(p["thread_settings"] as? [String: Any], modelKey: "model", effortKey: "reasoning_effort") }
                // Esc in Codex (0.166, measured): `turn_aborted` with reason "interrupted".
                if p["type"] as? String == "turn_aborted", p["reason"] as? String == "interrupted" {
                    out.append(TranscriptMessage(role: "note", text: interrupted, time: ident(d["timestamp"] as? String, 64), id: "\(line.offset)-0"))
                }
                continue
            }
            guard kind == "response_item" else { continue }
            let time = ident(d["timestamp"] as? String, 64)
            let id = "\(line.offset)-0"
            func call(_ name: String, _ input: Any?) {
                var m = TranscriptMessage(role: "tool", text: toolSummary(name, input), time: time, id: id)
                m.model = model; m.effort = effort
                // Codex's plan tool is its to-do list: in `detail`, the same "todos" entry as
                // Claude's TodoWrite (the phone draws it as that card).
                if detail, name == "update_plan", let todos = codexPlan(input) {
                    m = TranscriptMessage(role: "todos", text: todos, time: time, id: id)
                    m.model = model; m.effort = effort
                    m.tool = name; m.call = ident(p["call_id"] as? String, 200)
                    out.append(m); return
                }
                if detail {
                    m.tool = ident(name, 100) ?? "tool"; m.call = ident(p["call_id"] as? String, 200)
                    m.files = codexPatchFiles(name, input)
                    if let s = input as? String { m.detail = clipDetail(s, 2_000) }
                    else if let o = input, let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) { m.detail = clipDetail(String(decoding: data, as: UTF8.self), 2_000) }
                }
                out.append(m)
            }
            switch p["type"] as? String {
            case "message":
                let role = p["role"] as? String
                guard role == "user" || role == "assistant" else { continue }
                for (index, block) in (p["content"] as? [[String: Any]] ?? []).enumerated() {
                    let t = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, !isInjected(t) else { continue }
                    var m = TranscriptMessage(role: role!, text: clip(t), time: time, id: "\(line.offset)-\(index)")
                    if role == "assistant" { m.model = model; m.effort = effort }
                    out.append(m)
                }
            case "reasoning":
                guard detail else { continue }
                let summary = (p["summary"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    var m = TranscriptMessage(role: "thinking", text: clipDetail(summary, maxThinking), time: time, id: id)
                    m.model = model; m.effort = effort
                    out.append(m)
                }
            case "custom_tool_call": call(p["name"] as? String ?? "tool", p["input"])
            case "function_call": call(p["name"] as? String ?? "tool", p["arguments"])
            case "web_search_call":
                // Codex's own web search (`action.query`; an `open_page` action carries `url`).
                // No output record follows it, so it is never a pending step.
                let action = p["action"] as? [String: Any]
                let what = string(action?["query"]) ?? string(action?["url"]) ?? ""
                var m = TranscriptMessage(role: "tool", text: say("搜索：", "Search: ", "Búsqueda: ") + oneLine(what), time: time, id: id)
                m.model = model; m.effort = effort
                if detail { m.tool = "web_search" }
                out.append(m)
            case "local_shell_call":
                let cmd = ((p["action"] as? [String: Any])?["command"] as? [String])?.joined(separator: " ")
                var m = TranscriptMessage(role: "tool", text: "shell：\(oneLine(cmd ?? ""))", time: time, id: id)
                if detail {
                    m.tool = "shell"; m.call = ident(p["call_id"] as? String, 200); m.detail = clipDetail(cmd ?? "", 2_000)
                    if let argv = (p["action"] as? [String: Any])?["command"] as? [String], argv.count == 2, argv[0] == "apply_patch" {
                        m.files = patchFiles(argv[1])
                    }
                }
                out.append(m)
            case "custom_tool_call_output", "function_call_output", "local_shell_call_output":
                guard detail, let callID = ident(p["call_id"] as? String, 200) else { continue }
                var text = ""
                if let s = p["output"] as? String { text = s }
                else if let parts = p["output"] as? [[String: Any]] { text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
                var m = TranscriptMessage(role: "result", text: clipDetail(text), time: time, id: id)
                m.call = callID
                out.append(m)
            default: continue
            }
        }
        return out
    }

    /// `update_plan`'s arguments (0.163, measured): `{"explanation"?, "plan": [{"step", "status":
    /// pending | in_progress | completed}]}`, as a JSON string. The lines TodoWrite gets; nil when
    /// they are not a plan.
    static func codexPlan(_ input: Any?) -> String? {
        var object = input as? [String: Any]
        if let s = input as? String, s.utf8.count <= 1_000_000, let data = s.data(using: .utf8) {
            object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let plan = object?["plan"] as? [[String: Any]] else { return nil }
        return plan.prefix(60).map { item -> String in
            let status = item["status"] as? String ?? ""
            let mark = status == "completed" ? "☑" : status == "in_progress" ? "▶" : "☐"
            return "\(mark) \(oneLine(item["step"] as? String ?? "", 200))"
        }.joined(separator: "\n")
    }

    /// Consecutive tool calls become one "tool" message, one call per line: an agent turn often
    /// runs dozens of them, and they would otherwise crowd the actual conversation out of `limit`.
    static func mergingTools(_ messages: [TranscriptMessage]) -> [TranscriptMessage] {
        var out: [TranscriptMessage] = [], tools: [String] = []
        var time: String?, id: String?
        func flush() {
            if !tools.isEmpty {
                var lines = tools
                if lines.count > maxToolLines {
                    let n = lines.count - maxToolLines
                    lines = [say("…（省略 \(n) 步）", n == 1 ? "…(1 earlier step not shown)" : "…(\(n) earlier steps not shown)",
                                 n == 1 ? "…(1 paso anterior omitido)" : "…(\(n) pasos anteriores omitidos)")] + lines.suffix(maxToolLines)
                }
                out.append(TranscriptMessage(role: "tool", text: lines.joined(separator: "\n"), time: time, id: id))
            }
            tools.removeAll(keepingCapacity: true)
        }
        for message in messages {
            if message.role == "tool" {
                if tools.isEmpty { time = message.time; id = message.id }
                tools.append(message.text)
            } else { flush(); out.append(message) }
        }
        flush()
        return out
    }
}

extension Transcript {
    /// The newest user and assistant text of a transcript, oldest first, about
    /// `Dictation.contextChars` of it: what the conversation just talked about, for dictation.
    /// Read from the end in growing windows: Claude Code also logs whole API requests (measured
    /// 2026-10-18: the last 256 KB of a long session were 31 records and no conversation text).
    /// 0.16.1 (D-6): two windows, and half the context is enough to stop — the text is prompt
    /// material, and while the agent writes, every partial reads this again (the cache misses).
    /// `onWindow`: told each window as it is read (tests).
    static func recentText(_ path: String, agent: String, windows: [Int] = [256 * 1024, 1024 * 1024],
                           onWindow: (Int) -> Void = { _ in }) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        var text = ""
        for bytes in windows {
            onWindow(bytes)
            let start = max(0, size - bytes)
            guard let read = try? snapshot(path, handle, from: start, maxBytes: bytes) else { return nil }
            let lines = completeLines(read.data, from: start, cut: start > 0).lines
            text = recentText(parse(agent: agent, lines: lines))
            if text.count >= Dictation.contextChars / 2 || start == 0 { break }
        }
        return text
    }
    static func recentText(_ messages: [TranscriptMessage]) -> String {
        var picked: [String] = [], total = 0
        for message in messages.reversed() where message.role == "user" || message.role == "assistant" {
            picked.append(message.text); total += message.text.count
            if total >= Dictation.contextChars { break }
        }
        return picked.reversed().joined(separator: "\n")
    }
}

extension HostService {
    /// `known`: the client's etag (unchanged → nothing is read). `since`: the client's cursor; when
    /// it still names this file, only the records after it are returned (`delta: true`), else the
    /// usual window with `reset: true`. Every answer carries the new `cursor`.
    /// `language` (0.13.0): the helper's own notes in the reply; part of the etag and of the cursor's
    /// identity (Chinese adds nothing, as before), so a client that switches language never keeps
    /// text in the other one: its etag no longer matches and its cursor gets a whole window.
    /// `before` (0.17.4, feature `transcript_before`): "identity:offset", the file identity of the
    /// client's cursor and the byte offset of the oldest record it holds; the answer is the page of
    /// entries before it (`earlier: true`, no etag or cursor: the client's own stay as they are). A
    /// different file, or an offset that is no longer a line start, answers `reset: true` and nothing.
    func transcript(_ s: SessionRecord, limit: Int, known: String? = nil, since: String? = nil, detail: Bool = false,
                    before: String? = nil, language: HostLanguage = .zh) throws -> [String: Any] {
        try Transcript.$language.withValue(language) {
            try transcriptReply(s, limit: limit, known: known, since: since, detail: detail, before: before, language: language)
        }
    }
    private func transcriptReply(_ s: SessionRecord, limit: Int, known: String?, since: String?, detail: Bool,
                                 before: String?, language: HostLanguage) throws -> [String: Any] {
        guard let pane = tmux.livePane(s, try tmux.panes()), let pid = Int32(exactly: pane.pid) else {
            throw HostError("session_gone", "会话已不存在")
        }
        let location = try transcriptLocation(s, pid: pid, exited: pane.dead)
        let file = location.path
        guard let stamp = TranscriptStamp.read(file) else { throw HostError("transcript_unavailable", "无法读取对话记录") }
        let tongue = language == .zh ? "" : "-" + language.rawValue
        // The language goes before `-d`: the App tells a detail cache by that suffix.
        let etag = "\(Transcript.fnv(file))-\(stamp.tag)-\(limit)" + tongue + (detail ? "-d" : "")
        let identity = "\(Transcript.fnv(file))-\(stamp.device)-\(stamp.inode)" + tongue
        if known == etag {
            var out: [String: Any] = ["agent": location.agent, "unchanged": true, "etag": etag, "messages": [], "truncated": false]
            if let since = since.flatMap(TranscriptCursor.init), since.identity == identity { out["cursor"] = since.string }
            return out
        }
        // `detail` keeps every call its own entry (the phone groups them and attaches results).
        func parse(_ lines: [TranscriptLine]) -> [TranscriptMessage] {
            var parsed: [TranscriptMessage]
            if location.agent == "agy", detail, let first = lines.first?.offset, first > 0 {
                // 0.18.1: agy's results carry no call id and are paired by position, so a read that
                // starts after a call (a delta polled while the command ran, a page, a tail window)
                // needs the lines before it: up to `agyLookback` of them are parsed for pairing only.
                let before = (try? Transcript.linesBefore(file, offset: first, window: Transcript.agyLookback, grow: false))??.lines ?? []
                parsed = Transcript.parseAgy(before + lines, detail: true, from: first)
            } else {
                parsed = Transcript.parse(agent: location.agent, lines: lines, detail: detail)
            }
            return detail ? parsed : Transcript.mergingTools(parsed)
        }
        if let before {
            let parts = before.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == Substring(identity), let offset = Int(parts[1]),
                  let page = try Transcript.linesBefore(file, offset: offset) else {
                return ["agent": location.agent, "messages": [], "truncated": false, "earlier": true, "reset": true]
            }
            var messages = parse(page.lines)
            let dropped = Transcript.fit(&messages, limit: limit)
            return ["agent": location.agent, "messages": messages.map(\.json), "truncated": page.truncated || dropped, "earlier": true]
        }
        if let since = since.flatMap(TranscriptCursor.init), since.identity == identity,
           let delta = try Transcript.linesSince(file, cursor: since) {
            var messages = parse(delta.lines)
            let budget = Transcript.fit(&messages, limit: limit)
            let next = TranscriptCursor(identity: identity, offset: delta.cursor.end, checkStart: delta.cursor.checkStart, check: delta.cursor.check)
            var out: [String: Any] = ["agent": location.agent, "messages": messages.map(\.json), "truncated": budget,
                                      "etag": etag, "delta": true, "cursor": next.string]
            // 0.16.6: only when the new lines hold a figure; the client keeps the one it has otherwise.
            if let context = ContextMeter.scan(delta.lines, agent: location.agent) { out["context"] = context.json }
            return out
        }
        let tail = try Transcript.tailLines(file)
        var messages = parse(tail.lines)
        let dropped = Transcript.fit(&messages, limit: limit)
        var out: [String: Any] = ["agent": location.agent, "messages": messages.map(\.json),
                                  "truncated": tail.truncated || dropped, "etag": etag,
                                  "cursor": TranscriptCursor(identity: identity, offset: tail.cursor.end, checkStart: tail.cursor.checkStart, check: tail.cursor.check).string]
        if since != nil { out["reset"] = true }
        if let context = ContextMeter.scan(tail.lines, agent: location.agent) { out["context"] = context.json }
        return out
    }
}

extension Transcript {
    /// What a message costs in the JSON reply: its UTF-8 bytes, the escapes JSON adds (quotes,
    /// backslashes, control characters, and "/" which Foundation escapes), plus the envelope.
    static func replyBytes(_ message: TranscriptMessage) -> Int {
        var bytes = 96
        if let time = message.time { for byte in time.utf8 { bytes += escapedCost(byte) } }
        for byte in message.text.utf8 { bytes += escapedCost(byte) }
        if let detail = message.detail { bytes += 16; for byte in detail.utf8 { bytes += escapedCost(byte) } }
        if let questions = message.questions { bytes += jsonBytes(questions) + 16 }
        if let tool = message.tool { bytes += 12; for byte in tool.utf8 { bytes += escapedCost(byte) } }
        if let call = message.call { bytes += 12; for byte in call.utf8 { bytes += escapedCost(byte) } }
        if let files = message.files { bytes += 12; for file in files { bytes += 4; for byte in file.utf8 { bytes += escapedCost(byte) } } }
        return bytes
    }
    /// Keeps the newest `limit` messages that fit the reply budget; true when any were dropped.
    static func fit(_ messages: inout [TranscriptMessage], limit: Int) -> Bool {
        var dropped = false
        if messages.count > limit { messages = Array(messages.suffix(limit)); dropped = true }
        var total = 0, keep = messages.count
        for (index, message) in messages.enumerated().reversed() {
            total += replyBytes(message)
            if total > maxReplyBytes, index < messages.count - 1 { keep = messages.count - 1 - index; break }
        }
        if keep < messages.count { messages = Array(messages.suffix(keep)); dropped = true }
        // The newest entry alone must fit too (clip bounds a text block; a merged tool run has its
        // own line cap, but never trust either): cut it on a character boundary.
        if let last = messages.last, replyBytes(last) > maxReplyBytes {
            // The extra fields go first (the text is what the phone must show); then the text
            // itself on a character boundary.
            var cut = last
            cut.detail = nil; cut.questions = nil; cut.files = nil
            if replyBytes(cut) > maxReplyBytes, let shorter = prefix(cut.text, fitting: maxReplyBytes / 2) { cut.text = shorter + truncated }
            if replyBytes(cut) > maxReplyBytes { cut.tool = nil; cut.call = nil }   // identity fields are bounded; belt and braces
            messages[messages.count - 1] = cut
            dropped = true
        }
        return dropped
    }
}


/// Test access to the parsers from the self-contained test runner (no XCTest, no @testable).
public enum TranscriptProbe {
    /// `Transcript.recentText` on a file, with the windows it read (D-6).
    public static func recentText(path: String, agent: String) -> (text: String?, windows: [Int]) {
        var windows: [Int] = []
        let text = Transcript.recentText(path, agent: agent) { windows.append($0) }
        return (text, windows)
    }
    /// What a dictation request carries as context for this transcript.
    public static func dictationContext(agent: String, jsonl: String) -> String {
        var lines: [TranscriptLine] = [], offset = 0
        for line in jsonl.split(separator: "\n", omittingEmptySubsequences: false) {
            if !line.isEmpty { lines.append(TranscriptLine(offset: offset, text: String(line))) }
            offset += line.utf8.count + 1
        }
        return Dictation.screenContext(Transcript.recentText(Transcript.parse(agent: agent, lines: lines)))
    }
    public static func parse(agent: String, jsonl: String, detail: Bool = false, language: HostLanguage) -> [[String: Any]] {
        Transcript.$language.withValue(language) { parse(agent: agent, jsonl: jsonl, detail: detail) }
    }
    /// The tool-run merge (`detail` off) over parsed entries, in `language`.
    public static func merged(agent: String, jsonl: String, language: HostLanguage = .zh) -> [[String: Any]] {
        Transcript.$language.withValue(language) {
            var lines: [TranscriptLine] = [], offset = 0
            for part in jsonl.split(separator: "\n", omittingEmptySubsequences: false) {
                if !part.isEmpty { lines.append(TranscriptLine(offset: offset, text: String(part))) }
                offset += part.utf8.count + 1
            }
            return Transcript.mergingTools(Transcript.parse(agent: agent, lines: lines)).map(\.json)
        }
    }
    public static func parse(agent: String, jsonl: String, detail: Bool = false) -> [[String: Any]] {
        var lines: [TranscriptLine] = []
        var offset = 0
        for part in jsonl.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(part)
            if !text.isEmpty { lines.append(TranscriptLine(offset: offset, text: text)) }
            offset += text.utf8.count + 1
        }
        let messages = Transcript.parse(agent: agent, lines: lines, detail: detail)
        return messages.map(\.json)
    }
}
