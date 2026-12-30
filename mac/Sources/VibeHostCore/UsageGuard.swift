import CryptoKit
import Darwin
import Foundation
import os

/// 「额度管理」(helper 0.27.0, feature `usage_manager`; docs/USAGE_MANAGER.md): watches the Codex
/// allowance and, when the owner turned it on, redeems one banked reset before the allowance runs out.
/// This file holds the rules and the journal; UsageGuardHost.swift talks to the CLIs, launchd and phones.
///
/// What must never happen is a second reset spent by mistake:
/// - one redemption at a time on this Mac (`redeem.lock`, shared by the monitor and the phone's button);
/// - the attempt is on disk before the request leaves, and an attempt without a known end blocks the next;
/// - its idempotency key is derived from the account and the reset itself, so another Mac or phone
///   that picks the same reset sends the same key, and the service counts it once.
public struct GuardSettings: Codable, Equatable, Sendable {
    public var monitor = false
    public var auto = false
    /// Percent left at which a reset is redeemed, and at which the owner is told.
    public var threshold = 8
    public var warn = 15
    /// Minutes: no reset when the allowance comes back by itself within this time.
    public var gap = 5
    public var cooldown = 10
    /// Seconds between reads: normal, low, plenty left.
    public var interval = 60
    public var lowInterval = 15
    public var idleInterval = 300
    /// Redeem in a reset's last 3 hours even above the threshold, instead of letting it lapse.
    public var useExpiring = false
    /// Hold new Codex work sent through Kitestring while a reset is due; `credits`: whether work may
    /// go on (on usage credits) once no reset is left.
    public var strict = false
    public var credits = true
    public var notifyLow = true, notifyReset = true, notifyEmpty = true, notifyExpiry = true, notifyErrors = true, notifyClaude = true
    public var quiet = true
    public var quietFrom = 22, quietTo = 7
    /// The account automatic redemption was turned on for (a hash).
    public var account: String?
    public var lang: String?
    var releaseGeneration: String?
    public init() {}

    // One policy for the queue and its per-period suppression markers.
    // A manual reset can have a receipt even when monitoring is off.
    func permitsNotice(_ id: String) -> Bool {
        let key = id.hasPrefix("observed-") ? id.dropFirst("observed-".count) : id[...]
        let category = key.prefix { $0 != "-" }
        switch category {
        case "reset": return notifyReset
        case "unconfirmed": return notifyErrors
        case "low": return monitor && notifyLow
        case "empty", "pending", "credits": return monitor && notifyEmpty
        case "expiry": return monitor && notifyExpiry
        case "account", "refused", "incomplete": return monitor && auto && notifyErrors
        case "claude": return monitor && notifyClaude
        default: return monitor && notifyErrors
        }
    }

    static var booleans: [String: WritableKeyPath<GuardSettings, Bool>] { [
        "monitor": \.monitor, "auto": \.auto, "use_expiring": \.useExpiring, "strict": \.strict, "credits": \.credits,
        "notify_low": \.notifyLow, "notify_reset": \.notifyReset, "notify_empty": \.notifyEmpty, "notify_expiry": \.notifyExpiry,
        "notify_errors": \.notifyErrors, "notify_claude": \.notifyClaude, "quiet": \.quiet] }
    static var numbers: [String: (WritableKeyPath<GuardSettings, Int>, ClosedRange<Int>)] { [
        "threshold": (\.threshold, 1...30), "warn": (\.warn, 5...50), "gap": (\.gap, 0...1440), "cooldown": (\.cooldown, 5...1440),
        "interval": (\.interval, 30...600), "low_interval": (\.lowInterval, 15...300), "idle_interval": (\.idleInterval, 60...3600),
        "quiet_from": (\.quietFrom, 0...23), "quiet_to": (\.quietTo, 0...23)] }

    var valid: Bool {
        Self.numbers.values.allSatisfy { path, range in range.contains(self[keyPath: path]) } &&
            warn >= threshold && (!auto || (monitor && account?.isEmpty == false))
    }

    /// Every value checked before any is taken.
    public mutating func apply(_ changes: [String: Any]) throws {
        var next = self
        for (name, value) in changes {
            if let path = Self.booleans[name], let flag = jsonBool(value) { next[keyPath: path] = flag }
            else if let (path, range) = Self.numbers[name], jsonBool(value) == nil, let number = jsonInteger(value), range.contains(number) { next[keyPath: path] = number }
            else { throw HostError("bad_request", "Invalid usage setting: \(name)", detail: name) }
        }
        guard next.warn >= next.threshold else { throw HostError("bad_request", "warn must not be below threshold", detail: "warn") }
        if !next.monitor { next.auto = false }
        if !next.auto { next.account = nil }
        self = next
    }
    public var json: [String: Any] {
        var out: [String: Any] = [:]
        for (name, path) in Self.booleans { out[name] = self[keyPath: path] }
        for (name, entry) in Self.numbers { out[name] = self[keyPath: entry.0] }
        return out
    }
}

public struct GuardWindow: Codable, Equatable, Sendable {
    public var minutes: Int?
    public var used: Double
    public var resetsAt: Double?
    public var left: Double { max(0, 100 - used) }
    /// `weekly`, `session` or the length: the windows are told apart by it, never by position.
    public var kind: String { minutes == 10_080 ? "weekly" : minutes == 300 ? "session" : minutes.map { "m\($0)" } ?? "unknown" }
    public init(minutes: Int?, used: Double, resetsAt: Double?) { self.minutes = minutes; self.used = used; self.resetsAt = resetsAt }
    var json: [String: Any] {
        var out: [String: Any] = ["kind": kind, "used_percent": JSONDouble(used)]
        if let minutes { out["window_minutes"] = minutes }
        if let resetsAt { out["resets_at"] = Int(resetsAt) }
        return out
    }
}

public struct GuardReset: Codable, Equatable, Sendable {
    public var id: String
    public var type: String
    public var status: String
    public var grantedAt: Double
    public var expiresAt: Double?
    public init(id: String, type: String = "codexRateLimits", status: String = "available", grantedAt: Double = 0, expiresAt: Double? = nil) {
        self.id = id; self.type = type; self.status = status; self.grantedAt = grantedAt; self.expiresAt = expiresAt
    }
    func usable(_ now: Double) -> Bool { type == "codexRateLimits" && status == "available" && (expiresAt ?? .infinity) > now + 60 }
}

/// One answer of `account/rateLimits/read`. nil is "not told", never zero.
public struct GuardSnapshot: Codable, Equatable, Sendable {
    public var at: Double
    public var account: String?
    public var label: String?
    public var plan: String?
    public var windows: [GuardWindow] = []
    public var resetCount: Int?
    public var resets: [GuardReset]?
    public var hasCredits: Bool?
    public var unlimitedCredits: Bool?
    public var balance: String?
    public var reached: Bool = false
    public init(at: Double, account: String?, windows: [GuardWindow], resetCount: Int?, resets: [GuardReset]? = nil, balance: String? = nil) {
        self.at = at; self.account = account; self.windows = windows; self.resetCount = resetCount; self.resets = resets
        self.balance = balance; hasCredits = balance.map { _ in true }
    }

    public static func hash(_ account: String) -> String {
        SHA256.hash(data: Data(("kitestring-usage|" + account).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    /// "f***@g***.com": enough for the owner to recognise, not an address.
    public static func mask(_ email: String?) -> String? {
        guard let email, email.count <= 254 else { return nil }
        let parts = email.split(separator: "@")
        guard parts.count == 2, let a = parts[0].first, let b = parts[1].first, let end = parts[1].split(separator: ".").last else { return nil }
        return "\(a)***@\(b)***.\(end.prefix(12))"
    }

    /// The Codex pool only: another pool (a single model's) never triggers a reset.
    public static func parse(_ result: [String: Any], account: [String: Any]? = nil, at: Double) -> GuardSnapshot? {
        let pools = result["rateLimitsByLimitId"] as? [String: Any]
        guard let limits = (pools?["codex"] ?? result["rateLimits"]) as? [String: Any] else { return nil }
        if let id = limits["limitId"] as? String, id != "codex" { return nil }
        var windows: [GuardWindow] = []
        for name in ["primary", "secondary"] {
            guard let raw = limits[name], !(raw is NSNull) else { continue }
            // A display percentage can be rounded. A spending decision must use
            // the original value and may not hide a malformed second window.
            guard let window = raw as? [String: Any], jsonBool(window["usedPercent"]) == nil,
                  let number = window["usedPercent"] as? NSNumber, (0...100).contains(number.doubleValue) else { return nil }
            let minutes = jsonInteger(window["windowDurationMins"]), end = AccountUsage.epochSeconds(window["resetsAt"])
            if let value = window["windowDurationMins"], !(value is NSNull), (minutes ?? 0) <= 0 { return nil }
            if let value = window["resetsAt"], !(value is NSNull), end == nil { return nil }
            windows.append(GuardWindow(minutes: minutes, used: number.doubleValue, resetsAt: end.map(Double.init)))
        }
        guard !windows.isEmpty else { return nil }
        var count: Int?, details: [GuardReset]?
        if let summary = result["rateLimitResetCredits"] as? [String: Any] {
            count = jsonInteger(summary["availableCount"]).flatMap { $0 >= 0 ? $0 : nil }
            if let raw = summary["credits"], !(raw is NSNull) {
                guard let list = raw as? [[String: Any]] else { return nil }
                var ids = Set<String>(), parsed: [GuardReset] = []
                for item in list.prefix(50) {
                    guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
                          ids.insert(id).inserted else { return nil }
                    let expiry = AccountUsage.epochSeconds(item["expiresAt"])
                    if let value = item["expiresAt"], !(value is NSNull), expiry == nil { return nil }
                    parsed.append(GuardReset(id: id, type: item["resetType"] as? String ?? "unknown", status: item["status"] as? String ?? "unknown",
                                             grantedAt: Double(AccountUsage.epochSeconds(item["grantedAt"]) ?? 0),
                                             expiresAt: expiry.map(Double.init)))
                }
                // An oversized list cannot be trusted for selection, even
                // if its prefix looks fine. Preserve the usage windows.
                if list.count > 50 { count = nil } else { details = parsed }
            }
        }
        let identity = (result["accountId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = GuardSnapshot(at: at, account: identity.flatMap { $0.isEmpty ? nil : hash($0) }, windows: windows, resetCount: count, resets: details)
        let who = account?["account"] as? [String: Any]
        out.label = mask(who?["email"] as? String)
        out.plan = AccountUsage.planWord(limits["planType"])
        if let credits = limits["credits"] as? [String: Any] {
            out.hasCredits = jsonBool(credits["hasCredits"]); out.unlimitedCredits = jsonBool(credits["unlimited"])
            if let text = credits["balance"] as? String, text.range(of: #"\A[0-9]{1,15}(\.[0-9]{1,12})?\z"#, options: .regularExpression) != nil { out.balance = text }
        }
        out.reached = limits["rateLimitReachedType"] is String || jsonBool(result["ordinaryUsageAllowed"]) == false
        return out
    }

    var valid: Bool {
        guard (0...10_000_000_000).contains(at), !windows.isEmpty, windows.count <= 2, (resetCount ?? 0) >= 0,
              windows.allSatisfy({ (0...100).contains($0.used) && ($0.minutes ?? 1) > 0 && (0...10_000_000_000).contains($0.resetsAt ?? 0) }) else { return false }
        guard Set((resets ?? []).map(\.id)).count == (resets?.count ?? 0) else { return false }
        return (resets ?? []).allSatisfy {
            !$0.id.isEmpty && (0...10_000_000_000).contains($0.grantedAt) && (0...10_000_000_000).contains($0.expiresAt ?? 0)
        }
    }
    func hasEndedWindow(_ now: Double) -> Bool {
        windows.contains { ($0.resetsAt ?? .infinity) <= now }
    }
    func currentWindows(_ now: Double) -> Bool {
        valid && Set(windows.map(\.kind)).count == windows.count &&
            windows.allSatisfy { ($0.minutes ?? 0) > 0 && ($0.resetsAt ?? 0) > now }
    }
    func actionable(_ now: Double) -> Bool {
        (-5...GuardRules.freshFor).contains(now - at) && currentWindows(now)
    }
    func complete(_ now: Double) -> Bool {
        guard account?.isEmpty == false, let count = resetCount, currentWindows(now) else { return false }
        return count == 0 || !onlyUnusable(now)
    }
    func window(_ kind: String) -> GuardWindow? { windows.first { $0.kind == kind } }
    public var lowest: GuardWindow? { windows.min { $0.left < $1.left } }
    /// Soonest to lapse first, then the oldest. nil with a count above zero: the service picks.
    public func pick(_ now: Double) -> GuardReset? {
        resets?.filter { $0.usable(now) }.min {
            ($0.expiresAt ?? .infinity, $0.grantedAt, $0.id) < ($1.expiresAt ?? .infinity, $1.grantedAt, $1.id)
        }
    }
    /// The details list some resets, none of a kind this helper knows how to use.
    func onlyUnusable(_ now: Double) -> Bool { !(resets ?? []).isEmpty && pick(now) == nil }
}

/// One attempt. `sending`: on disk, the request may or may not have left. `verifying`: the service
/// took it. Both, and `unconfirmed`, block the next attempt.
public struct GuardRedemption: Codable, Equatable, Sendable {
    public var id: String
    public var key: String
    public var account: String
    public var reset: String?
    public var requestedAt: Double
    public var trigger: String
    public var kind: String
    public var beforeLeft: Double
    public var beforeCount: Int
    public var beforeResetsAt: Double?
    public var status = "sending"
    public var outcome: String?
    public var error: String?
    public var afterLeft: Double?
    public var afterCount: Int?
    public var settledAt: Double?
    var request: String?
    var firstExpiry: Double?
    var reportedUnconfirmed: Bool?
    public var open: Bool { ["sending", "verifying", "unconfirmed"].contains(status) }
    func unconfirmed(at now: Double) -> Bool {
        status == "unconfirmed" || (open && !(0..<360).contains(now - requestedAt))
    }
    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "at": Int(requestedAt), "trigger": trigger, "kind": kind, "status": status,
                                  "before_left": JSONDouble(beforeLeft), "before_count": beforeCount]
        if let outcome { out["outcome"] = outcome }
        if let error { out["error"] = error }
        if let afterLeft { out["after_left"] = JSONDouble(afterLeft) }
        if let afterCount { out["after_count"] = afterCount }
        if let settledAt { out["settled_at"] = Int(settledAt) }
        return out
    }
}

/// A message for the phones: kept until each has it, or a day has passed.
public struct GuardNotice: Codable, Equatable, Sendable {
    public var id: String
    public var at: Double
    public var title: String
    public var body: String
    /// Sent during quiet hours too.
    public var urgent: Bool
    public var done: Bool
    public var delivered: [String] = []
    /// A known reset time. A queued warning must not outlive its allowance window.
    public var validUntil: Double?
    /// Only Claude warnings need live validation by the independent usage probe.
    public var verifiedAt: Double?
    // A new reading can update the percentage or the deadline while
    // the relay is responding. Receipts belong to the original event.
    func sameEvent(as other: GuardNotice) -> Bool { id == other.id && at == other.at }
    public func current(at now: Double) -> Bool {
        at <= now + 5 && at >= now - 86_400 && (warningDeadline ?? .infinity) > now &&
            (!id.hasPrefix("claude-") || verifiedAt.map { (-5...600).contains(now - $0) } == true)
    }
    /// Legacy window warnings encoded a known end in the last ID component
    /// or, when unknown, used the enqueue time instead.
    var claudeRecovery: Bool { id.hasPrefix("claude-") && done && id.contains("-back-") }
    var warningDeadline: Double? {
        if claudeRecovery { return nil }
        if let validUntil { return validUntil }
        guard id.hasPrefix("low-") || id.hasPrefix("empty-") || id.hasPrefix("pending-") || id.hasPrefix("claude-"),
              let tail = id.split(separator: "-").last, let end = Double(tail), end.isFinite, end > at else { return nil }
        return end
    }
}

public struct GuardState: Codable, Equatable, Sendable {
    public var snapshot: GuardSnapshot?
    public var redemption: GuardRedemption?
    public var cooldownUntil: Double?
    public var retryAfter: Double?
    /// What was announced: a name → the period (reset time) or stage it was announced for.
    public var announced: [String: Double] = [:]
    public var outbox: [GuardNotice] = []
    // An unresolved spend needs a reminder when error alerts return,
    // unless it was fully delivered. This never authorizes a spend.
    var mutedUnconfirmed: GuardNotice?
    /// Last known account hash for alert deduplication only. Never used
    /// for binding, authorizing, or deciding whether to spend a reset.
    var warningAccount: String?
    public var failures = 0
    public var error: String?
    public var failingSince: Double?
    public var startedAt: Double?
    public var heartbeat: Double?
    var monitorPID: Int32?
    var monitorBirth: String?
    var heartbeatDue: Double?
    var monitorCheckFailed: Bool?
    public var changedAt: Double?
    /// The owner let work through for the period that ends at this time.
    public var released: Double?
    /// Bound to this account, window, period and reason. A legacy date alone grants nothing.
    public var releasedFor: String?
    /// Codex can report a slightly different second each time. Never roll this
    /// anchor forward on every read; cumulative drift must not bridge periods.
    var periodAnchors: [String: Double]?
    func anchor(_ window: GuardWindow, now: Double) -> Double? {
        guard let end = window.resetsAt else { return nil }
        if let first = periodAnchors?[window.kind], first > now, abs(first - end) <= 60 { return first }
        return end
    }
    /// The phone's button: its request id, and how it ended.
    public var request: String?
    public var requestAt: Double?
    public var requestResult: String?
    /// Keep a bounded history across intervening taps and process restarts. Old journals only
    /// have the last ID, which is moved to this list on the first new request.
    var priorRequests: [String]?
    var requestTarget: String?

    /// Reject invalid persisted numeric values before conversion, logging or decisions.
    /// Leave the original journal in place, especially a possibly open attempt.
    var valid: Bool {
        let range = 0.0...10_000_000_000.0
        let times = [mutedUnconfirmed?.at, heartbeat, heartbeatDue, startedAt, failingSince, cooldownUntil, retryAfter, changedAt, released, requestAt,
                     redemption?.requestedAt, redemption?.settledAt, redemption?.beforeResetsAt, redemption?.firstExpiry]
        guard times.compactMap({ $0 }).allSatisfy(range.contains), (0...1_000_000_000).contains(failures),
              snapshot?.valid != false, outbox.allSatisfy({ range.contains($0.at) && $0.validUntil.map(range.contains) != false && $0.verifiedAt.map(range.contains) != false }) else { return false }
        if let r = redemption {
            return ["sending", "verifying", "unconfirmed", "confirmed", "dismissed", "refused", "not_used"].contains(r.status)
                && (0...100).contains(r.beforeLeft) && (0...100).contains(r.afterLeft ?? 0)
                && r.beforeCount > 0 && (r.afterCount ?? 0) >= 0
        }
        return true
    }

    /// No cooldown can be longer than one day. If its end is damaged,
    /// keep protecting a recent or future settlement instead of spending again.
    func cooldown(at now: Double) -> Double? {
        guard let end = cooldownUntil, end > now else { return nil }
        if end - now <= 86_405 { return end }
        guard let settled = redemption?.settledAt, settled + 86_400 > now else { return nil }
        return min(settled + 86_400, 10_000_000_000)
    }

    /// Never turn an abandoned request into a fresh attempt. An old or future timestamp
    /// has no reliable result. The open redemption journal still blocks any second reset.
    func requestOutcome(at now: Double) -> String {
        guard let result = requestResult else { return "usage_unconfirmed" }
        if result == "running", !(requestAt.map { (-5..<360).contains(now - $0) } ?? false) {
            return "usage_unconfirmed"
        }
        return result
    }

    mutating func recordOutcome(_ record: GuardRedemption) {
        guard let id = request, id == record.request || requestTarget == record.id,
              ["running", "unconfirmed", "usage_unconfirmed"].contains(requestResult ?? "") else { return }
        requestResult = record.status
    }
    func checkRequest(_ id: String?, now: Double, target: String? = nil) throws {
        guard let id else { return } // monitor, local tests
        guard request == id, requestOutcome(at: now) == "running", requestTarget == target else {
            throw HostError("usage_changed", "This usage request has ended")
        }
    }
    public init() {}
}

public enum GuardFailure: Error, Equatable {
    case signedOut, notInstalled, unsupported, timeout, failed
    case limited(Double?)
    /// The service refused the request itself: nothing was redeemed.
    case refused
    var word: String {
        switch self {
        case .signedOut: return "signed_out"
        case .notInstalled: return "not_installed"
        case .unsupported: return "unsupported_cli"
        case .timeout: return "timeout"
        case .failed: return "failed"
        case .limited: return "rate_limited"
        case .refused: return "refused"
        }
    }
}

public protocol GuardClient: AnyObject {
    func read(details: Bool) throws -> GuardSnapshot
    /// The service's outcome word. Any error but `.refused` and `.unsupported` leaves the end unknown.
    func consume(key: String, reset: String?) throws -> String
}

public enum GuardDecision: Equatable {
    case wait(String)
    case redeem(kind: String)
}

public enum GuardRules {
    static let expiringSpan = 3 * 3600.0
    /// Data older than this decides nothing.
    static let freshFor = 30.0

    public static func decide(_ s: GuardSettings, _ state: GuardState, _ snapshot: GuardSnapshot, now: Double) -> GuardDecision {
        guard s.monitor, s.auto else { return .wait("off") }
        guard state.error == nil, snapshot.actionable(now) else { return .wait("stale") }
        guard let account = snapshot.account, let bound = s.account else { return .wait("account_unknown") }
        guard account == bound else { return .wait("account_changed") }
        guard state.redemption?.open != true else { return .wait("unconfirmed") }
        if state.cooldown(at: now) != nil { return .wait("cooldown") }
        if let until = state.retryAfter, now < until, until - now < 3600 { return .wait("backoff") }
        guard let count = snapshot.resetCount else { return .wait("count_unknown") }
        guard count > 0 else { return .wait("no_resets") }
        guard !snapshot.onlyUnusable(now) else { return .wait("unknown_type") }
        let later = snapshot.windows.filter { ($0.resetsAt ?? 0) - now > Double(s.gap) * 60 }
        if let low = later.filter({ $0.left <= Double(s.threshold) }).min(by: { $0.left < $1.left }) { return .redeem(kind: low.kind) }
        if s.useExpiring, let end = snapshot.pick(now)?.expiresAt, end - now <= expiringSpan,
           let used = later.filter({ $0.left < 80 }).min(by: { $0.left < $1.left }) { return .redeem(kind: used.kind) }
        return .wait(snapshot.windows.contains { $0.left <= Double(s.threshold) } ? "resets_soon" : "enough")
    }

    /// The same reset gives the same key on every Mac. Without its id: this account's current period.
    public static func key(account: String, reset: String?, resetsAt: Double?) -> String {
        let subject = reset.map { "reset|" + $0 } ?? "period|\(Int(((resetsAt ?? 0) / 21_600).rounded()))"
        var bytes = Array(SHA256.hash(data: Data("kitestring-redeem|\(account)|\(subject)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x50; bytes[8] = bytes[8] & 0x3f | 0x80
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }

    /// Codex work sent through Kitestring waits. Never for a running turn.
    public static func hold(_ s: GuardSettings, _ state: GuardState, now: Double) -> String? {
        guard let reason = reason(s, state, now: now) else { return nil }
        if let scope = releaseScope(s, state, now: now), scope == state.releasedFor,
           let until = state.released, let low = state.snapshot?.lowest, until == state.anchor(low, now: now), until > now { return nil }
        return reason
    }

    /// A phone may be showing a different account, an earlier period, or a previous attempt.
    /// A changing percentage within the same hold does not invalidate the owner's decision.
    public static func releaseScope(_ s: GuardSettings, _ state: GuardState, now: Double) -> String? {
        guard let reason = reason(s, state, now: now), reason != "usage_unknown", reason != "account",
              let snapshot = state.snapshot, let account = snapshot.account, let low = snapshot.lowest,
              let end = state.anchor(low, now: now), let seconds = Int(exactly: end) else { return nil }
        let attempt = state.redemption.flatMap { $0.open ? $0.id : nil } ?? "-"
        return GuardSnapshot.hash("release|\(account)|\(low.kind)|\(seconds)|\(reason)|\(attempt)|\(s.releaseGeneration ?? "-")")
    }

    private static func reason(_ s: GuardSettings, _ state: GuardState, now: Double) -> String? {
        guard s.monitor, s.strict else { return nil }
        guard state.error == nil, let snapshot = state.snapshot, let account = snapshot.account, !account.isEmpty,
              (-5...Double(max(s.interval, s.lowInterval, s.idleInterval)) + 60).contains(now - snapshot.at),
              let low = snapshot.lowest, snapshot.currentWindows(now) else { return "usage_unknown" }
        if s.auto && s.account != account { return "account" }
        if let attempt = state.redemption, attempt.open {
            guard attempt.account == account else { return "account" }
            return attempt.unconfirmed(at: now) ? "unconfirmed" : "redeeming"
        }
        guard low.left <= Double(s.threshold) else { return nil }
        guard let count = snapshot.resetCount else { return "count_unknown" }
        if count > 0 { return s.auto ? "reset_due" : nil }
        return s.credits || low.left > 0 ? nil : "no_credits"
    }

    public static func pause(_ s: GuardSettings, _ state: GuardState, now: Double, jitter: Double = Double.random(in: 0.85...1.15)) -> Double {
        if state.failures > 0 { return min(1800, 30 * pow(2, Double(min(state.failures, 7)))) * jitter }
        guard let left = state.snapshot?.lowest?.left else { return Double(s.interval) }
        if state.snapshot?.hasEndedWindow(now) == true { return Double(min(s.interval, 60)) }
        let still = now - (state.changedAt ?? now) > 900
        if left < Double(s.warn) { return Double(still || state.snapshot?.resetCount == 0 ? s.interval : s.lowInterval) }
        return Double(left >= 50 || still ? s.idleInterval : s.interval)
    }

    public static func quiet(_ s: GuardSettings, hour: Int) -> Bool {
        guard s.quiet, s.quietFrom != s.quietTo else { return false }
        return s.quietFrom < s.quietTo ? (s.quietFrom..<s.quietTo).contains(hour) : hour >= s.quietFrom || hour < s.quietTo
    }
}

/// `<state>/usage/`: settings.json, state.json and history.jsonl, all 0600.
public struct GuardStore: Sendable {
    public let root: String
    public init(root: String) { self.root = root }
    var historyPath: String { root + "/history.jsonl" }
    public func prepare() throws { try makeDir(root) }
    /// Serialise the on-disk switch and its launchd job. Slow account reads happen
    /// before this lock; normal settings updates stay available during a live read.
    func configuring<T>(_ body: () throws -> T) throws -> T {
        try prepare()
        return try withFileLock(root + "/configure.lock", timeout: 20, body)
    }

    /// A monitor must not be stopped while a reset can be in flight.
    /// Never block here: dismiss already holds this lock when taking configure.lock.
    func excludingRedemption<T>(_ body: () throws -> T) throws -> T {
        try prepare()
        let fd = open(root + "/redeem.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostError("internal", "Usage lock unavailable") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw HostError("internal", "Usage lock unavailable")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw HostError("internal", "Usage lock unavailable") }
            throw HostError("usage_busy", "Another redemption is running")
        }
        return try body()
    }

    /// Stored values over the defaults, so a file from another version (a field more or fewer) still reads.
    private func load<T: Codable>(_ name: String, _ initial: T) throws -> T {
        let path = root + "/" + name
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return initial }
            throw HostError("state_corrupt", "Usage state is inaccessible", detail: path)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 1 << 20,
              let data = FileManager.default.contents(atPath: path),
              let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let base = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(initial))) as? [String: Any],
              let merged = try? JSONSerialization.data(withJSONObject: base.merging(stored) { $1 }),
              let value = try? JSONDecoder().decode(T.self, from: merged) else {
            throw HostError("state_corrupt", "Usage state is unreadable", detail: path)
        }
        return value
    }
    private func save<T: Encodable>(_ name: String, _ value: T) throws {
        try atomicWrite(try JSONEncoder().encode(value), to: root + "/" + name)
    }
    public func settings() throws -> GuardSettings {
        let value = try load("settings.json", GuardSettings())
        guard value.valid else { throw HostError("state_corrupt", "Invalid usage settings") }
        return value
    }
    public func state() throws -> GuardState {
        let value = try load("state.json", GuardState())
        guard value.valid else { throw HostError("state_corrupt", "Invalid usage journal") }
        return value
    }

    @discardableResult
    public func updateSettings<T>(_ body: (inout GuardSettings) throws -> T) throws -> T {
        try prepare()
        return try withFileLock(root + "/state.lock") {
            var value = try settings(); let old = value
            let result = try body(&value)
            if old.strict != value.strict || old.monitor != value.monitor || old.auto != value.auto ||
                old.account != value.account || old.credits != value.credits || old.threshold != value.threshold {
                value.releaseGeneration = uuid()
            }
            guard value.valid else { throw HostError("state_corrupt", "Invalid usage settings") }
            if value != old {
                try save("settings.json", value)
                // Never send a queued warning after its switch went off.
                // On re-enabling, retire stale markers from older helpers
                // as well. A fresh read may then announce a real condition.
                // A damaged journal cannot prevent turning protection off.
                if var journal = try? state() {
                    let prior = journal
                    journal.honor(old)
                    journal.honor(value)
                    if journal != prior { try? save("state.json", journal) }
                }
            }
            return result
        }
    }
    @discardableResult
    public func update<T>(forceWrite: Bool = false, _ body: (inout GuardState) throws -> T) throws -> T {
        try prepare()
        return try withFileLock(root + "/state.lock") {
            var value = try state(); let old = value
            let result = try body(&value)
            // A read / redemption started before the settings change
            // cannot put muted work back. Never gate persisting a spending
            // receipt on being able to read settings.
            if !value.outbox.isEmpty || !value.announced.isEmpty || value.mutedUnconfirmed != nil, let latest = try? settings() {
                value.honor(latest)
            }
            guard value.valid else { throw HostError("state_corrupt", "Invalid usage journal") }
            if forceWrite || value != old { try save("state.json", value) }
            return result
        }
    }

    /// History is independent of the spending journal. Only take this lock
    /// in the state -> history order; never hold it during an account read.
    private static let historyBytes = 1 << 20
    private static let lineBytes = 16_384
    private static let lifetime: Double = 90 * 86_400

    private func historyData(_ fd: Int32, from offset: off_t, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            var n = 0
            while n < count {
                let got = pread(fd, raw.baseAddress!.advanced(by: n), count - n, offset + off_t(n))
                if got < 0 && errno == EINTR { continue }
                guard got > 0 else { throw HostError("state_corrupt", "Unreadable usage history") }
                n += got
            }
        }
        return data
    }

    private func historySize(_ fd: Int32, appending: Bool) throws -> off_t {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1 || (!appending && info.st_nlink == 0), info.st_size >= 0 else {
            throw HostError("state_corrupt", "Invalid usage history file")
        }
        return info.st_size
    }

    private func historyRow(_ line: Data) -> ([String: Any], Double)? {
        guard line.count <= Self.lineBytes,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = object["type"] as? String, !type.isEmpty, let t = jsonInteger(object["t"]),
              (1..<10_000_000_000).contains(t) else { return nil }
        return (object, Double(t))
    }

    /// Never read more than a bounded suffix, even from an older installation.
    /// An incomplete write is not evidence that an operation finished.
    private func records(_ fd: Int32, size: off_t, limit: Int, at now: Double?, compacting: Bool = false) throws -> [[String: Any]] {
        guard size > 0, limit > 0 else { return [] }
        let start = max(0, size - off_t(Self.historyBytes) - 1)
        let data = try historyData(fd, from: start, count: Int(size - start))
        var rows: [[String: Any]] = []
        var old = false, unreadable = data.last != 10
        if let end = data.lastIndex(of: 10) {
            let lower = start == 0 ? data.startIndex : (data.firstIndex(of: 10) ?? end) + 1
            if lower < end {
                for line in data[lower..<end].split(separator: 10).reversed() {
                    guard let (row, stamp) = historyRow(line) else { unreadable = true; continue }
                    if let now {
                        if now - stamp > Self.lifetime { old = true; continue }
                        if !compacting, stamp > now + 5 { unreadable = true; continue }
                    }
                    rows.append(row)
                    if rows.count >= limit { break }
                }
            }
        }
        if !compacting, rows.isEmpty, !old || unreadable { throw HostError("state_corrupt", "No readable usage history") }
        return rows.reversed()
    }

    public func readHistory(limit: Int = 200, now: Double? = Date().timeIntervalSince1970) throws -> [[String: Any]] {
        let fd = open(historyPath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return [] }
        guard fd >= 0 else { throw HostError("state_corrupt", "Usage history unavailable") }
        defer { close(fd) }
        return try readHistory(openFile: fd, limit: limit, now: now)
    }

    /// A concurrent compaction can rename a new file over the path after
    /// open. The original descriptor (now zero links) is still a snapshot.
    package func readHistory(openFile fd: Int32, limit: Int, now: Double?) throws -> [[String: Any]] {
        try records(fd, size: historySize(fd, appending: false), limit: min(limit, 5000), at: now)
    }

    /// Retain the in-process lookup used with injected clocks. RPC and CLI
    /// use the throwing path with wall-clock retention and failure reporting.
    public func history(limit: Int = 200) -> [[String: Any]] {
        (try? readHistory(limit: limit, now: nil)) ?? []
    }

    public func log(_ type: String, _ fields: [String: Any], at: Double) {
        guard !type.isEmpty, (1..<10_000_000_000).contains(at) else { return }
        var row = fields; row["t"] = Int(at); row["type"] = type
        guard JSONSerialization.isValidJSONObject(row),
              var line = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              line.count <= Self.lineBytes else { return }
        line.append(10)
        do { try withFileLock(root + "/history.lock", timeout: 1) {
            let fd = open(historyPath, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw HostError("internal", "Usage history unavailable") }
            defer { close(fd) }
            let size = try historySize(fd, appending: true)
            var compact = size > off_t(Self.historyBytes - line.count)
            if size > 0, !compact {
                let first = try historyData(fd, from: 0, count: min(Int(size), Self.lineBytes + 1))
                let last = try historyData(fd, from: size - 1, count: 1)
                let stamp = first.firstIndex(of: 10).flatMap { historyRow(first[..<$0])?.1 }
                compact = last.first != 10 || stamp.map { at - $0 > Self.lifetime } != false
            }
            if !compact {
                try writeAll(line, to: fd) { _ in HostError("internal", "history") }
                return
            }
            // Rename under the same lock as append so another writer never
            // appends to the old inode between our snapshot and replacement.
            var kept = Data()
            for old in try records(fd, size: size, limit: Int.max, at: at, compacting: true) {
                kept.append(try JSONSerialization.data(withJSONObject: old, options: [.sortedKeys]))
                kept.append(10)
            }
            if kept.count + line.count > Self.historyBytes {
                kept = Data(kept.suffix(Self.historyBytes / 2).drop { $0 != 10 }.dropFirst())
            }
            kept.append(line)
            try atomicWrite(kept, to: historyPath)
        }} catch {
            // Recording a display event must never roll back a redemption.
            Logger(subsystem: "sh.kitestring.usage", category: "history").error("Could not append a usage event")
        }
    }
}

public final class GuardEngine {
    public let store: GuardStore
    let client: GuardClient
    let clock: () -> Double
    let sleep: (Double) -> Void
    /// A redemption was confirmed (sessions that wait for the reset may go on).
    public var onRestored: () -> Void = {}
    /// When to look again after a request, counted from it.
    static let checks: [Double] = [2, 10, 30, 60]

    public init(store: GuardStore, client: GuardClient, clock: @escaping () -> Double = { Date().timeIntervalSince1970 },
                sleep: @escaping (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.store = store; self.client = client; self.clock = clock; self.sleep = sleep
    }

    // MARK: reading

    @discardableResult
    public func refresh(details: Bool = true) throws -> GuardSnapshot {
        // Monitors and foreground refreshes can race across processes. Order observations
        // at the source; the short state lock is still free for status and settings reads.
        try store.prepare()
        return try withFileLock(store.root + "/read.lock", timeout: 52) { try readLocked(details: details) }
    }
    private func readLocked(details: Bool) throws -> GuardSnapshot {
        do {
            var next = try client.read(details: details)
            guard next.valid else { throw GuardFailure.failed }
            try store.update { state in
                let old = state.snapshot
                if next.account != nil, next.account == old?.account {
                    // A read without details keeps the ones it had, as long as they can still be right.
                    if !details, next.resets == nil, next.resetCount == old?.resetCount { next.resets = old?.resets }
                    next.label = next.label ?? old?.label
                } else {
                    state.released = nil; state.releasedFor = nil; state.periodAnchors = nil
                }
                var anchors: [String: Double] = [:]
                for window in next.windows { anchors[window.kind] = state.anchor(window, now: clock()) }
                state.periodAnchors = anchors
                let moved = old.map { o in
                    o.account != next.account || o.resetCount != next.resetCount || o.windows.count != next.windows.count
                        || zip(o.windows, next.windows).contains { abs($0.used - $1.used) >= 1 }
                } ?? true
                if moved {
                    state.changedAt = clock()
                    var line: [String: Any] = ["windows": next.windows.map { w -> [String: Any] in ["kind": w.kind, "left": Int(w.left.rounded())] }]
                    if let count = next.resetCount { line["resets"] = count }
                    if let balance = next.balance { line["balance"] = balance }
                    store.log("usage", line, at: clock())
                }
                Self.notices(&state, old: old, next: next, settings: (try? store.settings()) ?? GuardSettings(), now: clock())
                state.snapshot = next
                state.failures = 0; state.error = nil; state.failingSince = nil
            }
            return next
        } catch let failure as GuardFailure {
            try store.update { state in
                let now = clock()
                state.failures = min(state.failures + 1, 1_000_000_000)
                if state.error != failure.word { store.log("error", ["error": failure.word], at: now) }
                state.error = failure.word
                if state.failingSince == nil || (state.failingSince ?? now) > now + 5 { state.failingSince = now; state.announced["error"] = nil }
                let settings = (try? store.settings()) ?? GuardSettings()
                if settings.notifyErrors, now - (state.failingSince ?? now) >= 3600, state.announced["error"] == nil {
                    state.announced["error"] = now
                    let l = HostLanguage.rpc(settings.lang)
                    state.post("error-\(Int(now))", l.pick("Codex 额度读不到了", "Codex usage can't be read", "No se puede leer el uso de Codex"),
                               l.pick("已连续一小时失败，自动重置暂停。请检查 Codex 是否已登录。", "Failing for an hour; automatic resets are paused. Check that Codex is signed in.",
                                      "Falla desde hace una hora; los reinicios automáticos están en pausa. Comprueba la sesión de Codex."), at: now, urgent: true)
                }
            }
            throw failure
        }
    }

    // MARK: redeeming

    /// A detached worker can disappear even while signed out. The worker holds
    /// redeem.lock until it finishes, so only an abandoned attempt can be marked.
    public func markAbandoned() throws {
        guard let record = try store.state().redemption, record.open, record.status != "unconfirmed",
              !(0..<360).contains(clock() - record.requestedAt) else { return }
        try exclusive {
            let latest = try current()
            if latest.id == record.id, latest.open { _ = try unresolved(latest) }
        }
    }

    /// The monitor's step after each read: finish an attempt left open, else redeem if the rules say so.
    public func step() throws {
        let state = try store.state()
        if let open = state.redemption, open.open {
            // One that another process is working on right now holds the lock.
            do {
                try exclusive {
                    let current = try current()
                    guard current.id == open.id, current.open else { return }
                    // An abandoned manual tap is never issued by a monitor, however
                    // fresh the account still looks. Only the owner can check it again.
                    let recent = (0..<360).contains(clock() - current.requestedAt)
                    _ = try settle(resend: current.trigger == "auto" && current.status == "sending" && recent)
                }
            } catch let error as HostError where ["usage_busy", "usage_account"].contains(error.code) {}
            return
        }
        guard let snapshot = state.snapshot, case .redeem = GuardRules.decide(try store.settings(), state, snapshot, now: clock()) else { return }
        do { _ = try redeem(trigger: "auto") } catch let error as HostError where ["usage_busy", "usage_not_needed", "usage_changed", "usage_unconfirmed"].contains(error.code) {}
    }

    private func exclusive<T>(_ body: () throws -> T) throws -> T {
        try store.excludingRedemption(body)
    }

    /// `expected`: what the owner saw when confirming (the account and the number of resets).
    @discardableResult
    public func redeem(trigger: String, expected: (account: String, count: Int)? = nil, request: String? = nil) throws -> GuardRedemption {
        try exclusive {
            try store.state().checkRequest(request, now: clock())
            guard try store.state().redemption?.open != true else { throw HostError("usage_unconfirmed", "The last redemption is not confirmed") }
            // Never from kept data: read now, with the resets.
            let snapshot = try refresh(details: true)
            let now = clock(), state = try store.state()
            guard snapshot.actionable(now) else { throw HostError("usage_unknown", "Invalid usage window") }
            guard let account = snapshot.account, !account.isEmpty else { throw HostError("usage_account", "The account is unknown") }
            guard let count = snapshot.resetCount else { throw HostError("usage_unknown", "The number of resets is unknown") }
            let kind: String
            if trigger == "auto" {
                guard case .redeem(let found) = GuardRules.decide(try store.settings(), state, snapshot, now: now) else {
                    throw HostError("usage_not_needed", "No reset is needed")
                }
                kind = found
            } else {
                guard let expected, expected.account == account, expected.count == count else { throw HostError("usage_changed", "The account or its resets changed") }
                guard count > 0 else { throw HostError("usage_no_resets", "No resets left") }
                if state.cooldown(at: now) != nil { throw HostError("usage_cooldown", "Just reset") }
                guard !snapshot.onlyUnusable(now) else { throw HostError("usage_unknown", "Unknown kind of reset") }
                guard let low = snapshot.lowest, low.left < 100 else { throw HostError("usage_not_needed", "Nothing to reset") }
                kind = low.kind
            }
            let window = snapshot.window(kind), reset = snapshot.pick(now)
            let record = GuardRedemption(id: uuid(), key: GuardRules.key(account: account, reset: reset?.id, resetsAt: window?.resetsAt),
                                         account: account, reset: reset?.id, requestedAt: now, trigger: trigger, kind: kind,
                                         beforeLeft: window?.left ?? 0, beforeCount: count, beforeResetsAt: window?.resetsAt, request: request,
                                         firstExpiry: snapshot.resets?.compactMap(\.expiresAt).filter { $0 > now }.min())
            // On disk (fsync) before anything leaves; a failed write throws here and nothing is sent.
            try store.update { latest in
                try latest.checkRequest(request, now: clock())
                guard latest.snapshot == snapshot, latest.error == nil, snapshot.actionable(clock()) else {
                    throw HostError("usage_changed", "Usage changed during confirmation")
                }
                if trigger == "auto" {
                    guard case .redeem(kind) = GuardRules.decide(try store.settings(), latest, snapshot, now: clock()) else {
                        throw HostError("usage_not_needed", "No reset is needed")
                    }
                }
                // A second attempt may still fail in the same period.
                // Keep the identity and receipts of a partial delivery in
                // that case. Delivery pauses until the outcome is known.
                if let prior = latest.redemption, prior.status == "refused" {
                    let same = trigger == "auto" && account == prior.account && kind == prior.kind
                        && abs((record.beforeResetsAt ?? 0) - (prior.beforeResetsAt ?? 0)) <= 3600
                    if !same { latest.endRefusal() }
                }
                latest.redemption = record
            }
            store.log("redeem", ["id": record.id, "event": "requested", "trigger": trigger, "left": Int(record.beforeLeft.rounded()), "resets": count], at: now)
            return try send(record)
        }
    }

    private func send(_ record: GuardRedemption, retry: Bool = false) throws -> GuardRedemption {
        do {
            let outcome = try client.consume(key: record.key, reset: record.reset)
            switch outcome {
            case "reset", "alreadyRedeemed":
                try mark { $0.status = "verifying"; $0.outcome = outcome }
                return try verify(accepted: true)
            case "nothingToReset", "noCredit":
                if retry { return try unresolved(record) }
                return try finish("refused", outcome: outcome, retryIn: 900)
            default:
                try mark { $0.outcome = "unknown" }
                return try verify(accepted: false)
            }
        } catch GuardFailure.refused {
            if retry { return try unresolved(record) }
            return try finish("refused", outcome: "refused", retryIn: 1800)
        } catch GuardFailure.unsupported {
            if retry { return try unresolved(record) }
            return try finish("refused", outcome: "unsupported_cli", retryIn: 3500)
        } catch let failure as GuardFailure {
            try mark { $0.error = failure.word }
            return try verify(accepted: false)
        }
    }

    private func mark(_ body: (inout GuardRedemption) -> Void) throws {
        try store.update { state in
            guard var record = state.redemption else { return }
            body(&record); state.redemption = record
        }
    }
    private func current() throws -> GuardRedemption {
        guard let record = try store.state().redemption else { throw HostError("internal", "No redemption") }
        return record
    }

    /// Clearly more left than before, or a new period with more left.
    static func restored(_ record: GuardRedemption, _ window: GuardWindow) -> Bool {
        window.left >= record.beforeLeft + 10
            || (window.left > record.beforeLeft && (window.resetsAt ?? 0) - (record.beforeResetsAt ?? 0) > 3600)
    }
    private enum Finding { case restored, untouched, unclear }
    private func compare(_ record: GuardRedemption, _ now: GuardSnapshot) -> Finding {
        guard now.account == record.account, let window = now.window(record.kind) else { return .unclear }
        let up = Self.restored(record, window)
        guard let count = now.resetCount else { return .unclear }
        if count < record.beforeCount {
            // A reset may have expired while the allowance returned on its own.
            // Without a positive reply require both observations before either deadline.
            let observed = clock()
            guard let end = record.beforeResetsAt, observed >= record.requestedAt, observed < end,
                  observed < (record.firstExpiry ?? .infinity), count == record.beforeCount - 1 else { return .unclear }
            if let id = record.reset, now.resets?.contains(where: { $0.id == id && $0.status == "available" }) != false { return .unclear }
            return up ? .restored : .unclear
        }
        return .untouched
    }

    /// Looks 2, 10, 30 and 60 s after the request. Without the service's word, only a restored
    /// allowance together with one reset fewer counts as done.
    private func verify(accepted: Bool) throws -> GuardRedemption {
        let start = clock()
        for wait in Self.checks {
            let left = wait - max(0, clock() - start)
            if left > 0 { sleep(left) }
            let snapshot: GuardSnapshot
            do { snapshot = try refresh(details: true) }
            catch is GuardFailure { continue }
            catch {
                // The service may already have consumed this key. Retain an
                // unresolved receipt before reporting the storage failure.
                _ = try unresolved(current())
                throw error
            }
            guard snapshot.actionable(clock()) else { continue }
            let record = try current()
            if compare(record, snapshot) == .restored { return try confirm(snapshot) }
            // The service said yes and the allowance is back; the number of resets may lag behind.
            if accepted, snapshot.account == record.account, let window = snapshot.window(record.kind),
               Self.restored(record, window) { return try confirm(snapshot) }
        }
        return try unresolved(current())
    }

    private func unresolved(_ previous: GuardRedemption) throws -> GuardRedemption {
        guard previous.status != "unconfirmed" else { return previous }
        let settings = try store.settings()
        let record = try store.update { state -> GuardRedemption in
            guard var record = state.redemption, record.id == previous.id else { throw HostError("usage_changed", "Usage changed") }
            record.status = "unconfirmed"
            record.reportedUnconfirmed = true
            state.endRefusal()
            state.redemption = record
            state.recordOutcome(record)
            if previous.reportedUnconfirmed != true {
                let item = GuardState.unconfirmedNotice(record, settings, at: clock())
                if settings.notifyErrors { state.appendNotice(item) }
                else { state.mutedUnconfirmed = item }
            }
            return record
        }
        if previous.reportedUnconfirmed != true {
            store.log("redeem", ["id": record.id, "event": "unconfirmed", "error": record.error ?? record.outcome ?? "unknown"], at: clock())
        }
        return record
    }

    private func confirm(_ snapshot: GuardSnapshot) throws -> GuardRedemption {
        let settings = try store.settings(), now = clock()
        let record: GuardRedemption = try store.update { state in
            guard var record = state.redemption else { throw HostError("internal", "No redemption") }
            record.status = "confirmed"; record.settledAt = now; record.error = nil
            record.afterLeft = snapshot.window(record.kind)?.left; record.afterCount = snapshot.resetCount
            state.redemption = record
            state.recordOutcome(record)
            state.cooldownUntil = now + Double(settings.cooldown) * 60
            state.retirePending(record.id)
            state.retireExpired(snapshot, now: now, consumed: record.reset)
            state.endRefusal()
            for window in snapshot.windows where window.left >= Double(settings.warn) {
                state.clearWarning("low-" + window.kind)
                state.clearWarning("empty-" + window.kind)
                for prefix in ["low-", "empty-", "incomplete-"] {
                    state.announced[prefix + window.kind] = nil
                    state.announced["observed-" + prefix + window.kind] = nil
                }
            }
            if let low = snapshot.lowest, low.left >= Double(settings.warn) {
                state.announced["credits"] = nil; state.announced["observed-credits"] = nil
            }
            if settings.notifyReset {
                let l = HostLanguage.rpc(settings.lang), before = Int(record.beforeLeft.rounded()), after = Int((record.afterLeft ?? 0).rounded())
                let last = record.afterCount == 0
                let title = last ? l.pick("Codex 最后一次 Reset 已使用", "Last Codex reset used", "Último reinicio de Codex usado")
                    : record.trigger == "auto" ? l.pick("Codex 已自动重置", "Codex reset automatically", "Codex se reinició automáticamente")
                    : l.pick("Codex 已重置", "Codex reset", "Codex reiniciado")
                var body = l.pick("额度从 \(before)% 恢复到 \(after)%。", "Back from \(before)% to \(after)%.", "De \(before)% a \(after)%.")
                if last { body += l.pick("用完后可能开始使用 Credits。", " After this, usage credits may be spent.", " Después podrían gastarse créditos.") }
                else if let count = record.afterCount { body += l.pick("还剩 \(count) 次 Reset。", " Resets left: \(count).", " Reinicios restantes: \(count).") }
                state.post("reset-" + record.id, title, body, at: now, urgent: false, done: true)
            }
            return record
        }
        store.log("redeem", ["id": record.id, "event": "confirmed", "trigger": record.trigger, "before": Int(record.beforeLeft.rounded()),
                             "after": Int((record.afterLeft ?? 0).rounded()), "resets": record.afterCount ?? -1], at: now)
        onRestored()
        return record
    }

    private func finish(_ status: String, outcome: String, retryIn: Double) throws -> GuardRedemption {
        let now = clock(), settings = try store.settings()
        let record: GuardRedemption = try store.update { state in
            guard var record = state.redemption else { throw HostError("internal", "No redemption") }
            record.status = status; record.outcome = outcome; record.settledAt = now
            state.redemption = record; state.retryAfter = now + retryIn
            state.retirePending(record.id)
            state.recordOutcome(record)
            // Told once per period: the same refusal comes back at each retry.
            let period = record.beforeResetsAt ?? 0
            guard status == "refused", settings.notifyErrors, settings.auto, record.trigger == "auto",
                  state.warningAccount == record.account else {
                state.endRefusal()
                return record
            }
            let end = record.reset.flatMap { id in state.snapshot?.resets?.first { $0.id == id }?.expiresAt }
            let deadline = [record.beforeResetsAt, end].compactMap { $0 }.min()
            let l = HostLanguage.rpc(settings.lang)
            let title = l.pick("Codex 没能自动重置", "Codex was not reset", "Codex no se reinició")
            let left = Int(record.beforeLeft.rounded())
            let body = l.pick("申请时剩余额度 \(left)%，本次没有使用 Reset。", "\(left)% left at the time of the request. No reset was used.",
                              "Quedaba un \(left)% al solicitarlo. No se usó ningún reinicio.")
            if let i = state.outbox.firstIndex(where: { $0.id.hasPrefix("refused-") }) {
                if state.outbox[i].delivered.isEmpty {
                    state.endRefusal()
                } else {
                    state.outbox[i].title = title
                    state.outbox[i].body = body
                    state.outbox[i].validUntil = deadline
                    return record
                }
            }
            if abs((state.announced["refused"] ?? 0) - period) > 3600 {
                state.announced["refused"] = period
                state.post("refused-" + record.id, title, body, at: now, urgent: true, validUntil: deadline)
            }
            return record
        }
        store.log("redeem", ["id": record.id, "event": status, "outcome": outcome], at: now)
        do { try refresh(details: true) } catch is GuardFailure {}
        return record
    }

    /// After a crash, a lost answer or the owner's 「重新核对」. The request goes out again only with
    /// its own key, and only while the allowance is still the one it was meant for.
    @discardableResult
    func settle(resend: Bool, request: String? = nil) throws -> GuardRedemption {
        let record = try current()
        guard record.open else { return record }
        let snapshot = try refresh(details: true)
        guard snapshot.account == record.account else { throw HostError("usage_account", "Another account is signed in") }
        guard snapshot.actionable(clock()) else { return try unresolved(record) }
        // A positive reply stays positive even if verification timed out. Only observe it.
        let accepted = record.status == "verifying" || record.outcome == "reset" || record.outcome == "alreadyRedeemed"
        if accepted, let w = snapshot.window(record.kind), Self.restored(record, w) { return try confirm(snapshot) }
        if accepted { return record.status == "unconfirmed" ? record : try verify(accepted: true) }
        switch compare(record, snapshot) {
        case .restored: return try confirm(snapshot)
        case .unclear:
            return record.status == "unconfirmed" ? record : try verify(accepted: false)
        case .untouched:
            let now = clock()
            guard let window = snapshot.window(record.kind), let end = window.resetsAt, let previous = record.beforeResetsAt,
                  snapshot.resetCount == record.beforeCount else { return try unresolved(record) }
            if now >= previous, end > now, end > previous + 60, window.left > record.beforeLeft + 2 {
                if let id = record.reset, snapshot.resets?.contains(where: { $0.id == id && $0.usable(now) }) != true {
                    return try unresolved(record)
                }
                return try finish("not_used", outcome: "recovered", retryIn: 0)
            }
            guard resend, snapshot.actionable(now), end > now, previous > now, abs(end - previous) <= 60, window.left <= record.beforeLeft + 2,
                  record.beforeCount > 0, now >= record.requestedAt, now - snapshot.at <= GuardRules.freshFor,
                  snapshot.at - now < 5 else { return try unresolved(record) }
            if let id = record.reset {
                guard snapshot.resets?.contains(where: { $0.id == id && $0.usable(now) }) == true else { return try unresolved(record) }
            } else if snapshot.onlyUnusable(now) { return try unresolved(record) }
            let latest = try store.state()
            try latest.checkRequest(request, now: clock(), target: record.id)
            guard latest.snapshot == snapshot, latest.error == nil else { return try unresolved(record) }
            if record.trigger == "auto" {
                var deciding = latest
                deciding.redemption = nil // the only attempt in question is our own, under redeem.lock
                guard case .redeem(let kind) = GuardRules.decide(try store.settings(), deciding, snapshot, now: clock()),
                      kind == record.kind else { return try unresolved(record) }
            }
            return try send(record, retry: true)
        }
    }
    public func revalidate(request: String? = nil) throws -> GuardRedemption {
        try exclusive {
            let state = try store.state()
            try state.checkRequest(request, now: clock(), target: state.redemption?.id)
            return try settle(resend: true, request: request)
        }
    }

    /// The owner looked at the account and closes the open attempt. Automatic redemption goes off:
    /// it is theirs to turn on again.
    public func dismiss(expected: String? = nil) throws {
        try exclusive {
            guard let pending = try store.state().redemption, pending.open, expected == nil || expected == pending.id else {
                if expected == nil { return }
                throw HostError("usage_changed", "This redemption has ended")
            }
            // If interrupted between writes the attempt remains open and automatic work is off.
            try store.configuring {
                try store.updateSettings { $0.auto = false; $0.account = nil }
                try store.update { state in
                    guard var record = state.redemption, record.open, record.id == pending.id else { throw HostError("usage_changed", "This redemption has ended") }
                    record.status = "dismissed"; record.settledAt = clock(); state.redemption = record
                    state.recordOutcome(record)
                    state.endRefusal()
                    state.cooldownUntil = clock() + 600
                    state.retirePending(record.id)
                }
            }
        }
    }

    // MARK: what the owner is told

    static func notices(_ state: inout GuardState, old: GuardSnapshot?, next: GuardSnapshot, settings s: GuardSettings, now: Double) {
        guard s.monitor else { return }
        let l = HostLanguage.rpc(s.lang)
        // A missing end must not erase a known, still-live period. When
        // the first reading lacks an end, remember when it was observed.
        // An actual recovery or one full window ends that uncertainty.
        func first(_ name: String, _ window: GuardWindow) -> Bool {
            let missing = "observed-" + name
            let end = window.resetsAt.flatMap { $0 > now ? $0 : nil }
            let duration = Double(min(525_600, window.minutes ?? 1_440)) * 60
            if let told = state.announced[name], told > now || (end != nil && told >= now - 60),
               end == nil || abs(told - (end ?? told)) < min(3600, duration / 2) { return false }
            if let at = state.announced[missing], (-5..<duration).contains(now - at),
               end.map({ $0 - duration <= at + 60 }) ?? true {
                if let end { state.announced[name] = end; state.announced[missing] = nil }
                return false
            }
            state.announced[name] = end
            state.announced[missing] = end == nil ? now : nil
            return true
        }
        func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
        state.announced["error"] = nil
        state.outbox.removeAll { $0.id.hasPrefix("error-") }
        // A balance from a different account is not evidence about the
        // current one. Keep receipts and any unresolved spending record.
        let prior = state.warningAccount ?? old?.account
        state.warningAccount = next.account ?? prior
        if let prior, let account = next.account, prior != account {
            let prefixes = ["empty-", "pending-", "low-", "incomplete-", "credits-", "expiry-", "refused-"]
            state.outbox.removeAll { notice in prefixes.contains { notice.id.hasPrefix($0) } }
            state.announced = state.announced.filter { key, _ in
                let plain = key.hasPrefix("observed-") ? String(key.dropFirst(9)) : key
                return plain != "credits" && plain != "refused" && !prefixes.contains { plain.hasPrefix($0) }
            }
        }
        if !s.auto || next.account != nil {
            let keep = s.auto && next.account != s.account ? next.account.map { "account-" + $0 } : nil
            state.clearAccountWarnings(except: keep)
        }
        state.retireExpired(next, now: now)
        // An ended window cannot speak for another period or silence
        // current windows and independent expiry notices.
        let current = next.windows.filter { ($0.resetsAt ?? .infinity) > now }
        let lowest = current.min { $0.left < $1.left }
        for w in current where w.left >= Double(s.warn) {
            for prefix in ["empty-", "low-", "incomplete-", "pending-"] { state.announced["observed-" + prefix + w.kind] = nil }
        }
        if current.count == next.windows.count, let low = lowest, low.left >= Double(s.warn) { state.announced["observed-credits"] = nil }
        let complete = next.complete(now) && next.actionable(now)
        let pending = state.redemption.flatMap { $0.unconfirmed(at: now) ? $0 : nil }
        let working = state.redemption?.open == true && pending == nil
        func empty(_ w: GuardWindow) -> Bool { w.left <= 0 || (next.reached && w == next.lowest) }
        // Quiet hours or an offline phone can hold warnings for hours.
        // Withdraw only the affected window. A pause never delivered to
        // anyone may be announced if its condition returns in this period.
        for (kind, readings) in Dictionary(grouping: current, by: \.kind) where readings.count == 1 {
            let window = readings[0]
            if empty(window) || window.left >= Double(s.warn) { state.clearWarning("low-" + kind) }
            if !empty(window) {
                state.clearWarning("empty-" + kind)
                state.clearWarning("pending-" + kind, pendingKind: kind)
            }
        }
        if current.count == next.windows.count, !current.isEmpty, !current.contains(where: empty) {
            state.clearWarning("credits")
        }
        // A near-expiry request can fail even with 40% left. The
        // threshold alone proves neither recovery nor a new period.
        if !s.auto || !s.notifyErrors {
            state.endRefusal()
        } else if let record = state.redemption, record.status == "refused", record.account == next.account {
            let readings = current.filter { $0.kind == record.kind }
            if readings.count == 1 && restored(record, readings[0]) { state.endRefusal() }
        }
        let pause = lowest.flatMap { low in
            s.auto && !complete && state.redemption?.open != true && s.notifyErrors
                && (!empty(low) || !s.notifyEmpty) && low.left <= Double(s.threshold) ? low : nil
        }
        state.clearPauses(except: pause?.kind, previous: old?.lowest?.kind)
        if s.auto, let bound = s.account, let account = next.account, account != bound {
            if s.notifyErrors, state.announced["account-" + account] == nil {
                state.announced["account-" + account] = now
                state.post("account-\(account)-\(Int(now))", l.pick("Codex 换了账号", "Codex uses another account", "Codex usa otra cuenta"),
                           l.pick("自动重置已暂停。要用于新账号，请在额度管理里重新打开。", "Automatic resets are paused. Turn them on again to use this account.",
                                  "Los reinicios automáticos están en pausa. Actívalos de nuevo para esta cuenta."), at: now, urgent: true)
            }
            return
        }
        if let low = pause, first("incomplete-" + low.kind, low) {
            state.post("incomplete-\(low.kind)-\(Int(now))", l.pick("Codex 自动重置暂停", "Automatic resets paused", "Reinicios automáticos en pausa"),
                       l.pick("额度信息不完整，请刷新后核对。", "Usage is incomplete. Refresh to check.",
                              "Los datos de uso están incompletos. Actualiza para comprobarlos."), at: now, urgent: true, validUntil: low.resetsAt)
        }
        // A threshold alone cannot promise a reset. Cooldown, a close natural
        // reset or incomplete data can all stop it. Suppress "empty" only
        // while a reset is actually under way or can be requested now.
        var observed = state
        observed.error = nil
        let resetting: Bool
        let decision = GuardRules.decide(s, observed, next, now: now)
        if case .redeem = decision { resetting = true }
        else { resetting = working }
        // The 5-hour window comes and goes all day: only its end is worth a message.
        for window in current where window.left < Double(s.warn) {
            let period = window.resetsAt.flatMap { $0 > now ? $0 : nil } ?? now, count = next.resetCount
            if empty(window) {
                guard !resetting, s.notifyEmpty else { continue }
                if let pending {
                    guard first("pending-" + window.kind, window) else { continue }
                    state.post("pending-\(pending.id)-\(window.kind)-\(Int(period))",
                               l.pick("Codex 套餐额度已用完", "Codex allowance used up", "Límite de Codex agotado"),
                               l.pick("上次重置结果待确认，请先重新核对。", "The last reset is unconfirmed. Check its status first.",
                                      "El último reinicio no está confirmado. Comprueba primero su estado."), at: now, urgent: true, validUntil: window.resetsAt)
                    continue
                }
                guard first("empty-" + window.kind, window) else { continue }
                guard complete else {
                    state.post("empty-\(window.kind)-\(Int(period))", l.pick("Codex 套餐额度已用完", "Codex allowance used up", "Límite de Codex agotado"),
                               l.pick("Reset 状态不明，请刷新额度后核对。", "Reset availability is unclear. Refresh usage to check.",
                                      "No se pudo confirmar si quedan reinicios. Actualiza el uso para comprobarlo."), at: now, urgent: true, validUntil: window.resetsAt)
                    continue
                }
                let credits = next.unlimitedCredits == true || next.hasCredits == true
                if let count, count > 0, state.cooldown(at: now) != nil {
                    state.post("empty-\(window.kind)-\(Int(period))", l.pick("Codex 套餐额度已用完", "Codex allowance used up", "Límite de Codex agotado"),
                               l.pick("当前处于冷却期，请稍后核对额度。", "Resets are on cooldown. Check usage again later.",
                                      "Los reinicios están en espera. Vuelve a comprobar el uso más tarde."), at: now, urgent: true, validUntil: window.resetsAt)
                    continue
                }
                if let count, count > 0 {
                    state.post("empty-\(window.kind)-\(Int(period))", l.pick("Codex 套餐额度已用完", "Codex allowance used up", "Límite de Codex agotado"),
                               decision == .wait("resets_soon")
                                   ? l.pick("已接近自然恢复时间，暂不自动重置。", "The allowance renews soon. No automatic reset for now.",
                                            "El límite se renovará pronto. Por ahora no se reiniciará automáticamente.")
                                   : l.pick("还有 \(count) 次 Reset 没用。请查看额度。", "\(count) unused resets. Check usage.",
                                            "Quedan \(count) reinicios sin usar. Consulta el uso."), at: now, urgent: true, validUntil: window.resetsAt)
                    continue
                }
                state.post("empty-\(window.kind)-\(Int(period))", l.pick("Codex 套餐额度已用完", "Codex allowance used up", "Límite de Codex agotado"),
                           credits ? l.pick("没有 Reset 了，后续请求可能使用 Credits。", "No resets left; further requests may use credits.", "No quedan reinicios; se podrían usar créditos.")
                                   : l.pick("没有 Reset 了，等额度自然恢复。", "No resets left; wait for the allowance to come back.", "No quedan reinicios; espera a que se restablezca."), at: now, urgent: credits, validUntil: window.resetsAt)
            } else if !working, window.kind != "session", s.notifyLow,
                      pending != nil || complete || !s.auto || !s.notifyErrors || window.left > Double(s.threshold), first("low-" + window.kind, window) {
                // A quiet-hours notice can be delivered much later. Keep
                // transient account and automation state out of its text.
                let body = l.pick("还剩 \(percent(window.left))。", "\(percent(window.left)) left.", "Queda \(percent(window.left)).")
                state.post("low-\(window.kind)-\(Int(period))", l.pick("Codex 额度快用完了", "Codex allowance is low", "Queda poco límite de Codex"), body, at: now, urgent: false, validUntil: window.resetsAt)
            }
        }
        // Credits are certain only when the balance fell while the allowance was used up.
        if s.notifyEmpty, let old, old.account != nil, old.account == next.account, let low = lowest, low.left <= 0, (old.window(low.kind)?.left ?? 1) <= 0,
           let was = old.balance.flatMap(Double.init), let left = next.balance.flatMap(Double.init), left < was, first("credits", low) {
            state.post("credits-\(Int(now))", l.pick("Codex 正在使用 Credits", "Codex is using credits", "Codex está usando créditos"),
                       l.pick("套餐额度已用完，Credits 余额在减少。", "The allowance is used up and the credit balance is falling.", "El límite se agotó y el saldo de créditos baja."), at: now, urgent: true, validUntil: low.resetsAt)
        }
        if s.notifyExpiry, !working, next.account?.isEmpty == false, (next.resetCount ?? 0) > 0, let reset = next.pick(now), let end = reset.expiresAt, let stage = [2.0, 24, 48].first(where: { end - now <= $0 * 3600 }) {
            let name = "expiry-" + GuardSnapshot.hash(reset.id)
            if state.announced[name].map({ stage < $0 }) ?? true {
                state.announced[name] = stage
                // Stable in quiet hours, including a phone in a different time zone.
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd HH:mm Z"
                let date = formatter.string(from: Date(timeIntervalSince1970: end))
                state.outbox.removeAll { $0.id.hasPrefix(name + "-") }
                state.post("\(name)-\(Int(stage))", l.pick("有一次 Codex Reset 快过期了", "A Codex reset is about to expire", "Un reinicio de Codex está por caducar"),
                           l.pick("将于 \(date) 过期。请查看额度。", "Expires on \(date). Check usage.",
                                  "Caduca el \(date). Consulta el uso."), at: now, urgent: stage == 2, validUntil: end)
            }
        }
        if state.announced.count > 60 { state.announced = state.announced.filter { $0.value > now - 90 * 86_400 || $0.value <= 48 } }
    }

    /// Claude Code has no resets to redeem: low, used up, and back again.
    public static func claudeNotices(_ state: inout GuardState, _ engine: UsageEngine, settings s: GuardSettings, now: Double) {
        let kinds = ["session", "weekly"]
        // A missing reading must not renew an earlier claim. Retain partial
        // delivery receipts for a later, independent confirmation.
        for i in state.outbox.indices where state.outbox[i].id.hasPrefix("claude-") {
            state.outbox[i].verifiedAt = nil
        }
        if !s.monitor || !s.notifyClaude || engine.status == "signed_out" || engine.status == "not_installed" {
            state.clearClaude()
            return
        }
        guard engine.status == "ok", !engine.stale, let read = engine.fetchedAt,
              (0...10_000_000_000).contains(now), (0...10_000_000_000).contains(read),
              (-5...600).contains(now - read) else { return }
        let windows = engine.windows.filter { kinds.contains($0.kind) }
        guard !windows.isEmpty, Set(windows.map(\.kind)).count == windows.count,
              windows.allSatisfy({ w in
                  (0...100).contains(w.usedPercent) &&
                  w.resetsAt.map { Double($0) > now && Double($0) < now + 8 * 86_400 } != false
              }) else { return }
        let l = HostLanguage.rpc(s.lang)
        let credits = engine.credits?.enabled == true
        // The "available again" message refers to the account as a whole.
        // Never announce it while a known exhausted window is absent.
        let available = windows.allSatisfy { $0.usedPercent < 99.5 } && kinds.allSatisfy { kind in
            windows.contains { $0.kind == kind } || state.announced["claude-\(kind)-empty"] == nil
        }
        let exhausted = windows.contains { $0.usedPercent >= 99.5 }
        if exhausted { state.outbox.removeAll { $0.claudeRecovery } }
        var recovery: String?
        for w in windows {
            let name = "claude-" + w.kind, left = 100 - w.usedPercent
            let end = w.resetsAt.map(Double.init)
            let duration: Double = w.kind == "weekly" ? 604_800 : 18_000
            func same(_ stamp: Double) -> Bool {
                // Legacy zero meant that the period end was unknown.
                guard stamp > 0 else { return false }
                return end.map { abs(stamp - $0) < 3600 } ?? (stamp > now)
            }
            func reconcile(_ condition: Bool, _ kind: String, title: String, body: String, urgent: Bool = false) {
                let key = name + "-" + kind
                let unknown = key + "-observed"
                let old = state.announced[key]
                let unbounded = state.announced[unknown].map {
                    (-5..<duration).contains(now - $0) && (end ?? now) - duration <= $0 + 60
                } == true
                let matching = unbounded || old.map(same) == true
                if !condition || !matching {
                    let queued = state.outbox.filter { $0.id.hasPrefix(key + "-") }
                    if queued.contains(where: { $0.delivered.isEmpty }) {
                        state.announced[key] = nil; state.announced[unknown] = nil
                    }
                    state.outbox.removeAll { $0.id.hasPrefix(key + "-") }
                }
                guard condition else { return }
                if matching {
                    if unbounded, let end { state.announced[key] = end; state.announced[unknown] = nil }
                    guard let i = state.outbox.firstIndex(where: { $0.id.hasPrefix(key + "-") }) else { return }
                    state.outbox[i].verifiedAt = read
                    state.outbox[i].title = title; state.outbox[i].body = body; state.outbox[i].urgent = urgent
                    if let end { state.outbox[i].validUntil = end }
                    return
                }
                let period = end ?? (now + duration)
                state.announced[key] = period
                state.announced[unknown] = end == nil ? now : nil
                state.post("\(key)-\(Int(period))", title, body, at: now, urgent: urgent,
                           validUntil: period, verifiedAt: read)
            }
            let empty = name + "-empty"
            if available, left >= 50, state.announced[empty] != nil {
                recovery = name
                state.announced[empty] = nil
                state.announced[empty + "-observed"] = nil
            }
            reconcile(left <= 0.5, "empty",
                      title: l.pick("Claude Code 额度已用完", "Claude Code limit reached", "Límite de Claude Code agotado"),
                      body: credits ? l.pick("后续请求可能按 Credits 计费。", "Further requests may be billed to usage credits.", "Las próximas solicitudes podrían cobrarse como créditos.")
                                    : l.pick("恢复后会告诉你。", "You will be told when it is back.", "Te avisaremos cuando vuelva."), urgent: credits)
            reconcile(w.kind == "weekly" && left > 0.5 && left < Double(s.warn), "low",
                      title: l.pick("Claude Code 额度快用完了", "Claude Code limit is low", "Queda poco límite de Claude Code"),
                      body: l.pick("本周还剩 \(Int(left.rounded()))%。", "\(Int(left.rounded()))% of the week left.", "Queda \(Int(left.rounded()))% de la semana."))
        }
        // A recovery describes availability, not a particular quota period.
        // Quiet hours may span multiple session windows. Keep the receipt
        // and its original one-day lifetime, renewing only the live evidence.
        guard available else { return }
        if var queued = state.outbox.first(where: { $0.claudeRecovery }) {
            let all = state.outbox.filter { $0.claudeRecovery }
            state.outbox.removeAll { $0.claudeRecovery }
            queued.delivered = Array(Set(all.flatMap(\.delivered))).sorted()
            queued.validUntil = nil
            if windows.contains(where: { queued.id.hasPrefix("claude-" + $0.kind + "-") }) {
                queued.verifiedAt = read
            }
            state.outbox.append(queued)
        } else if let recovery {
            state.post("\(recovery)-back-\(Int(now))",
                       l.pick("Claude Code 额度已恢复", "Claude Code is available again", "Claude Code vuelve a estar disponible"),
                       l.pick("可以继续工作了。", "You can go on.", "Puedes continuar."), at: now, urgent: false, done: true, verifiedAt: read)
        }
    }
}

extension GuardState {
    static func unconfirmedNotice(_ record: GuardRedemption, _ settings: GuardSettings, at: Double) -> GuardNotice {
        let l = HostLanguage.rpc(settings.lang)
        return GuardNotice(id: "unconfirmed-" + record.id, at: at,
            title: l.pick("Codex 重置结果待确认", "Codex reset not confirmed", "Reinicio de Codex sin confirmar"),
            body: l.pick("自动重置已暂停，不会再用掉第二次。请打开额度管理，点「重新核对」。",
                         "Automatic resets are paused, so no second one is used. Open usage management and check again.",
                         "Los reinicios automáticos están en pausa. Abre la gestión de uso y vuelve a comprobar."),
            urgent: true, done: false)
    }

    mutating func honor(_ settings: GuardSettings) {
        // Rechecking the same spend can pass through verifying. Preserve
        // its partial receipts throughout, but never requeue a warning
        // until the result really is unconfirmed again.
        if let record = redemption, record.open {
            let key = "unconfirmed-" + record.id
            if mutedUnconfirmed?.id != key { mutedUnconfirmed = nil }
            if !settings.notifyErrors || record.status != "unconfirmed", let queued = outbox.first(where: { $0.id == key }) {
                mutedUnconfirmed = queued
                outbox.removeAll { $0.id == key }
            } else if settings.notifyErrors, record.status == "unconfirmed", let pending = mutedUnconfirmed {
                let now = Date().timeIntervalSince1970
                let at = pending.current(at: now) ? pending.at : now
                var item = Self.unconfirmedNotice(record, settings, at: at)
                item.delivered = pending.delivered
                appendNotice(item)
                mutedUnconfirmed = nil
            }
        } else { mutedUnconfirmed = nil }
        outbox.removeAll { !settings.permitsNotice($0.id) }
        announced = announced.filter { settings.permitsNotice($0.key) }
    }

    mutating func clearClaude() {
        outbox.removeAll { $0.id.hasPrefix("claude-") }
        announced = announced.filter { !$0.key.hasPrefix("claude-") }
    }

    mutating func endRefusal() {
        outbox.removeAll { $0.id.hasPrefix("refused-") }
        announced["refused"] = nil
    }

    mutating func retirePending(_ id: String) {
        if mutedUnconfirmed?.id == "unconfirmed-" + id { mutedUnconfirmed = nil }
        outbox.removeAll { $0.id == "unconfirmed-" + id || $0.id.hasPrefix("pending-" + id + "-") }
        announced = announced.filter { !$0.key.hasPrefix("pending-") && !$0.key.hasPrefix("observed-pending-") }
    }

    mutating func retireExpired(_ snapshot: GuardSnapshot, now: Double, consumed: String? = nil) {
        let details = snapshot.resets ?? []
        let full = snapshot.resetCount.map { n in n == 0 || details.filter { $0.status == "available" }.count >= n } == true
        let spent = consumed.map { "expiry-" + GuardSnapshot.hash($0) + "-" }
        var rearm: [String] = []
        outbox.removeAll { warning in
            guard warning.id.hasPrefix("expiry-") else { return false }
            if (warning.validUntil ?? .infinity) <= now || spent.map({ warning.id.hasPrefix($0) }) == true { return true }
            let item = details.first { warning.id.hasPrefix("expiry-" + GuardSnapshot.hash($0.id) + "-") }
            // A partial details list or a missing count cannot prove use.
            let withdraw = snapshot.resetCount == 0 || (item.map { !$0.usable(now) || $0.expiresAt == nil } ?? full)
            if withdraw, warning.delivered.isEmpty, let dash = warning.id.lastIndex(of: "-") {
                rearm.append(String(warning.id[..<dash]))
            }
            return withdraw
        }
        for name in rearm { announced[name] = nil }
    }

    mutating func clearWarning(_ name: String, pendingKind: String? = nil) {
        let prefix = name + "-"
        let queued = outbox.filter { notice in
            guard let pendingKind else { return notice.id.hasPrefix(prefix) }
            // pending-<UUID>-<kind>-<period>. The UUID itself contains dashes.
            return notice.id.hasPrefix("pending-") && notice.id.split(separator: "-").dropLast().last.map(String.init) == pendingKind
        }
        guard !queued.isEmpty else { return }
        let ids = Set(queued.map(\.id))
        outbox.removeAll { ids.contains($0.id) }
        if queued.allSatisfy({ $0.delivered.isEmpty }) {
            announced[name] = nil
            announced["observed-" + name] = nil
        }
    }

    mutating func clearPauses(except kind: String?, previous: String?) {
        // Earlier helpers queued incomplete-<timestamp>. Keep the original
        // ID (including any partial delivery receipt) while still paused.
        for notice in outbox where notice.id.hasPrefix("incomplete-") {
            let parts = notice.id.split(separator: "-")
            let source = parts.count == 3 ? String(parts[1]) : previous ?? kind
            if let kind, kind == source { continue }
            outbox.removeAll { $0.id == notice.id }
            if let source, notice.delivered.isEmpty {
                announced["incomplete-" + source] = nil
                announced["observed-incomplete-" + source] = nil
            }
        }
    }

    mutating func clearAccountWarnings(except name: String?) {
        let names = Set(outbox.compactMap { notice -> String? in
            guard notice.id.hasPrefix("account-"), let dash = notice.id.lastIndex(of: "-") else { return nil }
            return String(notice.id[..<dash])
        })
        for key in names where key != name { clearWarning(key) }
    }

    mutating func post(_ id: String, _ title: String, _ body: String, at: Double, urgent: Bool, done: Bool = false, validUntil: Double? = nil, verifiedAt: Double? = nil) {
        appendNotice(GuardNotice(id: id, at: at, title: title, body: body, urgent: urgent, done: done, validUntil: validUntil, verifiedAt: verifiedAt))
    }

    mutating func appendNotice(_ item: GuardNotice) {
        guard !outbox.contains(where: { $0.id == item.id }) else { return }
        outbox.append(item)
        if outbox.count > 40 { outbox.removeFirst(outbox.count - 40) }
    }
}
