import Darwin
import Foundation

/// `projects` (helper 0.29.0, docs/MULTI_MAC.md section 4): the owner's list of projects.
/// Every Mac keeps the whole list in `<state>/projects.json`; the phone carries records between
/// Macs and the newer `updated_at` wins, so no Mac is a server and an offline one catches up later.
/// Leaving the list keeps a record with `state: removed` (or `dismissed` for a found repository
/// that is no project): a Mac that was offline must not bring it back.
///
/// Nothing here deletes or changes a project's files. `create` makes one new folder, never writes
/// into an existing one, and git is run with GitChanges' hardening.
enum Projects {
    typealias Record = [String: Any]
    static let limit = 400, tiers = ["main", "regular", "low"], states = ["active", "removed", "dismissed"]
    static let sensitivities = ["normal", "company", "local_only"]
    static func bad(_ text: String) -> HostError { HostError("bad_request", text) }

    // MARK: records

    /// The known keys checked; unknown ones (a newer phone's) kept, so a round trip loses nothing.
    static func checked(_ raw: Record, now: Double = Date().timeIntervalSince1970) throws -> Record {
        guard let id = raw["id"] as? String, validUUID(id) else { throw bad("项目编号无效") }
        guard let at = jsonInteger(raw["updated_at"]), at > 0, Double(at) / 1000 < now + 86400 else { throw bad("项目的修改时间无效") }
        guard let name = raw["name"] as? String, let clean = text(name, 80) else { throw bad("项目名称不能为空，最多 80 个字") }
        var out = raw
        out["id"] = id.lowercased(); out["name"] = clean; out["updated_at"] = at
        func pick(_ key: String, _ allowed: [String], _ fallback: String) throws {
            guard let value = raw[key] else { out[key] = fallback; return }
            guard let string = value as? String, allowed.contains(string) else { throw bad("项目的 \(key) 无效") }
        }
        try pick("tier", tiers, "regular"); try pick("state", states, "active"); try pick("sensitivity", sensitivities, "normal")
        // 0.31.0. "none": the owner keeps it without Git; else finished work is committed (ProjectFacts.swift).
        if raw["vcs"] != nil { try pick("vcs", ["git", "none"], "git") }
        for (key, length) in [("owner", 60), ("group", 60), ("home", 64), ("remote", 300), ("goal", 1000)] {
            guard let value = raw[key], !(value is NSNull) else { out[key] = nil; continue }
            guard let string = value as? String else { throw bad("项目的 \(key) 无效") }
            // Refused, not dropped: the phone would show what no Mac holds.
            guard let clean = text(string, length) else {
                guard string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw bad("项目的 \(key) 无效") }
                out[key] = nil; continue
            }
            out[key] = clean
        }
        if let paths = raw["paths"] {
            guard let map = paths as? [String: String], map.count <= 32,
                  map.allSatisfy({ $0.key.count <= 64 && $0.value.hasPrefix("/") && $0.value.utf8.count <= 1024 && !hasControl($0.value) })
            else { throw bad("项目的文件夹无效") }
        }
        guard JSONSerialization.isValidJSONObject(out), let data = try? JSONSerialization.data(withJSONObject: out), data.count <= 16384
        else { throw bad("项目记录太大") }
        return out
    }
    static func hasControl(_ s: String) -> Bool { s.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
    private static func text(_ s: String, _ length: Int) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= length, !t.unicodeScalars.contains(where: { ($0.value < 32 && $0 != "\n") || $0.value == 127 }) else { return nil }
        return t
    }
    static func file(_ paths: Paths) -> String { paths.state + "/projects.json" }
    /// Throws when a list is there but cannot be read: it must not be replaced by an empty one.
    static func load(_ paths: Paths) throws -> [Record] {
        let path = file(paths)
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw HostError("internal", "项目清单无法读取")
        }
        guard let data = BriefStore.readFile(path, limit: 8 << 20),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let records = object["projects"] as? [Record] else { throw HostError("internal", "项目清单无法读取") }
        return records
    }
    /// Newer wins, record by record; the same time keeps what is here. Returns how many changed.
    static func merge(_ incoming: [Record], into current: [Record]) -> (records: [Record], changed: Int) {
        var out = current, changed = 0
        var index = Dictionary(current.enumerated().compactMap { i, r in (r["id"] as? String).map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        for record in incoming {
            guard let id = record["id"] as? String else { continue }
            if let i = index[id] {
                guard (jsonInteger(record["updated_at"]) ?? 0) > (jsonInteger(out[i]["updated_at"]) ?? 0) else { continue }
                out[i] = record
                // An older phone writes the record back without a setting it does not know (0.31.0).
                if record["vcs"] == nil, let kept = current[i]["vcs"] { out[i]["vcs"] = kept }
            } else { index[id] = out.count; out.append(record) }
            changed += 1
        }
        return (out, changed)
    }
    @discardableResult
    static func save(_ incoming: [Record], paths: Paths) throws -> Int {
        guard incoming.count <= limit else { throw bad("一次最多 \(limit) 个项目") }
        let records = try incoming.map { try checked($0) }
        try makeDir(paths.state)
        return try withFileLock(paths.state + "/projects.lock") {
            let result = merge(records, into: try load(paths))
            guard result.records.count <= limit else { throw bad("项目清单最多 \(limit) 个") }
            if result.changed > 0 {
                let data = try JSONSerialization.data(withJSONObject: ["v": 1, "projects": result.records], options: [.sortedKeys])
                try BriefStore.write(data, to: file(paths))
            }
            return result.changed
        }
    }

    // MARK: scan

    struct Found: Codable, Equatable {
        /// `path` is where it is worked on; `common` the git folder that every worktree of it shares.
        var path: String; var remote: String?; var days: Int; var last: Double?; var common: String
        /// Set up within the month and still without a commit (0.34.0).
        var fresh: Bool?
    }
    struct Scan: Codable { var v = 2; var at: Double; var repos: [Found] }
    static func scanFile(_ paths: Paths) -> String { paths.state + "/projects-scan.json" }
    /// Folders macOS asks the user about (Desktop, Documents, …), system and dependency folders are not entered.
    static let skipped: Set<String> = ["library", "desktop", "documents", "downloads", "pictures", "movies", "music", "public",
        "applications", "node_modules", "vendor", "pods", "build", "dist", "deriveddata", "_archived", "archive", "backup", "backups",
        "tmp", "temp", "worktrees", "venv", "site-packages"]
    /// Repositories of their own (`.git` is a folder; a worktree's is a file) up to three folders down.
    static func repositories(home: String, depth: Int = 3, limit: Int = 200, visits: Int = 4000) -> [String] {
        var out: [String] = [], queue: [(String, Int)] = [(home, 0)], index = 0
        while index < queue.count, index < visits, out.count < limit {
            let (dir, level) = queue[index]; index += 1
            var info = stat()
            if level > 0, lstat(dir + "/.git", &info) == 0 {
                if info.st_mode & S_IFMT == S_IFDIR { out.append(dir) }
                continue   // what is inside a repository belongs to it
            }
            guard level < depth, let handle = opendir(dir) else { continue }
            defer { closedir(handle) }
            var names: [String] = []
            while let entry = readdir(handle) {
                guard entry.pointee.d_type == DT_DIR else { continue }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name.hasPrefix(".") || skipped.contains(name.lowercased()) { continue }
                names.append(name)
            }
            queue += names.sorted().map { (dir + "/" + $0, level + 1) }
        }
        return out
    }
    /// `git@host:owner/repo.git`, `https://user:token@host/owner/repo` → `host/owner/repo`. No user or password is kept.
    static func normalized(remote: String) -> String? {
        var s = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("/"), !s.hasPrefix("."), !s.hasPrefix("file:") else { return nil }
        if let scheme = s.range(of: "://") {
            s = String(s[scheme.upperBound...])
            let host = s.prefix { $0 != "/" }
            if let at = host.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
            if let colon = s.prefix(while: { $0 != "/" }).firstIndex(of: ":") { s = String(s[..<colon]) + String(s[colon...].drop { $0 != "/" }) }
        } else {
            guard let colon = s.firstIndex(of: ":") else { return nil }
            let host = s[..<colon].split(separator: "@").last.map(String.init) ?? ""
            s = host + "/" + s[s.index(after: colon)...]
        }
        s = s.split { $0 == "?" || $0 == "#" }.first.map(String.init) ?? s
        while s.hasSuffix("/") { s.removeLast() }
        if s.lowercased().hasSuffix(".git") { s.removeLast(4) }
        return s.contains("/") && !hasControl(s) ? s.lowercased() : nil
    }
    static func archived(_ dir: String) -> Bool { access(dir + "/ARCHIVED.md", F_OK) == 0 }
    /// Where a repository is worked on: its own folder, or, when that one is marked `ARCHIVED.md`, its
    /// worktree used last (the index changes with every add, commit and checkout). Nil: nowhere.
    static func workFolder(_ root: String, home: String) -> String? {
        guard archived(root) else { return root }
        let dir = root + "/.git/worktrees"
        var best: (path: String, at: Double)?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            guard let text = BriefStore.readFile(dir + "/" + name + "/gitdir", limit: 4096).map({ String(decoding: $0, as: UTF8.self) }) else { continue }
            let file = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard file.hasPrefix("/"), let path = Files.realPath((file as NSString).deletingLastPathComponent).path, path.hasPrefix(home + "/"), !archived(path),
                  !path.dropFirst(home.count).split(separator: "/").contains(where: { $0.hasPrefix(".") || skipped.contains($0.lowercased()) }) else { continue }
            var info = stat()
            guard stat(dir + "/" + name + "/index", &info) == 0 else { continue }
            let at = Double(info.st_mtimespec.tv_sec)
            if at > (best?.at ?? 0) { best = (path, at) }
        }
        return best?.path
    }
    static func inspect(_ root: String, home: String, git: String) -> Found? {
        guard let place = workFolder(root, home: home) else { return nil }
        let env = GitChanges.environment(), base = ["-C", root, "--no-pager"] + GitChanges.hardening
        var found = Found(path: place, remote: nil, days: 0, last: nil, common: root + "/.git")
        if let r = try? command(git, base + ["config", "--get", "remote.origin.url"], environment: env, timeout: 2, outputLimit: 8192), r.code == 0 {
            found.remote = normalized(remote: r.out)
        }
        // Days with a commit made on this Mac, from the reflog: what was only fetched or pulled is not work done here.
        if let r = try? command(git, base + ["log", "-g", "HEAD", "--branches", "--since=30.days", "--no-show-signature", "--format=%ct %gs"],
                                environment: env, timeout: 5, outputLimit: 8 << 20), r.code == 0 {
            let zone = Double(TimeZone.current.secondsFromGMT())
            found.days = Set(r.out.split(separator: "\n").compactMap { line -> Int? in
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, parts[1].hasPrefix("commit"), let at = Double(parts[0]) else { return nil }
                return Int(((at + zone) / 86400).rounded(.down))
            }).count
        }
        if let r = try? command(git, base + ["log", "--all", "-1", "--no-show-signature", "--format=%ct"], environment: env, timeout: 5, outputLimit: 256),
           r.code == 0 { found.last = Double(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var info = stat()
        if found.last == nil, found.days == 0, lstat(root + "/.git", &info) == 0, Date().timeIntervalSince1970 - Double(info.st_birthtimespec.tv_sec) < 30 * 86400 { found.fresh = true }
        return found
    }
    static func scan(_ paths: Paths, protected: [String]) throws -> Scan {
        guard let git = GitChanges.executable() else { throw HostError("git_unavailable", "这台 Mac 上没有找到 git") }
        let home = Files.realPath(paths.home).path ?? paths.home
        let roots = repositories(home: home).filter { !Files.sensitive(rel: String($0.dropFirst(home.count)), abs: $0, protected: protected) }
        final class Box: @unchecked Sendable { let lock = NSLock(); var found: [Found] = [] }
        let box = Box(), queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3   // a scan must not make a busy Mac busier
        for root in roots { queue.addOperation { guard let f = inspect(root, home: home, git: git) else { return }; box.lock.lock(); box.found.append(f); box.lock.unlock() } }
        queue.waitUntilAllOperationsAreFinished()
        let scan = Scan(at: Date().timeIntervalSince1970, repos: box.found.sorted { $0.path < $1.path })
        try makeDir(paths.state)
        if let data = try? JSONEncoder().encode(scan) { try? BriefStore.write(data, to: scanFile(paths)) }
        return scan
    }
    static func lastScan(_ paths: Paths) -> Scan? {
        BriefStore.readFile(scanFile(paths), limit: 1 << 20).flatMap { try? JSONDecoder().decode(Scan.self, from: $0) }
    }
    /// Refused before it had a remote: with the address noted, a clone on another Mac is known as the same one and
    /// not asked about. Just newer than the record, never than one the owner changed since.
    static func addressed(_ records: [Record], repos: [Found], host: String) -> [Record] {
        let remotes = Dictionary(repos.compactMap { r in r.remote.map { (r.path, $0) } }, uniquingKeysWith: { a, _ in a })
        return records.compactMap { r in
            guard r["state"] as? String == "dismissed", r["remote"] == nil, let path = (r["paths"] as? [String: String])?[host], let remote = remotes[path] else { return nil }
            var out = r; out["remote"] = remote; out["updated_at"] = (jsonInteger(r["updated_at"]) ?? 0) + 1; return out
        }
    }
    /// Found, worked on within the month or just set up, and in no record (left and dismissed ones included). A
    /// copy of somebody else's code has no commit made here, so it is not among them.
    static func candidates(_ repos: [Found], records: [Record], host: String) -> [Found] {
        let remotes = Set(records.compactMap { $0["remote"] as? String })
        let known = Set(records.compactMap { ($0["paths"] as? [String: String])?[host] })
        return repos.filter { ($0.days > 0 || $0.fresh == true) && !known.contains($0.path) && !($0.remote.map(remotes.contains) ?? false) }
            .sorted { ($0.days, $0.last ?? 0) > ($1.days, $1.last ?? 0) }
    }

    /// Folders the owner's sessions are open in that are no repository and in no project: work that Git does not show.
    static func unlisted(_ cwds: [String], places: [String], records: [Record], host: String, home: String, protected: [String]) -> [Found] {
        let known = Set(records.compactMap { ($0["paths"] as? [String: String])?[host] }).union(places)
        return Set(cwds).filter { cwd in
            guard cwd.hasPrefix(home + "/"), !archived(cwd), GitSummary.locate(cwd) == nil, !known.contains(where: { cwd == $0 || cwd.hasPrefix($0 + "/") || $0.hasPrefix(cwd + "/") }) else { return false }
            let rel = String(cwd.dropFirst(home.count + 1)), parts = rel.split(separator: "/")
            // "Projects" itself holds projects and is none.
            return !parts.contains { $0.hasPrefix(".") || skipped.contains($0.lowercased()) } && !["projects", "developer", "development", "code", "src", "work", "repos"].contains(rel.lowercased())
                && !Files.sensitive(rel: rel, abs: cwd, protected: protected)
        }.sorted().map { Found(path: $0, remote: nil, days: 1, last: nil, common: "") }
    }

    // MARK: here

    /// Where a project is on this Mac: its recorded folder, else a scanned copy of the same repository.
    /// A folder marked `ARCHIVED.md` since is never offered: the worktree in use, another copy, or nothing.
    static func location(_ record: Record, host: String, home: String, scan: Scan?) -> String? {
        if let path = (record["paths"] as? [String: String])?[host], let real = Files.realPath(path).path {
            if !archived(real) { return real }
            if let common = GitSummary.locate(real)?.commonDir, common.hasSuffix("/.git"),
               let current = workFolder(String(common.dropLast(5)), home: home), !archived(current) { return current }
        }
        guard let remote = record["remote"] as? String else { return nil }
        return scan?.repos.filter { $0.remote == remote && !archived($0.path) }.max { ($0.last ?? 0) < ($1.last ?? 0) }.flatMap { Files.realPath($0.path).path }
    }
    /// Commits on HEAD that no remote branch has: a new branch without an upstream has no `ahead`.
    static func unpushed(_ place: String) -> Int? {
        guard let git = GitChanges.executable(),
              let r = try? command(git, ["-C", place, "--no-pager"] + GitChanges.hardening + ["rev-list", "--count", "HEAD", "--not", "--remotes"],
                                   environment: GitChanges.environment(), timeout: 5, outputLimit: 256), r.code == 0 else { return nil }
        return Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// `fresh`: git's state as of now, not the few seconds old one `list` may use (asked before leaving a project).
    static func list(_ paths: Paths, host: String, sessions: [(id: String, cwd: String)], protected: [String], fresh: Bool = false) throws -> [String: Any] {
        // The phone waits 20 s for all of it.
        let until = Date().addingTimeInterval(14)
        let records = try load(paths), scan = lastScan(paths), home = Files.realPath(paths.home).path ?? paths.home
        let active = records.filter { $0["state"] as? String == "active" }
        var places: [String: String] = [:]
        for r in active { if let id = r["id"] as? String, let p = location(r, host: host, home: home, scan: scan) { places[id] = p } }
        let gits = GitSummary.lookup(Array(places.values), paths: paths, protected: protected, fresh: fresh)
        let known = places.sorted { $0.key < $1.key }.map { ProjectFacts.Place(id: $0.key, path: $0.value, common: GitSummary.locate($0.value)?.commonDir) }
        let facts = ProjectFacts.lookup(known.filter { $0.common != nil }.map(\.path), paths: paths, host: host, places: known, fresh: fresh, until: until)
        let cwds = sessions.compactMap { s in Files.realPath(s.cwd).path.map { (id: s.id, cwd: $0, common: GitSummary.locate($0)?.commonDir) } }
        var here: [String: Any] = [:]
        for (id, place) in places {
            var item: [String: Any] = ["path": place]
            if let git = gits[place] { item["git"] = git }
            let common = known.first { $0.id == id }?.common
            // 0.31.0: a repository, also when git did not say more in time.
            if common != nil { item["repo"] = true }
            // By the shared git folder: a worktree is not scanned itself.
            if let repo = scan?.repos.first(where: { $0.common == common }) {
                if let last = repo.last { item["last_commit"] = Int(last) }
                item["remote"] = repo.remote != nil
                if let r = repo.remote { item["repository"] = r }
            }
            // 0.31.0: as of now, where the scan can be a day old.
            if let f = facts[place] {
                if let v = f.version { item["version"] = v }
                if let at = f.commitAt { item["commit_at"] = at }
                if let r = f.remote { item["remote"] = r }
                if var git = item["git"] as? [String: Any], let n = f.unpushed {
                    // An upstream can be a local branch: only this says that a remote has them.
                    git["unpushed"] = n
                    if git["ahead"] == nil { git["ahead"] = n }
                    item["git"] = git
                }
            }
            item["sessions"] = cwds.filter { $0.cwd == place || $0.cwd.hasPrefix(place + "/") || (common != nil && $0.common == common) }.map(\.id)
            here[id] = item
        }
        var out: [String: Any] = ["host_id": host, "projects": records, "here": here]
        if let report = ToolVersions.read(paths.home) { out["tools"] = report }
        else if ToolVersions.exists(paths.home) { out["tools_unverified"] = true }
        if let scan {
            out["scanned_at"] = Int(scan.at)
            out["found"] = (candidates(scan.repos, records: records, host: host) + unlisted(cwds.map(\.cwd), places: Array(places.values), records: records, host: host, home: home, protected: protected)).prefix(50).map { f -> [String: Any] in
                var item: [String: Any] = ["path": f.path, "name": (f.path as NSString).lastPathComponent, "days": f.days]
                if let r = f.remote { item["remote"] = r }
                if let l = f.last { item["last_commit"] = Int(l) }
                return item
            }
        }
        return out
    }

    // MARK: create

    static func folderName(_ name: String) -> String? {
        let bad = CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines)
        let t = name.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.hasPrefix("."), !t.hasPrefix("-"), t.utf8.count <= 200, !t.allSatisfy({ $0 == "-" }) else { return nil }
        return t
    }
    /// A new folder under ~/Projects with git and an AGENTS.md. An existing folder is refused: the phone registers those with `save`.
    static func create(_ raw: Record, paths: Paths, host: String) throws -> Record {
        var record = try checked(raw)
        guard let name = record["name"] as? String, let folder = folderName(name) else { throw bad("这个名称不能用作文件夹名，请换一个") }
        // A repeated request (the answer was lost on the way) finds what the first one made.
        if let old = try load(paths).first(where: { $0["id"] as? String == record["id"] as? String }),
           let path = (old["paths"] as? [String: String])?[host], Files.realPath(path).path != nil { return old }
        let git = GitChanges.executable(), plain = record["vcs"] as? String == "none"
        guard git != nil || plain else { throw HostError("git_unavailable", "这台 Mac 上没有找到 git") }
        let home = Files.realPath(paths.home).path ?? paths.home, parent = home + "/Projects"
        if mkdir(parent, 0o755) != 0, errno != EEXIST { throw HostError("internal", "无法建立项目文件夹") }
        let path = parent + "/" + folder
        guard mkdir(path, 0o755) == 0 else {
            throw errno == EEXIST ? HostError("folder_exists", "已经有同名文件夹，请换个名称，或选择已有文件夹") : HostError("internal", "无法建立项目文件夹")
        }
        var lines = ["# " + name, ""]
        if let goal = record["goal"] as? String { lines += [goal, ""] }
        try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path + "/AGENTS.md"))
        try Data("@AGENTS.md\n".utf8).write(to: URL(fileURLWithPath: path + "/CLAUDE.md"))
        if let git, !plain {
            let r = try command(git, ["-C", path, "-c", "init.defaultBranch=main", "init", "-q"], environment: GitChanges.environment(), timeout: 10)
            guard r.code == 0 else { throw HostError("internal", "文件夹已建好，但 git 初始化失败") }
        }
        var places = record["paths"] as? [String: String] ?? [:]
        places[host] = path; record["paths"] = places
        if record["home"] == nil { record["home"] = host }
        try save([record], paths: paths)
        return record
    }
    // MARK: check (0.30.0)

    /// Folders whose files are made again or belong to one Mac's tools, not to the project's setup.
    static let generated: Set<String> = [".git", ".build", ".claude", ".codex", ".cursor", ".vscode", ".idea", ".next", ".cache", ".gradle", ".swiftpm", ".expo",
        ".venv", ".tox", "coverage", "target", "out", "logs", "__pycache__", "xcuserdata", "carthage"]
    static let configNames: Set<String> = [".npmrc", ".netrc", ".yarnrc.yml", "google-services.json", "googleservice-info.plist", "keystore.properties", "exportoptions.plist",
        "config.json", "config.yml", "config.yaml", "config.toml", "config.ini", "settings.json", "settings.toml"]
    /// A file the project needs and git does not carry, by its name alone.
    static func configLike(_ raw: String) -> Bool {
        let name = raw.lowercased()
        if [".example", ".sample", ".template", ".dist", ".log", ".lock", ".pid", ".bak", ".swp", "~"].contains(where: name.hasSuffix) { return false }
        // Written again by the tools on each Mac.
        if ["local.properties", "generated.xcconfig"].contains(name) || (name.hasPrefix("pods-") && name.hasSuffix(".xcconfig")) { return false }
        if name == ".env" || name.hasPrefix(".env.") || configNames.contains(name) || Files.sensitiveName(name) { return true }
        if [".xcconfig", ".mobileprovision", ".tfvars"].contains(where: name.hasSuffix) { return true }
        if name.hasPrefix("secrets.") || name.hasPrefix("credentials.") || name.hasPrefix("local.") { return true }
        return name.contains(".local.") || name.hasSuffix(".local")
    }
    static func skips(_ rel: String) -> Bool { rel.split(separator: "/").contains { generated.contains($0.lowercased()) || skipped.contains($0.lowercased()) } }
    /// Untracked files under `root` that look like its setup. Names only: no file is opened.
    static func configFiles(_ root: String, git: String, limit: Int = 200) throws -> (files: [String], truncated: Bool) {
        let r = try command(git, ["-C", root, "--no-pager"] + GitChanges.hardening + ["ls-files", "-z", "--others", "--directory"],
                            environment: GitChanges.environment(), timeout: 8, outputLimit: 8 << 20)
        guard r.code == 0 else { throw HostError("internal", "没能核对这个项目的文件") }
        var out: Set<String> = [], visits = 0, cut = false
        func add(_ rel: String) { if !hasControl(rel), rel.utf8.count <= 1024 { out.insert(rel) } else { cut = true } }
        /// A folder with nothing tracked in it is one line of git's. Whatever is not looked at is said (`cut`).
        func enter(_ rel: String, _ depth: Int) {
            guard visits < 20000, depth >= 0, let handle = opendir(root + "/" + rel) else { cut = true; return }
            defer { closedir(handle) }
            while true {
                errno = 0
                guard let entry = readdir(handle) else { if errno != 0 { cut = true }; return }
                visits += 1
                guard visits < 20000 else { cut = true; return }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." || skips(name) { continue }
                if entry.pointee.d_type == DT_DIR { if access(root + "/" + rel + name + "/.git", F_OK) != 0 { enter(rel + name + "/", depth - 1) } }
                else if entry.pointee.d_type == DT_UNKNOWN { cut = true }
                else if configLike(name) { add(rel + name) }
            }
        }
        for part in r.out.split(separator: "\0") {
            let rel = String(part)
            if skips(rel) { continue }
            if rel.hasSuffix("/") { if access(root + "/" + rel + ".git", F_OK) != 0 { enter(rel, 12) } }
            else if configLike((rel as NSString).lastPathComponent) { add(rel) }
        }
        let all = out.sorted()
        return (Array(all.prefix(limit)), cut || all.count > limit)
    }
    /// Whether work on a project can go on here. The home Mac says what it has (`head`, `dirty`, `ahead`,
    /// `files`); another one, asked with that, what it lacks (`has`, `missing`). Nothing is read, copied or changed.
    static func check(_ params: [String: Any], paths: Paths, host: String, protected: [String]) throws -> [String: Any] {
        guard let id = (params["id"] as? String)?.lowercased(), let record = try load(paths).first(where: { $0["id"] as? String == id && $0["state"] as? String == "active" })
        else { throw bad("没有这个项目") }
        // Its data stays on the home Mac, file names included; the phone does not ask, and this holds if it does.
        guard record["sensitivity"] as? String != "local_only" else { throw bad("这个项目的资料不离开主力机，不核对") }
        let wanted = params["files"] as? [String], have = params["have"] as? String
        guard params["files"] == nil || (wanted.map { list in list.count <= 200 && list.allSatisfy { f in
            !f.isEmpty && !f.hasPrefix("/") && f.utf8.count <= 1024 && !hasControl(f) && !f.split(separator: "/").contains("..") } } ?? false),
              params["have"] == nil || (have.map { (40...64).contains($0.count) && $0.allSatisfy { $0.isHexDigit && $0.isASCII } } ?? false)
        else { throw bad("核对的参数无效") }
        let home = Files.realPath(paths.home).path ?? paths.home
        guard let place = location(record, host: host, home: home, scan: lastScan(paths)) else { return ["host_id": host, "place": false, "git": false] }
        var out: [String: Any] = ["host_id": host, "place": true, "git": false]
        if let wanted { out["missing"] = wanted.filter { var info = stat(); return stat(place + "/" + $0, &info) != 0 || info.st_mode & S_IFMT != S_IFREG } }   // a dead link is not a file
        guard let git = GitChanges.executable() else { throw HostError("git_unavailable", "这台 Mac 上没有找到 git") }
        let base = ["-C", place, "--no-pager"] + GitChanges.hardening, env = GitChanges.environment()
        guard GitSummary.locate(place) != nil else { return out }
        out["git"] = true
        func head() -> String? {
            guard let r = try? command(git, base + ["rev-parse", "--verify", "-q", "HEAD"], environment: env, timeout: 3, outputLimit: 256), r.code == 0 else { return nil }
            return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var at = head()
        out["head"] = at
        if let have {
            // 1: not in this branch; 128: a commit this copy has never seen. Anything else (a time limit) says nothing.
            if let r = try? command(git, base + ["merge-base", "--is-ancestor", have, "HEAD"], environment: env, timeout: 5, outputLimit: 4096), [0, 1, 128].contains(r.code) {
                out["has"] = r.code == 0
            }
        } else {
            // An agent may commit in between: the commit and the state have to belong together, else neither is said.
            for attempt in 0..<2 {
                out["dirty"] = nil; out["ahead"] = nil
                if let state = GitSummary.lookup([place], paths: paths, protected: protected, fresh: true)[place] {
                    out["dirty"] = state["dirty"]
                    if let ahead = state["ahead"] ?? unpushed(place) { out["ahead"] = ahead }
                }
                let now = head()
                if now == at { break }
                at = now; out["head"] = now
                if attempt == 1 { out["head"] = nil; out["dirty"] = nil; out["ahead"] = nil }
            }
        }
        if wanted == nil {
            let found = try configFiles(place, git: git)
            out["files"] = found.files
            if found.truncated { out["truncated"] = true }
        }
        return out
    }
}

extension HostService {
    /// `action`: list (default) | save {projects} | scan | create {project} | check {id, have?, files?} | history {id} | report {reports}.
    func projects(_ params: [String: Any]) throws -> [String: Any] {
        let store = try state.locked { $0 }
        let action = params["action"] as? String ?? "list"
        switch action {
        case "list": break
        case "scan":
            let scan = try Projects.scan(paths, protected: protectedFilePaths)
            let refused = Projects.addressed(try Projects.load(paths), repos: scan.repos, host: store.hostId)
            if !refused.isEmpty { _ = try Projects.save(refused, paths: paths) }
        case "save":
            guard let records = params["projects"] as? [[String: Any]] else { throw HostError("bad_request", "缺少参数 projects") }
            let saved = try Projects.save(records, paths: paths)
            // Not cleaned up is not saved: the phone sends it again.
            try Projects.forget(Set(records.filter { $0["sensitivity"] as? String == "local_only" || $0["state"] as? String != "active" }.compactMap { ($0["id"] as? String)?.lowercased() }), paths: paths)
            return ["host_id": store.hostId, "saved": saved]
        case "create":
            guard let record = params["project"] as? [String: Any] else { throw HostError("bad_request", "缺少参数 project") }
            return ["host_id": store.hostId, "project": try Projects.create(record, paths: paths, host: store.hostId)]
        case "history": return try Projects.history(params, paths: paths, host: store.hostId)
        case "report": return ["host_id": store.hostId, "saved": try Projects.report(params, paths: paths, host: store.hostId)]
        case "check": return try Projects.check(params, paths: paths, host: store.hostId, protected: protectedFilePaths)
        default: throw HostError("bad_request", "不支持的操作")
        }
        return try Projects.list(paths, host: store.hostId, sessions: store.sessions.filter { $0.closedAt == nil }.map { ($0.id, $0.cwd) },
                                 protected: protectedFilePaths, fresh: params["fresh"] as? Bool == true)
    }
    func machineStatus() throws -> [String: Any] {
        let store = try state.locked { $0 }
        let panes = (try? tmux.panes()) ?? [:]
        var roots: [Int32: String] = [:]
        for s in store.sessions { if let p = tmux.livePane(s, panes), !p.dead, let pid = Int32(exactly: p.pid), pid > 1 { roots[pid] = s.id } }
        var out = MachineStatus.read(home: paths.home, panes: roots, average: CPUHistory.note(paths), clean: Disk.advised(paths))
        out["host_id"] = store.hostId
        return out
    }
}

public enum ProjectsProbe {
    public static func normalized(_ remote: String) -> String? { Projects.normalized(remote: remote) }
    public static func configLike(_ name: String) -> Bool { Projects.configLike(name) }
    public static func folderName(_ name: String) -> String? { Projects.folderName(name) }
}
