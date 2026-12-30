import Foundation
import Darwin
import VibeHostCore

// `account_usage` (helper 0.16.8, build 81): the weekly and 5-hour limits of the Mac's Claude Code
// and Codex accounts. Here: the hello flag, the readers on the replies recorded from Claude Code
// 2.1.329 and codex-cli 0.171.0 (identifiers replaced), and an RPC with neither CLI installed.
// The probe itself (fake CLIs and tmux, cache, single flight, kills, stale answers, no leaks) is
// mac/tests/account_usage.py.

private func object(_ text: String) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw Failure("无效 JSON") }
    return value
}

@MainActor func accountUsageTests() {
    test("build 81 account_usage：hello 带 account_usage") {
        let f = try Fixture()
        let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
        try require(features.contains("account_usage") && AccountUsage.feature == "account_usage", "hello.features 缺 account_usage")
        try require(features.contains("app_update") && features.contains("git_root_check"), "旧的功能标记不能少")
    }

    test("build 81 account_usage：Claude get_usage 的 limits[]、旧键、退出登录与旧版 CLI") {
        // Signed in (Max), as recorded: weekly_all, a model-scoped weekly, ISO times with microseconds.
        let reply = try object(#"""
        {"type":"control_response","response":{"subtype":"success","request_id":"kitestring_usage","response":{
          "session":{"total_cost_usd":0},"subscription_type":"max","rate_limits_available":true,
          "rate_limits":{"five_hour":null,
            "seven_day":{"utilization":37,"resets_at":"2026-11-23T00:59:59.561639+00:00","limit_dollars":null},
            "limits":[
              {"kind":"weekly_all","group":"weekly","percent":37,"severity":"normal","resets_at":"2026-11-23T00:59:59.561639+00:00","scope":null,"is_active":true},
              {"kind":"weekly_scoped","group":"weekly","percent":14,"severity":"normal","resets_at":"2026-11-23T00:59:59.561827+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":false}],
            "model_scoped":[{"display_name":"Fable","utilization":14,"resets_at":"2026-11-23T00:59:59.561827+00:00"}],
            "spend":{"used":{"amount_minor":0,"currency":"USD"}}},
          "behaviors":null}}}
        """#)
        guard let engine = AccountUsage.claudeUsage(reply) else { throw Failure("有额度却当成没有") }
        try require(engine.status == "ok" && engine.plan == "max", "状态：\(engine)")
        try require(engine.windows == [UsageWindow(kind: "weekly", usedPercent: 37, resetsAt: 1_795_395_600, windowMinutes: 10_080),
                                       UsageWindow(kind: "weekly_model", label: "Fable", usedPercent: 14, resetsAt: 1_795_395_600, windowMinutes: 10_080)],
                    "窗口：\(engine.windows)")
        // An older shape without limits[]: seven_day / five_hour / model_scoped; percentages clamped.
        let old = try object(#"""
        {"response":{"subtype":"success","response":{"subscription_type":"pro","rate_limits_available":true,"rate_limits":{
          "five_hour":{"utilization":104.26,"resets_at":"2026-11-20T15:00:00Z"},"seven_day":{"utilization":5.55,"resets_at":1795395600},
          "model_scoped":[{"display_name":"Opus","utilization":-3,"resets_at":null},{"display_name":"\nbad","utilization":1}]}}}}
        """#)
        let older = AccountUsage.claudeUsage(old)
        try require(older?.windows.map(\.kind) == ["weekly", "session", "weekly_model"], "旧键：\(String(describing: older))")
        try require(older?.windows[0].usedPercent == 5.6 && older?.windows[1].usedPercent == 100 && older?.windows[2].usedPercent == 0
                    && older?.windows[1].resetsAt == 1_795_186_800 && older?.windows[2].resetsAt == nil, "数值：\(String(describing: older))")
        // Signed out (or an API key): no limits, the status call decides.
        let out = try object(#"{"response":{"subtype":"success","response":{"subscription_type":null,"rate_limits_available":false,"rate_limits":null}}}"#)
        try require(AccountUsage.claudeUsage(out) == nil, "没有额度时要问 auth status")
        try require(AccountUsage.claudeAuth(["loggedIn": false]) == .signedOut, "未登录")
        try require(AccountUsage.claudeAuth(["loggedIn": true, "authMethod": "api_key"]) == .unavailable("api_key"), "API key")
        try require(AccountUsage.claudeAuth(["loggedIn": true, "authMethod": "claude.ai", "apiProvider": "bedrock"]) == .unavailable("api_key"), "第三方")
        try require(AccountUsage.claudeAuth(["loggedIn": true, "authMethod": "claude.ai"]) == .unavailable("failed"), "登录了却没有额度")
        try require(AccountUsage.claudeAuth(nil) == .unavailable("failed"), "读不到状态")
        // A CLI from before the request, and answers that are not usable.
        let unsupported = try object(#"{"response":{"subtype":"error","request_id":"x","error":"Unsupported control request subtype: get_usage","error_code":"unsupported_request"}}"#)
        try require(AccountUsage.claudeUsage(unsupported) == .unavailable("unsupported_cli"), "旧版 CLI")
        let empty = try object(#"{"response":{"subtype":"success","response":{"rate_limits_available":true,"rate_limits":{"limits":[{"kind":"weekly_all","percent":"37"}]}}}}"#)
        try require(AccountUsage.claudeUsage(empty) == .unavailable("failed"), "没有可用窗口")
        try require(AccountUsage.claudeUsage(["type": "control_response"]) == .unavailable("failed"), "缺 response")
    }

    test("build 81 account_usage：Codex rateLimits 按窗口长度分类、退出登录、API key、旧版") {
        let live = try object(#"""
        {"id":2,"result":{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,
          "primary":{"usedPercent":68,"windowDurationMins":10080,"resetsAt":1795399762},"secondary":null,
          "credits":{"hasCredits":true,"unlimited":false,"balance":"12.34"},"individualLimit":null,"planType":"pro"},
          "accountId":"redacted","rateLimitUpsell":null}}
        """#)
        let engine = AccountUsage.codexUsage(rateLimits: live, account: nil)
        try require(engine == UsageEngine(status: "ok", plan: "pro", windows: [UsageWindow(kind: "weekly", usedPercent: 68, resetsAt: 1_795_399_762, windowMinutes: 10_080)]),
                    "Codex：\(String(describing: engine))")
        // The 5-hour window as primary, the week as secondary: classified by length; unknown lengths skipped.
        let both = try object(#"""
        {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12.5,"windowDurationMins":300,"resetsAt":1795320000},
          "secondary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":1795399762000}}}}
        """#)
        let two = AccountUsage.codexUsage(rateLimits: both, account: nil)
        try require(two?.windows.map(\.kind) == ["weekly", "session"] && two?.windows[0].resetsAt == 1_795_399_762 && two?.plan == nil,
                    "两个窗口（毫秒时间也认）：\(String(describing: two))")
        let odd = try object(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":3,"windowDurationMins":1440}}}}"#)
        try require(AccountUsage.codexUsage(rateLimits: odd, account: nil) == .unavailable("failed"), "未知长度的窗口不算")
        let refused = try object(#"{"id":2,"error":{"code":-32600,"message":"codex account authentication required to read rate limits"}}"#)
        try require(AccountUsage.codexUsage(rateLimits: refused, account: nil) == .signedOut, "按错误文字：未登录")
        try require(AccountUsage.codexUsage(rateLimits: refused, account: try object(#"{"id":3,"result":{"account":null,"userId":null}}"#)) == .signedOut, "account null")
        try require(AccountUsage.codexUsage(rateLimits: refused, account: try object(#"{"id":3,"result":{"account":{"type":"apiKey"}}}"#)) == .unavailable("api_key"), "apiKey")
        try require(AccountUsage.codexUsage(rateLimits: refused, account: try object(#"{"id":3,"result":{"account":{"type":"chatgpt"}}}"#)) == .unavailable("failed"), "登录了却拒绝")
        let old = try object(#"{"id":2,"error":{"code":-32601,"message":"method not found"}}"#)
        try require(AccountUsage.codexUsage(rateLimits: old, account: nil) == .unavailable("unsupported_cli"), "旧版 Codex")
        try require(AccountUsage.codexUsage(rateLimits: nil, account: nil) == nil, "没有回复交给调用方")
    }

    test("build 81 account_usage：时间与 JSON 只留白名单字段") {
        try require(AccountUsage.epochSeconds("2026-11-23T00:59:59.561639+00:00") == 1_795_395_600, "ISO 微秒")
        try require(AccountUsage.epochSeconds("2026-11-23T01:00:00Z") == 1_795_395_600, "ISO Z")
        try require(AccountUsage.epochSeconds(1_795_399_762) == 1_795_399_762 && AccountUsage.epochSeconds(true) == nil
                    && AccountUsage.epochSeconds("soon") == nil && AccountUsage.epochSeconds(12) == nil, "其他")
        let engine = UsageEngine(status: "ok", plan: "max", windows: [UsageWindow(kind: "weekly_model", label: "Fable", usedPercent: 14, resetsAt: 1, windowMinutes: 10_080)],
                                 fetchedAt: 1_795_000_000.5, stale: true)
        let keys = Set(engine.json().keys), window = Set((engine.json()["windows"] as? [[String: Any]])?.first?.keys ?? [:].keys)
        try require(keys == ["status", "plan", "windows", "fetched_at", "stale"] && window == ["kind", "label", "used_percent", "resets_at", "window_minutes"],
                    "字段：\(keys) \(window)")
        try require(Set(UsageEngine.signedOut.json().keys) == ["status"] && Set(UsageEngine.unavailable("timeout").json().keys) == ["status", "reason"], "无数字的状态")
    }

    test("build 81 account_usage：两个都没装时不启动任何东西；参数校验") {
        let f = try Fixture()
        // Agent discovery's own cache says neither is installed (as hello would have found).
        let state = f.root + "/state"
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970
        let cache: [String: Any] = ["v": 1, "shell": businessShellPath(), "at": now, "agents": [String: String](), "missing_until": now + 50]
        try encoded(cache).write(toFile: state + "/agents.json", atomically: true, encoding: .utf8)
        let reply = try f.result(f.rpc("account_usage"))
        let engines = reply["engines"] as? [String: [String: Any]] ?? [:]
        try require(engines["claude"]?["status"] as? String == "not_installed" && engines["codex"]?["status"] as? String == "not_installed"
                    && engines.values.allSatisfy({ $0.count == 1 }), "未安装：\(reply)")
        try require(reply["fetched_at"] is NSNumber, "fetched_at")
        try require(!FileManager.default.fileExists(atPath: state + "/account-usage"), "不该准备探测目录")
        var info = stat()
        try require(lstat(state + "/account-usage.json", &info) == 0 && info.st_mode & 0o777 == 0o600, "缓存 0600")
        try require(f.error(try f.rpc("account_usage", ["fresh": "yes"])) == "bad_request", "fresh 须为布尔值")
        try require(f.error(try f.rpc("account_usage", ["fresh": true, "x": 1])) == "bad_request", "多余参数")
    }

    test("build 81 account_usage：probe（假 CLI 与 tmux：缓存、fresh、单飞、超时清理、过期回退、不泄露）") {
        let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/account_usage.py"], timeout: 300)
        try require(result.code == 0, "account_usage 检查失败：\(result.out)\(result.err)")
        print(result.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
