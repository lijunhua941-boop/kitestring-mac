import Foundation
import Darwin

/// Driven by the menu bar App's existing refresh. Never run by list, RPC or a new service.
/// Only opted-in phones get an alert. Keep events separate from session push cooldowns.
public enum ToolAlerts {
    public static func refresh() {
        let paths = Paths()
        let board = ToolBoard(home: paths.home)
        guard board.configured, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            guard board.enabled else { check(); return }
            let file = board.root + "/presence.json"
            let stamp = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            if let stamp, (-5..<55).contains(-stamp.timeIntervalSinceNow) { check(); return }
            // The monitor only reads local evidence and checks versions. No SSH or installation.
            // It takes its own non-blocking lock and never stalls the menu or the alert sender.
            DispatchQueue.global(qos: .background).async {
                _ = try? command(board.executable, ["_sample"], timeout: 235, outputLimit: 4096)
            }
            check()
        }
    }

    private struct Delivery: Codable, Equatable {
        var announced = Set<String>()
        var latest = [String: String]()
        var attempted: Date?
        /// When each item was last delivered. Optional: history written by 0.25.0 has none.
        var sent: [String: Date]?
    }
    private struct History: Codable, Equatable {
        var firstSeen = [String: Date]()
        var delivered = [String: Delivery]()
    }
    private struct Event {
        let title: String
        let message: String
        let done: Bool
    }

    /// The CLI test harness uses its own install, clock, registered phones and loopback relay.
    public static func check(at time: Date = Date(), volume: (total: Int64, free: Int64)? = nil) {
        let paths = Paths()
        let board = ToolBoard(home: paths.home)
        guard board.configured else { return }
        let registry = PushRegistry(paths: paths)
        let devices = registry.load().devices.filter { $0.toolAlerts == true }
        guard !devices.isEmpty, let relay = Push.relay(paths) else { return }
        let lock = open(board.root + "/alerts.lock", O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        var stamps: [String: Date] = [:]
        guard flock(lock, LOCK_EX | LOCK_NB) == 0,
              let full = board.report(paths: paths, now: time, volume: volume, observations: { stamps = $0 }),
              var rows = full["rows"] as? [String: ToolBoard.Object] else { return }
        let path = board.root + "/alerts.json"
        let data = try? JSONSerialization.data(withJSONObject: board.read(path))
        let old = data.flatMap { try? JSONDecoder().decode(History.self, from: $0) } ?? History()
        var history = old
        defer {
            if history != old, let bytes = try? JSONEncoder().encode(history) {
                try? atomicWrite(bytes, to: path)
            }
        }
        // Only what stops work and needs the owner may interrupt; everything else waits in the tool
        // center. Each item: its name, how long it must last, and how long it then stays silent even
        // if it recovers and fails again.
        let hour = 3600.0
        var labels: [String: (name: String, hold: Double, silence: Double)] = [
            "claude": ("Claude Code 需要重新登录", 120, hour), "codex": ("Codex 需要重新登录", 120, hour),
            "disk": ("磁盘可用空间过低，请查看硬盘", 120, 6 * hour), "exit": ("网络出口已超过 10 分钟未确认恢复", 30, 6 * hour),
            "collector": ("工具状态采集已停止", 300, 6 * hour)]
        // Each of these is said once by itself, also when a lack of space was already announced.
        let room = volume.map { Disk.level(free: $0.free, floor: Disk.floor(paths)) } ?? Disk.level(paths)
        if room == 2 { labels["disk"]?.name = "内置硬盘空间不足，已暂停新的构建和测试" }
        labels["disk_full"] = ("内置硬盘快满了，请尽快处理", 120, 6 * hour)
        rows["disk_full"] = ["state": room == 3 ? "blocked" : "ok", "level": room == 3 ? "act" : "ok"]
        let down = Disk.hurt(paths)?.services ?? []
        labels["disk_service"] = ("清理后有服务停了（" + down.joined(separator: "、") + "），自动清理已关闭", 0, 6 * hour)
        rows["disk_service"] = ["state": down.isEmpty ? "ok" : "blocked", "level": down.isEmpty ? "ok" : "act"]
        // One peer reports a loss of visibility. A missing route alone cannot prove a power cut.
        if let us = full["machine"] as? String, let peer = ["A":"B","B":"C","C":"A"][us],
           rows["visible"+us]?["state"] as? String == "ok" {
            labels["visible"+peer] = ("Mac " + peer + " 连不上已超过 10 分钟", 600, 6 * hour)
        }
        let present = Set(labels.keys.filter { rows[$0]?["level"] as? String == "act" })
        history.firstSeen = history.firstSeen.filter { present.contains($0.key) && $0.value <= time }
        for id in present where history.firstSeen[id] == nil { history.firstSeen[id] = time }
        let registered = Set(devices.map(\.deviceId))
        history.delivered = history.delivered.filter { registered.contains($0.key) }
        let urgent = present.filter { id in
            guard let first = history.firstSeen[id], let rule = labels[id],
                  time.timeIntervalSince(first) >= rule.hold else { return false }
            // Reading one cached sample twice is one observation: a second, newer sample must agree.
            let kind = ["claude","codex"].contains(id) ? "login" : id.hasPrefix("visible") ? "visible" : id
            guard ["login","visible","exit"].contains(kind) else { return true }
            return (stamps[kind] ?? .distantPast) > first
        }
        let origin = (full["machine"] as? String).map { "Mac " + $0 } ?? "Mac"
        var results: [(group:String, key:String, event:Event)] = []
        for group in ["fleet","versions"] {
            let item = board.read(board.root + "/upgrade-" + group + ".json")
            guard let key = item["id"] as? String, UUID(uuidString: key) != nil,
                  let action = item["action"] as? String, action.hasPrefix("upgrade"), ToolBoard.actions.contains(action),
                  let when = item["at"] as? String, let date = ActivityRecord.date(when),
                  var status = item["outcome"] as? String, (-5...86400).contains(time.timeIntervalSince(date)) else { continue }
            if status == "pending" {
                let receipt = board.read(board.root + "/" + key + ".json")
                if receipt["id"] as? String == key, receipt["action"] as? String == action,
                   let final = receipt["outcome"] as? String, ["ok","unknown","failed"].contains(final) {
                    status = final
                } else {
                    guard !board.running(key, Int(time.timeIntervalSince(date))) else { continue }
                    status = "unknown"
                }
            }
            guard ["ok","unknown","failed"].contains(status) else { continue }
            let names = ["upgrade-a": "Mac A", "upgrade-b": "Mac B", "upgrade-c": "Mac C", "upgrade-all": "A、B、C"]
            let title = (names[action] ?? origin) + (status == "ok" ? " · 版本已复核" : " · 升级需复查")
            let event = Event(title: title, message: status == "ok" ? "两款命令行工具已核实。新会话使用当前版本。" :
                            "请在接管中心查看原任务和版本，避免重复升级。", done: status == "ok")
            results.append((group,key,event))
        }
        guard let host = try? State(paths).inspect()?.hostId.lowercased(), validUUID(host) else { return }
        for device in devices {
            var delivery = history.delivered[device.deviceId] ?? Delivery()
            defer { history.delivered[device.deviceId] = delivery }
            // Only a positive recovery rearms an alert. An unavailable sample cannot clear it.
            delivery.announced = delivery.announced.filter { !["ok","idle","installed"].contains(rows[$0]?["state"] as? String ?? "") }
            if let last = delivery.attempted, (0..<30).contains(time.timeIntervalSince(last)) { continue }
            let pending = urgent.subtracting(delivery.announced).filter { id in
                guard let last = delivery.sent?[id], let rule = labels[id] else { return true }
                return !(0..<rule.silence).contains(time.timeIntervalSince(last))
            }
            let result = results.first { delivery.latest[$0.group] != $0.key }
            let event: Event
            if let result {
                event = result.event
                if event.done && device.done == false {
                    delivery.latest[result.group] = result.key
                    continue
                }
            } else {
                guard !pending.isEmpty else { continue }
                let message = pending.sorted().compactMap { labels[$0]?.name }.joined(separator: "、")
                event = Event(title: origin + " 需要你处理", message: message + "。", done: false)
            }
            delivery.attempted = time
            // Existing sessionless relay kinds. Detail travels only inside an opted-in encrypted brief.
            let responses = PushSender.send([device], relay: relay, registry: registry) { device in
                let base: [String:Any] = ["kind":event.done ? "done":"waiting","mac":host]
                return Brief.withEnc(base, device: device, session: nil, plain: ["title":event.title,"body":event.message])
            }
            // Retry when the network is down. A delivered alert must not repeat on every refresh.
            guard let code = responses[device.deviceId], (200...299).contains(code) else { continue }
            if let result { delivery.latest[result.group] = result.key }
            else {
                delivery.announced.formUnion(pending)
                delivery.sent = (delivery.sent ?? [:]).merging(pending.map { ($0, time) }) { $1 }
            }
        }
    }
}
