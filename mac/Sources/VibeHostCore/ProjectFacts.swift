import Foundation

/// What a project's repository says about itself (helper 0.31.0, docs/MULTI_MAC.md section 4): the version it
/// is at, its last commit and what no remote has. Read when the project page asks, never by `list`, which is
/// polled; local only, no fetch. Cached in `<state>/project-facts.json` for a minute under GitSummary's key.
struct ProjectFacts: Codable, Equatable {
    /// The newest version tag of the product that is checked out: "1.0.25", its build "127", the tag itself, when.
    var number: String?, build: String?, tag: String?, at: Int?
    /// Commits after that tag. nil: the checkout does not contain it, and `checkout` is the version it stopped at.
    var since: Int?, checkout: String?
    /// The version written in the files, when it is above the tag's or there is no tag.
    var declared: String?
    var commitAt: Int?, unpushed: Int?, remote: Bool?

    var version: [String: Any]? {
        var out: [String: Any] = [:]
        if let number { out["number"] = number }
        if let build { out["build"] = build }
        if let tag { out["tag"] = tag }
        if let at { out["at"] = at }
        if let since { out["since"] = since }
        if let checkout { out["checkout"] = checkout }
        if let declared { out["declared"] = declared }
        return out.isEmpty ? nil : out
    }

    struct Tag: Equatable {
        var name: String, family: String, number: String, parts: [Int], build: String?, at: Int
        static func newer(_ a: Tag, _ b: Tag) -> Bool {
            if a.parts != b.parts { return b.parts.lexicographicallyPrecedes(a.parts) }
            // 1.2.0 is above 1.2.0-beta.3.
            if a.number.contains("-") != b.number.contains("-") { return !a.number.contains("-") }
            if let x = a.build.flatMap(Int.init), let y = b.build.flatMap(Int.init), x != y { return x > y }
            return a.at > b.at
        }
    }
    static func parts(_ number: String) -> [Int] {
        var out = number.prefix { $0 != "-" }.split(separator: ".").compactMap { Int($0) }
        while out.last == 0 { out.removeLast() }
        return out
    }
    /// "kitestring-v1.0.25-b127-mac0.30.0" → family "kitestring", 1.0.25, build 127. nil: a tag without a version.
    static func tag(_ name: String, at: Int = 0) -> Tag? {
        guard name.utf8.count <= 200, !name.hasPrefix("archive/"),
              let m = name.firstMatch(of: /(?:^|[^0-9.])(\d{1,6}\.\d{1,6}(?:\.\d{1,6}){0,2})(-(?:alpha|beta|rc|preview|pre)[.\d]*)?(?:[-+_ ]?b?(\d{1,9}))?(?=$|[^0-9.])/) else { return nil }
        var family = String(name[..<m.1.startIndex]).lowercased()
        if family.hasSuffix("v") { family.removeLast() }
        while let last = family.last, "-_/. ".contains(last) { family.removeLast() }
        let number = String(m.1) + (m.2.map(String.init) ?? "")
        return Tag(name: name, family: family, number: number, parts: parts(number), build: m.3.map(String.init), at: at)
    }
    /// npm, Vite and Next write these into every new project: they say nothing.
    static let scaffold: Set<String> = ["0.0.0", "0.0.1", "0.1.0", "1.0.0"]

    // MARK: reading

    static let seconds: TimeInterval = 3, budget: TimeInterval = 8, ttl: Double = 60
    private struct Entry: Codable { var key: String; var at: Double; var facts: ProjectFacts }
    /// Where a project is on this Mac, as `list` last worked it out: the hook then looks at its own folder only.
    struct Place: Codable, Equatable { var id: String, path: String, common: String? }
    /// `host`, this Mac's own id, is kept along: the hook needs it and takes no lock.
    private struct Cache: Codable { var v = 1; var host: String?; var repos: [String: Entry] = [:]; var places: [Place]? }
    private static func cacheFile(_ paths: Paths) -> String { paths.state + "/project-facts.json" }
    private static func cached(_ paths: Paths) -> Cache {
        BriefStore.readFile(cacheFile(paths), limit: 1 << 20).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) } ?? Cache()
    }
    static func ownID(_ paths: Paths) -> String? { cached(paths).host }
    static func places(_ paths: Paths) -> [Place] { cached(paths).places ?? [] }
    /// What was last read for a repository, if it has not moved since. Starts no process.
    /// An edited file moves nothing the key looks at: after an hour the number in the files is left out.
    static func last(_ repo: GitSummary.Repository, paths: Paths) -> ProjectFacts? {
        guard let e = cached(paths).repos[repo.root], e.key == key(repo) else { return nil }
        var f = e.facts
        if !(0..<3600).contains(Date().timeIntervalSince1970 - e.at) { f.declared = nil }
        return f
    }
    /// Also the tags, and the remotes' copy of this branch: a push moves only that one.
    private static func key(_ r: GitSummary.Repository) -> String {
        var parts = [GitSummary.key(r), GitSummary.mtime(r.commonDir + "/refs/tags")]
        if let head = BriefStore.readFile(r.gitDir + "/HEAD", limit: 1024).map({ String(decoding: $0, as: UTF8.self) }), head.hasPrefix("ref: refs/heads/") {
            let branch = head.dropFirst(16).trimmingCharacters(in: .whitespacesAndNewlines), remotes = r.commonDir + "/refs/remotes"
            if !branch.contains("..") { for name in ((try? FileManager.default.contentsOfDirectory(atPath: remotes)) ?? []).sorted().prefix(8) { parts.append(GitSummary.mtime(remotes + "/" + name + "/" + branch)) } }
        }
        return parts.joined(separator: "|")
    }

    /// By folder. A repository there was no time for keeps what was read of it before if it has not moved since, else is absent.
    static func lookup(_ dirs: [String], paths: Paths, host: String, places: [Place] = [], fresh: Bool = false, until: Date = .distantFuture) -> [String: ProjectFacts] {
        var repos: [String: GitSummary.Repository] = [:], roots: [String: String] = [:]
        for dir in Set(dirs) { if let r = GitSummary.locate(dir) { repos[r.root] = r; roots[dir] = r.root } }
        let kept = cached(paths), now = Date().timeIntervalSince1970, deadline = min(until, Date().addingTimeInterval(budget))
        let keys = repos.mapValues(key)
        let misses = repos.values.filter { r in
            guard !fresh, let e = kept.repos[r.root] else { return true }
            return e.key != keys[r.root] || !(0..<ttl).contains(now - e.at)
        }.map(\.root)
        var found: [String: Entry] = [:]
        if !misses.isEmpty, let git = GitChanges.executable() {
            let lock = NSLock(), gate = DispatchSemaphore(value: 4)
            DispatchQueue.concurrentPerform(iterations: misses.count) { i in
                gate.wait(); defer { gate.signal() }
                if let f = read(misses[i], git: git, deadline: deadline) { lock.lock(); found[misses[i]] = Entry(key: keys[misses[i]] ?? "", at: now, facts: f); lock.unlock() }
            }
        }
        // The window and a phone can look at the same time: joined under a lock, the later look wins.
        if !found.isEmpty || kept.host != host || kept.places != places {
            try? withFileLock(paths.state + "/project-facts.lock") {
                var cache = cached(paths)
                cache.repos = cache.repos.merging(found) { $0.at > $1.at ? $0 : $1 }.filter { now - $0.value.at < 30 * 86400 }
                cache.host = host; cache.places = places
                try BriefStore.write(try JSONEncoder().encode(cache), to: cacheFile(paths))
            }
        }
        return roots.compactMapValues { root in
            if let f = found[root] { return f.facts }
            guard !fresh, let old = kept.repos[root], old.key == keys[root] else { return nil }
            return old.facts
        }
    }
    private struct Reader {
        let root: String, git: String, deadline: Date
        func run(_ args: [String], limit: Int = 1 << 20, globs: Bool = false) -> String? {
            let left = min(ProjectFacts.seconds, deadline.timeIntervalSinceNow)
            guard left > 0.05 else { return nil }
            var env = GitChanges.environment()
            if globs { env["GIT_LITERAL_PATHSPECS"] = nil }
            guard let r = try? command(git, ["-C", root, "--no-pager", "-c", "log.showSignature=false"] + GitChanges.hardening + args,
                                       environment: env, timeout: left, outputLimit: limit), r.code == 0 else { return nil }
            return r.out
        }
        func count(_ args: [String]) -> Int? { run(["rev-list", "--count"] + args, limit: 256).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        func tags(merged: Bool) -> [Tag]? {
            run(["for-each-ref", "--count=2000", "--sort=-creatordate"] + (merged ? ["--merged=HEAD"] : []) + ["--format=%(refname:strip=2) %(creatordate:unix)", "refs/tags"])?
                .split(separator: "\n").compactMap { line in
                    let p = line.split(separator: " ")
                    return p.count == 2 ? ProjectFacts.tag(String(p[0]), at: Int(p[1]) ?? 0) : nil
                }
        }
        /// The checkout's own product first: one repository can hold several, each with its tags. `merged`: those in the checkout.
        func product() -> (family: [Tag], merged: [Tag])? {
            guard let all = tags(merged: false) else { return nil }
            guard !all.isEmpty else { return ([], []) }
            guard let merged = tags(merged: true) else { return nil }
            let name = merged.first?.family ?? all[0].family
            return (all.filter { $0.family == name }.sorted(by: Tag.newer), merged.filter { $0.family == name }.sorted(by: Tag.newer))
        }
    }
    /// nil: git did not answer in time; a part that is missing must not look like "there is none".
    static func read(_ root: String, git: String, deadline: Date) -> ProjectFacts? {
        let r = Reader(root: root, git: git, deadline: deadline)
        guard let remotes = r.run(["remote"], limit: 65536) else { return nil }
        var out = ProjectFacts()
        out.remote = !remotes.isEmpty
        // No commit yet.
        guard let head = r.run(["log", "-1", "--format=%ct"], limit: 256), let at = Int(head.trimmingCharacters(in: .whitespacesAndNewlines)) else { return deadline.timeIntervalSinceNow > 0 ? out : nil }
        out.commitAt = at
        if out.remote == true { out.unpushed = r.count(["HEAD", "--not", "--remotes"]) }
        guard let (family, merged) = r.product() else { return nil }
        if let top = family.first {
            out.number = top.number; out.build = top.build; out.tag = top.name; out.at = top.at
            if merged.contains(where: { $0.name == top.name }) { out.since = r.count(["refs/tags/" + top.name + "..HEAD"]) }
            else { out.checkout = merged.first?.number }
        }
        if let d = declared(r, tagged: out.number != nil), out.number.map({ parts($0).lexicographicallyPrecedes(parts(d)) }) ?? true { out.declared = d }
        return out
    }
    private static func declared(_ r: Reader, tagged: Bool) -> String? {
        var found: [String] = []
        if let text = r.run(["grep", "-hIE", "^[[:space:]]*MARKETING_VERSION[[:space:]]*[=:]", "--", "*.xcconfig", "*.pbxproj", "*project.yml"], globs: true) {
            found += text.split(separator: "\n").compactMap { $0.firstMatch(of: /[=:]\s*"?(\d{1,6}(?:\.\d{1,6}){1,3})"?\s*;?\s*$/).map { String($0.1) } }
        }
        // Flutter: Xcode's own number there is a placeholder. 1.0.16+17 is build 17 of 1.0.16.
        if let text = r.run(["grep", "-hIE", "^version:[[:space:]]*[0-9]", "--", "pubspec.yaml", "*/pubspec.yaml"], globs: true) {
            let flutter = text.split(separator: "\n").compactMap { $0.firstMatch(of: /^version:\s*(\d{1,6}(?:\.\d{1,6}){1,3})(?:\+\d+)?\s*$/).map { String($0.1) } }.filter { tagged || !scaffold.contains($0) }
            if !flutter.isEmpty { found = flutter }
        }
        if found.isEmpty {
            func text(_ name: String) -> String? { BriefStore.readFile(r.root + "/" + name, limit: 1 << 18).map { String(decoding: $0, as: UTF8.self) } }
            var file: String?
            if let t = text("package.json"), let o = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any] { file = o["version"] as? String }
            for name in ["Cargo.toml", "pyproject.toml"] where file == nil { file = text(name)?.firstMatch(of: /(?m)^version\s*=\s*"([^"]+)"/).map { String($0.1) } }
            if file == nil { file = text("VERSION")?.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let f = file, f.wholeMatch(of: /\d{1,6}(\.\d{1,6}){1,3}/) != nil, tagged || !scaffold.contains(f) { found = [f] }
        }
        return found.max { parts($0).lexicographicallyPrecedes(parts($1)) }
    }
    /// The product's versions, newest first, and the checkout's last commits.
    static func history(_ root: String) throws -> [String: Any] {
        guard let git = GitChanges.executable() else { throw HostError("git_unavailable", "这台 Mac 上没有找到 git") }
        let reader = Reader(root: root, git: git, deadline: Date().addingTimeInterval(budget))
        guard let family = reader.product()?.family else { throw HostError("internal", "没能读到版本和提交记录") }
        let versions = family.prefix(30).map { t -> [String: Any] in
            var o: [String: Any] = ["number": t.number, "tag": t.name, "at": t.at]
            if let b = t.build { o["build"] = b }
            return o
        }
        let commits = (reader.run(["log", "-30", "--format=%h%x00%ct%x00%s%x1e"]) ?? "").split(separator: "\u{1e}").compactMap { row -> [String: Any]? in
            let f = row.trimmingCharacters(in: .newlines).split(separator: "\0", omittingEmptySubsequences: false)
            guard f.count == 3, let at = Int(f[1]) else { return nil }
            return ["id": String(f[0]), "at": at, "subject": Projects.plain(String(f[2]), 200)]
        }
        return ["versions": versions, "commits": commits]
    }
}

extension Projects {
    /// One line without control characters.
    static func plain(_ s: String, _ limit: Int) -> String {
        String(String(String.UnicodeScalarView(s.unicodeScalars.map { CharacterSet.controlCharacters.union(.newlines).contains($0) ? " " : $0 })).prefix(limit))
    }
    /// `remote`: asked by a phone. Commit messages of a project whose data stays on its home Mac are for this Mac only.
    static func history(_ params: [String: Any], paths: Paths, host: String, remote: Bool = true) throws -> [String: Any] {
        guard let id = (params["id"] as? String)?.lowercased(), let record = try load(paths).first(where: { $0["id"] as? String == id && $0["state"] as? String == "active" })
        else { throw bad("没有这个项目") }
        if remote, record["sensitivity"] as? String == "local_only" { throw HostError("forbidden", "这个项目的资料不离开主力机") }
        let home = Files.realPath(paths.home).path ?? paths.home
        guard let place = location(record, host: host, home: home, scan: lastScan(paths)), let repo = GitSummary.locate(place) else {
            return ["host_id": host, "versions": [], "commits": []]
        }
        return try ProjectFacts.history(repo.root).merging(["host_id": host]) { a, _ in a }
    }

    // MARK: what the phone saw on the other Macs

    static func reportsFile(_ paths: Paths) -> String { paths.state + "/project-reports.json" }
    /// By host: `at` and `here` (version, git, commit_at, remote). Macs have no way to ask each other; the phone
    /// leaves what it read on its way. A project whose data stays on its home Mac is left out here as well.
    static func reports(_ paths: Paths) -> [String: [String: Any]] {
        (BriefStore.readFile(reportsFile(paths), limit: 4 << 20).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["hosts"] as? [String: [String: Any]] ?? [:]
    }
    static func report(_ params: [String: Any], paths: Paths, host own: String, now: Double = Date().timeIntervalSince1970) throws -> Int {
        guard let hosts = params["reports"] as? [[String: Any]], hosts.count <= 32 else { throw bad("缺少参数 reports") }
        func ints(_ o: [String: Any], _ keys: [String]) -> [String: Any] { var out: [String: Any] = [:]; for k in keys { if let n = jsonInteger(o[k]), n >= 0 { out[k] = n } }; return out }
        func texts(_ o: [String: Any], _ keys: [String]) -> [String: Any] { var out: [String: Any] = [:]; for k in keys { if let s = o[k] as? String, !s.isEmpty { out[k] = plain(s, 200) } }; return out }
        return try withFileLock(paths.state + "/project-reports.lock") {
            // Read under the lock `forget` takes too: one marked as staying a moment ago is not written after it was taken out.
            let allowed = Set(try load(paths).filter { $0["state"] as? String == "active" && $0["sensitivity"] as? String != "local_only" }.compactMap { $0["id"] as? String })
            var all = reports(paths), changed = 0
            for host in all.keys { if let here = all[host]?["here"] as? [String: Any] { all[host]?["here"] = here.filter { allowed.contains($0.key) } } }
            for r in hosts {
                guard let host = (r["host"] as? String)?.lowercased(), validUUID(host), host != own, let at = jsonInteger(r["at"]), at > 0, Double(at) < now + 3600,
                      at >= (jsonInteger(all[host]?["at"]) ?? 0), let here = r["here"] as? [String: [String: Any]], here.count <= limit else { continue }
                var clean: [String: Any] = [:]
                for (id, item) in here where allowed.contains(id) {
                    var o = ints(item, ["commit_at"])
                    for k in ["remote", "working", "repo"] { if let b = item[k] as? Bool { o[k] = b } }
                    if let v = item["version"] as? [String: Any] { o["version"] = ints(v, ["at", "since"]).merging(texts(v, ["number", "build", "tag", "checkout", "declared"])) { a, _ in a } }
                    if let g = item["git"] as? [String: Any] {
                        var git = ints(g, ["dirty", "ahead", "behind", "unpushed"]).merging(texts(g, ["branch"])) { a, _ in a }
                        if let u = g["upstream"] as? Bool { git["upstream"] = u }
                        o["git"] = git
                    }
                    clean[id] = o
                }
                all[host] = ["at": at, "here": clean]; changed += 1
            }
            if changed > 0 {
                all = Dictionary(uniqueKeysWithValues: all.sorted { (jsonInteger($0.value["at"]) ?? 0) > (jsonInteger($1.value["at"]) ?? 0) }.prefix(32).map { ($0.key, $0.value) })
                try BriefStore.write(try JSONSerialization.data(withJSONObject: ["v": 1, "hosts": all], options: [.sortedKeys]), to: reportsFile(paths))
            }
            return changed
        }
    }

    /// What other Macs' copies were like is dropped for projects whose data stays, or that were left.
    static func forget(_ ids: Set<String>, paths: Paths) throws {
        guard !ids.isEmpty else { return }
        // The file is looked for under the lock: the first report may be on its way.
        try withFileLock(paths.state + "/project-reports.lock") {
            var all = reports(paths), changed = false
            for (host, report) in all {
                guard let here = report["here"] as? [String: Any], here.keys.contains(where: ids.contains) else { continue }
                all[host]?["here"] = here.filter { !ids.contains($0.key) }; changed = true
            }
            if changed { try BriefStore.write(try JSONSerialization.data(withJSONObject: ["v": 1, "hosts": all], options: [.sortedKeys]), to: reportsFile(paths)) }
        }
    }

    // MARK: what a new conversation is told

    /// The project of the folder it starts in, the version it is at, and that finished work is committed. Files
    /// only: no process, no lock. nil: a folder of no project.
    static func context(cwd: String, paths: Paths, host: String) -> String? {
        guard let real = Files.realPath(cwd).path, let records = try? load(paths) else { return nil }
        // Only this folder is looked at: another project's may lie on a disk that is away.
        let active = Dictionary(records.filter { $0["state"] as? String == "active" }.compactMap { r in (r["id"] as? String).map { ($0, r) } }, uniquingKeysWith: { a, _ in a })
        var places = ProjectFacts.places(paths).filter { active[$0.id] != nil }
        let known = Set(places.map(\.id))
        for (id, r) in active where !known.contains(id) { if let path = (r["paths"] as? [String: String])?[host] { places.append(.init(id: id, path: path, common: nil)) } }
        let repo = GitSummary.locate(real)
        func depth(_ p: ProjectFacts.Place) -> Int? {
            if real == p.path || real.hasPrefix(p.path + "/") { return p.path.utf8.count }
            return p.common != nil && p.common == repo?.commonDir ? 0 : nil
        }
        guard let deepest = places.compactMap(depth).max() else { return nil }
        let mine = places.filter { depth($0) == deepest }.compactMap { active[$0.id] }
        let names = mine.compactMap { ($0["name"] as? String).map(Machines.plainName) }
        var text = "This folder is the owner's project \(names.joined(separator: ", "))"
        if let repo, let f = ProjectFacts.last(repo, paths: paths) {
            if let n = f.number { text += ", last tagged \(n)" + (f.build.map { " (\($0))" } ?? "") }
            if let d = f.declared { text += ", version \(d) in its files" }
        }
        text += "."
        if mine.contains(where: { $0["vcs"] as? String == "none" }) { return text + " The owner keeps it without Git: do not commit or set up a repository there." }
        return text + " By default finished work is committed: once a piece of work is done and checked, commit it on the current branch, only the files of that work, never secrets and never changes you did not make. Push, tag or release only as the project's own instructions or the owner say; those come first wherever they differ."
    }
}

public enum ProjectFactsProbe {
    /// family|number|build, or nil for a tag without a version.
    public static func tag(_ name: String) -> String? { ProjectFacts.tag(name).map { "\($0.family)|\($0.number)|\($0.build ?? "")" } }
}
