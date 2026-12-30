import Foundation
import Darwin

/// `account_usage` (helper 0.16.8, build 81; docs/ARCHITECTURE.md RPC table): how much of the
/// weekly (and 5-hour) limits the Mac's signed-in Claude Code and Codex accounts have used, read
/// with each CLI's own read-only call. No model turn, nothing billed:
/// - Claude Code: one stream-json control request `get_usage`. When its answer has no limits,
///   `claude auth status --json` tells a signed-out CLI from one on an API key. Claude Code reads
///   its login from the login keychain, which an SSH login may not reach (it would then look
///   signed out), so it runs only inside the managed tmux server, as `auth_start` and the
///   terminal assistant do; without the server it is `unavailable` / `service_not_running`.
/// - Codex: `codex app-server` JSON-RPC, `account/rateLimits/read` and `account/read` (whose
///   `account.type` alone tells signed out from an API key). Inside the server when it runs,
///   else from a detached runner (Codex keeps its login in its own folder).
///
/// Credentials are never read, copied or passed: the user's login shell starts the official CLIs
/// (`businessShellLaunch`, as business sessions start). Their replies stay in the runner's
/// memory; only whitelisted fields (status, reason, plan word, windows) reach the runner's result
/// file, the cache and the reply: no e-mail, account, organisation or user id, no credit balance.
/// Each CLI runs in a process group of its own, killed as soon as it answered, at its deadline
/// or when the waiting RPC gives up.
///
/// One probe at a time (a lock; a caller that waited reads what the first one found). The answer
/// is kept in `<state>/account-usage.json` (0600): 5 minutes when every installed engine answered,
/// 60 s otherwise; `fresh` probes again once the answer is 30 s old. An engine that cannot be read
/// now but had an answer within the last day keeps that answer, marked `stale`.
public enum AccountUsage {
    /// The word in `hello.features`.
    public static let feature = "account_usage"
    public static let engines = ["claude", "codex"]
    static let okSeconds: TimeInterval = 300
    static let otherSeconds: TimeInterval = 60
    static let freshAfter: TimeInterval = 30
    /// How old a kept answer may be to stand in for one that failed.
    static let staleLimit: TimeInterval = 86_400
    /// One engine's probe, from its login shell's start to its answer (both run side by side).
    /// `VIBETERM_TEST_USAGE_SECONDS` shortens it for tests.
    static var engineSeconds: TimeInterval {
        let value = ProcessInfo.processInfo.environment["VIBETERM_TEST_USAGE_SECONDS"].flatMap(Double.init) ?? 10
        return min(10, max(0.5, value))
    }
    /// How long the RPC waits for its runner (which ends its CLIs at `engineSeconds`).
    static var overallSeconds: TimeInterval { engineSeconds + 5 }

    static let statuses: Set<String> = ["ok", "signed_out", "not_installed", "unavailable"]
    static let reasons: Set<String> = ["timeout", "unsupported_cli", "api_key", "service_not_running", "failed"]
    static let kinds: Set<String> = ["weekly", "session", "weekly_model"]
    static let claudeRequestID = "kitestring_usage"

    // MARK: the CLIs (constant text; nothing from a request reaches a command line)

    static let claudeUsageScript = #"{ set +x +v; } 2>/dev/null; exec claude -p --input-format stream-json --output-format stream-json --verbose --no-session-persistence --setting-sources "" --strict-mcp-config"#
    static let claudeAuthScript = #"{ set +x +v; } 2>/dev/null; exec claude auth status --json"#
    /// No MCP servers: the app-server is only asked about the account.
    static let codexScript = #"{ set +x +v; } 2>/dev/null; exec codex app-server -c "mcp_servers={}""#
    static var claudeInput: [[String: Any]] {
        [["type": "control_request", "request_id": claudeRequestID, "request": ["subtype": "get_usage", "skip_behaviors": true]]]
    }
    static var codexInput: [[String: Any]] {
        [["jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": ["clientInfo": ["name": "kitestring_usage", "version": helperVersion], "capabilities": NSNull()]],
         ["jsonrpc": "2.0", "method": "initialized"],
         ["jsonrpc": "2.0", "id": 2, "method": "account/rateLimits/read", "params": ["excludeResetCreditDetails": true]],
         ["jsonrpc": "2.0", "id": 3, "method": "account/read", "params": ["refreshToken": false]]]
    }

    // MARK: reading the answers (public for the helper's tests)

    /// Claude Code's `control_response` line for `get_usage`. nil: the answer has no limits
    /// (signed out, or an API key): `claudeAuth` decides which.
    public static func claudeUsage(_ message: [String: Any]) -> UsageEngine? {
        guard let response = message["response"] as? [String: Any] else { return .unavailable("failed") }
        if response["subtype"] as? String == "error" {
            // A CLI from before the request (2.1.32x and older): "Unsupported control request subtype".
            return .unavailable(response["error_code"] as? String == "unsupported_request" ? "unsupported_cli" : "failed")
        }
        guard response["subtype"] as? String == "success", let body = response["response"] as? [String: Any] else {
            return .unavailable("failed")
        }
        guard jsonBool(body["rate_limits_available"]) != false, let limits = body["rate_limits"] as? [String: Any] else { return nil }
        let windows = claudeWindows(limits)
        guard !windows.isEmpty else { return .unavailable("failed") }
        var engine = UsageEngine(status: "ok", plan: planWord(body["subscription_type"]), windows: windows)
        engine.credits = UsageCredits.claude(limits)
        return engine
    }

    /// `claude auth status --json`, asked only when `get_usage` had no limits.
    public static func claudeAuth(_ status: [String: Any]?) -> UsageEngine {
        guard let status, let loggedIn = jsonBool(status["loggedIn"]) else { return .unavailable("failed") }
        guard loggedIn else { return .signedOut }
        let method = status["authMethod"] as? String ?? ""
        let provider = status["apiProvider"] as? String ?? "firstParty"
        if ["api_key", "api_key_helper", "third_party"].contains(method) || provider != "firstParty" { return .unavailable("api_key") }
        // Signed in to claude.ai and still no limits (a plan without them, a service hiccup).
        return .unavailable("failed")
    }

    /// The windows of Claude Code's `rate_limits`: `limits[]` first (the current shape), then the
    /// older `seven_day` / `five_hour` / `model_scoped` keys for whatever it did not carry.
    static func claudeWindows(_ limits: [String: Any]) -> [UsageWindow] {
        var weekly: UsageWindow?, session: UsageWindow?, models: [UsageWindow] = []
        func add(_ window: UsageWindow) {
            switch window.kind {
            case "weekly": if weekly == nil { weekly = window }
            case "session": if session == nil { session = window }
            default:
                if models.count < 8, let label = window.label, !models.contains(where: { $0.label == label }) { models.append(window) }
            }
        }
        for item in limits["limits"] as? [[String: Any]] ?? [] {
            guard let used = percent(item["percent"] ?? item["utilization"]) else { continue }
            let kind = item["kind"] as? String ?? "", group = item["group"] as? String ?? ""
            let resets = epochSeconds(item["resets_at"])
            switch kind {
            case "weekly_all":
                add(UsageWindow(kind: "weekly", usedPercent: used, resetsAt: resets, windowMinutes: 10_080))
            case "weekly_scoped":
                // Scoped to a model (scope.model.display_name); other scopes (a surface) are left out.
                let model = (item["scope"] as? [String: Any])?["model"] as? [String: Any]
                if let label = displayLabel(model?["display_name"]) {
                    add(UsageWindow(kind: "weekly_model", label: label, usedPercent: used, resetsAt: resets, windowMinutes: 10_080))
                }
            default:
                if ["session", "five_hour"].contains(where: { kind.hasPrefix($0) || group == $0 }) {
                    add(UsageWindow(kind: "session", usedPercent: used, resetsAt: resets, windowMinutes: 300))
                }
            }
        }
        if let old = limits["seven_day"] as? [String: Any], let used = percent(old["utilization"]) {
            add(UsageWindow(kind: "weekly", usedPercent: used, resetsAt: epochSeconds(old["resets_at"]), windowMinutes: 10_080))
        }
        if let old = limits["five_hour"] as? [String: Any], let used = percent(old["utilization"]) {
            add(UsageWindow(kind: "session", usedPercent: used, resetsAt: epochSeconds(old["resets_at"]), windowMinutes: 300))
        }
        if models.isEmpty {
            for item in limits["model_scoped"] as? [[String: Any]] ?? [] {
                guard let used = percent(item["utilization"]), let label = displayLabel(item["display_name"]) else { continue }
                add(UsageWindow(kind: "weekly_model", label: label, usedPercent: used, resetsAt: epochSeconds(item["resets_at"]), windowMinutes: 10_080))
            }
        }
        return [weekly, session].compactMap { $0 } + models
    }

    /// Codex's replies to `account/rateLimits/read` (id 2) and `account/read` (id 3), as far as
    /// they came. nil: no reply to the first (the caller knows whether it timed out or exited).
    public static func codexUsage(rateLimits: [String: Any]?, account: [String: Any]?) -> UsageEngine? {
        guard let rateLimits else { return nil }
        // `account/read`: only `account` (null = signed out) and its `type` are looked at.
        let accountResult = account?["result"] as? [String: Any]
        let signedIn: Bool? = accountResult.map { $0["account"] is [String: Any] }
        let accountType = (accountResult?["account"] as? [String: Any])?["type"] as? String
        if let error = rateLimits["error"] as? [String: Any] {
            if jsonInteger(error["code"]) == -32601 { return .unavailable("unsupported_cli") }
            if accountType == "apiKey" { return .unavailable("api_key") }
            if signedIn == false { return .signedOut }
            if signedIn == true { return .unavailable("failed") }
            // "codex account authentication required to read rate limits" (codex-cli 0.171.0).
            let text = (error["message"] as? String ?? "").lowercased()
            return text.contains("authentication") || text.contains("not logged in") ? .signedOut : .unavailable("failed")
        }
        guard let result = rateLimits["result"] as? [String: Any], let limits = result["rateLimits"] as? [String: Any] else {
            return .unavailable("failed")
        }
        var windows: [UsageWindow] = []
        for key in ["primary", "secondary"] {
            // Classified by length, not by position: which window is "primary" differs by plan.
            guard let window = limits[key] as? [String: Any], let used = percent(window["usedPercent"]),
                  let minutes = jsonInteger(window["windowDurationMins"]) else { continue }
            let kind: String
            switch minutes {
            case 10_080: kind = "weekly"
            case 300: kind = "session"
            default: continue
            }
            guard !windows.contains(where: { $0.kind == kind }) else { continue }
            windows.append(UsageWindow(kind: kind, usedPercent: used, resetsAt: epochSeconds(window["resetsAt"]), windowMinutes: minutes))
        }
        guard !windows.isEmpty else { return .unavailable(accountType == "apiKey" ? "api_key" : "failed") }
        windows.sort { $0.kind == "weekly" && $1.kind != "weekly" }
        return UsageEngine(status: "ok", plan: planWord(limits["planType"]), windows: windows)
    }

    /// 0–100, one decimal; nil for anything but a finite JSON number.
    static func percent(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let raw = number.doubleValue
        guard raw.isFinite else { return nil }
        return (min(100, max(0, raw)) * 10).rounded() / 10
    }

    /// Epoch seconds from a JSON number (seconds; milliseconds are recognised) or an ISO 8601
    /// string with any number of fractional digits ("2026-11-23T00:59:59.561639+00:00").
    public static func epochSeconds(_ value: Any?) -> Int? {
        var seconds: Double?
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let raw = number.doubleValue
            seconds = raw > 100_000_000_000 ? raw / 1000 : raw
        } else if let text = value as? String, text.utf8.count <= 64 {
            var fraction = 0.0, plain = text
            if let range = text.range(of: #"\.[0-9]+"#, options: .regularExpression) {
                fraction = Double("0" + text[range]) ?? 0
                plain.removeSubrange(range)
            }
            seconds = ISO8601DateFormatter().date(from: plain).map { $0.timeIntervalSince1970 + fraction }
        }
        // 2001 … 2286: anything else is not a reset time.
        guard let seconds, seconds.isFinite, seconds > 1_000_000_000, seconds < 10_000_000_000 else { return nil }
        return Int(seconds.rounded())
    }

    /// The plan as the CLI names it ("max", "pro", "plus"): one short word, else none.
    static func planWord(_ value: Any?) -> String? {
        guard let text = value as? String, text.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.+ -]{0,31}\z"#, options: .regularExpression) != nil else { return nil }
        return text
    }

    /// A model's display name ("Fable", "Opus 5"): printable, at most 40 characters.
    static func displayLabel(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= 40,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }) else { return nil }
        return text
    }
}

/// One limit window: `weekly` (all models), `session` (the 5-hour window), `weekly_model` (one
/// model's weekly allowance, `label` = its display name).
public struct UsageWindow: Equatable, Sendable {
    public var kind: String
    public var label: String?
    public var usedPercent: Double
    public var resetsAt: Int?
    public var windowMinutes: Int?
    public init(kind: String, label: String? = nil, usedPercent: Double, resetsAt: Int? = nil, windowMinutes: Int? = nil) {
        self.kind = kind; self.label = label; self.usedPercent = usedPercent; self.resetsAt = resetsAt; self.windowMinutes = windowMinutes
    }
    /// `wire`: for the RPC reply, whose writer keeps a fraction only on a `JSONDouble`; the
    /// runner's result and the cache are written with JSONSerialization (plain numbers).
    public func json(wire: Bool = false) -> [String: Any] {
        var object: [String: Any] = ["kind": kind, "used_percent": wire ? JSONDouble(usedPercent) : usedPercent]
        if let label { object["label"] = label }
        if let resetsAt { object["resets_at"] = resetsAt }
        if let windowMinutes { object["window_minutes"] = windowMinutes }
        return object
    }
    /// Back from the runner's result or the cache: the same whitelist again.
    static func parse(_ value: Any?) -> UsageWindow? {
        guard let object = value as? [String: Any], let kind = object["kind"] as? String, AccountUsage.kinds.contains(kind),
              let used = AccountUsage.percent(object["used_percent"]) else { return nil }
        let label = AccountUsage.displayLabel(object["label"])
        if kind == "weekly_model" && label == nil { return nil }
        let minutes = jsonInteger(object["window_minutes"]).flatMap { (1...100_000).contains($0) ? $0 : nil }
        return UsageWindow(kind: kind, label: kind == "weekly_model" ? label : nil, usedPercent: used,
                           resetsAt: AccountUsage.epochSeconds(object["resets_at"]), windowMinutes: minutes)
    }
}

/// One engine's answer: `ok` (with windows), `signed_out`, `not_installed` or `unavailable`
/// (`reason`). `stale`: an earlier `ok` kept because reading now failed (`reason` says why).
public struct UsageEngine: Equatable, Sendable {
    public var status: String
    public var reason: String?
    public var plan: String?
    public var windows: [UsageWindow] = []
    public var fetchedAt: Double?
    public var stale = false
    /// Claude Code only (0.27.0): whether work goes on, billed, once the plan's limits are used up.
    public var credits: UsageCredits?
    public init(status: String, reason: String? = nil, plan: String? = nil, windows: [UsageWindow] = [],
                fetchedAt: Double? = nil, stale: Bool = false) {
        self.status = status; self.reason = reason; self.plan = plan; self.windows = windows; self.fetchedAt = fetchedAt; self.stale = stale
    }
    public static func unavailable(_ reason: String) -> UsageEngine { UsageEngine(status: "unavailable", reason: reason) }
    public static let signedOut = UsageEngine(status: "signed_out")
    public static let notInstalled = UsageEngine(status: "not_installed")
    public func json(wire: Bool = false) -> [String: Any] {
        var object: [String: Any] = ["status": status]
        if let reason { object["reason"] = reason }
        if status == "ok" {
            if let plan { object["plan"] = plan }
            object["windows"] = windows.map { $0.json(wire: wire) }
            if let fetchedAt { object["fetched_at"] = wire ? JSONDouble(fetchedAt) : fetchedAt }
            if stale { object["stale"] = true }
            if let credits { object["credits"] = credits.json(wire: wire) }
        }
        return object
    }
    static func parse(_ value: Any?) -> UsageEngine? {
        guard let object = value as? [String: Any], let status = object["status"] as? String, AccountUsage.statuses.contains(status) else { return nil }
        let reason = (object["reason"] as? String).flatMap { AccountUsage.reasons.contains($0) ? $0 : nil }
        guard status == "ok" else { return UsageEngine(status: status, reason: status == "unavailable" ? reason ?? "failed" : nil) }
        let windows = (object["windows"] as? [Any] ?? []).prefix(10).compactMap(UsageWindow.parse)
        guard !windows.isEmpty else { return nil }
        let at = (object["fetched_at"] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var engine = UsageEngine(status: "ok", reason: reason, plan: AccountUsage.planWord(object["plan"]), windows: windows,
                                 fetchedAt: at, stale: jsonBool(object["stale"]) ?? false)
        engine.credits = UsageCredits.parse(object["credits"])
        return engine
    }
}

/// Usage credits as Claude Code reports them: on or off, what was spent and the monthly limit in the
/// account's currency. Nothing is converted.
public struct UsageCredits: Equatable, Sendable {
    public var enabled: Bool
    public var used: Double?
    public var limit: Double?
    public var currency: String?
    static func claude(_ limits: [String: Any]) -> UsageCredits? {
        guard let spend = limits["spend"] as? [String: Any], let enabled = jsonBool(spend["enabled"]) else { return nil }
        func amount(_ value: Any?) -> (Double, String?)? {
            guard let money = value as? [String: Any], let minor = jsonInteger(money["amount_minor"]), minor >= 0,
                  let exponent = jsonInteger(money["exponent"]), (0...4).contains(exponent) else { return nil }
            return (Double(minor) / pow(10, Double(exponent)), money["currency"] as? String)
        }
        let used = amount(spend["used"]), limit = amount(spend["limit"])
        return parse(["enabled": enabled, "used": used?.0 as Any, "limit": limit?.0 as Any, "currency": (used?.1 ?? limit?.1) as Any])
    }
    static func parse(_ value: Any?) -> UsageCredits? {
        guard let object = value as? [String: Any], let enabled = jsonBool(object["enabled"]) else { return nil }
        func number(_ name: String) -> Double? {
            guard jsonBool(object[name]) == nil else { return nil }
            return (object[name] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        let currency = (object["currency"] as? String).flatMap { $0.range(of: #"\A[A-Z]{3}\z"#, options: .regularExpression) != nil ? $0 : nil }
        return UsageCredits(enabled: enabled, used: number("used"), limit: number("limit"), currency: currency)
    }
    func json(wire: Bool) -> [String: Any] {
        var object: [String: Any] = ["enabled": enabled]
        if let used { object["used"] = wire ? JSONDouble(used) : used }
        if let limit { object["limit"] = wire ? JSONDouble(limit) : limit }
        if let currency { object["currency"] = currency }
        return object
    }
}

/// The RPC's answer, also the cache file's contents (plus `"v": 1`).
struct UsageReply {
    var fetchedAt: Double
    var engines: [String: UsageEngine]
    /// The RPC's reply.
    var wire: [String: Any] { ["fetched_at": JSONDouble(fetchedAt), "engines": engines.mapValues { $0.json(wire: true) }] }
    var fileData: Data {
        let object: [String: Any] = ["v": 1, "fetched_at": fetchedAt, "engines": engines.mapValues { $0.json() }]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
    /// Every installed engine answered now (no failure, nothing kept from before).
    var complete: Bool {
        let values = AccountUsage.engines.compactMap { engines[$0] }
        return values.contains { $0.status == "ok" } && values.allSatisfy { ($0.status == "ok" && !$0.stale) || $0.status == "not_installed" }
    }
    func servable(at now: Double, fresh: Bool) -> Bool {
        let age = now - fetchedAt
        guard age > -5 else { return false }   // from the future: the clock moved
        for engine in engines.values where engine.status == "ok" {
            guard let at = engine.fetchedAt, at <= fetchedAt + 5, at < now + 5,
                  now - at < (engine.stale ? AccountUsage.staleLimit : AccountUsage.okSeconds) else { return false }
            // A new period has begun since this reading. Probe once rather
            // than serving the exhausted prior window for another 5 minutes.
            if engine.windows.contains(where: { window in
                guard let end = window.resetsAt else { return false }
                return Double(end) > fetchedAt && Double(end) <= now
            }) { return false }
        }
        if fresh && age >= AccountUsage.freshAfter { return false }
        return age < (complete ? AccountUsage.okSeconds : AccountUsage.otherSeconds)
    }
    static func read(_ path: String) -> UsageReply? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 65_536,
              let data = FileManager.default.contents(atPath: path),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], jsonInteger(object["v"]) == 1,
              jsonBool(object["fetched_at"]) == nil, let at = (object["fetched_at"] as? NSNumber)?.doubleValue,
              (1_000_000_000...10_000_000_000).contains(at),
              let stored = object["engines"] as? [String: Any] else { return nil }
        var engines: [String: UsageEngine] = [:]
        for name in AccountUsage.engines {
            guard let engine = UsageEngine.parse(stored[name]) else { return nil }
            engines[name] = engine
        }
        return UsageReply(fetchedAt: at, engines: engines)
    }
}

/// Results from the engines' threads.
private final class UsageResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: UsageEngine] = [:]
    func set(_ name: String, _ value: UsageEngine) { lock.lock(); values[name] = value; lock.unlock() }
    var all: [String: UsageEngine] { lock.lock(); defer { lock.unlock() }; return values }
}

/// One CLI in its own process group: `input` goes to its stdin, which stays open (Codex's
/// app-server exits at the end of its input before it answers); stdout is read as JSON lines
/// (anything else, such as a startup file's output, is skipped) until `done` is satisfied, the
/// CLI exits, the deadline passes or the request is cancelled. Then the whole group is killed.
/// `whole`: the output is one JSON document (`claude auth status --json` prints it on several
/// lines), read once the CLI has exited. What it printed stays in memory.
struct UsageCLI {
    enum End: Equatable { case done, exited, timedOut, failed }
    static func run(_ script: String, input: [[String: Any]], directory: String, deadline: TimeInterval, whole: Bool = false,
                    cancelled: () -> Bool, done: ([[String: Any]]) -> Bool) -> (messages: [[String: Any]], end: End) {
        let launch = businessShellLaunch(script)
        guard let child = try? AuthProcess(launch.executable, launch.arguments, directory: directory) else { return ([], .failed) }
        defer { child.stop() }
        var bytes = Data()
        for object in input {
            guard let line = try? JSONSerialization.data(withJSONObject: object) else { return ([], .failed) }
            bytes += line + Data([10])
        }
        if !bytes.isEmpty {
            do { try child.send(bytes) } catch { return ([], .failed) }
        }
        var output = Data(), parsed = 0, messages: [[String: Any]] = []
        func take() -> Bool {
            output.append(child.readAvailable())
            guard output.count <= 1 << 20 else { return false }
            guard !whole else { return true }
            while let end = output[parsed...].firstIndex(of: 10) {
                if let object = (try? JSONSerialization.jsonObject(with: output[parsed..<end])) as? [String: Any] { messages.append(object) }
                parsed = end + 1
            }
            return true
        }
        while true {
            guard take() else { return (messages, .failed) }
            if done(messages) { return (messages, .done) }
            if child.pollExit() != nil {
                guard take() else { return (messages, .failed) }
                if whole, let document = Self.document(output) { messages.append(document) }
                return (messages, done(messages) ? .done : .exited)
            }
            if ProcessInfo.processInfo.systemUptime >= deadline || cancelled() { return (messages, .timedOut) }
            usleep(20_000)
        }
    }
    /// The output as one JSON object, or from its first line that opens one (a startup file may
    /// have printed something before it).
    static func document(_ output: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any] { return object }
        let text = String(decoding: output, as: UTF8.self)
        guard let start = text.range(of: "\n{")?.lowerBound else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text[text.index(after: start)...].utf8))) as? [String: Any]
    }
}

extension HostService {
    var usageRoot: String { paths.state + "/account-usage" }
    var usageCachePath: String { paths.state + "/account-usage.json" }

    /// The `account_usage` RPC. `fresh`: probe again unless the answer is younger than 30 s.
    func accountUsage(_ params: [String: Any]) throws -> [String: Any] {
        guard Set(params.keys).isSubset(of: ["fresh"]) else { throw HostError("bad_request", "account_usage 只接受 fresh 参数") }
        if params["fresh"] != nil && jsonBool(params["fresh"]) == nil { throw HostError("bad_request", "fresh 须为布尔值") }
        let fresh = jsonBool(params["fresh"]) ?? false
        let asked = Date().timeIntervalSince1970
        if let cached = UsageReply.read(usageCachePath), cached.servable(at: asked, fresh: fresh) { return cached.wire }
        try makeDir(paths.state)
        do {
            return try withFileLock(paths.state + "/account-usage.lock", timeout: AccountUsage.overallSeconds + 10) {
                let previous = UsageReply.read(usageCachePath)
                // Recheck under the lock. A newer timestamp may also mean
                // clock rollback, so it must pass the same freshness checks.
                if let previous, previous.servable(at: Date().timeIntervalSince1970, fresh: fresh) {
                    return previous.wire
                }
                let reply = probeAccountUsage(previous: previous)
                try? atomicWrite(reply.fileData, to: usageCachePath)
                return reply.wire
            }
        } catch let error as HostError where error.code == "lock_timeout" {
            let now = Date().timeIntervalSince1970
            let cached = UsageReply.read(usageCachePath)
            if let cached, cached.servable(at: now, fresh: fresh) { return cached.wire }
            let engines = Dictionary(uniqueKeysWithValues: AccountUsage.engines.map { ($0, UsageEngine.unavailable("timeout")) })
            return usageFallback(engines, at: now, previous: cached).wire
        }
    }

    /// Probes the installed engines (agent discovery, no CLI started for one that is missing).
    func probeAccountUsage(previous: UsageReply?) -> UsageReply {
        let found = agentAvailabilityAll()
        var engines: [String: UsageEngine] = [:]
        let installed = AccountUsage.engines.filter { found[$0]?.found == true }
        for name in AccountUsage.engines where !installed.contains(name) { engines[name] = .notInstalled }
        if !installed.isEmpty {
            let server = probeServer()
            var run = installed
            if !server.running, installed.contains("claude") {
                // Not from SSH: there Claude Code may not reach its keychain and would look signed out.
                engines["claude"] = .unavailable(server.error == nil ? "service_not_running" : "failed")
                run.removeAll { $0 == "claude" }
            }
            if !run.isEmpty { engines.merge(runUsageProbe(run, insideServer: server.running)) { $1 } }
        }
        let now = (Date().timeIntervalSince1970 * 1000).rounded() / 1000
        return usageFallback(engines, at: now, previous: previous)
    }

    /// A timeout waiting for a peer has the same age limits and stale
    /// indication as a timed-out probe. It never writes the peer's cache.
    private func usageFallback(_ readings: [String: UsageEngine], at now: Double, previous: UsageReply?) -> UsageReply {
        var engines = readings
        for name in AccountUsage.engines {
            guard var engine = engines[name] else { engines[name] = .unavailable("failed"); continue }
            if engine.status == "ok" { engine.fetchedAt = now; engines[name] = engine; continue }
            // Reading failed now: the last answer stands in for a day, marked as such.
            if engine.status == "unavailable", let previous, previous.fetchedAt < now + 5,
               var kept = previous.engines[name], kept.status == "ok",
               let at = kept.fetchedAt, at <= previous.fetchedAt + 5, now - at < AccountUsage.staleLimit, now - at > -5 {
                kept.stale = true; kept.reason = engine.reason
                engines[name] = kept
            }
        }
        return UsageReply(fetchedAt: now, engines: engines)
    }

    /// Starts `usage-runner` (inside the managed server when it runs, else detached) for these
    /// engines and waits for its result.
    func runUsageProbe(_ names: [String], insideServer: Bool) -> [String: UsageEngine] {
        func all(_ reason: String) -> [String: UsageEngine] { Dictionary(uniqueKeysWithValues: names.map { ($0, UsageEngine.unavailable(reason)) }) }
        guard (try? makeDir(usageRoot)) != nil else { return all("failed") }
        sweepUsageRequests()
        let id = uuid(), directory = usageRoot + "/" + id
        guard mkdir(directory, 0o700) == 0 else { return all("failed") }
        guard mkdir(directory + "/work", 0o700) == 0,
              (try? atomicWrite(Data(names.joined(separator: ",").utf8), to: directory + "/engines")) != nil else {
            try? FileManager.default.removeItem(atPath: directory); return all("failed")
        }
        do {
            if insideServer {
                // Constant text and a validated UUID; quiet, and always "succeeds", so tmux never
                // shows anything in a pane.
                let command = "exec </dev/null >/dev/null 2>&1; " + shellQuoted(helperExecutable) + " usage-runner " + id + "; exit 0"
                guard try tmux.run(["run-shell", "-b", command], timeout: 5).code == 0 else { throw HostError("internal", "run-shell") }
            } else {
                _ = try AuthProcess(helperExecutable, ["usage-runner", id], detached: true)
            }
        } catch {
            try? FileManager.default.removeItem(atPath: directory); return all("failed")
        }
        func result() -> [String: UsageEngine]? {
            var info = stat()
            guard lstat(directory + "/result.json", &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536,
                  let data = FileManager.default.contents(atPath: directory + "/result.json"),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            var out: [String: UsageEngine] = [:]
            for name in names { out[name] = UsageEngine.parse(object[name]) ?? .unavailable("failed") }
            return out
        }
        let limit = ProcessInfo.processInfo.systemUptime + AccountUsage.overallSeconds
        while ProcessInfo.processInfo.systemUptime < limit {
            if let found = result() { try? FileManager.default.removeItem(atPath: directory); return found }
            usleep(50_000)
        }
        // The runner sees this, ends its CLIs and removes the directory itself.
        _ = FileManager.default.createFile(atPath: directory + "/cancel", contents: nil)
        if let found = result() { try? FileManager.default.removeItem(atPath: directory); return found }
        return all("timeout")
    }

    /// Request directories nothing can still use: every runner ends its CLIs at `engineSeconds`.
    func sweepUsageRequests() {
        let now = Date()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: usageRoot)) ?? [] where validUUID(name) {
            let path = usageRoot + "/" + name
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > AccountUsage.overallSeconds + 60 else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// `usage-runner <id>`: started by tmux run-shell (or detached), never by the phone directly.
    /// Probes the engines its request names side by side and writes their whitelisted answers.
    func runAccountUsage(_ id: String) -> Int32 {
        guard validUUID(id) else { return 2 }
        let directory = usageRoot + "/" + id.lowercased()
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              let list = try? String(contentsOfFile: directory + "/engines", encoding: .utf8) else { return 2 }
        let names = list.split(separator: ",").map(String.init).filter(AccountUsage.engines.contains)
        guard !names.isEmpty else { return 2 }
        // One runner per request.
        let claim = open(directory + "/runner", O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard claim >= 0 else { return 2 }
        _ = close(claim)
        _ = signal(SIGPIPE, SIG_IGN)
        let deadline = ProcessInfo.processInfo.systemUptime + AccountUsage.engineSeconds
        let work = directory + "/work"
        // Cancelled by the RPC that gave up, or its directory is gone.
        let cancelled: @Sendable () -> Bool = { access(directory + "/cancel", F_OK) == 0 || access(directory, F_OK) != 0 }
        let results = UsageResults()
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let name = names[index]
            results.set(name, name == "claude" ? Self.probeClaude(work, deadline, cancelled) : Self.probeCodex(work, deadline, cancelled))
        }
        let object = results.all.mapValues { $0.json() }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            try? atomicWrite(data, to: directory + "/result.json")
        }
        if access(directory + "/cancel", F_OK) == 0 { try? FileManager.default.removeItem(atPath: directory) }
        return 0
    }

    static func probeClaude(_ work: String, _ deadline: TimeInterval, _ cancelled: () -> Bool) -> UsageEngine {
        func answer(_ messages: [[String: Any]]) -> [String: Any]? {
            messages.first { $0["type"] as? String == "control_response"
                && ($0["response"] as? [String: Any])?["request_id"] as? String == AccountUsage.claudeRequestID }
        }
        let usage = UsageCLI.run(AccountUsage.claudeUsageScript, input: AccountUsage.claudeInput, directory: work,
                                 deadline: deadline, cancelled: cancelled) { answer($0) != nil }
        guard let reply = answer(usage.messages) else { return .unavailable(usage.end == .timedOut ? "timeout" : "failed") }
        if let engine = AccountUsage.claudeUsage(reply) { return engine }
        // No limits: signed out, or an API key? Its own status says (read here, never kept).
        let status = UsageCLI.run(AccountUsage.claudeAuthScript, input: [], directory: work, deadline: deadline, whole: true,
                                  cancelled: cancelled) { $0.contains { $0["loggedIn"] != nil } }
        if status.end == .timedOut { return .unavailable("timeout") }
        return AccountUsage.claudeAuth(status.messages.first { $0["loggedIn"] != nil })
    }

    static func probeCodex(_ work: String, _ deadline: TimeInterval, _ cancelled: () -> Bool) -> UsageEngine {
        func reply(_ messages: [[String: Any]], _ id: Int) -> [String: Any]? {
            messages.first { jsonInteger($0["id"]) == id && $0["method"] == nil }
        }
        let run = UsageCLI.run(AccountUsage.codexScript, input: AccountUsage.codexInput, directory: work,
                               deadline: deadline, cancelled: cancelled) { messages in
            guard let limits = reply(messages, 2) else { return reply(messages, 1)?["error"] != nil }
            // An answer, or a refusal with the account to tell signed out from an API key.
            return limits["result"] != nil || reply(messages, 3) != nil
        }
        if let engine = AccountUsage.codexUsage(rateLimits: reply(run.messages, 2), account: reply(run.messages, 3)) { return engine }
        return .unavailable(run.end == .timedOut ? "timeout" : "failed")
    }
}
