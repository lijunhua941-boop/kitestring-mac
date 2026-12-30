import Foundation

/// How full the agent's context is (helper 0.16.6, hello feature `transcript_context`): an
/// optional `context` object on the `transcript` reply, read from the same lines the reply was
/// parsed from (the tail window, or only the new lines of a delta), newest first, so it costs a
/// substring check per line until the newest relevant record. Old clients ignore the field.
///
/// - `{used, window?, left?, source}`: `used` = tokens in the context at the agent's latest model
///   call; `window` = the model's context window; `left` = percent of it still free, 0–100, the way
///   the agent's own UI counts it (nil without a window).
/// - `{compacted: true, source}`: the newest record is a compaction (manual or automatic) with no
///   model call after it, so the previous figure no longer holds and the next one is not known yet.
///
/// Codex (`source: "codex"`): its newest `token_count` event: `info.last_token_usage.total_tokens`
/// and `info.model_context_window`; `left` as Codex's `/status` shows it ("97% left (25.4K used /
/// 475K)", measured 2026-11-18 with codex-cli 0.170.0): a 12 000-token baseline is taken off both.
///
/// Claude Code (`source: "claude-estimate"`): its newest main-thread assistant record's `usage`:
/// input + cache creation + cache read tokens (equal to what Claude Code's status line reports as
/// `context_window.current_usage`, measured 2026-11-18 with 2.1.327). The record has no window:
/// it is estimated from the model id (`claudeWindow`), and `left` = 100 − the status line's
/// `used_percentage` (round(used / window)). An unknown model gives no window and no `left`.
struct TranscriptContext: Equatable {
    var used: Int?
    var window: Int?
    var left: Int?
    let source: String
    var compacted = false
    var json: [String: Any] {
        var out: [String: Any] = ["source": source]
        if compacted { out["compacted"] = true; return out }
        if let used { out["used"] = used }
        if let window { out["window"] = window }
        if let left { out["left"] = left }
        return out
    }
}

enum ContextMeter {
    /// Codex keeps this many tokens out of its percentage (its instructions and tools).
    static let codexBaseline = 12_000

    /// The newest context figure in `lines` (oldest first), or nil when they hold none (a delta of
    /// tool output only: the client keeps the figure it has).
    static func scan(_ lines: [TranscriptLine], agent: String) -> TranscriptContext? {
        for line in lines.reversed() {
            let found: TranscriptContext?
            switch agent {
            case "codex": found = codex(line.text)
            case "kimi": found = kimi(line.text)
            case "minimax": found = minimax(line.text)
            case "claude", "agy": found = claude(line.text)
            default: found = nil
            }
            if let found { return found }
        }
        return nil
    }

    /// One Claude Code record: a context figure, a compaction, or nil (not relevant).
    static func claude(_ text: String) -> TranscriptContext? {
        let hasUsage = text.contains("\"usage\"")
        guard hasUsage || text.contains("isCompactSummary") || text.contains("compact_boundary"),
              let d = object(text) else { return nil }
        guard d["isSidechain"] as? Bool != true else { return nil }
        let type = d["type"] as? String
        if (type == "user" && d["isCompactSummary"] as? Bool == true)
            || (type == "system" && d["subtype"] as? String == "compact_boundary") {
            return TranscriptContext(source: "claude-estimate", compacted: true)
        }
        guard hasUsage, type == "assistant", d["isApiErrorMessage"] as? Bool != true,
              let message = d["message"] as? [String: Any], let usage = message["usage"] as? [String: Any] else { return nil }
        let model = message["model"] as? String ?? ""
        // "<synthetic>": a record Claude Code made itself (an error, an interruption), all zeros.
        guard !model.hasPrefix("<") else { return nil }
        let used = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .reduce(0) { $0 + max(0, int(usage[$1]) ?? 0) }
        guard used > 0 else { return nil }
        let window = claudeWindow(model, used: used)
        let left = window.map { 100 - min(100, Int((Double(used) * 100 / Double($0)).rounded())) }
        return TranscriptContext(used: used, window: window, left: left, source: "claude-estimate")
    }

    /// One Codex rollout record: a context figure, a compaction, or nil.
    static func codex(_ text: String) -> TranscriptContext? {
        let isCount = text.contains("\"token_count\"")
        guard isCount || text.contains("\"compacted\""), let d = object(text) else { return nil }
        if d["type"] as? String == "compacted" { return TranscriptContext(source: "codex", compacted: true) }
        guard isCount, d["type"] as? String == "event_msg", let p = d["payload"] as? [String: Any],
              p["type"] as? String == "token_count",
              // `info` is null on a count sent before the first model call.
              let info = p["info"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any],
              let used = int(last["total_tokens"]), used >= 0 else { return nil }
        let window = int(info["model_context_window"]).flatMap { $0 > 0 ? $0 : nil }
        return TranscriptContext(used: used, window: window, left: window.map { codexLeft(used: used, window: $0) }, source: "codex")
    }

    /// Kimi Code (0.33.0): each model call's `usage.record`; its window is not in the record.
    static func kimi(_ text: String) -> TranscriptContext? {
        guard text.contains("\"usage.record\"") || text.contains("\"context.apply_compaction\""), let d = object(text),
              (d["agentId"] as? String ?? "main") == "main" else { return nil }
        if d["type"] as? String == "context.apply_compaction" { return TranscriptContext(source: "kimi", compacted: true) }
        guard d["type"] as? String == "usage.record", let usage = d["usage"] as? [String: Any] else { return nil }
        let used = ["inputOther", "inputCacheRead", "inputCacheCreation", "output"].reduce(0) { $0 + max(0, int(usage[$1]) ?? 0) }
        return used > 0 ? TranscriptContext(used: used, source: "kimi") : nil
    }
    /// MiniMax Code (0.33.0): an assistant message's `usage`.
    static func minimax(_ text: String) -> TranscriptContext? {
        guard text.contains("\"usage\""), let message = object(text)?["message"] as? [String: Any], message["role"] as? String == "assistant",
              let usage = message["usage"] as? [String: Any] else { return nil }
        let used = ["input", "cacheRead", "cacheWrite", "output"].reduce(0) { $0 + max(0, int(usage[$1]) ?? 0) }
        return used > 0 ? TranscriptContext(used: used, source: "minimax") : nil
    }

    /// Codex's own "% left": the baseline comes off the window and off what is used.
    static func codexLeft(used: Int, window: Int) -> Int {
        guard window > codexBaseline else { return 0 }
        let effective = window - codexBaseline
        let remaining = max(0, effective - max(0, used - codexBaseline))
        return min(100, max(0, Int((Double(remaining) * 100 / Double(effective)).rounded())))
    }

    /// The context window of a Claude model, from its id (Claude Code records none). 1M: the
    /// `[1m]` variants and the models whose window is 1M (Opus and Sonnet 4.6 on, Haiku 5 on,
    /// Fable, Mythos); 200k: the older ones. Measured with Claude Code 2.1.327's status line
    /// (2026-11-18): claude-opus-5-5 1 000 000 with or without `[1m]`, claude-haiku-4-5 200 000.
    /// A context already past the estimate means the session runs a larger window: 1M if it fits.
    /// nil: a model this does not know (the phone then shows the token count only).
    static func claudeWindow(_ model: String, used: Int = 0) -> Int? {
        let id = model.lowercased()
        var window: Int?
        if id.contains("[1m]") { window = 1_000_000 }
        else if let r = id.range(of: "claude-") {
            let parts = id[r.upperBound...].split(separator: "-").map(String.init)
            if let first = parts.first, Int(first) != nil { window = 200_000 }   // claude-3-5-sonnet-…, claude-2…
            else if let family = parts.first, parts.count >= 2, let major = Int(parts[1]) {
                // A third part of one or two digits is the minor version; eight digits are a date.
                let minor = parts.count >= 3 && parts[2].count <= 2 ? Int(parts[2]) ?? 0 : 0
                let version = major * 10 + minor
                switch family {
                case "opus", "sonnet": window = version >= 46 ? 1_000_000 : 200_000
                case "haiku": window = version >= 50 ? 1_000_000 : 200_000
                case "fable", "mythos": window = 1_000_000
                default: window = nil
                }
            } else if let family = parts.first, ["fable", "mythos"].contains(family) { window = 1_000_000 }
        }
        if let estimate = window, used > estimate { return used <= 1_000_000 ? 1_000_000 : nil }
        return window
    }

    private static func object(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    /// A JSON integer (not a boolean, not a fraction).
    private static func int(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 1e15 else { return nil }
        return n.intValue
    }
}

extension TranscriptProbe {
    /// The `context` a transcript reply would carry for these JSONL lines (nil: none).
    public static func context(agent: String, jsonl: String) -> [String: Any]? {
        var lines: [TranscriptLine] = [], offset = 0
        for part in jsonl.split(separator: "\n", omittingEmptySubsequences: false) {
            if !part.isEmpty { lines.append(TranscriptLine(offset: offset, text: String(part))) }
            offset += part.utf8.count + 1
        }
        return ContextMeter.scan(lines, agent: agent)?.json
    }
    public static func claudeWindow(_ model: String, used: Int = 0) -> Int? { ContextMeter.claudeWindow(model, used: used) }
    public static func codexLeft(used: Int, window: Int) -> Int { ContextMeter.codexLeft(used: used, window: window) }
}
