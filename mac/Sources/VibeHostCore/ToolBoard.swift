import Foundation
import Darwin
import CoreFoundation
import CryptoKit

/// Optional, owner-installed integration. The hot list path never spawns a process.
struct ToolBoard {
    let home: String
    var root: String { home + "/.local/state/kite-tools" }
    var executable: String { home + "/bin/kite-tools" }
    static let actions = ["inspect", "links", "agents", "guardian", "versions", "versions-all", "upgrade", "upgrade-all", "upgrade-a", "upgrade-b", "upgrade-c", "restore-tools"]
    static let cached = ["home", "peerA", "peerB", "peerC", "relay", "jobs", "browser", "project", "transfer", "delivery", "signing", "bridge", "skills", "mirrorAX", "mirrorScreen", "deviceCheck", "pastJobs"]
    static let states = ["ok", "warning", "blocked", "unknown", "stale", "idle", "busy", "pending", "installed", "absent", "failed", "optional"]
    typealias Object = [String: Any]

    /// The one place that decides how loud a state is: "act" needs the owner, "note" is only worth
    /// knowing. Nothing for a healthy, unknown or merely aged row. The phone and the alerts read this.
    static func level(_ id: String, rows: [String: Object], state: String) -> String? {
        guard ["blocked","absent","failed","warning"].contains(state) else { return nil }
        // AgentLink's summary repeats a lost login that has its own row.
        if id == "agent", ["claude","codex"].contains(where: { rows[$0]?["state"] as? String == "blocked" }) { return nil }
        let needsOwner = ["claude","codex","collector","assistant","disk","exit","remote","relay","visibleA","visibleB","visibleC"]
        return state != "warning" && needsOwner.contains(id) ? "act" : "note"
    }

    /// After a login from the phone: note the time and ask the desktop monitor for a new sample.
    func loginFinished(_ provider: String) {
        guard configured, ["claude","codex"].contains(provider) else { return }
        if let json = try? JSONSerialization.data(withJSONObject: ["at": Date().ISO8601Format()]) {
            try? atomicWrite(json, to: root + "/login-" + provider + ".json")
        }
        _ = try? command("/bin/launchctl", ["kickstart", "gui/\(getuid())/com.agentlink.monitor"], timeout: 3, outputLimit: 1024)
    }

    private func owned(_ path: String, directory: Bool = false) -> Bool {
        var s = stat()
        return lstat(path, &s) == 0 && s.st_uid == getuid() && s.st_mode & 0o077 == 0 &&
            s.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
    }
    var configured: Bool { owned(root, directory: true) && owned(root + "/enabled-v1") }
    var enabled: Bool {
        configured && owned(executable) && access(executable, X_OK) == 0 && owned(root + "/versions.py")
    }
    private var managed: [(String,String,mode_t)] {
        [(root + "/versions.py","versions.py",0o600),
         (home + "/.claude/skills/kite-tools/SKILL.md","SKILL.md",0o600),
         (home + "/.codex/skills/kite-tools/SKILL.md","SKILL.md",0o600),
         (executable,"kite-tools",0o700)]
    }
    private func missing(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) != 0 && errno == ENOENT
    }
    private var hasRecovery: Bool {
        owned(root + "/recovery", directory: true) && owned(root + "/recovery/files.json")
    }
    private func bytes(_ path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == getuid(), s.st_mode & S_IFMT == S_IFREG,
              s.st_mode & 0o022 == 0, s.st_size > 0, s.st_size <= 65536,
              let data = try? handle.read(upToCount: 65537), data.count == s.st_size else { return nil }
        return data
    }
    func read(_ path: String) -> Object {
        guard let data = bytes(path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? Object else { return [:] }
        return obj
    }
    // Each process owns a lease. After the launch grace period a missing
    // lease means a reboot or an interrupted check, never successful work.
    func running(_ id: String, _ age: Int) -> Bool {
        guard age >= 0 else { return false }
        if age < 30 { return true }
        let fd = open(root + "/" + id + ".lease", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }
    static let loginTTL = 1200
    static func sampleAge(_ raw: Any?, now: Date, format: ISO8601DateFormatter) -> Int {
        guard let string = raw as? String, string.count < 48 else { return -1 }
        format.formatOptions = string.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let date = format.date(from: string) else { return -1 }
        let d = now.timeIntervalSince(date)
        return d >= -5 && d < 315360000 ? max(0, Int(d)) : -1
    }
    struct AgentSample {
        var raw: Object, age: Int
        var login: [String: Bool] = [:], pending: [String: Int] = [:]
        func confirmed(_ agent: String) -> Bool? {
            (0...ToolBoard.loginTTL).contains(age) && pending[agent] == nil ? login[agent] : nil
        }
    }
    /// Share the exact same freshness, type and context checks with doctor. A newer
    /// login is pending verification; an old negative must not cause a second login.
    func agentSample(now: Date = Date()) -> AgentSample {
        let format = ISO8601DateFormatter()
        let raw = read(home + "/.local/state/agentlink/status.json")
        let a = raw["schema"] as? String == "agentlink.status/1" && raw["context"] as? String == "gui" ? raw : [:]
        let elapsed = Self.sampleAge(a["checked_at"], now: now, format: format)
        var sample = AgentSample(raw: a, age: a["stale"] as? Bool == true ? -1 : elapsed)
        for id in ["claude", "codex"] {
            if let row = a[id] as? Object, row["installed"] as? Bool != false,
               let b = row["logged_in"] as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() {
                sample.login[id] = b.boolValue
            }
            let login = Self.sampleAge(read(root + "/login-" + id + ".json")["at"], now: now, format: format)
            if (0...Self.loginTTL).contains(login), login <= sample.age || sample.age < 0 { sample.pending[id] = login }
        }
        return sample
    }

    static func capacity(free: Int64, total: Int64, least: Int64 = 0) -> String {
        guard total > 0, free >= 0, free <= total else { return "unknown" }
        if MachineStatus.diskLow(free: free, total: total) { return "blocked" }
        if Disk.level(free: free, floor: least) >= 2 { return "blocked" }   // the owner hears about it
        return free < max(40_000_000_000, least) ? "warning" : "ok"
    }

    func report(paths: Paths, now: Date = Date(), volume: (total: Int64, free: Int64)? = nil,
                observations: (([String: Date]) -> Void)? = nil) -> Object? {
        guard configured else { return nil }
        var rows = [String: Object]()
        let format = ISO8601DateFormatter()
        func age(_ raw: Any?) -> Int { Self.sampleAge(raw, now: now, format: format) }
        func put(_ id: String, _ value: String, _ seconds: Int = 0, _ ttl: Int = 60, _ count: Int = -1) {
            let state = seconds < 0 || !Self.states.contains(value) ? "unknown" : seconds > ttl ? "stale" : value
            rows[id] = ["state": state, "age": seconds, "count": min(999999, max(-1, count)), "ttl": ttl]
        }
        func outcome(_ value: Any?) -> String {
            guard let b = value as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() else { return "unknown" }
            return b.boolValue ? "ok" : "blocked"
        }
        let sample = agentSample(now: now), a = sample.raw, checked = sample.age
        let overall = a["overall"] as? String ?? "unknown"
        // A failed live call is kept by AgentLink for 24 hours. It is history, not a lost login.
        let codes = (a["issues"] as? [Object] ?? []).filter { $0["severity"] as? String == "error" }.compactMap { $0["code"] as? String }
        let historic = overall == "blocked" && !codes.isEmpty && codes.allSatisfy { $0.hasPrefix("live_") || $0.hasPrefix("cross_") }
        let live = a["live"] as? [String: Object]
        var summary = ["ok", "blocked", "attention"].contains(overall) ? (overall == "attention" || historic ? "warning" : overall) : "unknown"
        let providers = ["claude", "codex"]
        let resolving = !codes.isEmpty && codes.allSatisfy { code in
            providers.contains { sample.pending[$0] != nil &&
                (code == $0 + "_logged_out" || code == "live_" + $0 + "_failed") }
        }
        let lost = providers.contains { sample.login[$0] == false && sample.pending[$0] == nil }
        if !sample.pending.isEmpty && !lost && (overall == "ok" || (overall == "blocked" && resolving)) {
            summary = "pending"
        } else if overall == "ok" {
            // A headline is never evidence of the two logins on its own.
            if providers.contains(where: { sample.login[$0] == false }) { summary = "blocked" }
            else if !providers.allSatisfy({ sample.login[$0] == true }) || (a["issues"] as? [Object])?.isEmpty != true ||
                        (a["live"] != nil && live == nil) || live?.values.contains(where: { outcome($0["ok"]) != "ok" }) == true {
                summary = "unknown"
            }
        }
        if summary == "pending", let oldest = sample.pending.values.max() {
            put("agent", summary, oldest, 600)
        } else { put("agent", summary, checked, Self.loginTTL) }
        for id in ["claude", "codex"] {
            if let login = sample.pending[id] { put(id, "pending", login, 600) }
            else { put(id, outcome(sample.login[id]), checked, Self.loginTTL) }
        }
        for id in ["claude_to_codex", "codex_to_claude"] {
            let entry = live?[id]
            // A single direction may have been checked long after the other one.
            put(id, outcome(entry?["ok"]), age(entry?["at"] ?? a["live_checked_at"]), 86400)
        }
        if missing(home + "/.local/state/agentlink/status.json") && missing(home + "/bin/agentlink") &&
            missing(home + "/Library/LaunchAgents/com.agentlink.monitor.plist") {
            for id in ["agent","claude","codex","claude_to_codex","codex_to_claude"] { put(id,"optional") }
        }
        let g = read(home + "/Library/Application Support/ExitNodeGuardian/state.json")
        let phase = g["phase"] as? String ?? ""
        let net = outcome((g["probe"] as? Object)?["ok"])
        let beat = age(g["heartbeatAt"])
        // Losing a probe is visible immediately. Escalation still requires a
        // sustained failure AND a live guardian, never a silent heartbeat.
        let verified = (g["lastSuccessAt"] as? NSNumber).map { now.timeIntervalSince1970 - $0.doubleValue / 1000 } ?? -1_000
        let quiet = verified >= -5 && verified < 315360000 ? max(0, Int(verified)) : -1
        let degraded = ["waiting-tailscale","switching","set-failed","no-backup","restoring","rollback","degraded","cooldown","error"]
        if phase == "paused" { put("exit", "idle", beat, 120) }
        else if phase == "healthy", net == "ok" {
            let consistent = g["lastSuccessAt"] == nil || (quiet >= 0 && abs(quiet - beat) <= 120)
            put("exit", consistent ? "ok" : "unknown", beat, 120)
        } else if phase == "failover-verified" {
            // This phase follows a separate check of the replacement node.
            put("exit", quiet >= 0 && abs(quiet - beat) <= 120 ? "ok" : "unknown", beat, 120)
        } else if degraded.contains(phase) || phase == "healthy" {
            // Never infer an outage from time spent paused or asleep. Old
            // guardians lack a continuous interval and can warn, not escalate.
            let state: String
            if let start = jsonInteger(g["unverifiedSince"]), let end = jsonInteger(g["observedAt"]),
               start > 0, end >= start, let text = g["heartbeatAt"] as? String,
               let stamp = ActivityRecord.date(text), abs(stamp.timeIntervalSince1970 - Double(end) / 1000) <= 5 {
                let duration = end - start
                state = duration > 600_000 ? "blocked" : duration > 180_000 ? "warning" : "unknown"
            } else { state = quiet > 180 ? "warning" : "unknown" }
            put("exit", state, beat, 120)
        } else { put("exit", "unknown", beat, 120) }
        // A guardian installation with a missing heartbeat still needs attention.
        // Only the private collector needs to know service labels.
        if missing(home + "/Library/Application Support/ExitNodeGuardian") &&
            missing(home + "/Library/LaunchAgents/org.kitestring.exit-node-guardian.plist") { put("exit","optional") }
        let space = volume ?? Disk.space(home)
        let capacity = Self.capacity(free: space.free, total: space.total, least: Disk.floor(paths))
        // The existing count field is in GiB. Compare exact bytes before rounding.
        put("disk", capacity, 0, 60, capacity == "unknown" ? -1 : Int(space.free / (1 << 30)))
        let job = Disk.observe(paths)
        rows["disk"]?["task"] = job.issue ?? (job.running ? "busy" : "idle")
        if access(home + "/.local/bin/apple-release", X_OK) == 0 {
            let dir = home + "/.local/share/apple-release/"
            let x = read(dir + "incidents.json")
            let localTime = DateFormatter()
            localTime.locale = Locale(identifier: "en_US_POSIX")
            localTime.dateFormat = "yyyy-MM-dd HH:mm:ss"
            for key in ["state", "health"] {
                let data = bytes(dir + key) ?? Data()
                let words = String(decoding: data.prefix(256), as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
                let id = key == "state" ? "release" : "preflight"
                guard words.count >= 4, let date = localTime.date(from: String(words[0]) + " " + String(words[1])) else {
                    put(id, "unknown"); continue
                }
                let status = ["PASS":"ok","FAIL":"blocked","QUEUED":"pending","RUNNING":"busy"][String(words[2])] ?? "unknown"
                let delta = now.timeIntervalSince(date)
                put(id, status, (-5..<315360000).contains(delta) ? max(0, Int(delta)) : -1,
                    ["pending","busy"].contains(status) ? 7200 : 86400)
            }
            if let active = x["active"] as? Object, let pending = x["pending"] as? [Any] {
                let n = active.count + pending.count
                let timestamp = (x["observed"] as? NSNumber)?.doubleValue ?? 0
                let delta = now.timeIntervalSince1970 - timestamp
                put("alerts", n > 0 ? "warning" : "idle", (0..<315360000).contains(delta) ? Int(delta) : -1, 3600, n)
            } else { put("alerts", "unknown") }
        }
        for section in ["inspect", "links"] {
            let record = read(root + "/" + section + ".json")
            let elapsed = age(record["at"])
            let items = record["rows"] as? [String: Object] ?? [:]
            for key in Self.cached where (key.hasPrefix("peer") || key == "home") == (section == "links") {
                put(key, items[key]?["state"] as? String ?? "unknown", elapsed, 300, items[key]?["count"] as? Int ?? -1)
                // An on-demand check that has aged is not a fault: keep what it last found.
                if rows[key]?["state"] as? String == "stale", let found = items[key]?["state"] as? String,
                   Self.states.contains(found), found != "unknown" { rows[key]?["last"] = found }
            }
        }
        let desktop = DesktopHealth.report(paths.state + "/desktop", now: now)
        switch desktop["state"] {
        case "off": put("remote","idle")
        case "listener_failed":
            put("remote","blocked")
            // Older helpers use the same bare "blocked" for permission and
            // listener failures. Only an explicit diagnosis tells them apart.
            rows["remote"]?["reason"] = "listener_failed"
        case "listening":
            let trusted = ["screen","ax","post"].allSatisfy { desktop[$0] == "yes" } && desktop["refused"] == "no"
            let console = desktop["console"] ?? "unknown"
            let status = !trusted || console == "login_window" ? "blocked" : console == "unlocked" ? "ok" : "unknown"
            // Accept only a live (<25s) DesktopHealth sample here. Give the phone
            // the same display budget as handoffHealth for transit + refresh.
            put("remote", status, Int(desktop["age"] ?? "") ?? -1, 34)
            rows["remote"]?["console"] = console
        default: put("remote","unknown",-1)
        }
        let presence = read(root + "/presence.json")
        let observed = age(presence["at"])
        // Keep the timestamp and verdict from the SAME read. A monitor can
        // replace any of these files between computing the board and an alert.
        if let observations {
            var stamps: [String: Date] = [:]
            for (key, value) in [("login", a["checked_at"]), ("exit", g["heartbeatAt"]), ("visible", presence["at"])] {
                if let text = value as? String, let date = ActivityRecord.date(text), date <= now { stamps[key] = date }
            }
            observations(stamps)
        }
        if !enabled {
            put("collector", missing(executable) || missing(root + "/versions.py") ? "absent" : "blocked")
        } else if observed < 0 {
            let start = (try? FileManager.default.attributesOfItem(atPath: root + "/enabled-v1"))?[.modificationDate] as? Date
            put("collector", now.timeIntervalSince(start ?? now) > 300 ? "stale" : "unknown")
        } else {
            put("collector", "ok", observed, 210)
        }
        let passive = presence["rows"] as? [String:Object] ?? [:]
        for id in ["visibleA","visibleB","visibleC","voice","speech","mirror","device","rc","assistant"] {
            put(id, passive[id]?["state"] as? String ?? "unknown", observed, 210)
        }
        for id in Self.cached where !id.hasPrefix("peer") && !["home","project","mirrorAX","mirrorScreen","deviceCheck"].contains(id) {
            guard let item = passive[id], let prior = rows[id]?["age"] as? Int,
                  observed >= 0 && (prior < 0 || observed < prior) else { continue }
            // An expired passive sample cannot refresh an on-demand check or
            // displace an unexpired one it agrees with. If they disagree, do
            // not resurrect an older positive in place of a later failure.
            if observed > 210, (0...300).contains(prior), let state = item["state"] as? String,
               state == rows[id]?["state"] as? String,
               (item["count"] as? Int ?? -1) == rows[id]?["count"] as? Int { continue }
            put(id, item["state"] as? String ?? "unknown", observed, 210, item["count"] as? Int ?? -1)
        }
        for (id, row) in rows {
            if let level = Self.level(id, rows: rows, state: row["state"] as? String ?? "") { rows[id]?["level"] = level }
        }
        var result: Object = ["rows": rows]
        if hasRecovery && managed.contains(where: { missing($0.0) }) { result["canRestore"] = true }
        if let mac = presence["host"] as? String, ["A","B","C"].contains(mac), (0...210).contains(observed) {
            result["machine"] = mac
        }
        // Never forward command output, filenames, environment or arbitrary remote labels.
        func versionPhase(_ raw: Any?) -> String {
            let choices = ["queued","checking","updating","verified","available","ahead","unknown","failed","busy","offline","skipped"]
            guard let value = raw as? String, choices.contains(value) else { return "unknown" }
            return value
        }
        func versions(_ source: Object) -> Object {
            var items = Object()
            for key in ["claude","codex"] {
                guard let item = (source["items"] as? [String: Object])?[key] else { continue }
                let elapsed = age(item["at"])
                var value: Object = ["phase": (0...3600).contains(elapsed) ? versionPhase(item["phase"]) : "stale", "age":elapsed]
                if value["phase"] as? String == "updating", let mb = item["mib"] as? Int, (0...2048).contains(mb) {
                    value["mib"] = mb
                }
                if value["phase"] as? String == "updating", let stage = item["stage"] as? String,
                   ["peerCopy","download","package","activate","nativeInstall"].contains(stage) {
                    value["stage"] = stage
                }
                if let reason = item["reason"] as? String,
                   ["entry","source","space","install","verify","download","package","activate"].contains(reason) {
                    value["reason"] = reason
                }
                for field in ["current","latest"] {
                    if let v = item[field] as? String, v.utf8.count <= 20,
                       v.range(of: #"^[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\z"#, options: .regularExpression) != nil {
                        value[field] = v
                    }
                }
                if value["phase"] as? String == "verified",
                   value["current"] == nil || value["current"] as? String != value["latest"] as? String {
                    value["phase"] = "unknown"
                }
                items[key] = value
            }
            return items
        }
        let requested = read(root + "/versions.json")
        let sampled = read(root + "/observed.json")
        let newer = age(sampled["at"])
        let prior = age(requested["at"])
        let local = newer >= 0 && (prior < 0 || newer < prior) ? sampled : requested
        result["versions"] = versions(local)
        let group = read(root + "/fleet.json")
        var fleet = Object()
        let elapsed = age(group["at"])
        let activeGroup = read(root + "/fleet.active")
        let following: Bool = {
            guard let id = group["id"] as? String, UUID(uuidString:id) != nil, activeGroup["id"] as? String == id else { return false }
            let receipt = read(root + "/" + id + ".json")
            return receipt["outcome"] as? String == "pending" && running(id, age(receipt["at"]))
        }()
        for k in ["A","B","C"] {
            guard let h = (group["hosts"] as? [String: Object])?[k] else { continue }
            let observed = h["at"] != nil ? age(h["at"]) : elapsed
            var items = versions(h)
            let batch = h["batch"] as? String
            let earlier = batch != nil && batch != group["id"] as? String
            let raw = versionPhase(h["phase"])
            let active = following && !earlier && ["queued","checking","updating","offline","busy"].contains(raw)
            var phase = active || (0...3600).contains(observed) ? raw : "stale"
            if earlier && ["queued","checking","updating","busy"].contains(phase) {
                phase = "stale"
                items = [:]
            }
            if phase == "verified" {
                let states = (items as? [String: Object] ?? [:]).values.compactMap { $0["phase"] as? String }
                if states.count != 2 || !states.allSatisfy({ ["verified","ahead"].contains($0) }) { phase = "unknown" }
            }
            fleet[k] = ["phase":phase,"items":items,"earlier":earlier] as Object
        }
        result["fleet"] = fleet
        if let id = group["id"] as? String, UUID(uuidString: id) != nil,
           let op = group["action"] as? String, ["versions-all","upgrade-all","upgrade-a","upgrade-b","upgrade-c"].contains(op) {
            result["fleetID"] = id
            result["fleetAction"] = op
            if op == "upgrade-all", outcome(group["finalCheck"]) == "ok" { result["finalCheck"] = true }
        }
        var operations = [String: Object]()
        for category in ["versions","fleet"] {
            let gate = read(root + "/" + category + ".active")
            guard let id = gate["id"] as? String, UUID(uuidString: id) != nil else { continue }
            let record = read(root + "/" + id + ".json")
            guard let action = record["action"] as? String, Self.actions.contains(action),
                  record["id"] as? String == id, let state = record["outcome"] as? String,
                  Self.states.contains(state) else { continue }
            let elapsed = age(record["at"])
            let interrupted = state == "pending" && !running(id, elapsed)
            let status = interrupted ? "unknown" : state
            operations[category] = ["id":id,"action":action,"outcome":status,"age":elapsed]
            // Acknowledgement precedes the worker's first write. Never display a previous
            // batch or a previous success as the result of this newly accepted request.
            if status == "pending", category == "fleet", group["id"] as? String != id {
                let one = ["upgrade-a":"A","upgrade-b":"B","upgrade-c":"C"][action]
                var queued = Object()
                for host in ["A","B","C"] where one == nil || one == host {
                    queued[host] = ["phase":"queued","items":Object()] as Object
                }
                result["fleet"] = queued
                result["fleetID"] = id
                result["fleetAction"] = action
                result.removeValue(forKey: "finalCheck")
            }
            if status == "pending", category == "versions", local["id"] as? String != id {
                var items = result["versions"] as? [String:Object] ?? [:]
                for key in ["claude","codex"] {
                    var item = items[key] ?? ["age":elapsed]
                    item["phase"] = "queued"
                    item.removeValue(forKey:"mib")
                    item.removeValue(forKey:"reason")
                    item.removeValue(forKey:"stage")
                    items[key] = item
                }
                result["versions"] = items
            }
            if interrupted || (state == "unknown" && category == "versions") {
                if category == "versions", local["id"] as? String == id {
                    var items = result["versions"] as? [String: Object] ?? [:]
                    for (key,item) in items where ["checking","updating","queued"].contains(item["phase"] as? String ?? "") {
                        items[key]?["phase"] = "unknown"
                    }
                    result["versions"] = items
                } else if category == "fleet", group["id"] as? String == id {
                    result["fleet"] = Object()
                }
            }
        }
        result["operations"] = operations
        let last = read(root + "/latest.json")
        if let id = last["id"] as? String, UUID(uuidString: id) != nil,
           let action = last["action"] as? String, Self.actions.contains(action),
           let status = last["outcome"] as? String, Self.states.contains(status) {
            let elapsed = age(last["at"])
            var value = status == "pending" && (action.hasPrefix("upgrade") || action.hasPrefix("versions")) && !running(id, elapsed) ? "unknown" : status
            if value == "pending", action == "agents" || action == "guardian" {
                let row = rows[action == "agents" ? "agent" : "exit"]
                if let sampleAge = row?["age"] as? Int, sampleAge >= 0, sampleAge < elapsed, elapsed - sampleAge <= 90 {
                    value = row?["state"] as? String ?? "unknown"
                } else if elapsed > 90 || elapsed < 0 { value = "unknown" }
            }
            result["receipt"] = ["id": id, "action": action, "outcome": value, "age": elapsed]
        }
        return result
    }
    private func parents(_ file: String, create: Bool) -> Bool {
        guard file.hasPrefix(home + "/") else { return false }
        var folder = home
        for component in file.dropFirst(home.count + 1).split(separator: "/").dropLast() {
            folder += "/" + component
            if missing(folder) {
                if !create { continue }
                guard mkdir(folder, 0o700) == 0 || errno == EEXIST else { return false }
            }
            var dir = stat()
            guard lstat(folder, &dir) == 0, dir.st_uid == getuid(),
                  dir.st_mode & S_IFMT == S_IFDIR, dir.st_mode & 0o022 == 0 else { return false }
        }
        return true
    }

    /// Restore absent files only, from the last local installation. There is no RPC path,
    /// download, shell command, permission change, or overwrite of an existing file.
    private func restore(_ id: String) throws -> String {
        let lock = open(root + "/queue.lock", O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return "blocked" }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return "busy" }
        let record = root + "/" + id + ".json"
        if !missing(record) {
            let prior = read(record)
            guard prior["id"] as? String == id, prior["action"] as? String == "restore-tools",
                  let status = prior["outcome"] as? String, Self.states.contains(status) else { return "blocked" }
            return status
        }
        func save(_ state: String) throws {
            let task = ["action":"restore-tools","at":Date().ISO8601Format(),"id":id,"outcome":state]
            let json = try JSONSerialization.data(withJSONObject: task)
            try atomicWrite(json, to: record)
            try atomicWrite(json, to: root + "/latest.json")
        }
        guard hasRecovery, configured else { return "blocked" }
        let sources = read(root + "/recovery/files.json")
        var plan = [(String,Data,mode_t)]()
        for (file, name, mode) in managed {
            guard parents(file, create: false) else { return "blocked" }
            let path = root + "/recovery/" + name
            guard owned(path), let data = bytes(path), let digest = sources[name] as? String,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { return "blocked" }
            if missing(file) { plan.append((file,data,mode)) }
            else if !owned(file) || bytes(file) != data { return "blocked" }
        }
        try save("unknown")
        for (file, data, mode) in plan {
            guard configured, parents(file, create:true) else { try save("blocked"); return "blocked" }
            let temp = file + ".restore-" + UUID().uuidString
            try atomicWrite(data, to: temp, mode: mode)
            defer { unlink(temp) }
            guard configured, link(temp, file) == 0 else { try save("blocked"); return "blocked" }
        }
        let status = enabled && managed.allSatisfy({ owned($0.0) }) ? "ok" : "blocked"
        try save(status)
        return status
    }
    func run(_ action: String, id: String) throws -> Object {
        guard configured, Self.actions.contains(action), let uuid = UUID(uuidString: id) else {
            throw HostError("bad_request", "Invalid tool check")
        }
        if action == "restore-tools" { return ["outcome":try restore(uuid.uuidString.lowercased())] }
        guard enabled else { throw HostError("bad_request", "Unavailable tool check") }
        let reply = try command(executable, [action, uuid.uuidString.lowercased()], timeout: 15, outputLimit: 4096)
        let value = reply.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["outcome": reply.code == 0 && Self.states.contains(value) ? value : "unknown"]
    }
}
