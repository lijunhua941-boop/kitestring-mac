import Darwin
import Foundation

/// 「重置后继续」(helper 0.17.0, feature `continue_at`): when an agent stopped on its usage limit,
/// the phone asks for it to be resumed when the limit resets. The helper keeps the request in
/// state/continue/<session>.json and a `continue-runner` (inside the managed server, like
/// usage-runner) waits for that moment on the Mac, so the phone may be closed. At the moment it
/// types `continue` + Enter, only if the pane still shows a usage-limit message, no dialog is open
/// and the hooks do not report a turn under way: anything else means the user already dealt with it.
struct ContinueRequest: Codable, Equatable {
    var at: Int          // epoch seconds (the reset time the phone read from account_usage)
    let token: String    // one runner per request: a newer request retires the older runner
    let text: String
    // Public identity for a conditional cancel. Never use the runner token on the wire.
    var reference: String?
    var format: Int?
    var scheduled: Int?
    var activitySeq: Int?
    var activityAt: String?
    var failedTurn: String?
    func sameTurn(_ status: ActivityRecord?) -> Bool {
        activitySeq == status?.seq && activityAt == status?.at
    }
    var runner: Int32?
    var birth: String?
    var attempting: Bool?
    var running: Bool {
        guard let runner, runner > 1, let birth, !birth.isEmpty else { return false }
        return authProcessBirth(runner) == birth
    }
    var expired: Bool {
        let now = Int(Date().timeIntervalSince1970)
        // At most one hour after the reset. A stalled monitor or a clock jump
        // cannot make yesterday's command type itself today.
        return at < now - 3600 || at > now + ContinueSchedule.horizon
    }
}

struct ContinueOutcome: Codable, Equatable {
    let at: Int          // when the runner acted
    let result: String   // "sent" only when Enter reached tmux; other results never imply a send
    var token: String?
    var reference: String?
}

enum ContinueSchedule {
    static let grace = 30            // seconds after the reset before typing
    static let horizon = 8 * 86_400  // a weekly limit is at most a week away
    static let outcomeShown = 6 * 3600

    static func directory(_ paths: Paths) -> String { paths.state + "/continue" }
    static func requestPath(_ paths: Paths, _ id: String) -> String { directory(paths) + "/" + id + ".json" }
    static func outcomePath(_ paths: Paths, _ id: String) -> String { directory(paths) + "/" + id + ".last" }

    static func load(_ paths: Paths, _ id: String) -> ContinueRequest? {
        guard let data = smallFile(requestPath(paths, id)) else { return nil }
        guard let saved = try? JSONDecoder().decode(ContinueRequest.self, from: data), saved.text == "continue",
              validUUID(saved.token), (1_000_000_000...10_000_000_000).contains(saved.at),
              saved.reference.map({ validUUID($0) && $0.lowercased() != saved.token.lowercased() }) != false else { return nil }
        return saved
    }
    static func outcome(_ paths: Paths, _ id: String) -> ContinueOutcome? {
        guard let data = smallFile(outcomePath(paths, id)),
              let value = try? JSONDecoder().decode(ContinueOutcome.self, from: data),
              value.reference.map({ validUUID($0) && $0.lowercased() != value.token?.lowercased() }) != false else { return nil }
        let now = Int(Date().timeIntervalSince1970)
        return (now - outcomeShown...now + 5).contains(value.at) ? value : nil
    }
    private static func smallFile(_ path: String) -> Data? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 4096 else { return nil }
        return FileManager.default.contents(atPath: path)
    }
    static func locked<T>(_ paths: Paths, _ id: String, timeout: TimeInterval = 8, _ body: () throws -> T) throws -> T {
        try makeDir(directory(paths))
        return try withFileLock(directory(paths) + "/" + id + ".lock", timeout: timeout, body)
    }
    static func save(_ paths: Paths, _ id: String, _ request: ContinueRequest) throws {
        try makeDir(directory(paths))
        try atomicWrite(try JSONEncoder().encode(request), to: requestPath(paths, id))
        unlink(outcomePath(paths, id))
    }
    static func record(_ paths: Paths, _ id: String, token: String, result: String) throws {
        guard let request = load(paths, id), request.token == token else { return }
        let outcome = ContinueOutcome(at: Int(Date().timeIntervalSince1970), result: result, token: token, reference: request.reference)
        try atomicWrite(try JSONEncoder().encode(outcome), to: outcomePath(paths, id))
        unlink(requestPath(paths, id))
    }

    static func reply(_ fields: [String: Any], reference: String?) -> [String: Any] {
        var result = fields
        if let reference { result["continue_ref"] = reference }
        return result
    }

    static func timestamp(_ paths: Paths, _ id: String, _ request: ContinueRequest) -> Int {
        var info = stat()
        return lstat(requestPath(paths, id), &info) == 0 ? info.st_mtimespec.tv_sec : request.scheduled ?? request.at
    }

    /// Under the same lock as save/cancel. An older list must not replace an
    /// active job, one that hasn't acknowledged yet, or a newly finished job.
    static func idle(_ paths: Paths, _ id: String, observed: String?, now: Int) throws -> Bool {
        if let current = load(paths, id) {
            guard current.format == 2, !current.running else { return false }
            if current.attempting == true, !current.expired {
                throw HostError("continue_unconfirmed", "上次可能已经输入，请检查终端")
            }
            let stamp = timestamp(paths, id, current)
            if current.runner == nil, !current.expired, stamp > now - 4 { return false }
            let visible = (now - outcomeShown...now + 5).contains(stamp)
            return (visible ? current.reference : nil) == observed
        }
        var info = stat()
        guard lstat(requestPath(paths, id), &info) != 0, errno == ENOENT else { return false }
        return outcome(paths, id)?.reference == observed
    }

    /// A pre-upgrade job has no proof of ownership and can still type via the
    /// old binary. Retire *that token only*. Never mark an active replacement gone.
    static func indication(_ paths: Paths, _ id: String, live: Bool) -> [String: Any] {
        if let request = load(paths, id) {
            let now = Int(Date().timeIntervalSince1970)
            if request.format == nil {
                let retired = try? locked(paths, id, timeout: 0) { () -> Bool in
                    guard let old = load(paths, id), old.token == request.token, old.format == nil else { return false }
                    try record(paths, id, token: old.token, result: "legacy")
                    return load(paths, id) == nil
                }
                if retired != true { return ["continue_result": "unconfirmed", "continue_result_at": now] }
            } else if request.format == 2 {
                if live, !request.expired, request.running { return reply(["continue_at": request.at], reference: request.reference) }
                let stamp = timestamp(paths, id, request)
                guard (now - outcomeShown...now + 5).contains(stamp) else { return [:] }
                if request.runner == nil, now - stamp < 4, request.attempting != true, !request.expired { return [:] }
                let result = request.attempting == true ? "unconfirmed" : request.expired ? "expired" : "gone"
                return reply(["continue_result": result, "continue_result_at": stamp], reference: request.reference)
            } else { return [:] }
        }
        if let last = outcome(paths, id) {
            return reply(["continue_result": last.result, "continue_result_at": last.at], reference: last.reference)
        }
        return [:]
    }

    /// The limit came back early (a reset was redeemed): the runners that wait for it go now. They
    /// still look at the screen first.
    static func bringForward(_ paths: Paths, agent: String, host: HostService) {
        let now = Int(Date().timeIntervalSince1970)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory(paths))) ?? [] where name.hasSuffix(".json") {
            let id = String(name.dropLast(5))
            guard validUUID(id), let seen = load(paths, id), seen.at > now, (try? host.resolve(id))?.agent == agent else { continue }
            try? locked(paths, id) {
                guard var request = load(paths, id), request.token == seen.token, request.at > now, !request.expired,
                      request.attempting != true, request.running else { return }
                request.at = now
                try save(paths, id, request)
            }
        }
    }

    /// A usage-limit message among the last lines on screen (Claude Code: "Claude usage limit
    /// reached. Your limit will reset at 5pm", "5-hour limit reached · resets 3pm", "You've hit your
    /// limit"; Codex: "You've hit your usage limit … try again at 3:05 PM").
    static func limitShown(_ screen: String) -> Bool {
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        return limitStart(rows) != nil
    }

    private static func limitStart(_ rows: [String]) -> Int? {
        let prefixes = ["claudeusagelimitreached", "usagelimitreached", "limitreached",
                        "5-hourlimitreached", "opusweeklylimitreached", "weeklylimitreached", "sessionlimitreached",
                        "yourlimitwillreset", "you'vehityourlimit", "you'vehityourusagelimit",
                        "you'vehityourweeklylimit", "you'vehityoursessionlimit", "you'vehityour5-hourlimit",
                        "youhavehityourusagelimit", "ratelimitreached", "outofusage", "you'reoutofusage"]
        var remaining = 12
        for i in rows.indices.reversed() where !rows[i].isEmpty {
            guard remaining > 0 else { break }
            remaining -= 1
            let text = rows[i...].prefix(3).prefix(while: { !$0.isEmpty }).joined()
                .prefix(80).lowercased().replacingOccurrences(of: "’", with: "'")
                .filter { !$0.isWhitespace }.drop(while: { "⎿■●⚠︎️✖✗×!".contains($0) })
            if prefixes.contains(where: { text.hasPrefix($0) }) { return i }
        }
        return nil
    }

    /// CLI wrapping is independent of tmux soft wrapping. Match a whole, bounded
    /// paragraph, including the CLI's own reset time, across arbitrary line breaks.
    /// No free-form tail: another prompt, response or unrelated text stops the job.
    private static func notice(_ paragraph: String, agent: String) -> Bool {
        let compact = paragraph.lowercased().replacingOccurrences(of: "’", with: "'")
            .filter { !$0.isWhitespace }.drop(while: { "⎿■●⚠︎️✖✗×!".contains($0) })
        guard compact.utf8.count <= 1024 else { return false }
        let when = #"(?:[a-z]{3,9}\d{1,2}(?:st|nd|rd|th)?(?:,\d{4})?,?(?:at)?)?\d{1,2}(?::\d\d)?(?:am|pm)?(?:\([a-z0-9_+./:-]{1,64}\))?"#
        let reason = #"(?:claudeusagelimitreached|(?:usage|weekly|opusweekly|session|5-hour|rate)?limitreached|you(?:'ve|have)hityour(?:weekly|session|5-hour|usage)?limit|(?:you're)?outofusage)"#
        let expiry = "(?:(?:yourlimitwillresetat|resets(?:at)?|(?:or)?tryagainat)" + when + "|(?:or)?tryagainlater)"
        let offer: String
        if agent == "codex" {
            let url = #"https://chatgpt\.com/"#
            let upgrade = #"upgradeto(?:plus|pro)(?:tocontinueusingcodex)?\("# + url + #"explore/(?:plus|pro)\),?"#
            let visit = "visit" + url + #"(?:codex/)?settings/usageto(?:purchase|buy)morecredits"#
            offer = "(?:" + upgrade + "(?:" + visit + ")?|" + visit
                + "|togetmoreaccessnow,sendarequesttoyouradmin|tobuyadditionalcredits)?"
        } else {
            offer = ""
        }
        let extra = agent == "claude" ? #"(?:/upgradetoincreaseyourusagelimit|/extra-usagetocontinue|/extra-usagetofinishwhatyou'reworkingon)?"# : ""
        let pattern = #"\A(?:"# + reason + #"[.·∙,]?"# + offer + "(?:" + expiry + ")?|" + expiry + #")\.?"# + extra + #"\.?\z"#
        return String(compact).range(of: pattern, options: .regularExpression) != nil
    }

    static func stillAtLimit(_ screen: String, agent: String) -> Bool {
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let prompts: [Character] = agent == "codex" ? ["›"] : ["❯", ">"]
        guard let start = limitStart(rows) else { return false }
        // Unmarked prose on the previous row may be a wrapped quote. A
        // recognized prefix in the middle of a reply does not identify a notice.
        if start > 0, !rows[start - 1].isEmpty, !rows[start - 1].allSatisfy({ "─━╌".contains($0) }),
           !["⎿", "■", "⚠", "✖"].contains(where: rows[start].hasPrefix) { return false }
        var found = false, afterBorder = false, paragraph = rows[start], ended = false
        for line in rows.dropFirst(start + 1) {
            if let first = line.first, prompts.contains(first) {
                if found { return false }
                found = true
                continue
            }
            if line.hasPrefix("⏺") || line.hasPrefix("•") { return false }
            if found {
                // A cursor on an empty first line does not rule out a multiline
                // draft below it. Only a border or known status line can follow.
                if line.isEmpty || afterBorder { continue }
                if line.allSatisfy({ "─━╌".contains($0) }) { afterBorder = true; continue }
                if agent == "codex", line == "? for shortcuts" || (line.contains(" · ") &&
                    (line.hasPrefix("gpt") || line.contains("% left") || line.contains("context left"))) { continue }
                return false
            }
            if line.isEmpty || line.allSatisfy({ "─━╌".contains($0) }) { ended = true; continue }
            if agent == "claude",
               line.lowercased().range(of: #"^✻ [\p{L}\p{M}]+ for (?:[0-9]+(?:\.[0-9]+)?[hms] ?)+(?:· done [0-9:]+ ?(?:am|pm)?)?$"#,
                                       options: .regularExpression) != nil {
                ended = true
                continue
            }
            guard !ended, paragraph.utf8.count + line.utf8.count <= 2048 else { return false }
            paragraph += " " + line
        }
        return found && notice(paragraph, agent: agent)
    }

    static func composer(_ styled: String, agent: String) -> String? {
        let prompts: Set<Unicode.Scalar> = agent == "codex" ? ["›"] : ["❯", ">"]
        return ModelSwitch.composer(styled, prompts: prompts)?.text
    }
}

extension HostService {
    /// Codex 0.180.0 writes task_complete.error on a 429, even when
    /// UserPromptSubmit was the last hook. Read only the last complete event
    /// of this process's open rollout. An incomplete tail never proves a stop.
    func codexEnd(_ session: SessionRecord, _ pane: Pane, _ status: ActivityRecord?,
                  location: TranscriptLocation? = nil) -> (id: String, limited: Bool)? {
        guard session.agent == "codex", let status, ["working", "waiting"].contains(status.activity),
              let stamp = ActivityRecord.date(status.at), let since = ActivityRecord.date(status.since ?? status.at),
              let pid = Int32(exactly: pane.pid),
              let file = location ?? (try? transcriptLocation(session, pid: pid, exited: false)), file.agent == "codex" else { return nil }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat(), end = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size > 0 else { return nil }
        let count = Int(min(16_384, info.st_size))
        var bytes = [UInt8](repeating: 0, count: count)
        guard pread(fd, &bytes, count, info.st_size - Int64(count)) == count, bytes.last == 10 else { return nil }
        let newline = bytes.dropLast().lastIndex(of: 10)
        guard newline != nil || info.st_size == count else { return nil }
        let tail = Data(bytes[((newline ?? -1) + 1)..<(count - 1)])
        guard tail.range(of: Data("task_complete".utf8)) != nil,
              let row = try? JSONSerialization.jsonObject(with: tail) as? [String: Any],
              row["type"] as? String == "event_msg", let at = row["timestamp"] as? String,
              let finished = ActivityRecord.date(at), finished >= stamp, finished.timeIntervalSinceNow <= 5,
              let payload = row["payload"] as? [String: Any], payload["type"] as? String == "task_complete",
              let id = payload["turn_id"] as? String, UUID(uuidString: id) != nil, payload["root_turn_id"] as? String == id,
              let start = jsonInteger(payload["started_at"]), let stop = jsonInteger(payload["completed_at"]), stop >= start,
              abs(Double(start) - since.timeIntervalSince1970) <= 3, abs(Double(stop) - finished.timeIntervalSince1970) <= 2,
              let failure = payload["error"] as? [String: Any], let code = failure["codex_error_info"] as? String, !code.isEmpty,
              fstat(fd, &end) == 0, info.st_size == end.st_size, info.st_mtimespec.tv_sec == end.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == end.st_mtimespec.tv_nsec else { return nil }
        return (id, code == "usage_limit_exceeded")
    }

    /// RPC continue_at. Scheduling and cancellation share the final send lock. Once
    /// the runner owns input, a late cancellation cannot promise it prevented a send.
    func continueAt(_ params: [String: Any]) throws -> [String: Any] {
        guard let id = params["id"] as? String, validUUID(id) else { throw HostError("invalid_id", "无效的会话 UUID") }
        let s = try resolve(id)
        guard ["claude", "codex"].contains(s.agent) else { throw HostError("bad_request", "只有 Claude Code 和 Codex 会话可以重置后继续") }
        let observed = params["continue_ref"] as? String
        guard params["continue_ref"] == nil || observed.map(validUUID) == true else {
            throw HostError("bad_request", "无效的继续任务编号")
        }
        let changed = HostError("continue_changed", "继续任务已变化，请刷新")
        if let cancel = params["cancel"] {
            let expected = jsonInteger(params["if_at"])
            guard jsonBool(cancel) == true, params["at"] == nil, params["if_empty"] == nil,
                  params["if_at"] == nil || expected != nil else { throw HostError("bad_request", "cancel 须为 true") }
            try ContinueSchedule.locked(paths, s.id) {
                var info = stat()
                if observed == nil, expected == nil, lstat(ContinueSchedule.requestPath(paths, s.id), &info) != 0,
                   errno == ENOENT, ContinueSchedule.outcome(paths, s.id) == nil { return }
                guard let request = ContinueSchedule.load(paths, s.id), request.attempting != true,
                      observed == nil && expected == nil || request.reference == observed,
                      expected == nil || expected == request.at,
                      unlink(ContinueSchedule.requestPath(paths, s.id)) == 0 else { throw changed }
            }
            return ["cancelled": true]
        }
        let ifEmpty = jsonBool(params["if_empty"]) == true
        guard params["if_at"] == nil, params["if_empty"] == nil || ifEmpty, observed == nil || ifEmpty,
              jsonBool(params["at"]) == nil, let at = jsonInteger(params["at"]) else { throw HostError("bad_request", "缺少继续时间 at") }
        let now = Int(Date().timeIntervalSince1970)
        if ifEmpty, at <= now { throw HostError("continue_elapsed", "重置时间已过，请重新读取额度") }
        guard at > now - 3600, at < now + ContinueSchedule.horizon else { throw HostError("bad_request", "继续时间须在 8 天之内") }
        guard let pane = tmux.livePane(s, try tmux.panes()), !pane.dead else { throw HostError("session_gone", "会话已不存在") }
        let turn = ActivityStore(paths: paths).current(s, pane: pane)
        let failure = codexEnd(s, pane, turn)
        let reference = uuid()
        let request = ContinueRequest(at: at, token: uuid(), text: "continue", reference: reference, format: 2, scheduled: now,
                                      activitySeq: turn?.seq, activityAt: turn?.at, failedTurn: failure?.limited == true ? failure?.id : nil)
        try ContinueSchedule.locked(paths, s.id) {
            if ifEmpty {
                let current = Int(Date().timeIntervalSince1970)
                guard at > current else { throw HostError("continue_elapsed", "重置时间已过，请重新读取额度") }
                guard try ContinueSchedule.idle(paths, s.id, observed: observed, now: current) else { throw changed }
            }
            try ContinueSchedule.save(paths, s.id, request)
            do {
                let command = "exec </dev/null >/dev/null 2>&1; " + shellQuoted(helperExecutable) + " continue-runner " + s.id + " " + request.token + "; exit 0"
                if try tmux.run(["run-shell", "-b", command], timeout: 5).code != 0 {
                    _ = try AuthProcess(helperExecutable, ["continue-runner", s.id, request.token], detached: true)
                }
            } catch {
                unlink(ContinueSchedule.requestPath(paths, s.id))
                throw HostError("internal", "无法安排重置后继续")
            }
        }
        // tmux queues a shell even if exec will fail. Wait for this runner's own
        // acknowledgement or a matching result, and retire only our token on timeout.
        let end = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            if let current = ContinueSchedule.load(paths, s.id), current.token == request.token, current.running {
                return ["continue_at": current.at, "continue_ref": reference]
            }
            if let last = ContinueSchedule.outcome(paths, s.id), last.token == request.token {
                return ["continue_at": at, "continue_ref": reference, "continue_result": last.result]
            }
            usleep(25_000)
        } while ProcessInfo.processInfo.systemUptime < end
        return try ContinueSchedule.locked(paths, s.id) {
            if let current = ContinueSchedule.load(paths, s.id), current.token == request.token {
                if current.running { return ["continue_at": current.at, "continue_ref": reference] }
                unlink(ContinueSchedule.requestPath(paths, s.id))
            }
            if let last = ContinueSchedule.outcome(paths, s.id), last.token == request.token {
                return ["continue_at": at, "continue_ref": reference, "continue_result": last.result]
            }
            throw HostError("internal", "无法安排重置后继续")
        }
    }

    private func continueBlocked(_ session: SessionRecord) -> Bool {
        guard session.agent == "codex" else { return false }
        guard let settings = try? usageStore.settings() else { return true }
        guard settings.monitor && settings.strict else { return false }
        guard let state = try? usageStore.state() else { return true }
        return GuardRules.hold(settings, state, now: Date().timeIntervalSince1970) != nil
    }

    /// A matching prompt before typing and again before Return. Never submit a
    /// local edit, a form, or the contents of an unrelated pane.
    private func continueInput(_ session: SessionRecord, _ pane: Pane) -> String? {
        guard pane.count == 1, !pane.dead, let mode = try? tmux.run(["display-message", "-p", "-t", pane.paneID, "#{pane_in_mode}"], timeout: 2),
              mode.code == 0, mode.out.trimmingCharacters(in: .whitespacesAndNewlines) == "0",
              let line = try? tmux.cursorLine(pane, escapes: true) else { return nil }
        return ContinueSchedule.composer(line, agent: session.agent)
    }

    /// One owner per token. A replacement, a cancellation, a killed runner, and
    /// a new process reusing an old PID are all distinct from this owner.
    func runContinue(_ id: String, token: String) -> Int32 {
        guard let birth = authProcessBirth(getpid()) else { return 1 }
        do {
            let claimed = try ContinueSchedule.locked(paths, id) {
                guard var req = ContinueSchedule.load(paths, id), req.token == token,
                      req.format == 2, req.runner == nil, req.attempting != true else { return false }
                req.runner = getpid(); req.birth = birth
                try ContinueSchedule.save(paths, id, req)
                return true
            }
            guard claimed else { return 0 }
            while let request = ContinueSchedule.load(paths, id), request.token == token, request.runner == getpid() {
                let due = request.at + ContinueSchedule.grace - Int(Date().timeIntervalSince1970)
                if due > 0 && due <= ContinueSchedule.horizon + ContinueSchedule.grace {
                    sleep(UInt32(min(due, 30))); continue
                }
                // Do not hold this lock while waiting for the reset or for a broken
                // usage state to recover. Re-read the token under it before any action.
                let finished = try ContinueSchedule.locked(paths, id) {
                    guard var current = ContinueSchedule.load(paths, id), current.token == token,
                          current.runner == getpid(), current.birth == birth, current.attempting != true else { return true }
                    func finish(_ result: String) throws -> Bool {
                        try ContinueSchedule.record(paths, id, token: token, result: result)
                        return true
                    }
                    guard !current.expired else { return try finish("expired") }
                    guard let s = try? resolve(id), ["codex", "claude"].contains(s.agent),
                          let panes = try? tmux.panes(), let pane = tmux.livePane(s, panes), !pane.dead else { return try finish("gone") }
                    if continueBlocked(s) { return false }
                    let activity = ActivityStore(paths: paths)
                    let turn = activity.current(s, pane: pane)
                    guard current.sameTurn(turn) else { return try finish("changed") }
                    func sameFailure(_ pane: Pane) -> Bool {
                        guard let id = current.failedTurn else {
                            return turn?.activity != "working" && !(s.agent == "codex" && turn?.activity == "waiting")
                        }
                        guard let failure = codexEnd(s, pane, turn) else { return false }
                        return failure.id == id && failure.limited
                    }
                    guard sameFailure(pane) else { return try finish("working") }
                    if turn?.activity == "stopped", turn?.reason != "rate_limit" { return try finish("changed") }
                    guard let screen = try? tmux.screen(pane, back: 0) else { return try finish("gone") }
                    if Tmux.choiceFooterVisible(screen, requireOptions: false) || Tmux.codexFormVisible(screen) { return try finish("dialog") }
                    guard ContinueSchedule.limitShown(screen) else { return try finish("no_limit") }
                    guard ContinueSchedule.stillAtLimit(screen, agent: s.agent) else { return try finish("changed") }
                    guard continueInput(s, pane) == "" else { return try finish("input") }
                    guard sameFailure(pane), current.sameTurn(activity.current(s, pane: pane)) else { return try finish("changed") }
                    if continueBlocked(s) { return false }
                    // This tombstone precedes all input. Failure or a crash after
                    // this point is never grounds for replaying the instruction.
                    current.attempting = true
                    try ContinueSchedule.save(paths, id, current)
                    do { try tmux.sendLiteral(pane, "continue") }
                    catch { return try finish("unconfirmed") }
                    var echoed = false
                    for _ in 0..<8 {
                        usleep(100_000)
                        guard let line = continueInput(s, pane) else { continue }
                        guard "continue".hasPrefix(line) else { break }
                        if line == "continue" { echoed = true; break }
                    }
                    guard echoed, !continueBlocked(s), !current.expired,
                          let latest = try? tmux.livePane(s, tmux.panes()), latest.paneID == pane.paneID, !latest.dead,
                          let after = try? tmux.screen(latest, back: 0),
                          !Tmux.choiceFooterVisible(after, requireOptions: false), !Tmux.codexFormVisible(after),
                          ContinueSchedule.stillAtLimit(after, agent: s.agent),
                          continueInput(s, latest) == "continue", sameFailure(latest), current.sameTurn(activity.current(s, pane: latest)) else { return try finish("unconfirmed") }
                    do { try tmux.sendKey(latest, "Enter") }
                    catch { return try finish("unconfirmed") }
                    return try finish("sent")
                }
                if finished { return 0 }
                sleep(30)
            }
            return 0
        } catch { return 1 }
    }
}

/// The limit rule, for the test executable (the type that holds it is internal).
public enum ContinueProbe {
    public static func stillAtLimit(_ screen: String, agent: String) -> Bool { ContinueSchedule.stillAtLimit(screen, agent: agent) }
    public static func limitShown(_ screen: String) -> Bool { ContinueSchedule.limitShown(screen) }
    public static func composer(_ line: String, agent: String) -> String? { ContinueSchedule.composer(line, agent: agent) }
}
