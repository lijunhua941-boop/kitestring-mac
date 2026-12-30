import Foundation

/// All projects as Kitestring for Mac's own window shows them (0.31.0, docs/MAC_APP.md): the shared list, this
/// Mac's copies as they are now, and the other Macs' as a phone last read them (`report`), each with its time.
public struct ProjectOverview: Sendable, Equatable {
    public struct Version: Sendable, Equatable {
        public var number: String?, build: String?, checkout: String?, declared: String?
        public var at: Int?, since: Int?
        /// "1.0.25 (127)"; the files' own number only where no tag has one.
        func older(than b: Version) -> Bool {
            func top(_ v: Version) -> [Int] { let t = ProjectFacts.parts(v.number ?? ""), d = ProjectFacts.parts(v.declared ?? ""); return t.lexicographicallyPrecedes(d) ? d : t }
            let x = top(self), y = top(b)
            if x != y { return x.lexicographicallyPrecedes(y) }
            // Alike: a released one before one only in the files, before a trial one ("2.0-rc.1"); then the build.
            func rank(_ v: Version) -> (Int, Int) { ProjectFacts.parts(v.number ?? "") == x && !x.isEmpty ? (v.number?.contains("-") == true ? 0 : 2, v.build.flatMap(Int.init) ?? 0) : (1, 0) }
            return rank(self) < rank(b)
        }
        public var text: String? { number.map { n in n + (build.map { " (\($0))" } ?? "") } ?? declared }
    }
    public enum Git: Sendable, Equatable { case unknown, exempt, outside, work(dirty: Int, ahead: Int), committed, pushed }
    public struct Copy: Sendable, Equatable, Identifiable {
        public var host: String
        public var id: String { host }
        /// nil: this Mac, now. Else when a phone read it.
        public var seenAt: Int?
        public var path: String?
        public var version: Version?
        /// Its last commit was read, so a missing version means there is none.
        public var looked = false
        public var git = Git.unknown
        public var branch: String?
        public var behind = 0
        public var commitAt: Int?
        public var remote: Bool?
        public var sessions: [String] = []
        /// Git answered only in part: whether a remote has everything is not known.
        public var partial = false
        /// A session here is in the middle of a task: what is uncommitted is not left over.
        public var working = false
        public var loose: Bool {
            switch git { case .outside: return true; case .work(_, let ahead): return ahead > 0 || !working; default: return false }
        }
    }
    public struct Item: Sendable, Equatable, Identifiable {
        public var id: String, name: String, owner: String, group: String?, tier: String, goal: String?, home: String?
        public var localOnly = false
        /// The home Mac's first.
        public var copies: [Copy] = []
        /// Whichever Mac has the newest; the home Mac's where they are alike.
        public var version: Version? { copies.compactMap(\.version).reduce(nil) { best, v in best.map { $0.older(than: v) ? v : $0 } ?? v } }
        public var unmarked: Bool { version == nil && copies.contains(where: \.looked) }
        /// The one with something left to save, else the home Mac's.
        public var shown: Copy? { copies.first(where: \.loose) ?? copies.first }
        public var loose: Bool { copies.contains(where: \.loose) }
        /// Its Git state is not known: nothing can be said about what is left.
        public var unread: Bool { !loose && (copies.isEmpty || copies.contains { $0.git == .unknown || $0.partial }) && !exempt }
        /// Kept without Git by the owner's choice.
        public var exempt = false
        public var sessions: [String] { copies.flatMap(\.sessions) }
    }
    public struct Machine: Sendable, Equatable, Identifiable {
        public var id: String, label: String, name: String
        public var isThis: Bool
        public var seenAt: Int?
        /// The owner's word for it, else its own name; empty: neither is known.
        public var title: String { label.isEmpty ? name : label }
    }
    public struct Business: Sendable, Equatable, Identifiable {
        public var owner: String
        public var lines: [(name: String, items: [Item])] = []
        public var rest: [Item] = []
        public var low: [Item] = []
        public var id: String { owner }
        public var all: [Item] { lines.flatMap(\.items) + rest + low }
        public static func == (a: Self, b: Self) -> Bool { a.owner == b.owner && a.all == b.all }
    }
    public enum Filter: String, CaseIterable, Sendable { case all, often, loose }

    public var host = ""
    public var items: [Item] = []
    public var machines: [Machine] = []
    /// Folders worked on here that are in no project.
    public struct Found: Sendable, Equatable, Identifiable { public var path: String, name: String, remote: String?; public var id: String { path } }
    public var found: [Found] = []
    public var owners: [String] { Dictionary(items.map { ($0.owner, 1) }, uniquingKeysWith: +).filter { !$0.key.isEmpty }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key) }
    public init() {}

    public func machine(_ host: String?) -> Machine? { host.flatMap { h in machines.first { $0.id == h } } }

    /// Business, line, project, as on the phone: most projects first, names in order, "" last, seldom touched ones apart.
    public func tree(_ filter: Filter = .all, matching text: String = "") -> [Business] {
        let q = text.trimmingCharacters(in: .whitespaces)
        let kept = items.filter { i in
            (filter == .all || (filter == .often ? i.tier == "main" : i.loose))
                && (q.isEmpty || [i.name, i.owner, i.group ?? ""].contains { $0.localizedCaseInsensitiveContains(q) })
        }.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) { case .orderedAscending: return true; case .orderedDescending: return false; case .orderedSame: return a.id < b.id }
        }
        let sizes = Dictionary(items.map { ($0.owner, 1) }, uniquingKeysWith: +)
        return Dictionary(grouping: kept, by: \.owner).map { owner, all in
            let shown = all.filter { $0.tier != "low" }
            var b = Business(owner: owner)
            b.lines = Dictionary(grouping: shown.filter { $0.group != nil }) { $0.group! }.map { (name: $0.key, items: $0.value) }
                .sorted { ($1.items.count, $0.name) < ($0.items.count, $1.name) }
            b.rest = shown.filter { $0.group == nil }; b.low = all.filter { $0.tier == "low" }
            return b
        }.sorted { a, b in (a.owner.isEmpty ? 1 : 0, -(sizes[a.owner] ?? 0), a.owner) < (b.owner.isEmpty ? 1 : 0, -(sizes[b.owner] ?? 0), b.owner) }
    }

    // MARK: reading

    static func copy(_ o: [String: Any], host: String, vcs: String?, seenAt: Int?) -> Copy {
        var c = Copy(host: host, seenAt: seenAt)
        c.path = o["path"] as? String
        if let v = o["version"] as? [String: Any] {
            c.version = Version(number: v["number"] as? String, build: v["build"] as? String, checkout: v["checkout"] as? String, declared: v["declared"] as? String,
                                at: jsonInteger(v["at"]), since: jsonInteger(v["since"]))
        }
        let git = o["git"] as? [String: Any]
        c.looked = o["commit_at"] != nil; c.commitAt = jsonInteger(o["commit_at"]) ?? jsonInteger(o["last_commit"])
        c.remote = o["remote"] as? Bool; c.branch = git?["branch"] as? String; c.behind = jsonInteger(git?["behind"]) ?? 0
        c.sessions = o["sessions"] as? [String] ?? []
        if vcs == "none" { c.git = .exempt }
        else if let git {
            let dirty = jsonInteger(git["dirty"]) ?? 0, unpushed = jsonInteger(git["unpushed"])
            let ahead = [jsonInteger(git["ahead"]), unpushed].compactMap { $0 }.max()
            c.git = dirty > 0 || (ahead ?? 0) > 0 ? .work(dirty: dirty, ahead: ahead ?? 0) : c.remote == true && git["upstream"] as? Bool == true && ahead == 0 && unpushed == 0 ? .pushed : .committed
        } else if c.remote == nil && !c.looked && o["repo"] as? Bool != true { c.git = .outside }
        c.working = o["working"] as? Bool ?? false
        if vcs != "none", o["repo"] as? Bool == true { c.partial = !c.looked || (c.remote == true && git?["unpushed"] == nil) }
        return c
    }
    /// `reply`: what `projects` answers; `labels`: the Macs' records; `reports`: Projects.reports.
    static func make(_ reply: [String: Any], labels: [[String: Any]], reports: [String: [String: Any]], name: String, working: Set<String> = []) -> ProjectOverview {
        var out = ProjectOverview()
        out.host = reply["host_id"] as? String ?? ""
        let here = reply["here"] as? [String: [String: Any]] ?? [:]
        for r in reply["projects"] as? [[String: Any]] ?? [] where r["state"] as? String == "active" {
            guard let id = r["id"] as? String, let title = r["name"] as? String else { continue }
            let vcs = r["vcs"] as? String
            var item = Item(id: id, name: title, owner: r["owner"] as? String ?? "", group: r["group"] as? String, tier: r["tier"] as? String ?? "regular",
                            goal: r["goal"] as? String, home: r["home"] as? String, localOnly: r["sensitivity"] as? String == "local_only")
            item.exempt = vcs == "none"
            if let mine = here[id] { var c = copy(mine, host: out.host, vcs: vcs, seenAt: nil); c.working = c.sessions.contains(where: working.contains); item.copies.append(c) }
            // Marked as staying on its Mac since it was reported: what was said before is not shown either.
            if !item.localOnly {
                for (host, report) in reports.sorted(by: { $0.key < $1.key }) where host != out.host {
                    if let there = (report["here"] as? [String: [String: Any]])?[id] { item.copies.append(copy(there, host: host, vcs: vcs, seenAt: jsonInteger(report["at"]) ?? 0)) }
                }
            }
            item.copies.sort { ($0.host == item.home ? 0 : 1, $0.host) < ($1.host == item.home ? 0 : 1, $1.host) }
            out.items.append(item)
        }
        out.found = (reply["found"] as? [[String: Any]] ?? []).compactMap { f in
            guard let path = f["path"] as? String, let name = f["name"] as? String else { return nil }
            return Found(path: path, name: name, remote: f["remote"] as? String)
        }
        var known: [String: Machine] = [out.host: Machine(id: out.host, label: "", name: name, isThis: true)]
        for r in labels {
            guard let id = r["id"] as? String else { continue }
            known[id, default: Machine(id: id, label: "", name: "", isThis: false)].label = r["label"] as? String ?? ""
            if id != out.host { known[id]?.name = r["name"] as? String ?? "" }
        }
        for (host, report) in reports where host != out.host { known[host, default: Machine(id: host, label: "", name: "", isThis: false)].seenAt = jsonInteger(report["at"]) }
        // A Mac nothing is known of but an id stays out.
        out.machines = known.values.filter { $0.isThis || !$0.title.isEmpty || $0.seenAt != nil }
            .sorted { ($0.title.isEmpty ? 1 : 0, $0.title.lowercased(), $0.id) < ($1.title.isEmpty ? 1 : 0, $1.title.lowercased(), $1.id) }
        return out
    }
    public static func sample(_ reply: String, labels: String, reports: String, working: Set<String> = []) -> ProjectOverview {
        func read(_ s: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        return make(read(reply) as? [String: Any] ?? [:], labels: read(labels) as? [[String: Any]] ?? [], reports: read(reports) as? [String: [String: Any]] ?? [:], name: "This Mac", working: working)
    }
}

public struct ProjectLog: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable { public let id: String, text: String, at: Int; public init(id: String, text: String, at: Int) { self.id = id; self.text = text; self.at = at } }
    public var versions: [Row], commits: [Row]
    public init(versions: [Row], commits: [Row]) { self.versions = versions; self.commits = commits }
}
/// This Mac's load, in thousandths; the same readings as the phone's lights.
public struct MacLoad: Sendable, Equatable {
    public var cpu: Int?, memory: Int?, diskFree: Int?, alerts: [String]
    /// What is free on drives plugged in here; nil without one.
    public var outside: Int?
    public init(cpu: Int?, memory: Int?, diskFree: Int?, alerts: [String], outside: Int? = nil) { self.outside = outside; self.cpu = cpu; self.memory = memory; self.diskFree = diskFree; self.alerts = alerts }
}

extension KiteHelper {
    public static func projects(fresh: Bool = false, working: Set<String> = []) throws -> ProjectOverview {
        let host = HostService()
        // New projects are looked for about once an hour while a window or a phone is open.
        let old = Date().timeIntervalSince1970 - (Projects.lastScan(host.paths)?.at ?? 0) > 3600
        let scanned = old ? try? host.execute("projects", params: ["action": "scan", "fresh": fresh], requestId: nil) : nil
        let reply = try scanned ?? host.execute("projects", params: ["action": "list", "fresh": fresh], requestId: nil)
        return ProjectOverview.make(reply, labels: (try? Machines.load(host.paths)) ?? [], reports: Projects.reports(host.paths),
                                    name: Host.current().localizedName ?? ProcessInfo.processInfo.hostName, working: working)
    }
    /// Adds a found folder to the list, or notes that it is no project; the other Macs get it like any change.
    public static func decide(_ found: ProjectOverview.Found, join owner: String?) throws {
        let host = HostService(), id = try host.state.locked { $0.hostId }
        var r: [String: Any] = ["id": UUID().uuidString.lowercased(), "name": String(found.name.prefix(80)), "state": owner == nil ? "dismissed" : "active", "tier": "regular", "sensitivity": "normal",
                                "home": id, "paths": [id: found.path], "updated_at": Int(Date().timeIntervalSince1970 * 1000)]
        if let remote = found.remote { r["remote"] = remote }
        if let owner, !owner.isEmpty { r["owner"] = owner }
        _ = try host.execute("projects", params: ["action": "save", "projects": [r]], requestId: nil)
    }
    public static func projectLog(_ id: String) throws -> ProjectLog {
        let r = try { () -> [String: Any] in
            let host = HostService()
            return try Projects.history(["id": id], paths: host.paths, host: try host.state.locked { $0.hostId }, remote: false)
        }()
        func rows(_ key: String, _ make: ([String: Any]) -> (String, String)?) -> [ProjectLog.Row] {
            (r[key] as? [[String: Any]] ?? []).compactMap { o in make(o).map { .init(id: $0.0, text: $0.1, at: jsonInteger(o["at"]) ?? 0) } }
        }
        return ProjectLog(versions: rows("versions") { o in
            guard let tag = o["tag"] as? String, let n = o["number"] as? String else { return nil }
            return (tag, n + ((o["build"] as? String).map { " (\($0))" } ?? ""))
        }, commits: rows("commits") { o in (o["id"] as? String).flatMap { id in (o["subject"] as? String).map { (id, $0) } } })
    }
    /// The disk page's calls, answered as a phone would get them.
    public static func disk(_ params: [String: Any]) throws -> Data {
        let host = HostService(); return try JSONSerialization.data(withJSONObject: Disk.call(params, paths: host.paths, helper: host.helperExecutable))
    }
    public static func tidyDisk() { let host = HostService(); Disk.tidy(host.paths, helper: host.helperExecutable) }
    public static func load() throws -> MacLoad {
        let r = try HostService().execute("machine_status", params: [:], requestId: nil)
        let memory = r["memory"] as? [String: Any]
        let used = jsonInteger(memory?["used"]) ?? 0, total = jsonInteger(memory?["total"]) ?? 0
        let outside = (r["drives"] as? [[String: Any]] ?? []).compactMap { jsonInteger($0["free"]) }
        return MacLoad(cpu: jsonInteger((r["cpu_avg"] as? [String: Any])?["permille"]) ?? jsonInteger(r["cpu_permille"]), memory: MachineStatus.memoryPermille(used: used, total: total),
                       diskFree: jsonInteger((r["disk"] as? [String: Any])?["free"]), alerts: r["alerts"] as? [String] ?? [], outside: outside.isEmpty ? nil : outside.reduce(0, +))
    }
    /// Where the window's 「我的工具」 are listed: `[{"name", "path", "note"}]`, the owner's own file.
    public static var toolsFile: String { HostService().paths.home + "/.config/kitestring/tools.json" }
}
