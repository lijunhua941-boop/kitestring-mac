import Foundation
import VibeHostCore

// 「额度管理」(helper 0.27.0): the rules, the journal and every way a redemption can go wrong, against
// a pretend service with its own clock. Nothing here can reach a real account.

private final class Service: GuardClient, @unchecked Sendable {
    let lock = NSLock()
    var time = 1_800_000_000.0
    var windows: [GuardWindow]
    var count: Int?
    var resets: [GuardReset]?
    var account: String? = "acc"
    var balance: String?
    var spent: [String] = []          // keys that took a reset
    var asked: [(key: String, reset: String?)] = []
    var readFailure: GuardFailure?
    /// What `consume` does: the outcome word, or "lost" (done, answer lost), "dropped" (never arrived),
    /// "odd" (unknown word, nothing done), "lagging" (done, seen only after 40 s), "blank" (says yes, does nothing).
    var mode = "reset"
    var visibleAt = 0.0
    var delay: useconds_t = 0
    var afterConsumption: (() throws -> Void)?
    init(left: Double, count: Int?, resets: [GuardReset]? = nil, resetsIn: Double = 3 * 86_400) {
        windows = [GuardWindow(minutes: 10_080, used: 100 - left, resetsAt: time + resetsIn)]
        self.count = count; self.resets = resets
    }
    private var before: ([GuardWindow], Int?)?
    func read(details: Bool) throws -> GuardSnapshot {
        lock.lock(); defer { lock.unlock() }
        if let readFailure { throw readFailure }
        let old = before.flatMap { time < visibleAt ? $0 : nil }
        return GuardSnapshot(at: time, account: account.map(GuardSnapshot.hash), windows: old?.0 ?? windows, resetCount: old?.1 ?? count, resets: details ? resets : nil, balance: balance)
    }
    private func spend(_ key: String, _ reset: String?) {
        spent.append(key); before = (windows, count)
        count = count.map { $0 - 1 }
        resets?.removeAll { $0.id == reset }
        windows = windows.map { GuardWindow(minutes: $0.minutes, used: 1, resetsAt: time + Double($0.minutes ?? 0) * 60) }
    }
    func consume(key: String, reset: String?) throws -> String {
        if delay > 0 { usleep(delay) }
        lock.lock(); defer { lock.unlock() }
        asked.append((key, reset))
        if spent.contains(key) { return "alreadyRedeemed" }
        switch mode {
        case "lost": spend(key, reset); throw GuardFailure.timeout
        case "dropped": throw GuardFailure.timeout
        case "lagging": visibleAt = time + 40; spend(key, reset); return "reset"
        case "reset": spend(key, reset); try afterConsumption?(); return "reset"
        case "blank": return "reset"
        case "unsupported": throw GuardFailure.unsupported
        case "refused": throw GuardFailure.refused
        case "limited": throw GuardFailure.limited(nil)
        default: return mode
        }
    }
}

private final class Bench {
    let service: Service, store: GuardStore, engine: GuardEngine, root: String
    init(_ service: Service, auto: Bool = true, root existing: String? = nil, _ change: (inout GuardSettings) -> Void = { _ in }) throws {
        self.service = service
        root = existing ?? NSTemporaryDirectory() + "kite-usage-" + UUID().uuidString
        store = GuardStore(root: root)
        engine = Bench.engine(store, service)
        if existing == nil {
            try store.updateSettings { s in
                s.monitor = true; s.auto = auto; s.account = GuardSnapshot.hash("acc"); s.lang = "zh-Hans"; change(&s)
            }
        }
    }
    static func engine(_ store: GuardStore, _ service: Service) -> GuardEngine {
        GuardEngine(store: store, client: service, clock: { service.time }, sleep: { service.time += $0 })
    }
    deinit { try? FileManager.default.removeItem(atPath: root) }
    func tick(_ seconds: Double = 0) throws { service.time += seconds; try engine.refresh(); try engine.step() }
    var state: GuardState { get throws { try store.state() } }
    func titles() throws -> [String] { try state.outbox.map(\.title) }
}
private func code(_ body: () throws -> Void) -> String {
    do { try body(); return "" } catch { return String(describing: error).components(separatedBy: "code: \"").dropFirst().first?.components(separatedBy: "\"").first ?? "\(error)" }
}

@MainActor func usageGuardTests() {
    test("usage_manager 关闭提醒撤回已排队项目和去重标记，不抹消费记录，过期读取不可复活") {
        let b = try Bench(Service(left: 1, count: 2))
        b.service.mode = "dropped"
        try b.tick()
        let receipt = try b.state.redemption
        try require(receipt?.status == "unconfirmed", "需要一条待核对记录")
        let ids = ["low-weekly", "pending-r-weekly", "empty-weekly", "credits", "account-a", "refused", "incomplete-weekly",
                   "expiry-r", "error", "reset-r", "unconfirmed-r", "claude-weekly-empty"]
        let data = try JSONSerialization.data(withJSONObject: ids.map {
            ["id": $0 + "-1", "at": b.service.time, "title": "N", "body": "B", "urgent": true, "done": false,
             "delivered": ["one"]] as [String: Any]
        })
        let notices = try JSONDecoder().decode([GuardNotice].self, from: data)
        func insert() throws {
            try b.store.update { state in
                state.outbox = notices
                state.announced = Dictionary(uniqueKeysWithValues: (ids + ["observed-low-weekly", "observed-credits"]).map { ($0, b.service.time) })
            }
        }
        func expect(_ expected: [String]) throws {
            let current = try b.state
            try require(current.outbox.map(\.id) == expected.map { $0 + "-1" } &&
                        current.outbox.allSatisfy { $0.delivered == ["one"] }, "提醒类型或已接受回执失真")
            var markers = Set(expected)
            if markers.contains("low-weekly") { markers.insert("observed-low-weekly") }
            if markers.contains("credits") { markers.insert("observed-credits") }
            try require(Set(current.announced.keys) == markers && current.redemption == receipt,
                        "标记未同步，或待核对记录被改动")
        }
        try insert()
        try expect(ids)
        try b.store.updateSettings { $0.notifyLow = false; $0.notifyExpiry = false; $0.notifyClaude = false }
        try expect(["pending-r-weekly", "empty-weekly", "credits", "account-a", "refused", "incomplete-weekly", "error", "reset-r", "unconfirmed-r"])
        try b.store.updateSettings { $0.auto = false; $0.notifyEmpty = false }
        try expect(["error", "reset-r", "unconfirmed-r"])
        try insert()
        try expect(["error", "reset-r", "unconfirmed-r"])
        try b.store.updateSettings { $0.monitor = false }
        try expect(["reset-r", "unconfirmed-r"])
        try b.store.updateSettings { $0.notifyReset = false; $0.notifyErrors = false }
        try expect([])
        // A previous helper may still have left an old warning on disk
        // while the switch was off. Enabling must not re-send it.
        var legacy = try b.state
        legacy.outbox = notices
        legacy.announced = ["claude-weekly-empty": b.service.time, "observed-low-weekly": b.service.time]
        try JSONEncoder().encode(legacy).write(to: URL(fileURLWithPath: b.root + "/state.json"), options: .atomic)
        try b.store.updateSettings { $0.monitor = true; $0.notifyLow = true; $0.notifyClaude = true }
        try expect([])
        try insert()
        try expect(["low-weekly", "claude-weekly-empty"])
    }
    test("usage_manager 恢复错误提醒只重排仍在待核对的未送达通知，绝不再用一次") {
        for scenario in 0..<4 {
            let b = try Bench(Service(left: 1, count: 2)) { $0.notifyErrors = scenario != 0 }
            b.service.mode = "dropped"
            try b.tick()
            let receipt = try b.state.redemption
            try require(receipt?.status == "unconfirmed", "应当待核对")
            if scenario == 1 {
                try b.store.update { journal in
                    for i in journal.outbox.indices where journal.outbox[i].id.hasPrefix("unconfirmed-") {
                        journal.outbox[i].delivered = ["first"]
                    }
                }
            } else if scenario == 2 {
                try b.store.update { $0.outbox.removeAll() } // already sent
            }
            try b.store.updateSettings { $0.notifyErrors = false }
            try require(try !b.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") }, "禁用后未撤回")
            if scenario == 3 {
                b.service.windows[0].used = 1
                b.service.count = 1
                try require(try b.engine.revalidate().status == "confirmed", "未确认已恢复的记录")
            }
            try b.store.updateSettings { $0.notifyErrors = true }
            let notices = try b.state.outbox.filter { $0.id.hasPrefix("unconfirmed-") }
            try require(notices.count == (scenario < 2 ? 1 : 0) && b.service.asked.count == 1, "未正确处理待核对提醒 \(scenario)")
            if scenario < 2 {
                try require(try b.state.redemption == receipt && notices[0].delivered == (scenario == 1 ? ["first"] : []),
                            "消费或投递回执被改写")
            }
        }
    }
    test("usage_manager 静音中重新核对仍没有结果，保留原部分回执，重新开启不多花") {
        let b = try Bench(Service(left: 5, count: 3))
        b.service.time = Date().timeIntervalSince1970 - 120
        b.service.windows[0].resetsAt = b.service.time + 3 * 86_400
        b.service.mode = "dropped"
        try b.tick()
        let original = try b.state.outbox.first { $0.id.hasPrefix("unconfirmed-") }
        try b.store.update { journal in
            for i in journal.outbox.indices where journal.outbox[i].id.hasPrefix("unconfirmed-") {
                journal.outbox[i].delivered = ["first"]
            }
        }
        try b.store.updateSettings { $0.notifyErrors = false }
        b.service.mode = "blank"
        let result = try b.engine.revalidate()
        try require(result.status == "unconfirmed" && b.service.asked.count == 2 &&
                    b.service.asked[0].0 == b.service.asked[1].0, "需实际重走 verifying，只核对原请求")
        try require(try !b.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") }, "静音中重发")
        try b.store.updateSettings { $0.notifyErrors = true }
        let warnings = try b.state.outbox.filter { $0.id == "unconfirmed-" + result.id }
        try require(warnings.count == 1 && warnings[0].delivered == ["first"] && warnings[0].at == original?.at &&
                    b.service.asked.count == 2 && b.service.spent.isEmpty, "漏报或重复使用")

        // Turn the switch off and on in the middle of a recheck.
        try b.store.update { $0.redemption?.status = "verifying" }
        try b.store.updateSettings { $0.notifyErrors = false }
        try b.store.updateSettings { $0.notifyErrors = true }
        try require(try !b.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") }, "正在核对时抢发通知")
        try b.store.update { $0.redemption?.status = "unconfirmed" }
        let back = try b.state.outbox.filter { $0.id == "unconfirmed-" + result.id }
        try require(back == warnings && b.service.asked.count == 2, "核对中切换提醒丢失原回执")
    }
    test("usage_manager 重置完成后读取锁故障要保留待确认记录，恢复后只核对") {
        let b = try Bench(Service(left: 1, count: 2))
        let file = b.root + "/read.lock"
        b.service.afterConsumption = {
            try FileManager.default.removeItem(atPath: file)
            try FileManager.default.createDirectory(atPath: file, withIntermediateDirectories: false)
        }
        try require(code { try b.tick() } == "internal", "读取锁故障未上报")
        try require(try b.state.redemption?.status == "unconfirmed" && b.service.spent.count == 1, "待确认记录丢失")
        try FileManager.default.removeItem(atPath: file)
        try b.tick(30)
        try require(try b.state.redemption?.status == "confirmed" && b.service.asked.count == 1, "重放了已经完成的重置")
    }
    test("usage_manager 后台任务：核对登录许可、服务身份、启动及停止结果，绝不改动同名外部任务") {
        let b = try Bench(Service(left: 90, count: 0))
        try b.store.updateSettings { $0.monitor = false; $0.auto = false }
        let helper = "/bin/echo", label = GuardAgent.label
        let file = b.root + "/Library/LaunchAgents/" + label + ".plist"
        let target = "gui/\(getuid())/" + label
        var flags = "runatload | keepalive | inferred program", program = helper, path = file
        var loaded = false, blocked = "", registers = true, stops = true, pid = 120
        var actions: [String] = []
        let agent = GuardAgent(home: b.root) { args in
            switch args[0] {
            case "print-disabled":
                return (0, "\n\tdisabled services = {\n\(blocked)\n\t}\n", "")
            case "print":
                guard loaded else { return (113, "", "Could not find service \"\(label)\" in domain for user gui: \(getuid())") }
                return (0, """
                \(target) = {
                    path = \(path)
                    program = \(program)
                    arguments = {
                        \(program)
                        usage-monitor
                    }
                    pid = \(pid)
                    properties = \(flags)
                }
                """, "")
            case "bootstrap": loaded = registers; flags = "runatload | keepalive"
            case "kickstart": pid += 1
            case "bootout": if stops { loaded = false }
            default: return (1, "", "")
            }
            actions.append(args[0])
            return (0, "", "")
        }
        let fm = FileManager.default
        for value in ["disabled", "other"] {
            blocked = "\t\t\"\(label)\" => \(value)"
            try require(code { try agent.install(helper, store: b.store) } == "usage_agent" && actions.isEmpty && !fm.fileExists(atPath: file), "覆盖了禁止运行的设置")
        }
        blocked = ""; registers = false
        try require(code { try agent.install(helper, store: b.store) } == "usage_agent" && !fm.fileExists(atPath: file), "只有零退出码、没有任务也算成功")
        registers = true; actions = []
        try require(code { try agent.install(helper, store: b.store) { throw GuardFailure.failed } } != "" && !loaded && !fm.fileExists(atPath: file), "提交失败留下启动项")
        actions = []
        let fd = open(b.root + "/redeem.lock", O_RDWR)
        try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "锁")
        let busy = code { try agent.install(helper, store: b.store) }
        close(fd)
        try require(busy == "usage_busy" && actions.isEmpty && !loaded, "重置中启用并回滚任务")
        try b.store.updateSettings { $0.monitor = true }
        try require(code { try agent.install(helper, store: b.store) { throw GuardFailure.failed } } != ""
                    && loaded && fm.fileExists(atPath: file), "已在用的任务因设置失败被卸载")
        try agent.install(helper, store: b.store)
        try require(actions == ["bootstrap"] && agent.owns(helper, pid: 120) && !agent.owns(helper, pid: 121), "归属未核对")
        try fm.removeItem(atPath: file)
        try agent.install(helper, store: b.store)
        try require(actions == ["bootstrap"] && fm.fileExists(atPath: file), "补齐文件却中断运行")
        try agent.install(helper, store: b.store, restart: true)
        try require(actions.last == "kickstart" && agent.owns(helper, pid: 121), "重启")
        func owner(_ pid: Int32) throws -> GuardState {
            let data = try JSONEncoder().encode(b.store.state())
            var obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            obj["monitorPID"] = pid; obj["monitorBirth"] = "fixture"
            return try JSONDecoder().decode(GuardState.self, from: JSONSerialization.data(withJSONObject: obj))
        }
        let old = try owner(120), now = try owner(121)
        try require(agent.confirmsRestart(helper, previous: old, current: now, monitor: "starting"), "漏掉已接管的新进程")
        try require(!agent.confirmsRestart(helper, previous: now, current: now, monitor: "running"), "进程没换")
        try require(!agent.confirmsRestart(helper, previous: now, current: old, monitor: "running"), "launchd 指向别的 PID")
        try require(!agent.confirmsRestart(helper, previous: old, current: now, monitor: "unknown"), "没有持锁证据")
        loaded = false
        try agent.install(helper, store: b.store, restart: true)
        try require(actions.last == "bootstrap" && loaded, "丢失注册后不能自救")
        actions = []
        program = "/bin/date"
        try require(code { try agent.install(helper, store: b.store, restart: true) } == "usage_agent" && actions.isEmpty, "同名异程序")
        program = helper; path += ".elsewhere"
        try require(code { try agent.remove(helper) } == "usage_agent" && actions.isEmpty, "同名异路径")
        path = file; flags = "runatload"
        try agent.install(helper, store: b.store)
        try require(actions == ["bootout", "bootstrap"] && agent.owns(helper, pid: 121), "配置损坏后启用未修复 KeepAlive")
        actions = []; flags = "runatload"
        try agent.install(helper, store: b.store, restart: true)
        try require(actions == ["bootout", "bootstrap"] && agent.owns(helper, pid: 121), "重启未修复 KeepAlive")
        stops = false
        try require(code { try agent.remove(helper) } == "usage_agent" && fm.fileExists(atPath: file), "停止未生效却删掉配置")
        stops = true
        try agent.remove(helper)
        try require(!loaded && !fm.fileExists(atPath: file), "未完成清理")
        try Data("foreign".utf8).write(to: URL(fileURLWithPath: file))
        try require(code { try agent.install(helper, store: b.store) } == "usage_agent" && code { try agent.remove(helper) } == "usage_agent", "覆盖或移除了未知配置")
        let bad = GuardAgent(home: b.root + "/bad") { _ in (0, "disabled services = {", "") }
        try require(code { try bad.install(helper, store: b.store) } == "usage_agent", "不完整的登录项报告")
    }
    test("usage_manager 额度：100/50/14/9% 不兑换，8% 与 0% 只兑换一个") {
        for left in [100.0, 50, 14, 9] {
            let b = try Bench(Service(left: left, count: 3)); try b.tick(); try b.tick(60)
            try require(b.service.asked.isEmpty, "\(left)% 时兑换了")
            try require(try b.titles().count == (left == 14 || left == 9 ? 1 : 0), "\(left)% 的提醒：\(try b.titles())")
        }
        for (left, count) in [(8.0, 3), (0, 1)] {
            let b = try Bench(Service(left: left, count: count)); try b.tick()
            let r = try b.state.redemption
            try require(b.service.spent.count == 1 && r?.status == "confirmed" && r?.afterLeft == 99 && r?.afterCount == count - 1, "\(left)%：\(String(describing: r))")
            for _ in 0..<20 { try b.tick(60) }
            try require(b.service.spent.count == 1, "又兑换了一次")
            try require(try b.titles().contains(count == 1 ? "Codex 最后一次 Reset 已使用" : "Codex 已自动重置"), "提醒：\(try b.titles())")
        }
    }
    test("usage_manager 额度：设成 1% 时，8、3、2% 不兑换，1% 与 0% 只兑换一个") {
        for left in [8.0, 3, 2, 1, 0] {
            let b = try Bench(Service(left: left, count: 1))
            try b.store.updateSettings { try $0.apply(["threshold": 1, "use_expiring": false]) }
            for _ in 0..<5 { try b.tick(60) }
            try require(b.service.asked.isEmpty == (left > 1) && b.service.spent.count == (left > 1 ? 0 : 1), "\(left)%：\(b.service.spent.count)")
        }
    }
    test("usage_manager 额度：没有、未知或缺失的数据都不兑换") {
        for count in [0, nil] as [Int?] {
            let b = try Bench(Service(left: 0, count: count)); try b.tick(); try b.tick(60)
            try require(b.service.asked.isEmpty, "数量 \(String(describing: count)) 时兑换了")
            try require(try b.titles() == ["Codex 套餐额度已用完"], "提醒：\(try b.titles())")
        }
        try require(GuardSnapshot.parse(["rateLimits": ["primary": ["windowDurationMins": 10_080]]], at: 0) == nil, "缺 usedPercent 却有快照")
        let other = GuardSnapshot.parse(["rateLimits": ["limitId": "other", "primary": ["usedPercent": 99]]], at: 0)
        try require(other == nil, "别的额度池被当成 Codex")
        let none = GuardSnapshot.parse(["accountId": "a", "rateLimits": ["limitId": "codex", "primary": ["usedPercent": 99, "windowDurationMins": 10_080]]], at: 0)
        try require(none != nil && none?.resetCount == nil && none?.balance == nil && none?.hasCredits == nil, "缺失的数据变成了数字：\(String(describing: none))")
        let stale = GuardSnapshot(at: 0, account: "x", windows: [GuardWindow(minutes: 10_080, used: 99, resetsAt: 9e9)], resetCount: 1)
        var s = GuardSettings(); s.monitor = true; s.auto = true; s.account = "x"
        try require(GuardRules.decide(s, GuardState(), stale, now: 120) == .wait("stale"), "旧数据")
        try require(GuardSnapshot.mask("demo@example.com") == "d***@e***.com", "邮箱遮掩")
    }
    test("usage_manager 边界：不用显示舍入做决定，时段缺失、损坏或重叠时不消费") {
        let time = 1_800_000_000.0
        let valid: [String: Any] = ["usedPercent": 91.99, "resetsAt": time + 3600, "windowDurationMins": 300]
        func parse(_ first: Any, _ second: Any = NSNull(), details: Any = NSNull()) -> GuardSnapshot? {
            GuardSnapshot.parse(["accountId": "acc", "rateLimits": ["primary": first, "secondary": second],
                                 "rateLimitResetCredits": ["availableCount": 2, "credits": details]], at: time)
        }
        guard let near = parse(valid) else { throw Failure("有效数据无法解析") }
        try require(near.windows.first?.used == 91.99, "精度丢失")
        var s = GuardSettings(); s.monitor = true; s.auto = true; s.account = GuardSnapshot.hash("acc")
        try require(GuardRules.decide(s, GuardState(), near, now: time) == .wait("enough"), "尚未触底却重置")
        for bad in [-1.0, 100.1, 1e40, true, "99", NSNull()] as [Any] {
            var other = valid; other["usedPercent"] = bad
            try require(parse(other) == nil && parse(valid, other) == nil, "非法额度被吞掉")
        }
        for bad in [["id": "R", "expiresAt": "bad"], ["id": ""]] {
            try require(parse(valid, details: [bad]) == nil, "非法明细被当成无期限")
        }
        for bad in [["id": "R"], [["id": "R"], ["id": "R"]]] as [Any] {
            try require(parse(valid, details: bad) == nil, "非法 Reset 明细被当作可用")
        }
        let excess = (1...51).map { ["id": "R\($0)"] }
        let oversized = parse(valid, details: excess)
        try require(oversized?.windows.first?.used == 91.99 && oversized?.resetCount == nil && oversized?.resets == nil,
                    "过长明细丢掉额度或允许自动消费")
        for condition in 0..<5 {
            let b = try Bench(Service(left: 1, count: 2))
            switch condition {
            case 0: b.service.windows[0].minutes = nil
            case 1: b.service.windows[0].resetsAt = nil
            case 2: b.service.windows[0].resetsAt = time
            case 3: b.service.windows.append(GuardWindow(minutes: 300, used: 89, resetsAt: nil))
            default: b.service.windows.append(b.service.windows[0])
            }
            try b.tick()
            let me = GuardSnapshot.hash("acc")
            try require(code { _ = try b.engine.redeem(trigger: "manual", expected: (me, 2)) } == "usage_unknown", "手动确认缺少有效期")
            try require(b.service.asked.isEmpty, "自动使用了无效额度")
            var settings = try b.store.settings(); settings.strict = true
            try require(try GuardRules.hold(settings, b.state, now: time) == "usage_unknown", "严格模式误放行")
            if condition == 2 { try require(try b.state.outbox.isEmpty, "过期窗口误报") }
            else { try require(try b.titles().contains("Codex 自动重置暂停"), "未告知缺失的读数") }
        }
    }
    test("usage_manager 读数不完整时仍提示用完，不宣称没有或一定使用 Reset") {
        for count in [nil, 2] as [Int?] {
            let b = try Bench(Service(left: 0, count: count))
            if count != nil { b.service.windows[0].minutes = nil }
            try b.tick()
            try require(try b.state.outbox.first?.body.contains("状态不明") == true && b.service.asked.isEmpty, "误导用完提醒")
        }
    }
    test("usage_manager 自动重置待确认、冷却中、低额度后暂停，提醒不误导") {
        let open = try Bench(Service(left: 0, count: 3))
        open.service.mode = "dropped"
        try open.tick(); try open.tick(60)
        try require(try open.state.redemption?.status == "unconfirmed" && open.state.outbox.last?.body.contains("请先重新核对") == true,
                    "未决时未引导核对")
        try open.engine.dismiss(); try open.tick(5)
        try require(try !open.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") || $0.id.hasPrefix("pending-") }, "核销后仍有待确认提醒")
        try require(try open.state.outbox.last?.body == "当前处于冷却期，请稍后核对额度。", "核销误报成功")
        let soon = try Bench(Service(left: 0, count: 2, resetsIn: 120))
        try soon.tick()
        try require(try soon.state.outbox.last?.body.contains("自然恢复") == true && soon.service.asked.isEmpty, "催促不必要的重置")
        let cool = try Bench(Service(left: 0, count: 3))
        try cool.tick(); cool.service.windows[0].used = 100; try cool.tick(60)
        try require(try cool.state.outbox.last?.body == "当前处于冷却期，请稍后核对额度。", "冷却时提示再兑换")
        let pause = try Bench(Service(left: 14, count: 2))
        try pause.tick(); pause.service.count = nil; pause.service.windows[0].used = 93
        try pause.tick(5); try pause.tick(60)
        try require(try pause.titles().filter { $0.contains("暂停") }.count == 1, "低额度后重复或遗漏暂停提醒")
        let end = pause.service.windows[0].resetsAt
        pause.service.windows[0].used = 100
        for t in [end, nil, end, nil] { pause.service.windows[0].resetsAt = t; try pause.tick(5) }
        try require(try pause.titles().filter { $0.contains("已用完") }.count == 1, "重置时间间歇缺失导致重复提醒")
        let flicker = try Bench(Service(left: 5, count: 0))
        var queued = 0
        for n: Int? in [0, nil, 0, nil, 0, nil] {
            flicker.service.count = n; try flicker.tick(15)
            queued += try flicker.titles().filter { $0.contains("暂停") }.count
            try flicker.store.update { $0.outbox = [] } // delivered
        }
        try require(queued == 1, "读数抖动导致反复紧急提醒")
        let manual = try Bench(Service(left: 2, count: 2), auto: false)
        try manual.store.update { $0.cooldownUntil = 9_000_000_000 }
        try require(try manual.engine.redeem(trigger: "manual", expected: (GuardSnapshot.hash("acc"), 2)).status == "confirmed", "损坏的冷却阻断手动确认")
    }
    test("usage_manager 关闭错误提醒不压掉用完提醒，跨期未结算仍有低额度与到期提醒") {
        let b = try Bench(Service(left: 0, count: 3)) { $0.notifyErrors = false }
        b.service.mode = "dropped"
        try b.tick(); try b.tick(60); try b.tick(60)
        try require(try b.titles() == ["Codex 套餐额度已用完"] && b.state.outbox.first?.body.contains("重新核对") == true, "错误开关吞掉用完提醒")
        b.service.time += 4 * 86_400
        b.service.windows[0].resetsAt = b.service.time + 6 * 86_400
        b.service.windows[0].used = 93; b.service.count = 2
        b.service.resets = [GuardReset(id: "x", expiresAt: b.service.time + 3600)]
        try b.tick()
        try require(try b.titles().contains("Codex 额度快用完了") && b.titles().contains("有一次 Codex Reset 快过期了"), "未决跨期吞掉其他提醒")
        b.service.windows[0].used = 100; try b.tick(60)
        try require(try b.state.redemption?.status == "unconfirmed" && b.titles().filter { $0.contains("已用完") }.count == 1 &&
                    b.state.outbox.last?.at == b.service.time && b.service.asked.count == 1, "跨期漏报或重发")
        let expiry = try Bench(Service(left: 50, count: 1, resets: [GuardReset(id: "y", expiresAt: 1_800_003_600)]), auto: false)
        expiry.service.windows[0].resetsAt = nil
        try expiry.tick()
        try require(try expiry.titles() == ["有一次 Codex Reset 快过期了"], "窗口缺失时吞掉独立到期信息")
    }
    test("usage_manager 静默期不保留短暂的读数错误或旧次数，恢复后清除旧低额度提醒") {
        for count: Int? in [nil, 3] {
            let b = try Bench(Service(left: 14, count: count))
            try b.tick()
            b.service.count = 2; try b.tick(15)
            try require(try b.state.outbox.map(\.body) == ["还剩 14%。"], "低额度提醒夹带短暂状态或旧次数")
            b.service.windows[0].used = 95; b.service.count = nil; try b.tick(15)
            try require(try b.titles().contains("Codex 自动重置暂停"), "触底未提示暂停")
            b.service.count = 2; try b.tick(15)
            try require(try b.titles() == ["Codex 已自动重置"], "确认恢复后仍有过时提醒")
        }
    }
    test("usage_manager 已知周期的 Credits 和换号警报只重试未送达的，兼容旧暂停队列") {
        for partial in [false, true] {
            let b = try Bench(Service(left: 0, count: 0))
            for n in [50, 49] { b.service.balance = String(n); try b.tick(5) }
            try require(try b.titles().contains("Codex 正在使用 Credits"), "首次余额下降未提醒")
            if partial { try b.store.update { state in
                for i in state.outbox.indices where state.outbox[i].id.hasPrefix("credits-") { state.outbox[i].delivered = ["phone"] }
            } }
            b.service.windows[0].used = 95; try b.tick(5)
            try require(try !b.titles().contains("Codex 正在使用 Credits"), "已恢复仍推 Credits")
            b.service.windows[0].used = 100
            for n in [48, 47] { b.service.balance = String(n); try b.tick(5) }
            try require(try b.titles().contains("Codex 正在使用 Credits") != partial, "同周期 Credits 未按送达情况重试")

            let other = try Bench(Service(left: 80, count: 0))
            other.service.account = "other"; try other.tick()
            try require(try other.titles() == ["Codex 换了账号"], "首次换号漏报")
            if partial { try other.store.update { $0.outbox[0].delivered = ["phone"] } }
            other.service.account = "acc"; try other.tick(5)
            try require(try other.state.outbox.isEmpty, "换回账号未撤回")
            other.service.account = "other"; try other.tick(5)
            try require(try other.titles().contains("Codex 换了账号") != partial, "换号提醒丢失或重复")

            let legacy = try Bench(Service(left: 5, count: nil))
            try legacy.tick()
            try legacy.store.update { state in
                state.outbox[0].id = "incomplete-1800000000"
                state.outbox[0].validUntil = nil
                if partial { state.outbox[0].delivered = ["phone"] }
            }
            let queued = try legacy.state.outbox
            try legacy.tick(5)
            try require(try legacy.state.outbox == queued, "旧暂停队列升级时丢失或重复")
            legacy.service.count = 0; try legacy.tick(5)
            try require(try !legacy.titles().contains("Codex 自动重置暂停"), "旧暂停队列未撤回")
            legacy.service.count = nil; try legacy.tick(5)
            try require(try legacy.titles().contains("Codex 自动重置暂停") != partial, "旧暂停去重标志未按送达情况恢复")
        }
    }
    test("usage_manager 暂缺账号保留已送达标记，真换号重新判断") {
        let b = try Bench(Service(left: 0, count: 0), auto: false)
        try b.tick()
        try require(try b.titles() == ["Codex 套餐额度已用完"], "初始为空")
        try b.store.update { $0.outbox = [] }
        for account in [nil, "acc", nil] {
            b.service.account = account; try b.tick(5)
            try require(try b.state.outbox.isEmpty, "缺少账号时重复发")
        }
        b.service.account = "other"; try b.tick(5)
        try require(try b.titles() == ["Codex 套餐额度已用完"], "换号后被旧标记压住")
    }
    test("usage_manager 待确认时额度先恢复或账号更换，撤回窗口警报但保留待确认凭据") {
        for swap in [false, true] {
            let b = try Bench(Service(left: 0, count: 3))
            b.service.mode = "dropped"
            try b.tick(); try b.tick(60); try b.tick(60)
            try require(try b.state.outbox.contains { $0.id.hasPrefix("pending-") }, "缺少待确认的用完提醒")
            if swap { b.service.account = "B" } else { b.service.windows[0].used = 20 }
            try b.engine.refresh()
            let state = try b.state
            try require(!state.outbox.contains { $0.id.hasPrefix("pending-") } && state.outbox.contains { $0.id.hasPrefix("unconfirmed-") }
                        && state.redemption?.open == true && b.service.asked.count == 1, "待确认记录与离线提醒混淆")
        }
        let b = try Bench(Service(left: 0, count: 0))
        b.service.account = "B"; try b.tick()
        b.service.account = nil; try b.tick(5)
        b.service.account = "B"; b.service.windows[0].used = 0; try b.tick(5)
        try require(try b.titles() == ["Codex 换了账号"], "换号分支未撤回")
    }
    test("usage_manager 到期提醒不因部分明细丢失，完整明细确认已用才撤回") {
        let list = [GuardReset(id: "x", expiresAt: 1_800_005_400)]
        let b = try Bench(Service(left: 50, count: 2, resets: list), auto: false)
        try b.tick()
        let first = try b.state.outbox
        try require(first.count == 1, "应提醒即将到期")
        b.service.resets = nil; try b.tick(20)
        try require(try b.state.outbox == first, "没有明细时误删")
        b.service.resets = [GuardReset(id: "y")]; try b.tick(20)
        try require(try b.state.outbox == first, "明细缺项时误删")
        b.service.count = 1; try b.tick(20)
        try require(try b.state.outbox.isEmpty, "已使用的 Reset 仍在队列")
    }
    test("usage_manager 自然恢复分窗口撤回，暂停未送达可再报，部分送达不重复") {
        let b = try Bench(Service(left: 9, count: 0), auto: false)
        b.service.windows.append(GuardWindow(minutes: 300, used: 100, resetsAt: b.service.time + 7200))
        try b.tick()
        try require(try b.state.outbox.count == 2 && b.state.outbox.allSatisfy { $0.validUntil != nil }, "缺少分窗口时限")
        b.service.windows[0].used = 0
        try b.tick(5)
        try require(try b.titles() == ["Codex 套餐额度已用完"] && b.state.outbox.first?.id.hasPrefix("empty-session-") == true, "另一窗口被误删")
        b.service.windows[1].used = 30; try b.tick(5)
        try require(try b.state.outbox.isEmpty, "恢复后醒来仍会收到旧警报")
        for partial in [false, true] {
            let pause = try Bench(Service(left: 5, count: nil))
            try pause.tick()
            try require(try pause.titles() == ["Codex 自动重置暂停"], "应暂停")
            if partial { try pause.store.update { $0.outbox[0].delivered = ["phone"] } }
            pause.service.count = 0
            try pause.tick(10)
            try require(try !pause.titles().contains("Codex 自动重置暂停"), "解除暂停不应再补发")
            pause.service.count = nil
            try pause.tick(10)
            try require(try pause.titles().filter { $0.contains("暂停") }.count == (partial ? 0 : 1), "暂停去重没有区分送达")
        }
        let swap = try Bench(Service(left: 0, count: 0), auto: false)
        try swap.tick()
        swap.service.account = "other"; swap.service.windows[0].used = 0
        try swap.tick(5)
        try require(try swap.state.outbox.isEmpty, "新账号收到旧账号的额度提醒")
    }
    test("usage_manager 低额度提示不会带着过时待确认结果过夜") {
        for dismiss in [false, true] {
            let b = try Bench(Service(left: 5, count: 3))
            b.service.mode = "dropped"; try b.tick()
            b.service.time += 4 * 86_400
            b.service.windows[0].resetsAt = b.service.time + 6 * 86_400
            b.service.windows[0].used = 90
            try b.engine.refresh()
            try require(try b.state.outbox.contains { $0.body.contains("还剩 10%") }, "未产生跨期低额度提醒")
            if dismiss { try b.engine.dismiss() } else { try b.engine.step() }
            try require(try b.state.redemption?.status == (dismiss ? "dismissed" : "not_used"), "未结算")
            try require(try !b.state.outbox.contains { $0.body.contains("待确认") || $0.title.contains("待确认") }, "过期提醒仍在队列里")
            try require(try b.state.outbox.contains { $0.body == "还剩 10%。" }, "误删仍有效的提示或附带不能确认的次数")
        }
    }
    test("usage_manager 已确认恢复后旧周期不会遮住缺到期时间的新提醒") {
        let b = try Bench(Service(left: 0, count: 2), auto: false)
        try b.tick()
        try require(try b.titles() == ["Codex 套餐额度已用完"], "首次用完应当提醒")
        _ = try b.engine.redeem(trigger: "manual", expected: (GuardSnapshot.hash("acc"), 2))
        try require(try !b.titles().contains("Codex 套餐额度已用完"), "确认后仍补发用完")
        b.service.windows[0].resetsAt = nil; b.service.windows[0].used = 100
        try b.tick(30)
        try require(try b.titles().filter { $0.contains("已用完") }.count == 1, "确认恢复后仍被之前的有效期压住")
    }
    test("usage_manager 次要窗口健康不能令 Credits 连续告急，恢复后可再次提醒") {
        let b = try Bench(Service(left: 0, count: 0))
        b.service.windows[0].resetsAt = nil
        b.service.windows.append(GuardWindow(minutes: 300, used: 20, resetsAt: b.service.time + 18_000))
        for round in 1...2 {
            for n in 0...3 { b.service.balance = String(90 - round * 10 - n); try b.tick(60) }
            try require(try b.titles().filter { $0.contains("正在使用 Credits") }.count == 1, "连续提醒或未再次提醒 \(round)")
            b.service.windows[0].used = 10; try b.tick(60)
            try require(try !b.titles().contains { $0.contains("正在使用 Credits") }, "恢复后仍投递 Credits 提醒")
            b.service.windows[0].used = 100
        }
    }
    test("usage_manager 自然恢复前后不拿已结束的窗口报警") {
        for left in [0.0, 5] {
            let b = try Bench(Service(left: left, count: 3, resetsIn: 120))
            try b.tick()
            let messages = try b.state.outbox
            try b.tick(121)
            try require(try b.state.outbox == messages && b.service.spent.isEmpty, "旧窗口重复报警或误消费")
        }
        let partial = try Bench(Service(left: 0, count: 1, resets: [GuardReset(id: "x", expiresAt: 1_800_003_600)], resetsIn: 120))
        partial.service.windows.append(GuardWindow(minutes: 300, used: 100, resetsAt: partial.service.time - 5))
        try partial.tick()
        try require(try partial.titles().filter { $0.contains("已用完") }.count == 1 && partial.titles().contains("有一次 Codex Reset 快过期了"), "已结束窗口压制独立提醒")
        partial.service.windows[0].resetsAt! += 5; try partial.tick(121)
        try require(try partial.titles().filter { $0.contains("已用完") }.count == 1, "重置时间漂移重复提醒")
        let b = try Bench(Service(left: 0, count: nil)) { $0.notifyEmpty = false }
        try b.tick()
        try require(try b.titles() == ["Codex 自动重置暂停"], "关闭用完提醒不应吞掉读数错误")
    }
    test("usage_manager 缺失重置时间不吞掉下一周期的用完提醒") {
        let week: Double = 7 * 86_400
        for missingFirst in [false, true] {
            let b = try Bench(Service(left: 0, count: 0))
            b.service.windows[0].resetsAt = missingFirst ? nil : b.service.time + 600
            try b.tick()
            b.service.time += week
            b.service.windows[0].resetsAt = missingFirst ? b.service.time + 600 : nil
            try b.tick()
            try require(try b.titles().filter { $0.contains("已用完") }.count == 2, "漏报新周期 \(missingFirst)")
        }
        let b = try Bench(Service(left: 0, count: 0))
        b.service.windows[0].resetsAt = nil
        try b.tick()
        try require(try b.titles() == ["Codex 套餐额度已用完"], "缺失重置时间首条提醒遗漏")
        b.service.windows[0].used = 0; try b.tick(15)
        try require(try b.state.outbox.isEmpty, "自然恢复后仍提醒")
        b.service.windows[0].resetsAt = b.service.time + 300
        b.service.windows[0].used = 100; try b.tick(60)
        try require(try b.titles().filter { $0.contains("已用完") }.count == 1, "恢复后遗漏用完提醒")
    }
    test("usage_manager 未结算记录损坏时原样保留，不能消费下一次") {
        for (field, bad) in [("beforeLeft", 999 as Any), ("status", "other" as Any)] {
            let b = try Bench(Service(left: 1, count: 2))
            b.service.mode = "dropped"; try b.tick()
            let file = URL(fileURLWithPath: b.root + "/state.json")
            var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            var record = state["redemption"] as! [String: Any]
            record[field] = bad; state["redemption"] = record
            let original = try JSONSerialization.data(withJSONObject: state)
            try original.write(to: file)
            try require(code { try b.tick() } == "state_corrupt", "未拦住损坏的未决记录")
            try require(try Data(contentsOf: file) == original && b.service.asked.count == 1, "损坏后覆盖或重发")
        }
    }
    test("usage_manager 配置和日志：结构正确但数值越界，不覆盖原记录，不消费") {
        for (name, contents) in [("settings", #"{"monitor":true,"auto":true}"#),
                                 ("settings", #"{"monitor":true,"interval":-30}"#),
                                 ("settings", #"{"threshold":8,"warn":5}"#),
                                 ("state", #"{"failures":9223372036854775807}"#),
                                 ("state", #"{"heartbeat":1e50}"#),
                                 ("state", #"{"snapshot":{"at":0,"windows":[{"used":999}],"reached":false}}"#)] {
            let b = try Bench(Service(left: 0, count: 2))
            let original = URL(fileURLWithPath: b.store.root + "/" + name + ".json")
            try Data(contents.utf8).write(to: original)
            let result = code { try b.tick() }
            try require(result == "state_corrupt" && b.service.asked.isEmpty, "未拦住 \(name) \(String(describing: result))")
            try require(try Data(contentsOf: original) == Data(contents.utf8), "覆盖了原记录")
        }
    }
    test("usage_manager 额度：两个窗口只兑换一次；快自然恢复时不兑换；恢复后重新计") {
        let two = Service(left: 5, count: 2)
        two.windows.append(GuardWindow(minutes: 300, used: 97, resetsAt: two.time + 7200))
        let b = try Bench(two); try b.tick(); try b.tick(700)
        try require(two.spent.count == 1, "两个窗口：\(two.spent.count) 次")
        let soon = try Bench(Service(left: 3, count: 2, resetsIn: 180)); try soon.tick()
        try require(soon.service.asked.isEmpty, "3 分钟后就恢复却兑换了")
        try require(try soon.titles() == ["Codex 额度快用完了"], "首个低额度周期")
        soon.service.windows = [GuardWindow(minutes: 10_080, used: 0, resetsAt: soon.service.time + 604_800)]
        try soon.tick(200)
        try require(try soon.state.outbox.isEmpty, "低额度自然恢复后未撤回")
        soon.service.windows[0].used = 90
        try soon.tick(60)
        try require(try soon.titles().filter { $0 == "Codex 额度快用完了" }.count == 1, "新周期应再提醒：\(try soon.titles())")
    }
    test("usage_manager Reset：明细为空、少于数量、按到期排序、未知类型") {
        let blank = try Bench(Service(left: 2, count: 2)); try blank.tick()
        try require(blank.service.asked.count == 1 && blank.service.asked[0].reset == nil, "没有明细时由服务端选")
        let t = 1_800_000_000.0
        let list = [GuardReset(id: "never", grantedAt: 1), GuardReset(id: "late", grantedAt: 1, expiresAt: t + 900_000), GuardReset(id: "gone", expiresAt: t - 5),
                    GuardReset(id: "busy", status: "redeeming", expiresAt: t + 100), GuardReset(id: "odd", type: "unknown", expiresAt: t + 200),
                    GuardReset(id: "new", grantedAt: 9, expiresAt: t + 90_000), GuardReset(id: "old", grantedAt: 3, expiresAt: t + 90_000)]
        let sorted = try Bench(Service(left: 2, count: 9, resets: list)); try sorted.tick()
        try require(sorted.service.asked.map(\.reset) == ["old"], "选了 \(sorted.service.asked)")
        let odd = try Bench(Service(left: 2, count: 1, resets: [GuardReset(id: "x", type: "unknown")])); try odd.tick()
        try require(odd.service.asked.isEmpty, "不认识的 Reset 被用掉")
    }
    test("usage_manager Reset：过期前 3 小时，只有打开开关才用；提醒 48/24/2 小时各一次") {
        func service() -> Service { let s = Service(left: 40, count: 1); s.resets = [GuardReset(id: "r", expiresAt: s.time + 50 * 3600)]; return s }
        let off = try Bench(service())
        var stages: [String] = []
        for _ in 0..<99 {
            try off.tick(1800)
            let queued = try off.state.outbox.filter { $0.id.hasPrefix("expiry-") }
            try require(queued.count <= 1, "新的时限未替换旧的")
            if let notice = queued.first, let stage = notice.id.split(separator: "-").last, stages.last != String(stage) {
                try require(notice.validUntil == 1_800_180_000 && notice.body.contains("2027-") && !notice.body.contains("小时"), "静默期使用过时的相对时间")
                stages.append(String(stage))
            }
        }
        try require(off.service.asked.isEmpty && stages == ["48", "24", "2"], "关着：\(stages)")
        try off.tick(1801)
        try require(try !off.titles().contains { $0.contains("快过期") }, "已过期仍补发")
        let on = try Bench(service()) { $0.useExpiring = true }
        for _ in 0..<93 { try on.tick(1800) }
        try require(on.service.asked.isEmpty, "太早用掉")
        for _ in 0..<4 { try on.tick(1800) }
        try require(on.service.spent.count == 1, "没有在过期前用掉")
        try require(try !on.titles().contains { $0.contains("快过期") }, "已消费仍补发")
    }
    test("usage_manager 临期拒绝只跟随本窗口恢复，重试和成功不留旧警报") {
        for mode in ["noCredit", "nothingToReset", "refused", "unsupported"] {
            let service = Service(left: 40, count: 1)
            let end = service.time + 9_600
            service.resets = [GuardReset(id: "near", expiresAt: end)]
            service.mode = mode
            let b = try Bench(service) { $0.useExpiring = true }
            try b.tick()
            let failures = try b.state.outbox.filter { $0.id.hasPrefix("refused-") }
            try require(failures.count == 1 && failures.first?.validUntil == end, "临期被拒漏报或时限错 \(mode)")
            try b.tick(3600)
            try require(service.asked.count == 2 && (try b.state.outbox.filter { $0.id.hasPrefix("refused-") }.count) == 1, "重试重复 \(mode)")
            service.mode = "reset"
            try b.tick(3600)
            try require(try b.state.redemption?.status == "confirmed" && b.state.outbox.count == 1 && b.state.outbox.first?.done == true, "成功残留警报 \(mode)")
        }
        let b = try Bench(Service(left: 5, count: 2))
        b.service.mode = "refused"
        let end = b.service.time + 14_400
        b.service.windows.append(GuardWindow(minutes: 300, used: 90, resetsAt: end))
        try b.tick()
        b.service.windows[1].used = 1
        try b.tick(30)
        try require(try b.state.outbox.contains { $0.id.hasPrefix("refused-") }, "另一窗口恢复清错拒绝")
        b.service.windows[1].used = 95
        b.service.windows[0].used = 5
        try b.tick(30)
        try require(try !b.state.outbox.contains { $0.id.hasPrefix("refused-") }, "本窗口恢复没有清掉拒绝")
    }
    test("usage_manager 部分送达的拒绝：同窗口重试、换窗口、待确认、已恢复") {
        for next in ["refused", "switch", "reset", "dropped", "not_used"] {
            let s = Service(left: 5, count: 2)
            let a = GuardReset(id: "a", expiresAt: s.time + 1200)
            let end = s.time + 5 * 86_400
            s.resets = [a, GuardReset(id: "b", expiresAt: end)]
            let b = try Bench(s)
            s.mode = "refused"; try b.tick()
            let first = try b.store.update { state -> GuardNotice? in
                guard let i = state.outbox.firstIndex(where: { $0.id.hasPrefix("refused-") }) else { return nil }
                state.outbox[i].delivered = ["A"]
                return state.outbox[i]
            }
            guard let first else { try require(false, "未产生拒绝"); return }
            if next == "switch" { s.windows.append(GuardWindow(minutes: 300, used: 99, resetsAt: s.time + 9000)) }
            s.mode = next == "switch" ? "refused" : next == "not_used" ? "dropped" : next
            if next == "refused" { s.windows[0].used = 97 }
            try b.tick(1810)
            let warnings = try b.state.outbox.filter { $0.id.hasPrefix("refused-") }
            switch next {
            case "refused":
                var expected = first
                try require(first.body.contains("5%"), "首次百分比不准确")
                expected.body = first.body.replacingOccurrences(of: "5%", with: "3%")
                expected.validUntil = s.windows[0].resetsAt
                try require(warnings == [expected] && s.asked.last?.reset == "b", "同一窗口重试丢失回执或未更新时间")
                s.windows[0].used = 50; try b.tick(30)
                try require(try !b.state.outbox.contains { $0.id.hasPrefix("refused-") }, "二次拒绝恢复后未撤回")
            case "switch":
                try require(warnings.count == 1 && warnings.first?.id != first.id && warnings[0].delivered.isEmpty, "另一窗口沿用旧通知")
            case "reset":
                try require(try warnings.isEmpty && b.state.redemption?.status == "confirmed" && b.state.announced["refused"] == nil, "成功时未撤回")
            default:
                try require(try warnings.isEmpty && b.state.redemption?.status == "unconfirmed", "待确认时未撤回")
                if next == "not_used" {
                    s.time += 4 * 86_400
                    s.windows[0].resetsAt = s.time + 6 * 86_400
                    s.windows[0].used = 60
                    try b.tick()
                    try require(try b.state.redemption?.status == "not_used" && !b.state.outbox.contains { $0.id.hasPrefix("refused-") }, "自然恢复残留旧拒绝")
                }
            }
        }
    }
    test("usage_manager 临期提醒未送达时短暂失去明细，恢复后补一次") {
        for missing in [false, true] {
            let item = GuardReset(id: "near", expiresAt: 1_800_005_400)
            let b = try Bench(Service(left: 50, count: 1, resets: [item]), auto: false)
            try b.tick()
            let first = try b.state.outbox.filter { $0.id.hasPrefix("expiry-") }
            try require(first.count == 1, "未入队")
            if missing { b.service.count = 0 } else { b.service.resets?[0].status = "redeeming" }
            try b.tick(30)
            try require(try !b.state.outbox.contains { $0.id.hasPrefix("expiry-") }, "未撤回")
            b.service.resets = [item]; b.service.count = 1
            try b.tick(30); try b.tick(30)
            try require(try b.state.outbox.map(\.id) == first.map(\.id), "未送达后没有补发")
        }
    }
    test("usage_manager 并发：多个监控、手机与自动、两台手机、两台 Mac 都只兑换一个") {
        for round in 0..<6 {
            let service = Service(left: 5, count: 5, resets: [GuardReset(id: "a", expiresAt: 1.9e9), GuardReset(id: "b", expiresAt: 1.95e9)])
            service.delay = 30_000
            let one = try Bench(service), shared = GuardSnapshot.hash("acc")
            _ = try one.engine.refresh()
            // Even rounds: one Mac, many callers. Odd: two Macs with their own state.
            let other = round % 2 == 1 ? try Bench(service) : nil
            _ = try other?.engine.refresh()
            let stores = [one.store, other?.store ?? one.store]
            DispatchQueue.concurrentPerform(iterations: 8) { n in
                let engine = GuardEngine(store: stores[n % 2], client: service, clock: { service.time }, sleep: { _ in usleep(2000) })
                if n < 4 { try? engine.step() } else { _ = try? engine.redeem(trigger: "manual", expected: (shared, 5)) }
            }
            try require(service.spent.count == 1 && service.count == 4, "第 \(round) 轮用掉 \(service.spent.count) 个")
        }
    }
    test("usage_manager 异常：回复丢失、延迟更新、请求没到、未知结果、限流") {
        let lost = try Bench(Service(left: 5, count: 3)); lost.service.mode = "lost"; try lost.tick()
        try require(try lost.state.redemption?.status == "confirmed" && lost.service.spent.count == 1, "丢了回复：\(String(describing: try lost.state.redemption))")
        let lag = try Bench(Service(left: 5, count: 3)); lag.service.mode = "lagging"; try lag.tick()
        try require(try lag.state.redemption?.status == "confirmed" && lag.service.asked.count == 1, "延迟更新")
        for mode in ["dropped", "odd", "limited"] {
            let b = try Bench(Service(left: 5, count: 3)); b.service.mode = mode; try b.tick()
            try require(try b.state.redemption?.status == "unconfirmed", "\(mode)：\(String(describing: try b.state.redemption))")
            b.service.mode = "reset"
            for _ in 0..<30 { try b.tick(900) }
            try require(b.service.asked.count == 1 && b.service.spent.isEmpty, "\(mode)：待确认时又发了请求")
            try require(try b.titles().filter { $0 == "Codex 重置结果待确认" }.count == 1, "\(mode)：\(try b.titles())")
            try require(code { _ = try b.engine.redeem(trigger: "manual", expected: (GuardSnapshot.hash("acc"), 3)) } == "usage_unconfirmed", "手动也必须被拦")
            // 「重新核对」: the same key again, one reset in all.
            let again = try b.engine.revalidate()
            try require(try !b.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") || $0.id.hasPrefix("pending-") }, "确认后仍有待确认提醒")
            try require(again.status == "confirmed" && b.service.spent.count == 1 && Set(b.service.asked.map(\.key)).count == 1, "\(mode)：重新核对 \(again)")
        }
    }
    test("usage_manager 已受理但回读延迟，服务已受理的请求只再查询，不再提交") {
        for mode in ["blank", "alreadyRedeemed"] {
            let b = try Bench(Service(left: 5, count: 3)); b.service.mode = mode; try b.tick()
            try require(try b.state.redemption?.status == "unconfirmed", "确认前误报成功")
            for _ in 0..<3 { try b.tick(900); _ = try b.engine.revalidate() }
            try require(b.service.asked.count == 1 && (try b.state.redemption?.open) == true, "重复提交 \(mode)")
            b.service.windows[0].used = 1; b.service.count = 2
            try require(try b.engine.revalidate().status == "confirmed" && b.service.asked.count == 1, "未认出恢复")
        }
    }
    test("usage_manager 核对前周期、余额、Reset、设置变化，不能重发旧指令") {
        for change in 0..<8 {
            let b = try Bench(Service(left: 5, count: 3, resets: [GuardReset(id: "first")]))
            b.service.mode = "dropped"; try b.tick()
            b.service.mode = "reset"
            switch change {
            case 0: b.service.windows[0].resetsAt! += 900
            case 1: b.service.count = 4
            case 2: b.service.resets = [GuardReset(id: "other")]
            case 3: try b.store.updateSettings { $0.auto = false }
            case 4: b.service.time -= 600
            case 5: b.service.windows[0].minutes = nil
            case 6: b.service.windows.append(b.service.windows[0])
            default: b.service.time += 345_600
            }
            try require(try b.engine.revalidate().status == "unconfirmed" && b.service.asked.count == 1, "又提交旧指令 \(change)")
        }
    }
    test("usage_manager 再次核对被拒不能解除第一次的不确定性") {
        for mode in ["refused", "unsupported", "noCredit", "nothingToReset"] {
            let b = try Bench(Service(left: 5, count: 3)); b.service.mode = "dropped"; try b.tick()
            b.service.mode = mode
            try require(try b.engine.revalidate().status == "unconfirmed" && b.service.asked.count == 2, "解除保护 \(mode)")
            try require(try b.state.redemption?.open == true && b.store.history().filter { $0["event"] as? String == "unconfirmed" }.count == 1, "未确认日志重复")
        }
    }
    test("usage_manager 到期次数减少和自然恢复不能当作兑换成功") {
        for deadline in [true, false] {
            let time = Service(left: 5, count: 3).time
            let b = try Bench(Service(left: 5, count: 3, resets: [GuardReset(id: "r", expiresAt: time + (deadline ? 600 : 10_000))], resetsIn: 800))
            b.service.mode = "dropped"; try b.tick()
            b.service.resets = []; b.service.count = 2
            b.service.windows[0].used = 0; b.service.windows[0].resetsAt! += 86_400
            try b.tick(deadline ? 600 : 900)
            try require(try b.state.redemption?.status == "unconfirmed" && b.service.asked.count == 1, "错误确认")
            try require(!b.store.history().contains { $0["event"] as? String == "confirmed" }, "不应记录成功")
            try require(try !b.titles().contains { $0.contains("已重置") || $0.contains("已自动重置") }, "不应提醒成功")
        }
    }
    test("usage_manager 已送达待确认提醒，重新核对仍无结果不重复告警") {
        let b = try Bench(Service(left: 5, count: 3)); b.service.mode = "dropped"; try b.tick()
        try b.store.update { $0.outbox = [] }
        b.service.mode = "blank"; _ = try b.engine.revalidate()
        try require(try b.state.redemption?.status == "unconfirmed" && b.state.outbox.isEmpty, "重复提醒")
        try require(b.store.history().filter { $0["event"] as? String == "unconfirmed" }.count == 1, "重复历史")
    }
    test("usage_manager 异常：alreadyRedeemed、noCredit、nothingToReset、不支持") {
        let done = try Bench(Service(left: 5, count: 3)); done.service.mode = "alreadyRedeemed"; try done.tick()
        try require(done.service.asked.count == 1 && (try done.state.redemption?.open) == true, "没有恢复就不能当成功，也不能换 key 再发")
        for mode in ["noCredit", "nothingToReset", "unsupported"] {
            let b = try Bench(Service(left: 5, count: 3)); b.service.mode = mode; try b.tick()
            try require(try b.state.redemption?.status == "refused" && (try b.state.snapshot?.resetCount) == 3, mode)
            for _ in 0..<10 { try b.tick(60) }
            try require(b.service.asked.count == 1, "\(mode) 之后没有等待")
            try b.tick(3600)
            try require(b.service.asked.count == 2 && (try b.titles().filter { $0 == "Codex 没能自动重置" }.count) == 1, "\(mode) 重试 \(b.service.asked.count)")
        }
    }
    test("usage_manager 崩溃：请求前、请求后、核对中重启都不会多用一个") {
        struct Crash: Error {}
        final class Dying: GuardClient {
            let base: Service, after: Bool
            init(_ base: Service, after: Bool) { self.base = base; self.after = after }
            func read(details: Bool) throws -> GuardSnapshot { try base.read(details: details) }
            func consume(key: String, reset: String?) throws -> String { if after { _ = try base.consume(key: key, reset: reset) }; throw Crash() }
        }
        for after in [false, true] {
            let b = try Bench(Service(left: 5, count: 3))
            let dying = GuardEngine(store: b.store, client: Dying(b.service, after: after), clock: { b.service.time }, sleep: { b.service.time += $0 })
            try dying.refresh(); try? dying.step()
            try require(try b.state.redemption?.status == "sending", "日志应先落盘")
            try b.tick(30)
            try require(try b.state.redemption?.status == "confirmed" && b.service.spent.count == 1 && b.service.count == 2, "after=\(after)：\(String(describing: try b.state.redemption))")
        }
        for trigger in ["manual", "recentManual", "auto", "gap"] {
            let manual = trigger == "manual" || trigger == "recentManual"
            let b = try Bench(Service(left: 5, count: 3, resetsIn: trigger == "gap" ? 350 : 86_400), auto: !manual)
            let d = GuardEngine(store: b.store, client: Dying(b.service, after: false), clock: { b.service.time }, sleep: { _ in })
            _ = try? d.redeem(trigger: manual ? "manual" : "auto", expected: (GuardSnapshot.hash("acc"), 3))
            try require(try b.state.redemption?.status == "sending", "无中断记录")
            try b.tick(trigger == "recentManual" ? 30 : trigger == "gap" ? 100 : 4_000)
            try require(try b.state.redemption?.status == "unconfirmed" && b.service.asked.isEmpty, "自动补发过期授权 \(trigger)")
        }
        let abandoned = try Bench(Service(left: 5, count: 3))
        let interrupted = GuardEngine(store: abandoned.store, client: Dying(abandoned.service, after: false), clock: { abandoned.service.time })
        _ = try? interrupted.redeem(trigger: "auto")
        abandoned.service.readFailure = .signedOut; abandoned.service.time += 600
        try abandoned.engine.markAbandoned(); try abandoned.engine.markAbandoned()
        try require(try abandoned.state.redemption?.status == "unconfirmed" && abandoned.titles().filter { $0 == "Codex 重置结果待确认" }.count == 1, "离线后卡在进行中")
        let newCredit = try Bench(Service(left: 5, count: 3, resets: [GuardReset(id: "old")]))
        newCredit.service.mode = "dropped"; try newCredit.tick()
        newCredit.service.resets = [GuardReset(id: "new")]
        newCredit.service.windows[0] = GuardWindow(minutes: 10_080, used: 0, resetsAt: newCredit.service.time + 1_000_000)
        try newCredit.tick(400_000)
        try require(try newCredit.state.redemption?.status == "unconfirmed", "次数不变但原有 Reset 已不在")
        for lag in [true, false] {
            let b = try Bench(Service(left: 5, count: 3))
            let request = UUID().uuidString
            try b.store.update { $0.request = request; $0.requestAt = b.service.time; $0.requestResult = "running" }
            let d = GuardEngine(store: b.store, client: Dying(b.service, after: lag), clock: { b.service.time }, sleep: { _ in })
            _ = try? d.redeem(trigger: "manual", expected: (GuardSnapshot.hash("acc"), 3), request: request)
            try require(try b.state.redemption?.status == "sending", "模拟未留下进行中的记录")
            b.service.count = lag ? 3 : 4
            try b.tick(30); try b.tick(30)
            try require(try b.state.redemption?.status == "unconfirmed" && b.state.requestResult == "unconfirmed", "次数与余额不同步误报")
            try require(try b.titles().filter { $0 == "Codex 重置结果待确认" }.count == 1, "未确认未提醒或重复提醒")
            try require(b.store.history().filter { $0["event"] as? String == "unconfirmed" }.count == 1, "未确认历史不正确")
            if lag {
                b.service.count = 2; try b.tick(30)
                try require(try b.state.requestResult == "confirmed" && b.service.asked.count == 1, "监控核对未更新手机回执")
            }
        }
        // Never sent, and by the time the Mac is back the week restarted on its own: no reset is spent.
        let late = try Bench(Service(left: 5, count: 3))
        let dying = GuardEngine(store: late.store, client: Dying(late.service, after: false), clock: { late.service.time }, sleep: { _ in })
        try dying.refresh(); try? dying.step()
        late.service.windows = [GuardWindow(minutes: 10_080, used: 0, resetsAt: late.service.time + 1_000_000)]
        late.service.time += 400_000
        try late.engine.markAbandoned()
        try require(try late.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") }, "未复现遗留的待确认提醒")
        try late.tick()
        try require(try !late.state.outbox.contains { $0.id.hasPrefix("unconfirmed-") || $0.id.hasPrefix("pending-") }, "自然恢复后仍有待确认提醒")
        try require(late.service.asked.isEmpty && (try late.state.redemption?.status) == "not_used", "自然恢复后又发了旧请求")
    }
    test("usage_manager 账号：登录过期、换账号、接口失败、睡眠醒来") {
        let b = try Bench(Service(left: 5, count: 3)); b.service.account = "someone"; try b.tick(); try b.tick(60)
        try require(b.service.asked.isEmpty && (try b.titles()) == ["Codex 换了账号"], "换账号：\(try b.titles())")
        let out = try Bench(Service(left: 50, count: 3)); try out.tick()
        out.service.readFailure = .signedOut
        try out.store.update { $0.failingSince = out.service.time + 86400 }
        for _ in 0..<8 { try? out.tick(600) }
        let s = try out.state
        try require(s.failures == 8 && s.error == "signed_out" && s.snapshot?.windows.first?.left == 50 && s.outbox.count == 1, "登录过期：\(s.failures) \(s.outbox.map(\.title))")
        try require(GuardRules.pause(GuardSettings(), s, now: 0, jitter: 1) == 1800, "退避上限")
        out.service.readFailure = nil; out.service.windows[0].used = 95
        try out.tick(8 * 3600)   // the Mac slept
        try require(out.service.spent.count == 1 && (try out.state.failures) == 0, "醒来后没有恢复")
    }
    test("usage_manager 手动：确认的内容变了就不兑换；冷却；关闭自动后不再执行") {
        let b = try Bench(Service(left: 40, count: 2), auto: false); try b.tick()
        let me = GuardSnapshot.hash("acc")
        try require(code { _ = try b.engine.redeem(trigger: "manual", expected: (me, 3)) } == "usage_changed", "数量变了")
        try require(code { _ = try b.engine.redeem(trigger: "manual", expected: ("0000", 2)) } == "usage_changed", "账号变了")
        try require(try b.engine.redeem(trigger: "manual", expected: (me, 2)).status == "confirmed", "手动兑换")
        try require(code { _ = try b.engine.redeem(trigger: "manual", expected: (me, 1)) } == "usage_cooldown", "冷却")
        b.service.windows[0].used = 97
        for _ in 0..<30 { try b.tick(60) }
        try require(b.service.spent.count == 1, "自动关着却兑换了")
        // Used up with a reset unused and automatic off: the owner hears that credits would be next.
        b.service.windows[0].used = 100; try b.tick(60)
        try require(try b.state.outbox.last?.body.contains("还有 1 次 Reset 没用") == true, "提醒：\(String(describing: try b.state.outbox.last))")
        let cool = try Bench(Service(left: 5, count: 3)); try cool.tick(); cool.service.windows[0].used = 99
        try cool.tick(60); try require(cool.service.spent.count == 1, "冷却期内又兑换")
        try cool.store.update { $0.cooldownUntil = 9_000_000_000 }
        try cool.tick(60); try require(cool.service.spent.count == 1, "异常时间覆盖了近期冷却")
        try cool.tick(86_400)
        try require(cool.service.spent.count == 2, "冷却后仍可兑换")
        try b.engine.dismiss()
    }
    test("usage_manager 设置、严格保护、静默时段、固定的 key") {
        var s = GuardSettings()
        for bad in [["threshold": 0], ["threshold": 31], ["threshold": true], ["auto": 1], ["nope": 1], ["warn": 5]] as [[String: Any]] {
            try require(code { try s.apply(bad) } == "bad_request" && s == GuardSettings(), "接受了 \(bad)")
        }
        try s.apply(["monitor": true, "auto": true, "threshold": 10, "strict": true]); s.account = "a"
        try require(s.auto && s.threshold == 10, "设置");
        var st = GuardState()
        func snap(_ left: Double, _ count: Int?) { st.snapshot = GuardSnapshot(at: 0, account: "a", windows: [GuardWindow(minutes: 10_080, used: 100 - left, resetsAt: 9_000)], resetCount: count) }
        snap(50, 1); try require(GuardRules.hold(s, st, now: 0) == nil, "额度够")
        snap(5, 1); try require(GuardRules.hold(s, st, now: 0) == "reset_due", "该等重置")
        snap(5, nil); try require(GuardRules.hold(s, st, now: 0) == "count_unknown", "数量未知")
        snap(0, 0); try require(GuardRules.hold(s, st, now: 0) == nil, "默认允许 Credits")
        s.credits = false; try require(GuardRules.hold(s, st, now: 0) == "no_credits", "不允许 Credits")
        st.released = 9_000
        try require(GuardRules.hold(s, st, now: 0) == "no_credits", "老版本无账号的放行不能套用")
        st.releasedFor = GuardRules.releaseScope(s, st, now: 0)
        try require(GuardRules.hold(s, st, now: 0) == nil, "手动放行")
        for change in 0..<8 {
            var copy = st
            switch change {
            case 0: copy.snapshot?.account = "b"
            case 1: copy.snapshot?.windows[0].minutes = 300
            case 2: copy.snapshot?.windows[0].resetsAt = 18_000
            case 3: copy.snapshot?.at = 6
            case 4: copy.snapshot?.at = -900
            case 5: copy.error = "signed_out"
            case 6: copy.snapshot?.windows[0].resetsAt = nil
            default: copy.snapshot = nil
            }
            try require(GuardRules.hold(s, copy, now: 0) != nil, "换账号、周期或不确定时继续放行")
        }
        try s.apply(["monitor": false]); try require(!s.auto && s.account == nil, "关监控也关自动")
        try require(GuardRules.quiet(s, hour: 23) && GuardRules.quiet(s, hour: 6) && !GuardRules.quiet(s, hour: 7) && !GuardRules.quiet(s, hour: 21), "静默时段")
        let key = GuardRules.key(account: "a", reset: "r", resetsAt: 1)
        try require(key == GuardRules.key(account: "a", reset: "r", resetsAt: 2) && key != GuardRules.key(account: "a", reset: "q", resetsAt: 1) && UUID(uuidString: key) != nil, "key")
    }
    test("usage_manager 账号或确认记录变化，旧确认不生效、无账号不继承明细") {
        let b = try Bench(Service(left: 5, count: 3, resets: [GuardReset(id: "r")]))
        b.service.mode = "dropped"; try b.tick()
        guard let record = try b.state.redemption else { try require(false, "no request"); return }
        var hold = try b.state, settings = try b.store.settings()
        settings.strict = true
        hold.released = hold.snapshot?.lowest?.resetsAt
        hold.releasedFor = GuardRules.releaseScope(settings, hold, now: b.service.time)
        try require(hold.releasedFor != nil && GuardRules.hold(settings, hold, now: b.service.time) == nil, "没有对原记录放行")
        hold.redemption?.status = "sending"
        try require(GuardRules.hold(settings, hold, now: b.service.time) == "redeeming", "不同状态沿用旧放行")
        hold.redemption?.status = "unconfirmed"; hold.redemption?.id = UUID().uuidString
        try require(GuardRules.hold(settings, hold, now: b.service.time) == "unconfirmed", "新记录沿用旧放行")
        try require(code { try b.engine.dismiss(expected: UUID().uuidString) } == "usage_changed", "核销了别的确认")
        try require(try b.state.redemption?.open == true && b.store.settings().auto, "旧操作改变自动重置")
        try b.engine.dismiss(expected: record.id)
        try require(try b.state.redemption?.open == false && !b.store.settings().auto, "核销未生效")
        try b.store.update { $0.released = 123; $0.releasedFor = "old" }
        b.service.account = nil; _ = try b.engine.refresh(details: false)
        try require(try b.state.snapshot?.resets == nil && b.state.releasedFor == nil, "向未知账号沿用明细和放行")
    }
    test("usage_manager Claude Code：只发送最近重新核实的结果，未送达的旧提醒随读数撤销") {
        var state = GuardState(), s = GuardSettings(); s.monitor = true; s.lang = "zh-Hans"
        func see(_ used: Double, _ resets: Int?, at: Double, kind: String = "weekly") {
            let w = UsageWindow(kind: kind, usedPercent: used, resetsAt: resets)
            GuardEngine.claudeNotices(&state, UsageEngine(status: "ok", windows: [w], fetchedAt: at), settings: s, now: at)
        }
        see(50, 100_000, at: 1); see(90, 100_000, at: 2)
        try require(state.outbox.map(\.title) == ["Claude Code 额度快用完了"], "低额度提醒缺失")
        let first = state.outbox[0].id
        state.outbox[0].delivered = ["one"]
        see(92, 100_001, at: 3)
        try require(state.outbox.count == 1 && state.outbox[0].id == first && state.outbox[0].body.contains("8%") &&
                    state.outbox[0].delivered == ["one"] && state.outbox[0].validUntil == 100001, "重复或没更新读数")
        see(99.5, 100_000, at: 4); see(100, 100_000, at: 5)
        try require(state.outbox.map(\.title) == ["Claude Code 额度已用完"], "已用完还发低额度提醒")
        try require(state.outbox[0].current(at: 605) && !state.outbox[0].current(at: 606), "不可延期旧读数")
        see(2, 700_000, at: 100_050); see(3, 700_000, at: 100_060)
        try require(state.outbox.map(\.title) == ["Claude Code 额度已恢复"] && state.outbox[0].verifiedAt == 100060, "恢复后仍积压或重复发")
        state.outbox.removeAll()
        see(4, 700_001, at: 100_070)
        try require(state.outbox.isEmpty, "送达后重复提醒")
        see(91, 700_000, at: 100_080); see(50, 700_000, at: 100_090); see(94, 700_000, at: 100_100)
        try require(state.outbox.count == 1 && state.outbox[0].body.contains("6%"), "完全未送达的情况要重新提醒")
        state = GuardState(); see(90, 100, at: 1, kind: "session")
        try require(state.outbox.isEmpty, "5 小时窗口快用完不打扰")
        see(100, nil, at: 2, kind: "session"); let missing = state.outbox.first?.id
        see(100, 100, at: 3, kind: "session")
        try require(missing != nil && state.outbox.count == 1 && state.outbox[0].id == missing &&
                    state.outbox[0].current(at: 99) && !state.outbox[0].current(at: 100), "补回窗口时间或截止时间有误")
    }
    test("usage_manager Claude Code：缺失、过期、重复、其他窗口耗尽、退出时不误报恢复") {
        var state = GuardState(), s = GuardSettings(); s.monitor = true
        func read(_ windows: [UsageWindow], at: Double = 1000, stale: Bool = false) {
            let engine = UsageEngine(status: "ok", windows: windows, fetchedAt: at, stale: stale)
            GuardEngine.claudeNotices(&state, engine, settings: s, now: 1000)
        }
        let full = UsageWindow(kind: "session", usedPercent: 0, resetsAt: 18_000)
        let empty = UsageWindow(kind: "session", usedPercent: 100, resetsAt: 1400)
        let busy = UsageWindow(kind: "weekly", usedPercent: 100, resetsAt: 405_000)
        let fresh = UsageWindow(kind: "weekly", usedPercent: 4, resetsAt: 605_000)
        read([empty])
        try require(state.outbox.count == 1 && state.outbox[0].current(at: 1000), "缺少用完告警")
        state.outbox[0].delivered = ["one"]
        func dormant() -> Bool { state.outbox.count == 1 && !state.outbox[0].current(at: 1000) && state.outbox[0].delivered == ["one"] }
        read([full], at: 399); try require(dormant(), "过时数据")
        read([empty]); read([full], at: 1006); try require(dormant(), "未来数据")
        read([empty]); read([full], stale: true); try require(dormant(), "失败时退回缓存")
        read([empty]); read([empty, full]); try require(dormant(), "重复窗口")
        read([empty]); read([fresh]); try require(dormant(), "漏一个窗口")
        read([empty]); read([UsageWindow(kind: "session", usedPercent: .nan)]); try require(dormant(), "无效百分比")
        read([empty]); read([UsageWindow(kind: "session", usedPercent: 0, resetsAt: 998)]); try require(dormant(), "重置时刻已过")
        read([empty]); try require(state.outbox[0].delivered == ["one"] && state.outbox[0].current(at: 1000), "部分送达记录丢失")
        read([empty, busy]); read([full, busy])
        try require(state.outbox.count == 1 && !state.outbox[0].done && state.outbox[0].id.contains("weekly"), "周额度仍然耗尽")
        read([full, fresh]); read([full, fresh])
        try require(state.outbox.count == 1 && state.outbox[0].done, "两个窗口恢复不应重复")
        GuardEngine.claudeNotices(&state, .signedOut, settings: s, now: 1000)
        try require(state.outbox.isEmpty && state.announced.isEmpty, "退出后沿用旧提醒")
        read([busy]); s.notifyClaude = false; read([busy])
        try require(state.outbox.isEmpty && state.announced.isEmpty, "关闭开关仍然提醒")
    }
    test("usage_manager Claude Code：跨夜、跨额度窗口重新确认恢复，部分送达只补给未收到的手机") {
        var s = GuardSettings(); s.monitor = true
        for missing in [true, false] {
            var state = GuardState()
            func tick(_ used: Double, at: Double, end: Int?) {
                let reading = UsageWindow(kind: "session", usedPercent: used, resetsAt: end)
                GuardEngine.claudeNotices(&state, UsageEngine(status: "ok", windows: [reading], fetchedAt: at), settings: s, now: at)
            }
            tick(100, at: 1000, end: 1400)
            state.outbox.removeAll()
            tick(4, at: 1500, end: missing ? nil : 19_500)
            guard let back = state.outbox.first, back.done else { try require(false, "没有生成恢复通知"); return }
            state.outbox[0].delivered = ["phone"]
            try require(!back.current(at: 2300), "旧读数到早上不能直接发")
            tick(70, at: 6000, end: 23_900)
            tick(75, at: 33_900, end: 42_000)
            let fresh = state.outbox.first
            try require(state.outbox.count == 1 && fresh?.id == back.id && fresh?.delivered == ["phone"] &&
                        fresh?.current(at: 33_901) == true && fresh?.at == 1500, "跨窗口或剩余不足一半后丢掉恢复记录")
            tick(80, at: 88_000, end: 91_000)
            try require(!state.outbox[0].current(at: 88_001), "恢复通知不能延长一天上限")
            tick(100, at: 88_100, end: 91_000)
            try require(!state.outbox.contains(where: { $0.done }), "再次耗尽还会报恢复")
        }
    }
    test("usage_manager history 只认完整近期记录，半行和损坏不能掩盖下一次追加") {
        let b = try Bench(Service(left: 80, count: 2)), now = b.service.time
        let path = b.root + "/history.jsonl"
        try require(try b.store.readHistory(now: now).isEmpty, "新日志")
        func save(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
        let valid = #"{"type":"usage","t":1800000000}"#
        try save(valid)
        try require((try? b.store.readHistory(now: now)) == nil, "半行被当成成功")
        b.store.log("error", ["error":"fixture"], at: now)
        try require(try b.store.readHistory(now: now).compactMap { $0["type"] as? String } == ["error"], "半行与追加相连")
        try save("bad\n" + valid + "\n" + #"{"t":true,"type":"usage"}"# + "\n" + valid + "\n" + String(valid.prefix(5)))
        try require(try b.store.readHistory(now: now).count == 2 && b.store.readHistory(limit: 1, now: now).count == 1 &&
                    b.store.readHistory(limit: -1, now: now).isEmpty, "坏行和错误上限")
        try save(valid + "\nbroken\n")
        try require((try? b.store.readHistory(now: now + 91 * 86_400)) == nil, "过期和损坏混在一起时不能当成空")
        try save(valid + "\n")
        try require((try? b.store.readHistory(now: now - 6)) == nil, "全为未来记录也应报错")
        try require(try b.store.readHistory(now: now + 91 * 86_400).isEmpty, "超过90天仍然可见")
        b.store.log("notice", [:], at: now + 91 * 86_400)
        try require(b.store.history().count == 1, "未超1MB时也要清过期记录")
    }
    test("usage_manager history 限量读写、并发轮换，管道和链接不阻塞") {
        let b = try Bench(Service(left: 80, count: 2)), now = b.service.time
        let store = b.store, path = b.root + "/history.jsonl", url = URL(fileURLWithPath: path)
        try require(mkfifo(path, 0o600) == 0, "创建管道")
        store.log("error", [:], at: now)
        try require((try? store.readHistory(now: now)) == nil, "不能读管道")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: b.root + "/settings.json")
        store.log("error", [:], at: now)
        try require((try? store.readHistory(now: now)) == nil && (try? store.settings()) != nil, "不能读写链接")
        try FileManager.default.removeItem(at: url)
        var seed = Data(repeating: 65, count: 3 << 20)
        seed.append(Data("\n{\"t\":1800000000,\"type\":\"usage\"}\n".utf8))
        try seed.write(to: url)
        try require(try store.readHistory(now: now).count == 1, "超大文件末尾记录")
        DispatchQueue.concurrentPerform(iterations: 16) { n in store.log("notice", ["i": n], at: now) }
        let all = try store.readHistory(now: now)
        try require(all.count == 17 && Set(all.compactMap { $0["i"] as? Int }) == Set(0..<16), "并发覆盖")
        try require(try Data(contentsOf: url).count < 1 << 20, "未清理超大日志")
    }
    test("usage_manager history 读者打开后发生原子替换，旧文件仍可读，轮换压力不丢记录") {
        let b = try Bench(Service(left: 75, count: 1)), now = b.service.time
        let path = b.root + "/history.jsonl", store = b.store, url = URL(fileURLWithPath: path)
        let seed = Data("{\"type\":\"usage\",\"t\":1800000000}\n".utf8)
        try seed.write(to: url)
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        try require(fd >= 0, "打开记录")
        defer { close(fd) }
        try seed.write(to: url, options: .atomic)
        var info = stat()
        try require(fstat(fd, &info) == 0 && info.st_nlink == 0, "须实际替换旧文件")
        try require(try store.readHistory(openFile: fd, limit: 2, now: now).count == 1, "仍然能读旧快照")
        let extra = b.root + "/linked.jsonl"
        try FileManager.default.linkItem(atPath: path, toPath: extra)
        try require((try? store.readHistory(now: now)) == nil, "不读多重硬链接")
        try FileManager.default.removeItem(atPath: extra)
        // Force compaction at less than 1 MiB with more than 5,000 good rows.
        var rows = Data("damaged\n".utf8)
        for _ in 0..<5050 { rows.append(seed) }
        try rows.write(to: url)
        store.log("error", [:], at: now)
        try require(try Data(contentsOf: url).split(separator: 10).count == 5051, "提前截掉了有效记录")
        let failed = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            if worker == 0 {
                // Every append compacts another expired first row.
                for n in 0..<40 {
                    var snapshot = Data("{\"type\":\"usage\",\"t\":1000}\n".utf8)
                    snapshot.append(seed)
                    do { try snapshot.write(to: url, options: .atomic) } catch { failed.signal() }
                    store.log("usage", ["n": n], at: now)
                }
            } else {
                for _ in 0..<300 {
                    if (try? store.readHistory(limit: 1, now: now).isEmpty) != false { failed.signal() }
                }
            }
        }
        try require(failed.wait(timeout: .now()) == .timedOut, "边整理边读出现误报")
    }
    test("usage_manager 真实进程（假 codex）：RPC、监控、重复点按、中途被杀、登录失效、清理") {
        let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/usage_manager.py"], timeout: 300)
        try require(result.code == 0, "usage_manager 检查失败：\(result.out)\(result.err)")
        print(result.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
