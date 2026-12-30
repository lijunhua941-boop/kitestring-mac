import Darwin
import Foundation

/// 「额度管理」, the Mac's side (docs/USAGE_MANAGER.md): the official `codex app-server` connection,
/// the background monitor (a LaunchAgent of this user, installed only when the owner turns monitoring
/// on), the RPC `usage_manager`, `vibeterm usage`, and the phones' alerts.
///
/// The CLI keeps its own sign-in: no token, credential file or keychain item is read here, and no
/// model turn is ever started.
final class CodexLink: GuardClient {
    private let directory: String
    private var child: AuthProcess?
    private var output = Data(), inbox: [[String: Any]] = [], nextID = 1
    init(directory: String) { self.directory = directory }
    deinit { close() }
    func close() { child?.stop(); child = nil; output = Data(); inbox = [] }

    private func pump() throws {
        guard let child else { throw GuardFailure.failed }
        output.append(child.readAvailable())
        guard output.count <= 1 << 20 else { close(); throw GuardFailure.failed }
        while let end = output.firstIndex(of: 10) {
            if let object = (try? JSONSerialization.jsonObject(with: output[output.startIndex..<end])) as? [String: Any] { inbox.append(object) }
            output = Data(output[output.index(after: end)...])
        }
        if inbox.count > 200 { inbox.removeFirst(inbox.count - 200) }
    }
    private func send(_ object: [String: Any]) throws {
        guard let child, let data = try? JSONSerialization.data(withJSONObject: object) else { throw GuardFailure.failed }
        do { try child.send(data + Data([10])) } catch { close(); throw GuardFailure.failed }
    }
    private func call(_ method: String, _ params: [String: Any], timeout: TimeInterval) throws -> [String: Any] {
        let id = nextID; nextID += 1
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try pump()
            if let at = inbox.firstIndex(where: { jsonInteger($0["id"]) == id && $0["method"] == nil }) { return inbox.remove(at: at) }
            if let code = child?.pollExit() {
                close()
                throw code == 127 ? GuardFailure.notInstalled : .failed
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { close(); throw GuardFailure.timeout }
            usleep(20_000)
        }
    }
    private func open() throws {
        if let child, child.pollExit() == nil { return }
        close()
        let launch = businessShellLaunch(AccountUsage.codexScript)
        guard let started = try? AuthProcess(launch.executable, launch.arguments, directory: directory) else { throw GuardFailure.failed }
        child = started
        let hello = try call("initialize", ["clientInfo": ["name": "kitestring_usage", "version": helperVersion], "capabilities": NSNull()], timeout: 20)
        guard hello["error"] == nil else { close(); throw GuardFailure.unsupported }
        try send(["jsonrpc": "2.0", "method": "initialized"])
    }

    static func failure(_ error: [String: Any]) -> GuardFailure {
        let text = (error["message"] as? String ?? "").lowercased()
        if jsonInteger(error["code"]) == -32601 { return .unsupported }
        if text.contains("429") || text.contains("too many requests") { return .limited(nil) }
        if text.contains("authentication") || text.contains("not logged in") || text.contains("401") { return .signedOut }
        return .failed
    }

    func read(details: Bool) throws -> GuardSnapshot {
        try open()
        let limits = try call("account/rateLimits/read", ["excludeResetCreditDetails": !details], timeout: 20)
        if let error = limits["error"] as? [String: Any] { throw Self.failure(error) }
        let account = try call("account/read", ["refreshToken": false], timeout: 10)
        guard let result = limits["result"] as? [String: Any],
              let snapshot = GuardSnapshot.parse(result, account: account["result"] as? [String: Any], at: Date().timeIntervalSince1970) else {
            throw GuardFailure.failed
        }
        return snapshot
    }

    func consume(key: String, reset: String?) throws -> String {
        // The account and count were read on this connection. Never reopen into an
        // unverified account between confirmation and consumption.
        guard let child, child.pollExit() == nil else { throw GuardFailure.refused }
        var params: [String: Any] = ["idempotencyKey": key]
        if let reset { params["creditId"] = reset }
        let reply = try call("account/rateLimitResetCredit/consume", params, timeout: 45)
        if let error = reply["error"] as? [String: Any] {
            switch jsonInteger(error["code"]) {
            case -32601: throw GuardFailure.unsupported
            case -32600, -32602: throw GuardFailure.refused
            default: throw Self.failure(error)
            }
        }
        return (reply["result"] as? [String: Any])?["outcome"] as? String ?? "unknown"
    }

    /// Whether the service pushed a change since the last look.
    func changed() -> Bool {
        guard child != nil, (try? pump()) != nil else { return false }
        let count = inbox.count
        inbox.removeAll { $0["method"] as? String == "account/rateLimits/updated" }
        return inbox.count != count
    }
}

/// The monitor's LaunchAgent: this user's, started at login (so after FileVault is unlocked and the
/// user signed in), restarted by launchd when it ends.
package struct GuardAgent {
    package static let label = "sh.kitestring.usage-monitor"
    private let home: String
    /// A test home cannot accidentally invoke launchctl. The package initializer
    /// can exercise the exact install and remove paths with a synthetic runner.
    package typealias Runner = ([String]) throws -> (code: Int32, out: String, err: String)
    private let run: Runner?
    private var domain: String { "gui/\(getuid())" }
    private var target: String { domain + "/" + Self.label }
    package var plist: String { home + "/Library/LaunchAgents/" + Self.label + ".plist" }
    private var failure: HostError { HostError("usage_agent", "Unable to confirm the background monitor in the login session", "host") }

    init(paths: Paths) { self.init(home: paths.home, isolated: false) }
    init(home: String, isolated: Bool) {
        self.home = home
        if isolated || ProcessInfo.processInfo.environment["VIBETERM_STATE_DIR"] != nil { run = nil }
        else {
            run = { args in
                guard let uid = getpwuid(getuid()), String(cString: uid.pointee.pw_dir) == home,
                      let result = try? command("/bin/launchctl", args, timeout: 5, outputLimit: 262144),
                      result.exitedNormally else { throw HostError("usage_agent", "Cannot inspect the login session", "host") }
                return (result.code, result.out, result.err)
            }
        }
    }
    package init(home: String, run: @escaping Runner) { self.home = home; self.run = run }

    private func contents(_ helper: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "Label": Self.label, "ProgramArguments": [helper, "usage-monitor"], "RunAtLoad": true, "KeepAlive": true,
            "ThrottleInterval": 30, "ProcessType": "Background", "WorkingDirectory": home,
            "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null"] as [String: Any], format: .xml, options: 0)
    }

    private func previous(_ helper: String) throws -> Data? {
        if run == nil {
            // A state-only override must never create or remove the real login item.
            guard let uid = getpwuid(getuid()),
                  URL(fileURLWithPath: home).resolvingSymlinksInPath().path != URL(fileURLWithPath: String(cString: uid.pointee.pw_dir)).resolvingSymlinksInPath().path
            else { throw failure }
        }
        var info = stat()
        guard lstat(plist, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let data = BriefStore.readFile(plist, limit: 16384),
              let record = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              record["Label"] as? String == Self.label, record["Program"] == nil || record["Program"] as? String == helper,
              record["ProgramArguments"] as? [String] == [helper, "usage-monitor"]
        else { throw failure }
        return data
    }

    private enum Job { case absent, ready, needsReload }
    private func job(_ helper: String, pid: Int32? = nil) throws -> Job {
        guard let run else { return .absent }
        let reply = try run(["print", target])
        if reply.code == 113, reply.err.contains("Could not find service \"\(Self.label)\"") { return .absent }
        let lines = reply.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard reply.code == 0, lines.first == target + " = {", lines.last == "}",
              lines.contains("path = " + plist), lines.contains("program = " + helper),
              let start = lines.firstIndex(of: "arguments = {"),
              lines.dropFirst(start + 1).starts(with: [helper, "usage-monitor", "}"]) else { throw failure }
        if let pid, !lines.contains("pid = \(pid)") { throw failure }
        let properties = lines.first(where: { $0.hasPrefix("properties = ") })?.dropFirst("properties = ".count)
        let flags = properties?.components(separatedBy: " | ") ?? []
        return flags.contains("runatload") && flags.contains("keepalive") ? .ready : .needsReload
    }

    package func owns(_ helper: String, pid: Int32) -> Bool {
        pid > 1 && (try? job(helper, pid: pid)) == .ready
    }

    package func confirmsRestart(_ helper: String, previous: GuardState, current: GuardState, monitor: String) -> Bool {
        guard let pid = current.monitorPID, current.monitorBirth?.isEmpty == false,
              pid != previous.monitorPID || current.monitorBirth != previous.monitorBirth,
              monitor == "starting" || monitor == "running" else { return false }
        return owns(helper, pid: pid)
    }

    private func stop(_ helper: String) throws {
        guard let run, try run(["bootout", target]).code == 0 else { throw failure }
        for _ in 0..<20 {
            if try job(helper) == .absent { return }
            usleep(100_000)
        }
        throw failure
    }

    /// Do not silently enable a job the owner disabled in System Settings.
    /// A successful launchctl command must be followed by proof of registration.
    package func install(_ helper: String, store: GuardStore, restart: Bool = false, commit: () throws -> Void = {}) throws {
        // Includes any reload and rollback. A newly registered job may start
        // immediately and find an existing auto-reset configuration.
        try store.excludingRedemption {
            try installLocked(helper, restart: restart, wasEnabled: store.settings().monitor, commit: commit)
        }
    }

    private func installLocked(_ helper: String, restart: Bool, wasEnabled: Bool, commit: () throws -> Void) throws {
        let desired = try contents(helper), before = try previous(helper)
        guard let run else {
            guard !restart else { throw failure }
            if before != desired { try write(desired) }
            try commit()
            return
        }
        let overrides = try run(["print-disabled", domain])
        let listing = overrides.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard overrides.code == 0, listing.hasPrefix("disabled services = {"), listing.hasSuffix("}"),
              LoginHealth.blockedByOverride(listing, label: Self.label) == nil,
              access(helper, X_OK) == 0 else { throw failure }
        let existing = try job(helper)
        if before != desired { try write(desired) }
        if existing == .ready {
            // Rewriting a missing/older plist does not justify terminating a live job.
            if restart {
                guard try run(["kickstart", "-k", target]).code == 0, try job(helper) == .ready else { throw failure }
            }
            try commit()
            return
        }
        if existing != .absent { try stop(helper) }
        do {
            guard try run(["bootstrap", domain, plist]).code == 0, try job(helper) == .ready else { throw failure }
            try commit()
        } catch {
            // Roll back only a brand new job and only while we still own its file.
            if existing == .absent, before == nil, !wasEnabled, !restart, (try? previous(helper)) == desired {
                try? remove(helper)
            }
            throw error
        }
    }

    private func write(_ data: Data) throws {
        try FileManager.default.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try atomicWrite(data, to: plist, mode: 0o644)
    }

    func verifyRemoval(_ helper: String) throws {
        _ = try previous(helper)
        _ = try job(helper)
    }

    package func remove(_ helper: String) throws {
        let old = try previous(helper)
        if try job(helper) != .absent { try stop(helper) }
        guard let old else { return }
        guard try previous(helper) == old, unlink(plist) == 0 || errno == ENOENT else { throw failure }
    }
}

extension HostService {
    var usageStore: GuardStore { GuardStore(root: paths.state + "/usage") }
    func usageEngine(_ link: CodexLink) -> GuardEngine {
        let engine = GuardEngine(store: usageStore, client: link)
        engine.onRestored = { [paths] in ContinueSchedule.bringForward(paths, agent: "codex", host: self) }
        return engine
    }
    /// Liveness requires both the monitor's lock and its original process.
    /// A stale heartbeat or an occupied lock alone cannot prove activity.
    private func monitorState(_ state: GuardState, now: Double) -> String {
        let fd = open(usageStore.root + "/monitor.lock", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? "stopped" : "unknown" }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return "unknown" }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return "stopped" }
        guard errno == EWOULDBLOCK || errno == EAGAIN, let pid = state.monitorPID, pid > 1,
              let birth = state.monitorBirth, !birth.isEmpty, authProcessBirth(pid) == birth,
              let started = state.startedAt else { return "unknown" }
        if state.monitorCheckFailed == true { return "stale" }
        guard let beat = state.heartbeat else { return (-5...240).contains(now - started) ? "starting" : "stale" }
        guard let due = state.heartbeatDue, (239...3841).contains(due - beat),
              started <= beat + 5, beat <= now + 5, now <= due else { return "stale" }
        return "running"
    }
    private var receivers: [PushDevice] { PushRegistry(paths: paths).load().devices.filter { $0.briefKey != nil } }

    // MARK: RPC

    /// `usage_manager` {action, …}. Everything but `status` and `history` names the Mac it is meant for.
    func usageManager(_ params: [String: Any], language: HostLanguage?) throws -> [String: Any] {
        guard let action = params["action"] as? String else { throw HostError("bad_request", "缺少参数 action") }
        let fields: [String: Set<String>] = ["status": [], "history": [], "refresh": [], "settings": ["set", "account"], "redeem": ["request", "account", "count"],
                                             "revalidate": ["request", "record"], "dismiss": ["record"], "release": ["release_scope"], "test": [], "restart": []]
        guard let own = fields[action], Set(params.keys).isSubset(of: own.union(["action", "host_id"])) else { throw HostError("bad_request", "Invalid usage request") }
        let store = usageStore
        if action == "history" { return ["events": Array(try store.readHistory().reversed())] }
        if action == "status" { return try usageStatus() }
        guard let host = params["host_id"] as? String, !host.isEmpty, host == state.diagnose().hostId else { throw HostError("bad_request", "Invalid usage target") }
        let record = params["record"] as? String
        if params["record"] != nil && !(record.map { validUUID($0) } ?? false) { throw HostError("bad_request", "Invalid usage record") }
        switch action {
        case "refresh": try readUsageNow()
        case "settings":
            guard let changes = params["set"] as? [String: Any], !changes.isEmpty else { throw HostError("bad_request", "缺少参数 set") }
            let expected = params["account"] as? String
            if params["account"] != nil && (expected?.isEmpty != false || jsonBool(changes["auto"]) != true) {
                throw HostError("bad_request", "Invalid usage account")
            }
            try changeUsage(changes, language: language, expected: expected)
        case "redeem", "revalidate":
            guard let id = (params["request"] as? String)?.lowercased(), validUUID(id) else { throw HostError("bad_request", "缺少参数 request") }
            var arguments = ["usage-action", id, action]
            if action == "redeem" {
                guard let account = params["account"] as? String, account.range(of: #"\A[0-9a-f]{16}\z"#, options: .regularExpression) != nil,
                      let count = jsonInteger(params["count"]), count > 0 else { throw HostError("bad_request", "Invalid usage confirmation") }
                arguments += [account, String(count)]
            }
            let now = Date().timeIntervalSince1970
            // The same tap twice is one request; it runs on its own, so the phone may leave.
            let start: Bool = try store.update { state in
                if state.request == id { return false }
                guard state.priorRequests?.contains(id) != true else { throw HostError("usage_changed", "This usage request has ended") }
                if state.requestOutcome(at: now) == "running" { throw HostError("usage_busy", "Another redemption is running") }
                if action == "revalidate", state.redemption?.open != true || (record != nil && record != state.redemption?.id) { throw HostError("usage_changed", "Nothing to verify") }
                if let previous = state.request {
                    state.priorRequests = Array(((state.priorRequests ?? []) + [previous]).suffix(2048))
                }
                state.requestTarget = action == "revalidate" ? state.redemption?.id : nil
                state.request = id; state.requestAt = now; state.requestResult = "running"
                return true
            }
            if start {
                do { _ = try AuthProcess(helperExecutable, arguments, detached: true) } catch {
                    try store.update { if $0.request == id { $0.requestResult = "failed" } }
                    throw HostError("internal", "Usage action could not start")
                }
            }
        case "dismiss": try usageEngine(CodexLink(directory: paths.home)).dismiss(expected: record)
        case "release":
            // Bind even old clients to the hold that existed before the live account check.
            func scope(_ state: GuardState) throws -> String {
                guard let value = GuardRules.releaseScope(try store.settings(), state, now: Date().timeIntervalSince1970) else {
                    throw HostError("usage_unknown", "No current hold to release")
                }
                return value
            }
            let seen = try store.state()
            let before = try scope(seen)
            if params["release_scope"] != nil && params["release_scope"] as? String != before {
                throw HostError("usage_changed", "The hold changed")
            }
            try readUsageNow()
            try store.update { state in
                let settings = try store.settings(), now = Date().timeIntervalSince1970
                guard settings.monitor, settings.strict, state.snapshot?.account == seen.snapshot?.account else {
                    throw HostError("usage_changed", "The hold changed")
                }
                // A completed reset between the prompt and this tap needs no exception.
                if GuardRules.hold(settings, state, now: now) == nil { return }
                guard try scope(state) == before, let low = state.snapshot?.lowest else { throw HostError("usage_changed", "The hold changed") }
                state.released = state.anchor(low, now: now)
                state.releasedFor = before
            }
        case "test":
            let saved = try store.settings().lang, l = language ?? HostLanguage.rpc(saved)
            // The result belongs only to this tap. A test cannot flush queued
            // alerts or reappear on the phone when a failed relay comes back.
            let phones = receivers
            guard !phones.isEmpty else { throw HostError("usage_no_phone", "No phone receives alerts from this Mac") }
            guard let relay = Push.relay(paths) else { throw HostError("usage_push", "The alert could not be sent") }
            let title = l.pick("额度提醒测试", "Usage alert test", "Prueba de aviso de uso")
            let body = l.pick("这是一条测试提醒。", "This is a test.", "Esto es una prueba.")
            let results = PushSender.send(phones, relay: relay, registry: PushRegistry(paths: paths)) { device in
                Brief.withEnc(["kind": "done", "mac": host.lowercased()], device: device, session: nil,
                              plain: ["title": title, "body": body, "page": "usage"])
            }
            guard results.values.contains(where: { (200...299).contains($0) }) else {
                throw HostError("usage_push", "The alert could not be sent")
            }
            try? store.prepare()
            store.log("notice", ["title": title, "body": body], at: Date().timeIntervalSince1970)
        case "restart": try restartUsageMonitor()
        default: break
        }
        return try usageStatus()
    }

    private func readUsageNow() throws {
        let link = CodexLink(directory: paths.home)
        defer { link.close() }
        do { _ = try usageEngine(link).refresh() } catch let failure as GuardFailure { throw HostError("usage_read", "Codex usage could not be read", detail: failure.word) }
    }

    /// A launchd exit status alone cannot acknowledge a restart. Require a new
    /// process to own both the launchd job and the monitor lock/journal.
    private func restartUsageMonitor() throws {
        let store = usageStore, helper = helperExecutable, agent = GuardAgent(paths: paths)
        let failure = HostError("usage_agent", "Could not confirm the restarted monitor", "host")
        try store.configuring {
            guard try store.settings().monitor else { throw failure }
            let old = try store.state()
            try agent.install(helper, store: store, restart: true)
            let deadline = ProcessInfo.processInfo.systemUptime + 6
            repeat {
                let state = try store.state()
                let monitor = monitorState(state, now: Date().timeIntervalSince1970)
                if agent.confirmsRestart(helper, previous: old, current: state, monitor: monitor) { return }
                usleep(100_000)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw failure
        }
    }

    func changeUsage(_ changes: [String: Any], language: HostLanguage?, expected: String? = nil) throws {
        let store = usageStore, before = try store.settings()
        var proposed = before
        try proposed.apply(changes)
        let enabling = jsonBool(changes["auto"]) == true
        var verified: String?, attempt: GuardRedemption?
        if enabling {
            guard proposed.auto else { throw HostError("bad_request", "Automatic resets require monitoring") }
            attempt = try store.state().redemption
            try readUsageNow()
            guard let snapshot = try store.state().snapshot, let account = snapshot.account, snapshot.complete(Date().timeIntervalSince1970) else {
                throw HostError("usage_unknown", "The account or its resets are unknown")
            }
            guard expected == nil || account == expected else { throw HostError("usage_changed", "The account changed") }
            verified = account
        }
        try store.configuring {
            let latest = try store.settings(), agent = GuardAgent(paths: paths)
            func edited(_ current: GuardSettings) throws -> GuardSettings {
                var next = current
                try next.apply(changes)
                if enabling {
                    let state = try store.state()
                    guard current.auto == before.auto, current.monitor == before.monitor, current.account == before.account,
                          state.redemption == attempt, state.redemption?.open != true, state.error == nil,
                          state.snapshot?.account == verified, state.snapshot?.complete(Date().timeIntervalSince1970) == true,
                          let at = state.snapshot?.at, (-5...30).contains(Date().timeIntervalSince1970 - at) else {
                        throw HostError("usage_changed", "The account or reset settings changed")
                    }
                    next.account = verified
                }
                if let language { next.lang = language.code }
                return next
            }
            let now = try edited(latest)
            func save() throws { try store.updateSettings { $0 = try edited($0) } }
            if now.monitor {
                if latest.monitor && !enabling && changes["monitor"] == nil {
                    // In particular, never prevent switching automatic resets off
                    // just because launchd is unavailable or has been disabled.
                    try save()
                } else { try agent.install(helperExecutable, store: store, commit: save) }
            } else if latest.monitor || changes["monitor"] != nil {
                try store.excludingRedemption {
                    try save()
                    try agent.remove(helperExecutable)
                }
            } else { try save() }
        }
    }

    func usageStatus() throws -> [String: Any] {
        let store = usageStore, settings = try store.settings(), state = try store.state(), now = Date().timeIntervalSince1970
        let phones = receivers.count
        let monitor = monitorState(state, now: now)
        var health: [String: Any] = ["running": monitor == "running" && settings.monitor, "monitor_state": monitor,
                                     "failures": state.failures, "receivers": phones,
                                     "push": phones > 0 && Push.relay(paths) != nil]
        for (name, value) in ["heartbeat": state.heartbeat, "heartbeat_due": state.heartbeatDue, "started_at": state.startedAt, "failing_since": state.failingSince] {
            if let value { health[name] = Int(value) }
        }
        if let error = state.error { health["error"] = error }
        else if settings.monitor && state.monitorCheckFailed == true { health["error"] = "usage_stale" }
        else if settings.auto {
            // A window which ended after the last good reading is due for a
            // refresh. The previous response itself was not incomplete.
            if let reading = state.snapshot, reading.hasEndedWindow(now) || reading.complete(reading.at) {
                if !reading.currentWindows(now) || !(-5...Double(max(settings.interval, settings.lowInterval, settings.idleInterval)) + 240).contains(now - reading.at) {
                    health["error"] = "usage_stale"
                } else if !reading.complete(now) { health["error"] = "usage_incomplete" }
            } else { health["error"] = "usage_incomplete" }
        }
        var out: [String: Any] = ["settings": settings.json, "health": health, "helper_version": helperVersion]
        if let s = state.snapshot {
            var codex: [String: Any] = ["at": Int(s.at), "windows": s.windows.map(\.json)]
            if let value = s.account { codex["account"] = value }
            if let value = s.label { codex["label"] = value }
            if let value = s.plan { codex["plan"] = value }
            if let value = s.resetCount { codex["resets"] = value }
            if let details = s.resets { codex["reset_details"] = details.map { r -> [String: Any] in
                var item: [String: Any] = ["granted_at": Int(r.grantedAt), "usable": r.usable(now)]
                if let end = r.expiresAt { item["expires_at"] = Int(end) }
                return item
            } }
            if let value = s.hasCredits { codex["has_credits"] = value }
            if let value = s.unlimitedCredits { codex["unlimited_credits"] = value }
            if let value = s.balance { codex["balance"] = value }
            out["codex"] = codex
            if settings.auto, let account = s.account, account != settings.account { out["paused"] = "account" }
        }
        if var record = state.redemption {
            // With monitoring off there may be no process left to update a stale journal.
            // Never promise that work is progressing after the worker's time budget.
            if record.unconfirmed(at: now) { record.status = "unconfirmed" }
            if record.status == "unconfirmed" { out["paused"] = "unconfirmed" }
            out["redemption"] = record.json
        }
        if let until = state.cooldown(at: now) { out["cooldown_until"] = Int(until) }
        if let reason = GuardRules.hold(settings, state, now: now) { out["hold"] = reason }
        if let scope = GuardRules.releaseScope(settings, state, now: now) { out["release_scope"] = scope }
        out["scoped_actions"] = true
        if let id = state.request { out["request"] = ["id": id, "result": state.requestOutcome(at: now)] }
        return out
    }

    /// `usage-action <request> redeem <account> <count>` or `… revalidate`: started by the RPC.
    func runUsageAction(_ args: [String]) -> Int32 {
        guard args.count >= 3, validUUID(args[1]) else { return 2 }
        _ = signal(SIGPIPE, SIG_IGN)
        let store = usageStore, link = CodexLink(directory: paths.home), engine = usageEngine(link)
        defer { link.close() }
        var result = "done"
        do {
            if args[2] == "redeem", args.count == 5, let count = Int(args[4]) { result = try engine.redeem(trigger: "manual", expected: (args[3], count), request: args[1]).status }
            else if args[2] == "revalidate" { result = try engine.revalidate(request: args[1]).status }
            else { return 2 }
        } catch let error as HostError { result = error.code } catch let failure as GuardFailure { result = failure.word } catch { result = "failed" }
        try? store.update { if $0.request == args[1], $0.requestResult == "running" { $0.requestResult = result } }
        _ = deliverUsageNotices()
        return 0
    }

    // MARK: the phones

    /// Sends what is due to every phone that takes encrypted text (nothing about an account ever
    /// goes through the relay in the clear). True when something reached a phone.
    @discardableResult
    func deliverUsageNotices(now: Date = Date()) -> Bool {
        let store = usageStore
        guard let state = try? store.state(), !state.outbox.isEmpty else { return false }
        return (try? withFileLock(store.root + "/delivery.lock", timeout: 0) {
            let cutoff = now.timeIntervalSince1970 - 86_400
            let initial = try store.settings()
            let quiet = GuardRules.quiet(initial, hour: Calendar.current.component(.hour, from: now))
            let pending = try store.update { current in
                func expired(_ item: GuardNotice) -> Bool {
                    if item.id.hasPrefix("test-") || item.at < cutoff || item.at > now.timeIntervalSince1970 + 86_400 { return true }
                    // Keep partial receipts dormant across a credit's expiry.
                    // A later refusal in the same allowance window can still
                    // reach the missing receivers, without repeating the first.
                    if item.id.hasPrefix("refused-"), !item.delivered.isEmpty { return false }
                    return (item.warningDeadline ?? .infinity) <= now.timeIntervalSince1970
                }
                if current.outbox.contains(where: { $0.id.hasPrefix("refused-") && $0.delivered.isEmpty && expired($0) }) {
                    current.announced["refused"] = nil
                }
                current.outbox.removeAll(where: expired)
                // Keep a small backward clock step from losing in-flight notices.
                return current.outbox.filter {
                    ($0.urgent || !quiet) && initial.permitsNotice($0.id) && $0.current(at: now.timeIntervalSince1970)
                }
            }
            guard !pending.isEmpty, let relay = Push.relay(paths), let host = self.state.diagnose().hostId?.lowercased() else { return false }
            let registry = PushRegistry(paths: paths)
            var accepted = false
            for notice in pending {
                let ids = receivers.map(\.deviceId)
                guard !ids.isEmpty else { break }
                // A slow relay can span a settings edit, a new registration,
                // a quiet-hours boundary or a terminal receipt. Revalidate
                // each recipient, without holding a state lock over the wire.
                for id in ids {
                    guard let phone = receivers.first(where: { $0.deviceId == id }) else { continue }
                    let live = try store.state()
                    guard let item = live.outbox.first(where: { $0.sameEvent(as: notice) }),
                          !item.id.hasPrefix("refused-") || live.redemption?.open != true else { break }
                    if item.delivered.contains(id) { continue }
                    let settings = try store.settings(), instant = Date()
                    guard settings.permitsNotice(item.id), item.current(at: instant.timeIntervalSince1970),
                          item.urgent || !GuardRules.quiet(settings, hour: Calendar.current.component(.hour, from: instant))
                    else { break }
                    let result = PushSender.send([phone], relay: relay, registry: registry) { device in
                        Brief.withEnc(["kind": item.done ? "done" : "waiting", "mac": host], device: device, session: nil,
                                      plain: ["title": item.title, "body": item.body, "page": "usage"])
                    }[id] ?? 0
                    // A 410 retires a registration, never a successful alert.
                    guard (200...299).contains(result) else { continue }
                    accepted = true
                    // The relay may have accepted the first delivery even if
                    // the owner withdrew this warning during the call.
                    let first = try store.update { current -> Bool in
                        func record(_ notice: inout GuardNotice) -> Bool {
                            guard !notice.delivered.contains(id) else { return false }
                            let first = notice.delivered.isEmpty
                            notice.delivered.append(id)
                            notice.delivered.sort()
                            return first
                        }
                        if let i = current.outbox.firstIndex(where: { $0.sameEvent(as: item) }) {
                            return record(&current.outbox[i])
                        }
                        if var held = current.mutedUnconfirmed, held.sameEvent(as: item) {
                            let first = record(&held)
                            current.mutedUnconfirmed = held
                            return first
                        }
                        return item.delivered.isEmpty
                    }
                    if first {
                        store.log("notice", ["title": item.title, "body": item.body], at: Date().timeIntervalSince1970)
                    }
                }
                // Recompute after 410, unregister, or a replacement phone.
                // With no phones left, retain the notice for re-registration.
                let active = receivers.map(\.deviceId)
                if !active.isEmpty {
                    try store.update { current in
                        current.outbox.removeAll { item in
                            item.sameEvent(as: notice) && active.allSatisfy(item.delivered.contains)
                        }
                    }
                }
            }
            return accepted
        }) ?? false
    }

    // MARK: the monitor

    /// `usage-monitor`: launchd's job. Reads, redeems when due, tells the phones; nothing it does can
    /// reach a session. Ends by itself when the helper was updated (launchd starts the new one).
    func runUsageMonitor() -> Int32 {
        _ = signal(SIGPIPE, SIG_IGN)
        let store = usageStore
        guard (try? store.prepare()) != nil else { Darwin.sleep(60); return 1 }
        let lock = open(store.root + "/monitor.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return 1 }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let birth = authProcessBirth(getpid()) else { return 1 }
        // A status check briefly takes an unclaimed lock to distinguish
        // "stopped" from an unknown owner. Retry that tiny collision.
        if flock(lock, LOCK_EX | LOCK_NB) != 0 {
            usleep(50_000)
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return 0 }
        }
        func stamp(_ path: String) -> [Int] {
            var info = stat()
            return lstat(path, &info) == 0 ? [Int(truncatingIfNeeded: info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec] : []
        }
        let helper = helperExecutable, version = stamp(helper), link = CodexLink(directory: paths.home), engine = usageEngine(link)
        defer { link.close() }
        let settingsPath = store.root + "/settings.json", journalPath = store.root + "/state.json"
        func claim() throws {
            try store.update { state in
                if state.monitorPID != getpid() || state.monitorBirth != birth {
                    state.startedAt = Date().timeIntervalSince1970
                    state.monitorPID = getpid(); state.monitorBirth = birth
                    state.heartbeat = nil; state.heartbeatDue = nil; state.monitorCheckFailed = nil
                }
            }
        }
        var details = 0.0, claude = 0.0, last = 0.0
        while true {
            // Snapshot before reading the settings. A write during a long
            // refresh (or between launchd bootstrap and enable) wakes us too.
            let configuration = stamp(settingsPath)
            let began = Date().timeIntervalSince1970
            if began < last - 5 { details = 0; claude = 0 }
            last = began
            var pause = 30.0, checked = false, journalLost = false
            autoreleasepool {
                // Unreadable settings or journal: nothing is redeemed until they can be read again.
                guard (try? claim()) != nil else { journalLost = true; return }
                guard let settings = try? store.settings(), let before = try? store.state(), settings.monitor else { return }
                let now = Date().timeIntervalSince1970
                let low = (before.snapshot?.lowest?.left ?? 0) < Double(settings.warn)
                let full = low || before.snapshot?.resets == nil || now - details > 1800
                var incomplete = false
                do { try engine.markAbandoned() }
                catch let error as HostError where error.code == "usage_busy" {}
                catch { incomplete = true }
                do {
                    try engine.refresh(details: full)
                    if full { details = now }
                    if !incomplete { try engine.step() }
                } catch is GuardFailure {
                    // A completed read with a recorded service error is still a check.
                    link.close()
                } catch {
                    // Storage and lock errors are different: this cycle could not
                    // check or reconcile. Keep the last completed heartbeat intact.
                    incomplete = true
                }
                if incomplete {
                    // A repeated failure must still prove that the journal can
                    // be written before a notification could require a receipt.
                    journalLost = (try? store.update(forceWrite: true) { $0.monitorCheckFailed = true }) == nil
                    guard !journalLost else { return }
                    link.close()
                }
                // Delivery and independent usage checks must not be starved by
                // an unavailable Codex lock. They cannot complete its heartbeat.
                if settings.notifyClaude, now >= claude, configuration == stamp(settingsPath) {
                    let engines = (try? accountUsage([:]))?["engines"] as? [String: Any]
                    let value = UsageEngine.parse(plainNumbers(engines?["claude"])) ?? .unavailable("failed")
                    let read = Date().timeIntervalSince1970
                    do {
                        let saved = try store.update { state -> Bool in
                            guard configuration == stamp(settingsPath) else { return false }
                            GuardEngine.claudeNotices(&state, value, settings: settings, now: read)
                            return true
                        }
                        let idle = value.status == "ok" && !value.stale && (value.windows.map(\.usedPercent).max() ?? 0) < 50
                        let next = value.windows.compactMap { $0.resetsAt.map(Double.init) }.filter { $0 > read }.min()
                        claude = saved ? min(read + (idle ? 900 : 300), (next ?? .infinity) + 1) : 0
                    } catch { incomplete = true; return }
                }
                if !settings.notifyClaude { claude = 0 }
                if configuration == stamp(settingsPath) { deliverUsageNotices() }
                guard !incomplete else { return }
                let beat = Date().timeIntervalSince1970
                checked = (try? store.update { state -> Void in
                    pause = GuardRules.pause(settings, state, now: beat)
                    if settings.notifyClaude { pause = min(pause, max(5, claude - beat)) }
                    if state.failures == 0, let end = state.snapshot?.windows.compactMap(\.resetsAt).filter({ $0 > beat }).min() {
                        pause = min(pause, max(5, end - beat + 1))
                    }
                    if (state.startedAt ?? beat) > beat + 5 { state.startedAt = beat }
                    state.monitorCheckFailed = nil
                    state.heartbeat = beat; state.heartbeatDue = beat + pause + 240
                }) != nil
                journalLost = !checked
                if pause > 90 && checked { link.close() }
            }
            // When we cannot even record a failed check, release the lock so
            // the old heartbeat cannot stay green. launchd throttles the retry.
            if journalLost { return 1 }
            if !checked { pause = 30; link.close() }
            let journal = checked ? [] : stamp(journalPath)
            // Wall time wakes a sleeping Mac's overdue check on resume. Bound
            // the wait by uptime too, and re-read after any backward step.
            let from = Date().timeIntervalSince1970, due = from + pause
            let deadline = ProcessInfo.processInfo.systemUptime + pause
            if from < began - 5 { details = 0; claude = 0; continue }
            while true {
                if stamp(helper) != version { return 0 }
                let wall = Date().timeIntervalSince1970
                if wall < from - 5 { details = 0; claude = 0; break }
                if wall >= due || ProcessInfo.processInfo.systemUptime >= deadline ||
                    stamp(settingsPath) != configuration || (!checked && stamp(journalPath) != journal) || link.changed() { break }
                Thread.sleep(forTimeInterval: min(5, due - wall))
            }
        }
    }
    /// `accountUsage` answers for the wire (JSONDouble); back to plain numbers.
    private func plainNumbers(_ value: Any?) -> Any? {
        if let number = value as? JSONDouble { return number.value }
        if let object = value as? [String: Any] { return object.compactMapValues(plainNumbers) }
        if let list = value as? [Any] { return list.compactMap(plainNumbers) }
        return value
    }

    // MARK: vibeterm usage

    func usageCommand(_ args: [String]) throws -> Int32 {
        let l = HostLanguage.current
        switch Array(args.dropFirst()) {
        case [], ["status"]: break
        case ["on"]: try changeUsage(["monitor": true], language: l)
        case ["off"]: try changeUsage(["monitor": false], language: l)
        case ["refresh"]: try readUsageNow()
        case ["history"]: emitJSON(["v": 1, "events": try usageStore.readHistory()]); return 0
        default: throw HostError("bad_request", "用法：vibeterm usage [status|on|off|refresh|history]")
        }
        emitJSON(try usageStatus()); return 0
    }
}
