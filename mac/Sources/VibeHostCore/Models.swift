import CryptoKit
import Darwin
import Foundation

/// The models and effort levels a session's agent offers (helper 0.10.0+), for the phone's picker.
/// Read-only. Claude Code: its aliases (the ones `/model` takes), the levels `/effort` takes, the
/// default in `~/.claude/settings.json`, and the models this session has already used. Codex: its
/// own catalog cache (`~/.codex/models_cache.json`, what its /model picker lists, per-model effort
/// levels), the defaults in `~/.codex/config.toml` (both under the session's CODEX_HOME when its
/// process has one, 0.11.4) and the models this rollout has used. Nothing else in those files is read out.
enum ModelCatalog {
    /// Claude Code 2.1.x: what `/model <alias>` accepts. Descriptions follow its own picker.
    static let claudeModels: [(id: String, name: String, description: String)] = [
        ("default", "默认（推荐）", "Claude Code 当前的默认模型"),
        ("opus", "Opus", "复杂工作与日常任务"),
        ("sonnet", "Sonnet", "简单任务最省"),
        ("haiku", "Haiku", "最快，适合小问题"),
        ("fable", "Fable", "最难的问题"),
        ("opusplan", "Opus 计划 · Sonnet 执行", "计划阶段用 Opus，执行用 Sonnet"),
        ("opus[1m]", "Opus · 1M 上下文", "百万字上下文"),
        ("sonnet[1m]", "Sonnet · 1M 上下文", "百万字上下文"),
    ]
    /// English and Spanish names and descriptions of `claudeModels` (0.13.0, the request's `lang`),
    /// by id. Model names (Opus, Sonnet…) are Claude Code's own and stay.
    static let claudeModelText: [String: (en: (String, String), es: (String, String))] = [
        "default": (("Default (recommended)", "Claude Code’s current default model"),
                    ("Predeterminado (recomendado)", "El modelo predeterminado actual de Claude Code")),
        "opus": (("Opus", "Complex work and everyday tasks"), ("Opus", "Trabajo complejo y tareas diarias")),
        "sonnet": (("Sonnet", "Most economical for simple tasks"), ("Sonnet", "El más económico para tareas sencillas")),
        "haiku": (("Haiku", "Fastest, for quick questions"), ("Haiku", "El más rápido, para preguntas breves")),
        "fable": (("Fable", "The hardest problems"), ("Fable", "Los problemas más difíciles")),
        "opusplan": (("Opus plans · Sonnet executes", "Opus for planning, Sonnet for carrying out the plan"),
                     ("Opus planifica · Sonnet ejecuta", "Opus para planificar, Sonnet para ejecutar")),
        "opus[1m]": (("Opus · 1M context", "A context of a million tokens"), ("Opus · contexto de 1M", "Un contexto de un millón de tokens")),
        "sonnet[1m]": (("Sonnet · 1M context", "A context of a million tokens"), ("Sonnet · contexto de 1M", "Un contexto de un millón de tokens")),
    ]
    /// Claude Code 2.1.x: what `/effort <level>` accepts, in its order.
    static let claudeEfforts: [(id: String, description: String)] = [
        ("low", "快而直接，开销最小"), ("medium", "速度与深度的平衡（默认）"), ("high", "更深入的推理"),
        ("xhigh", "再深一层（支持的模型）"), ("max", "最深（支持的模型）"), ("auto", "按模型自己的默认"),
    ]
    static let claudeEffortText: [String: (en: String, es: String)] = [
        "low": ("Quick and direct, lowest cost", "Rápido y directo, el menor coste"),
        "medium": ("A balance of speed and depth (default)", "Equilibrio entre velocidad y profundidad (predeterminado)"),
        "high": ("Deeper reasoning", "Razonamiento más profundo"),
        "xhigh": ("One level deeper (supported models)", "Un nivel más profundo (modelos compatibles)"),
        "max": ("Deepest (supported models)", "El más profundo (modelos compatibles)"),
        "auto": ("The model’s own default", "El valor predeterminado del propio modelo"),
    ]
    static let maxTail = 2 * 1024 * 1024

    /// Bound the read itself, not just parsing after an unbounded allocation.
    private static func read(_ path: String, limit: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    /// `codexHome`: the session's Codex folder as its process sees it (CODEX_HOME, from its transcript
    /// location), else `~/.codex`.
    /// `language` (0.13.0): Kitestring's own names and descriptions (Claude's list); Codex's catalog
    /// is Codex's own text and stays as it is.
    /// `snapshots`: the helper's folder for the newest Codex client's catalog.
    static func list(agent: String, home: String, transcriptPath: String?, codexHome: String? = nil,
                     language: HostLanguage = .zh, snapshots: String? = nil) -> [String: Any] {
        agent == "codex" ? codex(home: home, transcriptPath: transcriptPath, codexHome: codexHome, snapshots: snapshots)
                         : claude(home: home, transcriptPath: transcriptPath, language: language)
    }

    static func claude(home: String, transcriptPath: String?, language: HostLanguage = .zh) -> [String: Any] {
        var defaults: [String: Any] = [:]
        if let data = read(home + "/.claude/settings.json", limit: 1024 * 1024),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let model = Transcript.ident(object["model"] as? String, 64) { defaults["model"] = model }
            if let effort = Transcript.ident(object["effortLevel"] as? String, 16) { defaults["effort"] = effort }
        }
        var seen: [[String: Any]] = []
        if let transcriptPath { seen = modelsSeen(transcriptPath) }
        return ["agent": "claude", "source": "builtin", "persists": true,
                "models": claudeModels.map { model -> [String: Any] in
                    let text = claudeModelText[model.id].map { language == .es ? $0.es : $0.en }
                    let (name, description) = language == .zh ? (model.name, model.description) : text ?? (model.name, model.description)
                    return ["id": model.id, "name": name, "description": description]
                },
                "efforts": claudeEfforts.map { effort -> [String: Any] in
                    let text = claudeEffortText[effort.id].map { language == .es ? $0.es : $0.en }
                    return ["id": effort.id, "description": language == .zh ? effort.description : text ?? effort.description]
                },
                "default": defaults, "seen": seen]
    }

    /// The models a Claude session has used, with the names Claude Code gave them: its "model"
    /// attachment records (`identity.modelId` + `marketingName`) in the file's tail, newest first.
    static func modelsSeen(_ path: String) -> [[String: Any]] {
        var out: [[String: Any]] = [], ids: Set<String> = []
        for line in tailLines(path).reversed() {
            // Only model attachment records need JSON decoding; never mine arbitrary message text.
            guard line.range(of: Data("\"identity\"".utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "attachment",
                  let attachment = object["attachment"] as? [String: Any], attachment["type"] as? String == "model",
                  let identity = attachment["identity"] as? [String: Any],
                  let id = identity["modelId"] as? String, ModelSwitch.validModel(id),
                  let name = Transcript.ident(identity["marketingName"] as? String, 64),
                  ids.insert(id).inserted else { continue }
            out.append(["id": id, "name": name])
            if out.count >= 12 { break }
        }
        return out
    }
    /// The models a Codex session has used (0.11.4): the `turn_context` records (each turn's model
    /// slug) in the rollout's tail, newest first, named as the catalog names them (else the slug).
    static func codexModelsSeen(_ path: String, names: [String: String]) -> [[String: Any]] {
        var out: [[String: Any]] = [], ids: Set<String> = []
        for line in tailLines(path).reversed() {
            guard line.range(of: Data("\"turn_context\"".utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "turn_context", let payload = object["payload"] as? [String: Any],
                  let id = Transcript.ident(payload["model"] as? String, 64), ModelSwitch.validModel(id),
                  ids.insert(id).inserted else { continue }
            out.append(["id": id, "name": names[id] ?? id])
            if out.count >= 12 { break }
        }
        return out
    }
    /// The complete lines of a transcript's last `maxTail` bytes.
    private static func tailLines(_ path: String) -> [Data.SubSequence] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxTail) ? size - UInt64(maxTail) : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: maxTail), !data.isEmpty else { return [] }
        var lines = data.split(separator: 10, omittingEmptySubsequences: false)
        // A tail may start in the middle of a record: never interpret that fragment.
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    /// `snapshots`: the helper's own folder for the newest-client catalog snapshot (see
    /// `CodexSnapshot`); nil reads the live cache only.
    static func codex(home: String, transcriptPath: String? = nil, codexHome: String? = nil,
                      snapshots: String? = nil, now: Date = Date()) -> [String: Any] {
        var models: [[String: Any]] = []
        var fetched: Any = NSNull()
        let config = codexHome ?? home + "/.codex"
        var live = CodexSnapshot(clientVersion: nil, fetchedAt: nil, savedAt: now, models: [])
        if let data = read(config + "/models_cache.json", limit: 4 * 1024 * 1024),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            live.fetchedAt = object["fetched_at"] as? String
            live.clientVersion = Transcript.ident(object["client_version"] as? String, 32)
            let entries = (object["models"] as? [[String: Any]] ?? []).filter { ($0["visibility"] as? String ?? "list") == "list" }
                .sorted { ($0["priority"] as? Int ?? Int.max) < ($1["priority"] as? Int ?? Int.max) }
            for entry in entries.prefix(40) {
                guard let slug = Transcript.ident(entry["slug"] as? String, 64), ModelSwitch.validModel(slug) else { continue }
                var m: [String: Any] = ["id": slug, "name": Transcript.ident(entry["display_name"] as? String, 64) ?? slug]
                if let d = entry["description"] as? String, !d.isEmpty { m["description"] = Transcript.oneLine(d, 120) }
                if let levels = entry["supported_reasoning_levels"] as? [[String: Any]] {
                    m["efforts"] = levels.compactMap { level -> [String: Any]? in
                        guard let id = Transcript.ident(level["effort"] as? String, 16), ModelSwitch.validEffort(id) else { return nil }
                        var e: [String: Any] = ["id": id]
                        if let d = level["description"] as? String, !d.isEmpty { e["description"] = Transcript.oneLine(d, 120) }
                        return e
                    }
                }
                if let d = Transcript.ident(entry["default_reasoning_level"] as? String, 16) { m["default_effort"] = d }
                if let p = entry["priority"] as? Int { m["priority"] = p }
                live.models.append(m)
            }
        }
        // Two Codex clients (the CLI and the one inside ChatGPT.app) rewrite the same cache, each
        // with its own release's catalog: an older client's list does not replace a newer one's.
        let chosen = snapshots.map { CodexSnapshot.choose(live: live, directory: $0, codexHome: config, now: now) } ?? live
        models = chosen.models.map { var m = $0; m.removeValue(forKey: "priority"); return m }
        if let at = chosen.fetchedAt { fetched = at }
        var defaults: [String: Any] = [:]
        if let data = read(config + "/config.toml", limit: 1024 * 1024) {
            // Top-level `model = "…"` and `model_reasoning_effort = "…"` only (a profile's section is
            // another context); no other line of the file is interpreted.
            for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("[") { break }
                for (key, field) in [("model", "model"), ("model_reasoning_effort", "effort")] {
                    guard let r = line.range(of: "^\(key)\\s*=\\s*\"([^\"]{1,64})\"", options: .regularExpression) else { continue }
                    let value = String(line[r]).split(separator: "\"")
                    if value.count >= 2 { defaults[field] = String(value[1]) }
                }
            }
        }
        let source = models.isEmpty ? "none" : "catalog"   // the catalog's, before the default is added
        // The configured default is always offered (its Codex may be newer than the catalog's writer).
        if let model = defaults["model"] as? String, ModelSwitch.validModel(model), !models.contains(where: { $0["id"] as? String == model }) {
            let entry = codexEntry(model)
            if models.count >= 40 { models.removeLast() }   // the reply stays within its 40 models
            models.insert(entry, at: 0)
        }
        var seen: [[String: Any]] = []
        if let transcriptPath {
            var names: [String: String] = [:]
            for m in models { if let id = m["id"] as? String, let name = m["name"] as? String { names[id] = name } }
            seen = codexModelsSeen(transcriptPath, names: names)
        }
        return ["agent": "codex", "source": source, "persists": true,
                "models": models, "efforts": [], "default": defaults, "seen": seen, "fetched_at": fetched]
    }
    /// A picker entry for a Codex model the catalog does not list: named as the iPhone names it
    /// ("gpt-6.3-astra" → "GPT-6.3-Astra"). No `efforts`: they mean what that model supports, and
    /// nothing says so (the phone then hides the effort section and a switch keeps the effort).
    static func codexEntry(_ id: String) -> [String: Any] { ["id": id, "name": codexDisplayName(id)] }
    /// `ios/App/Model.swift` `displayName`, its "gpt-" rule; other ids stay as they are.
    static func codexDisplayName(_ id: String) -> String {
        guard id.hasPrefix("gpt-") else { return id }
        return id.split(separator: "-").map { $0 == "gpt" ? "GPT" : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "-")
    }
}

/// Switches a session's model / effort through the agent's own keyboard commands, reading the
/// screen to confirm each step. Claude Code: `/model <id>` and `/effort <level>` (its text form
/// saves the choice as the default for new sessions, as typing it would). Codex: `/model`, then its
/// picker — the row whose name matches, the effort row, Enter — each screen checked before the next
/// key; a screen that does not match backs out (Esc) and reports where it stopped. Nothing is typed
/// while Codex is working (Esc would interrupt it), and never more than the keys described here.
struct ModelSwitch {
    let tmux: Tmux
    let pane: Pane
    /// The language of the switch's own notes (0.13.0, the request's `lang`); the agent's lines stay.
    var language: HostLanguage = .zh
    /// How long the agent gets to answer a step before the step is reported unconfirmed.
    var stepTimeout: TimeInterval = 5
    var pollInterval: useconds_t = 150_000

    static func validModel(_ s: String) -> Bool {
        s.count <= 64 && s.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._:\[\]-]*\z"#, options: .regularExpression) != nil
    }
    static func validEffort(_ s: String) -> Bool { s.range(of: #"\A[a-z]{1,16}\z"#, options: .regularExpression) != nil }

    func apply(agent: String, model: String?, effort: String?) throws -> [String: Any] {
        switch agent {
        case "codex": return try codex(model: model, effort: effort)
        case "claude": return try claude(model: model, effort: effort)
        default: throw HostError("bad_request", "终端会话没有模型可选")
        }
    }

    // MARK: Claude Code

    func claude(model: String?, effort: String?) throws -> [String: Any] {
        var applied: [String: Any] = [:], notes: [String] = [], verified = true, queued = false
        func step(_ command: String, confirm: String, reject: String, record: (String) -> Void) throws {
            try waitForInputLine(command)
            // Read once the input line is there (R3 review L4): what Claude drew while it started
            // (an old 「Set model to」 among it) is not its answer to this command.
            // Build 85: with 300 lines of scrollback, so an earlier identical confirmation that the
            // answer scrolls off the top still counts as old (slow log: 7 switches waited out 5 s).
            let before = try tmux.screen(pane, back: Self.scrollback)
            try tmux.sendLiteral(pane, command)
            try confirmTyped(command)
            try tmux.sendKey(pane, "Enter")
            guard let line = try waitForLine(matching: "(\(confirm))|(\(reject))", notIn: before) else {
                verified = false
                // Typed while Claude works: it runs when the turn ends (its queue), so no answer yet.
                if (try tmux.screen(pane)).contains("queued messages") { queued = true }
                notes.append(language.pick("已输入 \(command)，还没看到 Claude 的回应", "Typed \(command); no answer from Claude yet.",
                                           "Se escribió \(command); Claude aún no ha respondido."))
                return
            }
            if line.range(of: reject, options: .regularExpression) != nil {
                throw HostError("model_rejected", Transcript.oneLine(line.replacingOccurrences(of: "⎿", with: "").trimmingCharacters(in: .whitespaces), 200))
            }
            record(line)
            notes.append(Transcript.oneLine(line.replacingOccurrences(of: "⎿", with: "").trimmingCharacters(in: .whitespaces), 200))
        }
        // `applied` names what was typed; a confirmation adds the agent's own name for it.
        if let model {
            applied["model"] = model
            try step("/model \(model)", confirm: #"Set model to|Kept model as"#, reject: #"Unknown model|Invalid model|Invalid argument|not (?:a )?(?:valid|known) model|Model .{1,60} (?:is not|isn't) available|Cannot switch"#) { line in
                let outcome = Transcript.claudeSwitchOutcome(line.replacingOccurrences(of: "⎿", with: "").trimmingCharacters(in: .whitespaces))
                if let name = outcome.modelName { applied["model_name"] = name }
            }
        }
        if let effort {
            applied["effort"] = effort
            try step("/effort \(effort)", confirm: #"Set effort level to|Effort set to|Effort level set to"#, reject: #"Unknown effort|Invalid argument|Effort '.{1,20}' exceeds|Failed to set effort|Not applied"#) { line in
                let outcome = Transcript.claudeSwitchOutcome(line.replacingOccurrences(of: "⎿", with: "").trimmingCharacters(in: .whitespaces))
                if let level = outcome.effort { applied["effort"] = level }
            }
        }
        return ["ok": true, "agent": "claude", "verified": verified, "queued": queued, "applied": applied, "note": notes.joined(separator: "\n")]
    }

    /// Enter submits the whole input box: pressed only when the box holds exactly `command`.
    /// Text already there (typed at the Mac) or written at the same moment would go with it —
    /// measured: "/effort high只回复 A2", rejected as one argument, the message lost with it.
    /// Otherwise the command is erased again where it can be, and the switch reports why.
    func confirmTyped(_ command: String) throws {
        let start = ProcessInfo.processInfo.systemUptime
        var window = min(stepTimeout, 1.5), line = "", seen = ""
        repeat {
            usleep(80_000)
            let asked = ProcessInfo.processInfo.systemUptime
            line = try tmux.cursorLine(pane)
            let now = ProcessInfo.processInfo.systemUptime, text = Self.inputText(line)
            if text == command { return }
            // 0.11.3: under load one look (two tmux calls) can take a good part of a fixed window.
            // The window grows with the slowest look, and stays open while the echo is still
            // arriving (the box holds a growing beginning of the command); never past stepTimeout.
            window = max(window, min(stepTimeout, 8 * (now - asked)))
            if let text, !text.isEmpty, text != seen, command.hasPrefix(text) { window = max(window, min(stepTimeout, now - start + 0.5)) }
            seen = text ?? ""
        } while ProcessInfo.processInfo.systemUptime - start < window
        if line.hasSuffix(command), Self.inputText(line) != nil {
            for _ in 0..<command.count { try tmux.sendKey(pane, "BSpace") }
            throw HostError("input_not_empty", "Claude 的输入框里还有别的文字，没有切换：先清空输入框（或发出那条消息）再试")
        }
        throw HostError("input_unconfirmed", "没在 Claude 的输入框里看到 \(command)，没有按回车：请到终端看一眼")
    }
    /// Keys go in only once the cursor sits on Claude's input line (0.11.3). Typed before Claude has
    /// drawn it (still starting, or redrawing its prompt just after the previous answer: seen under
    /// load) the echo lands on a bare line and the prompt after it ("/model opus❯ "), which no wait
    /// can confirm. Waits up to stepTimeout; a screen that never shows the input line gets nothing typed.
    func waitForInputLine(_ command: String) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + stepTimeout
        while true {
            if Self.inputText(try tmux.cursorLine(pane)) != nil { return }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            usleep(80_000)
        }
        throw HostError("input_unconfirmed", "没在 Claude 的输入框里看到 \(command)，没有按回车：请到终端看一眼")
    }
    /// What Claude Code's input line holds ("❯ text"), nil for a line that is not its input line.
    static func inputText(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "❯" || first == ">" else { return nil }
        return trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    // MARK: Codex

    struct Row { let number: Int; let name: String; let current: Bool; let selected: Bool }

    /// "› 2. GPT-6-Astra (current)  Frontier intelligence…" → number, name, markers.
    static func rows(_ screen: String) -> [Row] {
        var out: [Row] = []
        for raw in screen.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let selected = line.hasPrefix("›") || line.hasPrefix(">") || line.hasPrefix("❯")
            let body = selected ? line.dropFirst().trimmingCharacters(in: .whitespaces) : line
            guard let r = body.range(of: #"^(\d{1,2})\.\s+"#, options: .regularExpression), let number = Int(body[r].filter(\.isNumber)) else { continue }
            // The name ends at two spaces (the description column) or the end of the line.
            var rest = String(body[r.upperBound...])
            if let gap = rest.range(of: "  ") { rest = String(rest[..<gap.lowerBound]) }
            var name = rest.trimmingCharacters(in: .whitespaces)
            var current = false
            for marker in ["(current)", "(default)"] where name.hasSuffix(marker) {
                name = String(name.dropLast(marker.count)).trimmingCharacters(in: .whitespaces); current = true
            }
            guard !name.isEmpty else { continue }
            out.append(Row(number: number, name: name, current: current, selected: selected))
        }
        return out
    }
    /// Codex's effort row labels for its config values.
    static let effortLabels: [String: String] = ["low": "low", "medium": "medium", "high": "high", "xhigh": "extra high", "max": "max", "ultra": "ultra"]

    func codex(model: String?, effort: String?) throws -> [String: Any] {
        var screen = try tmux.screen(pane)
        if screen.contains("esc to interrupt") { throw HostError("agent_busy", "Codex 正在工作，等它停下再切换模型") }
        if screen.contains("Select Model and Effort") || screen.contains("Select Reasoning Level") {
            throw HostError("picker_open", "终端里已经打开了模型选择，请到终端里完成或按 Esc")
        }
        // 0.11.4: as for Claude, Enter only when the composer holds exactly "/model": text the
        // user has in it (typed at the Mac) would be submitted, or lost, with the command.
        try waitForCodexComposer()
        let before = try tmux.screen(pane)
        try tmux.sendLiteral(pane, "/model")
        try confirmCodexTyped("/model")
        usleep(150_000)   // its command popup settles; Enter takes /model from it or from the line
        try tmux.sendKey(pane, "Enter")
        // "Waiting for startup" means the picker is coming; give it longer than a step.
        let started = ProcessInfo.processInfo.systemUptime
        var startupDeadline = started + stepTimeout
        var modelRows: [Row] = []
        while ProcessInfo.processInfo.systemUptime < startupDeadline {
            screen = try tmux.screen(pane)
            if screen.contains("Select Model and Effort") { modelRows = Self.rows(screen); if !modelRows.isEmpty { break } }
            if screen.contains("Waiting for startup") { startupDeadline = started + max(stepTimeout, 10) }
            usleep(pollInterval)
        }
        guard !modelRows.isEmpty else {
            try backOut(typed: "/model", screen: screen)
            throw HostError("picker_unavailable", "Codex 没有打开模型选择（\(Transcript.oneLine(lastLines(screen, 2), 160))）")
        }
        let target: Row?
        if let model { target = modelRows.first { $0.name.lowercased() == model.lowercased() } ?? modelRows.first { $0.name.lowercased().replacingOccurrences(of: " ", with: "-") == model.lowercased() } }
        else { target = modelRows.first(where: \.current) ?? modelRows.first(where: \.selected) }
        guard let target else {
            try tmux.sendKey(pane, "Escape")
            throw HostError("model_not_listed", "Codex 的列表里没有 \(model ?? "当前模型")：\(modelRows.map(\.name).joined(separator: "、"))")
        }
        try move(to: target, in: modelRows, screen: &screen, title: "Select Model and Effort")
        try tmux.sendKey(pane, "Enter")
        // Step two: the effort rows for that model.
        var deadline = Date().addingTimeInterval(stepTimeout)
        var effortRows: [Row] = []
        while Date() < deadline {
            screen = try tmux.screen(pane)
            if screen.contains("Select Reasoning Level") { effortRows = Self.rows(screen); if !effortRows.isEmpty { break } }
            usleep(pollInterval)
        }
        guard !effortRows.isEmpty else {
            try backOut(typed: nil, screen: screen)
            throw HostError("picker_mismatch", "选了模型后没有出现推理强度列表（\(Transcript.oneLine(lastLines(screen, 2), 160))）")
        }
        var effortTarget: Row?
        if let effort {
            let label = Self.effortLabels[effort] ?? effort
            effortTarget = effortRows.first { $0.name.lowercased() == label }
            if effortTarget == nil, let more = effortRows.first(where: { $0.name.lowercased().hasPrefix("more") }) {
                // Max / Ultra sit under "More reasoning…": open it and look again.
                try move(to: more, in: effortRows, screen: &screen, title: "Select Reasoning Level")
                try tmux.sendKey(pane, "Enter")
                deadline = Date().addingTimeInterval(stepTimeout)
                while Date() < deadline {
                    screen = try tmux.screen(pane)
                    let rows = Self.rows(screen)
                    if let found = rows.first(where: { $0.name.lowercased() == label }) { effortRows = rows; effortTarget = found; break }
                    usleep(pollInterval)
                }
            }
        } else { effortTarget = effortRows.first(where: \.current) ?? effortRows.first(where: \.selected) }
        guard let effortTarget else {
            try backOut(typed: nil, screen: screen); try backOut(typed: nil, screen: screen)
            throw HostError("effort_not_listed", "\(target.name) 没有 \(effort ?? "默认") 这一档：\(effortRows.map(\.name).joined(separator: "、"))")
        }
        try move(to: effortTarget, in: effortRows, screen: &screen, title: "Select Reasoning Level")
        try tmux.sendKey(pane, "Enter")
        // Codex confirms with "Model changed to <slug> <effort>" (and its footer shows both).
        deadline = Date().addingTimeInterval(stepTimeout)
        var confirmed: (String, String)?
        while Date() < deadline {
            screen = try tmux.screen(pane)
            if let line = newLines(screen, notIn: before).last(where: { $0.contains("Model changed to") }),
               let r = line.range(of: #"Model changed to (\S+) (\S+)"#, options: .regularExpression) {
                let parts = line[r].split(separator: " ")
                if parts.count >= 5 { confirmed = (String(parts[3]), String(parts[4])) }
                break
            }
            usleep(pollInterval)
        }
        var applied: [String: Any] = ["model": target.name.lowercased(), "model_name": target.name]
        if let confirmed { applied["model"] = confirmed.0; applied["effort"] = confirmed.1 }
        else if let effort { applied["effort"] = effort }
        return ["ok": true, "agent": "codex", "verified": confirmed != nil, "queued": false, "applied": applied,
                "note": confirmed.map { language.pick("Model changed to \($0.0) \($0.1)", "Model changed to \($0.0) \($0.1)", "Modelo cambiado a \($0.0) \($0.1)") } ?? language.pick("已在选择器里选好，Codex 还没确认", "Selected in the picker; Codex hasn’t confirmed it yet.",
                                                                                         "Seleccionado en el selector; Codex aún no lo ha confirmado.")]
    }

    /// Codex's composer line (0.163, measured): "› " and what it holds; empty, a dimmed (SGR 2)
    /// placeholder ("Ask Codex to do anything"). `styled` is the line with its SGR attributes
    /// (`capture-pane -e`). `text`: what is not dimmed (the input); `shown`: everything after the
    /// prompt (a pasted block is a "[Pasted Content …]" token in colour, not dim: it is text). nil
    /// for a line that is not the composer's first line (a wrapped draft continues without "›").
    static func codexComposer(_ styled: String) -> (text: String, shown: String)? {
        composer(styled, prompts: ["›"])
    }
    static func composer(_ styled: String, prompts: Set<Unicode.Scalar>) -> (text: String, shown: String)? {
        var dim = false, prompt = false, text = "", shown = ""
        var scalars = styled.unicodeScalars[...]
        while let c = scalars.first {
            scalars = scalars.dropFirst()
            if c == "\u{1B}" {
                if scalars.first == "[" {
                    // CSI: parameters up to the final byte; only SGR (m) matters here.
                    scalars = scalars.dropFirst()
                    var params = ""
                    while let p = scalars.first, (0x30...0x3F).contains(p.value) { params.unicodeScalars.append(p); scalars = scalars.dropFirst() }
                    while let p = scalars.first, (0x20...0x2F).contains(p.value) { scalars = scalars.dropFirst() }
                    if scalars.first == "m" {
                        // RGB (38;2;r;g;b) and indexed colours may contain 2 or 22.
                        // They are colour arguments, not changes to the dim attribute.
                        var codes = params.split(separator: ";", omittingEmptySubsequences: false)[...]
                        while let code = codes.popFirst() {
                            if code == "38" || code == "48" || code == "58" {
                                guard let kind = codes.popFirst(), kind == "2" || kind == "5" else { return nil }
                                let count = kind == "2" ? 3 : 1
                                guard codes.count >= count else { return nil }
                                codes = codes.dropFirst(count)
                            } else if code == "2" { dim = true }
                            else if code == "" || code == "0" || code == "22" { dim = false }
                        }
                    }
                    if !scalars.isEmpty { scalars = scalars.dropFirst() }
                } else if scalars.first == "]" {
                    // OSC (a hyperlink): to BEL or ESC \.
                    while let p = scalars.first, p != "\u{07}", p != "\u{1B}" { scalars = scalars.dropFirst() }
                    if scalars.first == "\u{1B}" { scalars = scalars.dropFirst() }
                    if !scalars.isEmpty { scalars = scalars.dropFirst() }
                } else if !scalars.isEmpty { scalars = scalars.dropFirst() }
                continue
            }
            if !prompt {
                if c == " " { continue }
                guard prompts.contains(c) else { return nil }
                prompt = true; continue
            }
            shown.unicodeScalars.append(c)
            if !dim { text.unicodeScalars.append(c) }
        }
        guard prompt else { return nil }
        return (text.trimmingCharacters(in: .whitespaces), shown.trimmingCharacters(in: .whitespaces))
    }
    /// Nothing is typed until the cursor is on Codex's composer and it holds no text of the user's.
    func waitForCodexComposer() throws {
        let deadline = ProcessInfo.processInfo.systemUptime + stepTimeout
        while true {
            if let composer = Self.codexComposer(try tmux.cursorLine(pane, escapes: true)) {
                guard composer.text.isEmpty else {
                    throw HostError("input_not_empty", "Codex 的输入框里还有别的文字，没有切换：先清空输入框（或发出那条消息）再试")
                }
                return
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            usleep(80_000)
        }
        throw HostError("input_unconfirmed", "没在 Codex 的输入框里看到光标，没有输入 /model：请到终端看一眼")
    }
    /// Enter only when the composer shows exactly `command` (nothing else, dimmed or not); else the
    /// command is erased again where it can be, and the switch reports why.
    func confirmCodexTyped(_ command: String) throws {
        let start = ProcessInfo.processInfo.systemUptime
        var window = min(stepTimeout, 1.5), composer: (text: String, shown: String)?
        repeat {
            usleep(80_000)
            let asked = ProcessInfo.processInfo.systemUptime
            composer = Self.codexComposer(try tmux.cursorLine(pane, escapes: true))
            let now = ProcessInfo.processInfo.systemUptime
            if let composer, composer.shown == command, composer.text == command { return }
            window = max(window, min(stepTimeout, 8 * (now - asked)))
            if let text = composer?.text, !text.isEmpty, command.hasPrefix(text) { window = max(window, min(stepTimeout, now - start + 0.5)) }
        } while ProcessInfo.processInfo.systemUptime - start < window
        if let composer, composer.text.hasSuffix(command) {
            for _ in 0..<command.count { try tmux.sendKey(pane, "BSpace") }
            throw HostError("input_not_empty", "Codex 的输入框里还有别的文字，没有切换：先清空输入框（或发出那条消息）再试")
        }
        throw HostError("input_unconfirmed", "没在 Codex 的输入框里看到 \(command)，没有按回车：请到终端看一眼")
    }

    /// Moves the picker's cursor to `row` with ↑/↓ from where it is, then checks it got there.
    private func move(to row: Row, in rows: [Row], screen: inout String, title: String) throws {
        let from = rows.first(where: \.selected)?.number ?? rows.first?.number ?? row.number
        let steps = row.number - from
        for _ in 0..<min(abs(steps), 40) { try tmux.sendKey(pane, steps > 0 ? "Down" : "Up"); usleep(40_000) }
        let deadline = Date().addingTimeInterval(stepTimeout)
        while Date() < deadline {
            screen = try tmux.screen(pane)
            if screen.contains(title), Self.rows(screen).first(where: \.selected)?.number == row.number { return }
            usleep(pollInterval)
        }
        try backOut(typed: nil, screen: screen)
        throw HostError("picker_mismatch", "光标没有停在「\(row.name)」上")
    }
    /// Esc closes a picker; a command still in the composer is erased key by key (Esc could do
    /// more than close while Codex is in another state).
    private func backOut(typed: String?, screen: String) throws {
        if screen.contains("esc to interrupt") { return }
        if let typed, screen.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces).hasSuffix(typed) && $0.contains("›") }) {
            for _ in 0..<typed.count { try tmux.sendKey(pane, "BSpace") }
            return
        }
        try tmux.sendKey(pane, "Escape")
    }
    /// A line on screen now that was not there before (bounded, trimmed; later lines first).
    private func newLines(_ screen: String, notIn before: String) -> [String] {
        var had: [String: Int] = [:]
        for l in before.split(whereSeparator: \.isNewline) { had[l.trimmingCharacters(in: .whitespaces), default: 0] += 1 }
        var out: [String] = []
        for l in screen.split(whereSeparator: \.isNewline) {
            let t = l.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if let n = had[t], n > 0 { had[t] = n - 1; continue }
            out.append(t)
        }
        return out
    }
    static let scrollback = 300
    private func waitForLine(matching pattern: String, notIn before: String) throws -> String? {
        let deadline = Date().addingTimeInterval(stepTimeout)
        while Date() < deadline {
            let screen = try tmux.screen(pane, back: Self.scrollback)
            if let line = newLines(screen, notIn: before).first(where: { $0.range(of: pattern, options: .regularExpression) != nil }) { return line }
            usleep(pollInterval)
        }
        return nil
    }
    private func lastLines(_ screen: String, _ n: Int) -> String {
        screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(n).joined(separator: " / ")
    }
}

/// The newest Codex client's model catalog, kept by the helper. The Codex CLI and the
/// Codex inside ChatGPT.app share `<CODEX_HOME>/models_cache.json`, and each rewrites it with its
/// own release's catalog (measured: CLI 0.177.1 lists gpt-6.3-astra first, ChatGPT.app's 0.174.0
/// does not list it), so the file flips between them. The helper keeps the picker entries of the
/// highest `client_version` it has seen, one small file per CODEX_HOME in its own state folder,
/// and lists them while an older client's cache is live, for up to `maxAge` after that newer list
/// was last seen live. Nothing of Codex's is changed. The file holds the client version, its
/// `fetched_at`, the time it was last seen and the parsed picker entries (id, name, description,
/// efforts, default_effort, priority): never Codex's instructions, templates or account fields.
/// Every failure (missing, unreadable, corrupt, oversized, expired) means the live cache, as before.
struct CodexSnapshot {
    var clientVersion: String?
    var fetchedAt: String?
    var savedAt: Date
    var models: [[String: Any]]

    static let maxAge: TimeInterval = 30 * 24 * 3600
    static let limit = 256 * 1024
    /// A snapshot seen live again is rewritten at most this often (only to renew its age).
    static let refresh: TimeInterval = 3600

    /// "0.177.1" → [0, 177, 1]; a pre-release or build tail ("0.178.0-alpha.1", "+abc") is not
    /// compared. Anything else ("999invalid", "v1", "1..2") is no version: treated as missing.
    static func version(_ text: String?) -> [Int]? {
        guard let text, text.count <= 32,
              text.range(of: #"\A[0-9]{1,9}(\.[0-9]{1,9}){0,7}([-+][0-9A-Za-z.+-]*)?\z"#, options: .regularExpression) != nil else { return nil }
        let head = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        return head.split(separator: ".").compactMap { Int($0) }
    }
    /// Numeric dotted comparison, missing parts as 0: -1, 0 or 1.
    static func compare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    static func file(directory: String, codexHome: String) -> String {
        let key = (codexHome as NSString).standardizingPath
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory + "/codex-" + digest.prefix(32) + ".json"
    }

    /// The list to show: the live cache unless an older client wrote it while a newer client's
    /// snapshot (≤ `maxAge`) exists. A live cache from the snapshot's client or a newer one
    /// replaces the snapshot.
    /// Two helper processes (two phones asking at once) decide under one lock per snapshot, so an
    /// older client's list read first can never be written after a newer one's.
    static func choose(live: CodexSnapshot, directory: String, codexHome: String, now: Date) -> CodexSnapshot {
        guard version(live.clientVersion) != nil, !live.models.isEmpty else { return live }
        let path = file(directory: directory, codexHome: codexHome)
        guard (try? makeDir(directory)) != nil,
              let chosen = try? withFileLock(path + ".lock", timeout: 1, { decide(live: live, path: path, now: now) }) else { return live }
        return chosen
    }
    private static func decide(live: CodexSnapshot, path: String, now: Date) -> CodexSnapshot {
        guard let liveVersion = version(live.clientVersion) else { return live }
        let stored = load(path).flatMap { s -> CodexSnapshot? in
            let age = now.timeIntervalSince(s.savedAt)
            return age <= maxAge && age >= -86400 ? s : nil
        }
        if let stored, let storedVersion = version(stored.clientVersion), compare(liveVersion, storedVersion) < 0 { return stored }
        if stored == nil || stored?.clientVersion != live.clientVersion || stored?.fetchedAt != live.fetchedAt
            || !NSArray(array: stored?.models ?? []).isEqual(to: live.models) || now.timeIntervalSince(stored!.savedAt) >= refresh {
            save(live, to: path, now: now)
        }
        return live
    }

    static func load(_ path: String) -> CodexSnapshot? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["v"] as? Int == 1,
              let client = Transcript.ident(object["client_version"] as? String, 32), version(client) != nil,
              let saved = object["saved_at"] as? Double, saved.isFinite,
              let entries = object["models"] as? [[String: Any]], !entries.isEmpty, entries.count <= 40 else { return nil }
        var models: [[String: Any]] = []
        for entry in entries {
            // Re-checked as the live cache is: the file is the helper's, but never trusted further.
            guard let id = Transcript.ident(entry["id"] as? String, 64), ModelSwitch.validModel(id),
                  let name = Transcript.ident(entry["name"] as? String, 64) else { return nil }
            var m: [String: Any] = ["id": id, "name": name]
            if let d = entry["description"] as? String, !d.isEmpty { m["description"] = Transcript.oneLine(d, 120) }
            if let levels = entry["efforts"] as? [[String: Any]] {
                m["efforts"] = levels.compactMap { level -> [String: Any]? in
                    guard let e = Transcript.ident(level["id"] as? String, 16), ModelSwitch.validEffort(e) else { return nil }
                    var out: [String: Any] = ["id": e]
                    if let d = level["description"] as? String, !d.isEmpty { out["description"] = Transcript.oneLine(d, 120) }
                    return out
                }
            }
            if let d = Transcript.ident(entry["default_effort"] as? String, 16) { m["default_effort"] = d }
            if let p = entry["priority"] as? Int { m["priority"] = p }
            models.append(m)
        }
        return CodexSnapshot(clientVersion: client, fetchedAt: (object["fetched_at"] as? String).map { Transcript.oneLine($0, 64) },
                             savedAt: Date(timeIntervalSince1970: saved), models: models)
    }

    static func save(_ snapshot: CodexSnapshot, to path: String, now: Date) {
        var object: [String: Any] = ["v": 1, "client_version": snapshot.clientVersion ?? "", "saved_at": now.timeIntervalSince1970,
                                     "models": snapshot.models]
        if let at = snapshot.fetchedAt { object["fetched_at"] = Transcript.oneLine(at, 64) }
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), data.count <= limit else { return }
        try? atomicWrite(data, to: path)
    }
}
