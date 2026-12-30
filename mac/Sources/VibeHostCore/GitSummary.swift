import Darwin
import Foundation

/// `list`'s `git` (helper 0.19.0, docs/SESSION_BRIEF.md §2): the branch of the repository a
/// session's folder is in, how many files differ from HEAD (tracked changes plus untracked files),
/// and how many commits are not pushed. Local information only (no fetch, no `gh`).
///
/// `list` is polled, so it must not get slower: each repository's answer is cached in
/// `<state>/git-summary.json` under a key made of the modification times of its HEAD, index,
/// current branch ref and packed-refs, for at most `ttl` seconds (edits to work-tree files change
/// none of those). A warm `list` starts no git process. On a miss, `git config` (to switch off
/// every configured filter driver, as GitChanges does) and one `git status --porcelain=v2` run with
/// GitChanges' hardening and a 2 s limit each; a failure or timeout is cached for five minutes and
/// the session simply has no `git`. Folders file browsing refuses (secrets, the helper's own
/// files), the whole disk and the home folder itself (a home directory under version control
/// would make every refresh scan the whole home) are never looked at.
enum GitSummary {
    static var ttl: TimeInterval {
        if let ms = ProcessInfo.processInfo.environment["VIBETERM_GIT_TTL_MS"].flatMap(Int.init), (0...600_000).contains(ms) { return Double(ms) / 1000 }
        return 10
    }
    static let failureTTL: TimeInterval = 300
    static let callSeconds: TimeInterval = 2
    static let dirtyCap = 999

    struct Summary: Codable, Equatable {
        var branch: String?
        var dirty: Int
        var ahead: Int?
        /// Commits the remote had at the last fetch and this branch lacks (0.31.0).
        var behind: Int?
        var upstream: Bool
        var detached: Bool
        var json: [String: Any] {
            var out: [String: Any] = ["dirty": dirty, "upstream": upstream, "detached": detached]
            if let branch { out["branch"] = branch }
            if let ahead { out["ahead"] = ahead }
            if let behind { out["behind"] = behind }
            return out
        }
    }
    struct Entry: Codable { var key: String; var at: Double; var summary: Summary? }
    struct CacheFile: Codable {
        var v = 1
        var repos: [String: Entry] = [:]
        /// The git last used, with its modification time, and whether it honors GIT_NO_LAZY_FETCH.
        var git: String? = nil
        var gitStamp: Double? = nil
        var gitLazyOff: Bool? = nil
    }

    static func cacheFile(_ paths: Paths) -> String { paths.state + "/git-summary.json" }

    struct Repository { let root: String; let gitDir: String; let commonDir: String }

    /// The repository whose work tree holds `dir` (a resolved path): `.git` folder, or a `.git` file
    /// pointing at a worktree's or submodule's git directory.
    static func locate(_ dir: String) -> Repository? {
        var current = dir
        while true {
            let dotGit = current == "/" ? "/.git" : current + "/.git"
            var info = stat()
            if lstat(dotGit, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFDIR {
                    return Repository(root: current, gitDir: dotGit, commonDir: dotGit)
                }
                if info.st_mode & S_IFMT == S_IFREG, info.st_size < 4096,
                   let text = BriefStore.readFile(dotGit, limit: 4096).map({ String(decoding: $0, as: UTF8.self) }),
                   text.hasPrefix("gitdir: ") {
                    var target = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !target.hasPrefix("/") { target = current + "/" + target }
                    target = Files.lexical(target)
                    var common = target
                    if let data = BriefStore.readFile(target + "/commondir", limit: 4096) {
                        var c = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !c.hasPrefix("/") { c = target + "/" + c }
                        common = Files.lexical(c)
                    }
                    return Repository(root: current, gitDir: target, commonDir: common)
                }
                return nil
            }
            if current == "/" { return nil }
            current = (current as NSString).deletingLastPathComponent
            if current.isEmpty { return nil }
        }
    }

    static func mtime(_ path: String) -> String {
        var info = stat()
        guard stat(path, &info) == 0 else { return "-" }
        return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec).\(info.st_size)"
    }
    /// HEAD, index, the branch HEAD names, packed-refs: any commit, checkout, stage or ref update changes one.
    static func key(_ repo: Repository) -> String {
        var parts = [mtime(repo.gitDir + "/HEAD"), mtime(repo.gitDir + "/index"), mtime(repo.commonDir + "/packed-refs")]
        if let head = BriefStore.readFile(repo.gitDir + "/HEAD", limit: 1024).map({ String(decoding: $0, as: UTF8.self) }),
           head.hasPrefix("ref: ") {
            let ref = head.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            if ref.hasPrefix("refs/"), !ref.contains("..") { parts.append(mtime(repo.commonDir + "/" + ref)) }
        }
        return parts.joined(separator: "|")
    }

    /// Resolved session folders → their `git` object; folders without one are absent.
    static func lookup(_ dirs: [String], paths: Paths, protected: [String], fresh uncached: Bool = false) -> [String: [String: Any]] {
        var repoOf: [String: Repository] = [:]
        let home = Files.realPath(paths.home).path ?? paths.home
        for dir in Set(dirs) where dir != "/" && dir != home && !Files.sensitive(rel: dir, abs: dir, protected: protected) {
            guard let repo = locate(dir), repo.root != "/", repo.root != home,
                  !Files.sensitive(rel: repo.root, abs: repo.root, protected: protected) else { continue }
            repoOf[dir] = repo
        }
        guard !repoOf.isEmpty else { return [:] }
        let file = cacheFile(paths)
        var cache = BriefStore.readFile(file, limit: 1 << 20).flatMap { try? JSONDecoder().decode(CacheFile.self, from: $0) } ?? CacheFile()
        let now = Date().timeIntervalSince1970
        var results: [String: Summary] = [:], misses: [Repository] = [], keys: [String: String] = [:]
        for repo in Dictionary(repoOf.values.map { ($0.root, $0) }, uniquingKeysWith: { a, _ in a }).values {
            let k = key(repo)
            keys[repo.root] = k
            if !uncached, let entry = cache.repos[repo.root], entry.key == k, now - entry.at >= 0,
               now - entry.at < (entry.summary == nil ? failureTTL : ttl) {
                if let s = entry.summary { results[repo.root] = s }
            } else { misses.append(repo) }
        }
        if !misses.isEmpty, let git = GitChanges.executable() {
            let stamp = (try? FileManager.default.attributesOfItem(atPath: git))?[.modificationDate] as? Date
            if cache.git != git || cache.gitStamp != stamp?.timeIntervalSince1970 || cache.gitLazyOff == nil {
                cache.git = git; cache.gitStamp = stamp?.timeIntervalSince1970; cache.gitLazyOff = GitChanges.honorsNoLazyFetch(git)
            }
            let lazyOff = cache.gitLazyOff ?? false
            final class Results: @unchecked Sendable {
                let lock = NSLock(); var values: [String: Summary?] = [:]
                func set(_ root: String, _ summary: Summary?) { lock.lock(); values[root] = .some(summary); lock.unlock() }
            }
            let fresh = Results(), roots = misses.map(\.root)
            DispatchQueue.concurrentPerform(iterations: roots.count) { index in
                fresh.set(roots[index], status(roots[index], git: git, lazyOff: lazyOff))
            }
            for (root, summary) in fresh.values {
                cache.repos[root] = Entry(key: keys[root] ?? "", at: now, summary: summary)
                if let summary { results[root] = summary }
            }
            cache.repos = cache.repos.filter { now - $0.value.at < 86400 }
            if let data = try? JSONEncoder().encode(cache) { try? BriefStore.write(data, to: file) }
        }
        var out: [String: [String: Any]] = [:]
        for (dir, repo) in repoOf { if let s = results[repo.root] { out[dir] = s.json } }
        return out
    }

    /// One repository's summary; nil when git fails, times out, or could fetch (a partial clone with a git older than 2.44).
    static func status(_ root: String, git: String, lazyOff: Bool) -> Summary? {
        let env = GitChanges.environment()
        let base = ["-C", root, "--no-pager", "--literal-pathspecs", "--no-optional-locks"] + GitChanges.hardening
        guard let config = try? command(git, base + ["config", "-z", "--name-only", "--get-regexp",
                                                      #"^(filter\..*|extensions\.partialclone|remote\..*\.promisor)$"#],
                                         environment: env, timeout: callSeconds, outputLimit: 1 << 20),
              config.code == 0 || config.code == 1 else { return nil }
        var filters: Set<String> = [], partial = false
        for name in config.out.split(separator: "\0").map({ String($0).lowercased() }) {
            if name == "extensions.partialclone" || (name.hasPrefix("remote.") && name.hasSuffix(".promisor")) { partial = true; continue }
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 3, parts[0] == "filter" { filters.insert(parts.dropFirst().dropLast().joined(separator: ".")) }
        }
        if partial && !lazyOff { return nil }
        let off = filters.sorted().flatMap { name in
            ["clean", "smudge", "process"].flatMap { ["-c", "filter.\(name).\($0)="] } + ["-c", "filter.\(name).required=false"]
        }
        guard let r = try? command(git, base + off + ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal",
                                                      "--ignore-submodules=all", "--no-renames"],
                                   environment: env, timeout: callSeconds, outputLimit: 8 << 20),
              r.code == 0 else { return nil }
        return parse(r.out)
    }

    static func parse(_ output: String) -> Summary {
        var summary = Summary(branch: nil, dirty: 0, ahead: nil, upstream: false, detached: false)
        for record in output.split(separator: "\0") {
            if record.hasPrefix("# branch.head ") {
                let head = String(record.dropFirst("# branch.head ".count))
                if head == "(detached)" { summary.detached = true } else { summary.branch = head }
            } else if record.hasPrefix("# branch.upstream ") {
                summary.upstream = true
            } else if record.hasPrefix("# branch.ab ") {
                let parts = record.dropFirst("# branch.ab ".count).split(separator: " ")
                if let first = parts.first, first.hasPrefix("+"), let n = Int(first.dropFirst()) { summary.ahead = n }
                if let last = parts.last, last.hasPrefix("-"), let n = Int(last.dropFirst()) { summary.behind = n }
            } else if let c = record.first, ["1", "2", "u", "?"].contains(c), record.dropFirst().first == " " {
                summary.dirty += 1
            }
        }
        summary.dirty = min(summary.dirty, dirtyCap)
        if !summary.upstream { summary.ahead = nil; summary.behind = nil }
        return summary
    }
}

public enum GitSummaryProbe {
    public static func parse(_ output: String) -> [String: Any] { GitSummary.parse(output).json }
}
