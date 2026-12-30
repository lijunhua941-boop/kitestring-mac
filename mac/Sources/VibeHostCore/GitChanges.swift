import Foundation
import Darwin

/// 「改动」(helper 0.16.6, feature `git_diff`, docs/GIT_CHANGES.md): what the agent changed in a
/// session's folder, compared with HEAD. Read-only: two RPCs, `git_changes` (the file list) and
/// `git_diff` (one file's unified diff).
///
/// Every git call runs from argv (never a shell) with the repository's ways of running a program
/// turned off: no external diff or textconv, no fsmonitor hook, every configured clean/smudge
/// filter emptied, no pager, and submodule work trees left alone (no child git there). Optional
/// locks are off, so `git status` never rewrites the index. Lazy fetching from a partial clone's
/// promisor remote is off (`GIT_NO_LAZY_FETCH`, git 2.44+; an older git refuses partial clones).
/// Each call has a time limit. Only the session's folder (and below) is looked at, the same
/// boundary as file browsing, and files that browsing treats as secrets are listed but their diff
/// is refused: `git_diff` takes single files only and checks every file in the diff it produced.
public enum GitChanges {
    /// One file's diff text, at most (bytes of UTF-8); cut at a line end, `truncated: true`.
    public static let diffLimit = 256 * 1024
    /// Files listed, at most; the rest are counted in `total` and `truncated: true`.
    public static let fileLimit = 2000
    /// Bytes of encoded file rows, at most (helper 0.16.7): a rename carries two paths and JSON
    /// escaping (`\/`, `\"`, `\u0001`) can triple a name, so 2000 rows alone do not keep the reply
    /// below the phone's 4 MiB limit for one RPC reply (SSHConnection). The rest of the reply (root,
    /// prefix, cwd, branch, host_id, counts) is well under the 1 MiB left.
    public static let rowBudget = 3 << 20
    /// Per git call; the whole request has `requestSeconds`.
    public static let callSeconds: TimeInterval = 5
    public static let requestSeconds: TimeInterval = 10
    /// Untracked files whose lines are counted (≤ 1 MiB each, not binary, not secret).
    static let countLimit = 300
    static let countBytes = 1 << 20

    // MARK: git itself

    /// The git to run: Homebrew's, then Apple's only when the developer tools are installed (the
    /// /usr/bin/git shim otherwise opens the "install command line tools" dialog on the Mac).
    /// `VIBETERM_GIT_BIN` overrides (tests).
    public static func executable(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let override = environment["VIBETERM_GIT_BIN"] {
            return override.hasPrefix("/") && access(override, X_OK) == 0 ? override : nil
        }
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where access(path, X_OK) == 0 { return path }
        let tools = ["/Library/Developer/CommandLineTools/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
        if tools.contains(where: { access($0, X_OK) == 0 }) { return "/usr/bin/git" }
        if let r = try? command("/usr/bin/xcode-select", ["-p"], timeout: 2), r.code == 0 {
            let dir = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if dir.hasPrefix("/"), access(dir + "/usr/bin/git", X_OK) == 0 { return "/usr/bin/git" }
        }
        return nil
    }

    /// The environment git runs with: the helper's own minus every `GIT_*` variable (a stray
    /// GIT_DIR, GIT_EXTERNAL_DIFF or GIT_CONFIG_PARAMETERS must not apply), plus the safe ones.
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base.filter { !$0.key.hasPrefix("GIT_") }
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_LITERAL_PATHSPECS"] = "1"
        // A partial clone missing a blob must not fetch it from its promisor remote (git 2.44+;
        // `guardLazyFetch` refuses partial clones when the git is older).
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_PAGER"] = "cat"; env["PAGER"] = "cat"
        env["GIT_ASKPASS"] = "/usr/bin/false"; env["SSH_ASKPASS"] = "/usr/bin/false"
        env["LC_ALL"] = "C"
        return env
    }

    /// Settings that win over the repository's (`-c` comes after every config file).
    static let hardening: [String] = [
        "core.fsmonitor=false", "core.untrackedCache=false", "core.pager=cat", "core.quotePath=false",
        "core.hooksPath=/dev/null", "diff.external=", "diff.noprefix=false", "diff.mnemonicPrefix=false",
        "diff.relative=false", "diff.submodule=short", "color.ui=false", "status.submoduleSummary=false",
    ].flatMap { ["-c", $0] }

    struct Runner {
        let git: String
        let cwd: String
        let env: [String: String]
        let deadline: TimeInterval
        var filters: [String] = []

        init(git: String, cwd: String) {
            self.git = git; self.cwd = cwd; env = GitChanges.environment()
            deadline = ProcessInfo.processInfo.systemUptime + GitChanges.requestSeconds
        }
        func run(_ args: [String], outputLimit: Int = 4 << 20) throws -> CommandResult {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0.05 else { throw GitChanges.timeout }
            let argv = ["-C", cwd, "--no-pager", "--literal-pathspecs", "--no-optional-locks"] + GitChanges.hardening + filters + args
            let r = try command(git, argv, environment: env, timeout: min(GitChanges.callSeconds, left), outputLimit: outputLimit)
            if r.code == commandTimeoutExitCode { throw GitChanges.timeout }
            return r
        }
        /// A git too old to turn lazy fetching off reads only repositories that cannot fetch lazily:
        /// any `extensions.partialClone` or `remote.*.promisor` (even `false`) refuses the request.
        func guardLazyFetch() throws {
            if GitChanges.honorsNoLazyFetch(git) { return }
            let r = try run(["config", "-z", "--name-only", "--get-regexp", #"^(extensions\.partialclone|remote\..+\.promisor)$"#],
                            outputLimit: 1 << 16)
            if r.code == 1 { return }   // none configured
            if r.code == 0 { throw GitChanges.partialClone }
            throw HostError("git_failed", "git status 失败", "host")
        }
        /// `rel` (below `cwd`) is a submodule's entry in the index, and nothing else is below it.
        func isGitlink(_ rel: String) throws -> Bool {
            let r = try run(["ls-files", "--stage", "-z", "--", rel], outputLimit: 1 << 16)
            let records = r.out.split(separator: "\0")
            guard r.code == 0, records.count == 1 else { return false }
            let record = records[0]
            guard let tab = record.firstIndex(of: "\t") else { return false }
            return record.hasPrefix("160000 ") && record[record.index(after: tab)...] == rel
        }
        /// Every filter driver configured anywhere (repository, user, system) emptied: a filter's
        /// clean command runs when status or diff reads a changed file. `git config` only reads.
        mutating func disableFilters() throws {
            let r = try run(["config", "-z", "--name-only", "--get-regexp", #"^filter\."#], outputLimit: 1 << 20)
            guard r.code == 0 else { return }   // 1: none configured
            var names: Set<String> = []
            for key in r.out.split(separator: "\0") {
                let parts = key.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count >= 3 else { continue }
                names.insert(parts.dropFirst().dropLast().joined(separator: "."))
            }
            filters = names.sorted().flatMap { name in
                ["clean", "smudge", "process"].flatMap { ["-c", "filter.\(name).\($0)="] } + ["-c", "filter.\(name).required=false"]
            }
        }
    }
    static var timeout: HostError { HostError("git_timeout", "git 没有及时回答，请稍后再试", "host", detail: "timeout") }
    static var partialClone: HostError {
        HostError("git_partial_clone", "这是部分克隆的仓库，这台 Mac 上的 git 太旧（需要 2.44 或更新），查看改动可能联网下载，已停止", "host")
    }

    // MARK: lazy fetching

    /// git 2.44 is the first to honor `GIT_NO_LAZY_FETCH`.
    static let lazyFetchSwitch = (major: 2, minor: 44)

    /// `git version 2.50.1 (Apple Git-155)` → (2, 50); nil when it says something else.
    static func parseVersion(_ text: String) -> (major: Int, minor: Int)? {
        guard let range = text.range(of: #"git version (\d+)\.(\d+)"#, options: .regularExpression) else { return nil }
        let numbers = text[range].dropFirst("git version ".count).split(separator: ".")
        guard numbers.count >= 2, let major = Int(numbers[0]), let minor = Int(numbers[1]) else { return nil }
        return (major, minor)
    }

    /// Whether this git turns lazy fetching off when asked (an unknown version: no).
    static func honorsNoLazyFetch(_ git: String) -> Bool {
        guard let r = try? command(git, ["--version"], environment: environment(), timeout: 2, outputLimit: 1 << 12), r.code == 0,
              let v = parseVersion(r.out) else { return false }
        return v.major > lazyFetchSwitch.major || (v.major == lazyFetchSwitch.major && v.minor >= lazyFetchSwitch.minor)
    }

    // MARK: paths

    /// A path relative to the session's folder as the phone sends it back: no absolute path, no
    /// `.`/`..` component, no NUL or control character, not empty, ≤ 4096 bytes.
    public static func validRelative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), Files.validPathText(path) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    /// `prefix`: the session's folder relative to the repository root ("" or "a/b/"). Paths
    /// outside it are nil.
    static func relative(_ repoPath: String, prefix: String) -> String? {
        guard repoPath.hasPrefix(prefix), repoPath.count > prefix.count else { return nil }
        return String(repoPath.dropFirst(prefix.count))
    }

    // MARK: git_changes

    struct Entry {
        var path: String
        var status: String
        var oldPath: String?
        var added: Int?
        var removed: Int?
        var binary = false
        var dir = false
    }

    /// The repository facts and the files changed below `cwd` (a real, existing folder).
    /// `secret(rel)` says whether a path below `cwd` is one file browsing refuses.
    public static func changes(cwd: String, git: String? = executable(), secret: (String) -> Bool) throws -> [String: Any] {
        guard let git else { return ["repo": false, "reason": "no_git"] }
        var runner = Runner(git: git, cwd: cwd)
        let top = try runner.run(["rev-parse", "--show-toplevel", "--show-prefix"], outputLimit: 1 << 16)
        guard top.code == 0 else {
            // Not inside a work tree (or inside .git, or a repository git refuses to trust).
            let reason = top.err.contains("dubious ownership") ? "unsafe" : "not_repo"
            return ["repo": false, "reason": reason]
        }
        let lines = top.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let root = lines.first ?? cwd
        let prefix = lines.count > 1 ? lines[1] : ""
        try runner.guardLazyFetch()
        try runner.disableFilters()

        // `git status` gives the branch, the untracked files and the conflicts; every other row
        // comes from the same comparison with HEAD that `git_diff` shows (a staged edit undone in
        // the work tree is `MM` to status but no change against HEAD: not listed).
        // Untracked files one by one; a folder of tens of thousands of them (an unignored
        // node_modules) is listed as the folder instead.
        var collapsed = false
        var status: CommandResult
        do { status = try runner.run(statusArgs("all")) }
        catch let e as HostError where e.code == "output_too_large" {
            collapsed = true
            status = try runner.run(statusArgs("normal"))
        }
        guard status.code == 0 else { throw HostError("git_failed", "git status 失败", "host") }
        let parsed = parseStatus(status.out, prefix: prefix)

        // Lines added/removed against HEAD (the empty tree before the first commit).
        let base: String
        if parsed.unborn {
            let empty = try runner.run(["hash-object", "-t", "tree", "/dev/null"], outputLimit: 1 << 12)
            base = empty.out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard empty.code == 0, !base.isEmpty else { throw HostError("git_failed", "git status 失败", "host") }
        } else { base = "HEAD" }
        let compare = ["-z", "-M", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", base, "--", "."]
        let names = try runner.run(["diff", "--name-status"] + compare, outputLimit: 16 << 20)
        guard names.code == 0 else { throw HostError("git_failed", "git diff 失败", "host") }
        let numstat = try runner.run(["diff", "--numstat"] + compare, outputLimit: 16 << 20)
        guard numstat.code == 0 else { throw HostError("git_failed", "git diff 失败", "host") }
        let counts = parseNumstat(numstat.out)

        // One row per path: a conflict is `U`; a file removed from the index but still on disk
        // (`git rm --cached`) is its deletion, not also an untracked file.
        let conflicts = Set(parsed.entries.filter { $0.status == "U" }.map(\.path))
        let tracked = parseNameStatus(names.out, prefix: prefix).filter { !conflicts.contains($0.path) }
        let trackedPaths = Set(tracked.map(\.path))
        var entries = parsed.entries.filter { $0.status == "U" || !trackedPaths.contains($0.path) } + tracked
        var counted = 0
        for index in entries.indices {
            let rel = entries[index].path
            if entries[index].status == "?" {
                guard !entries[index].dir, !secret(rel), counted < countLimit else { continue }
                counted += 1
                if let lines = lineCount(cwd + "/" + rel) {
                    entries[index].added = lines.binary ? nil : lines.lines
                    entries[index].removed = lines.binary ? nil : 0
                    entries[index].binary = lines.binary
                }
            } else if let c = counts[prefix + rel] {
                entries[index].added = c.added; entries[index].removed = c.removed; entries[index].binary = c.binary
            }
        }
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        let added = entries.reduce(0) { $0 + ($1.added ?? 0) }, removed = entries.reduce(0) { $0 + ($1.removed ?? 0) }
        // At most `fileLimit` rows and `rowBudget` bytes of them as the reply encodes them; the
        // totals still count every file.
        var files: [[String: Any]] = [], used = 2
        for e in entries.prefix(fileLimit) {
            var item: [String: Any] = ["path": e.path, "status": e.status, "binary": e.binary]
            if let a = e.added { item["added"] = a }
            if let r = e.removed { item["removed"] = r }
            if let old = e.oldPath { item["old_path"] = old }
            if e.dir { item["dir"] = true }
            if secret(e.path) || e.oldPath.map(secret) == true { item["sensitive"] = true }
            let size = encodedBytes(item) + 1   // and its comma
            guard used + size <= rowBudget else { break }
            used += size
            files.append(item)
        }
        var result: [String: Any] = [
            "repo": true, "root": root, "prefix": prefix, "unborn": parsed.unborn, "files": files,
            "total": entries.count, "added": added, "removed": removed,
            "truncated": files.count < entries.count, "untracked_collapsed": collapsed,
        ]
        if let branch = parsed.branch { result["branch"] = branch }
        if let head = parsed.head { result["head"] = String(head.prefix(12)) }
        return result
    }
    /// `value` as the RPC reply encodes it (emitJSON), in bytes.
    public static func encodedBytes(_ value: [String: Any]) -> Int {
        (try? encoder().encode(JSONValue(value)).count) ?? Int.max
    }
    static func statusArgs(_ untracked: String) -> [String] {
        ["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=" + untracked, "--ignore-submodules=dirty", "--", "."]
    }

    /// `git status --porcelain=v2 -z --branch`: paths there are relative to the repository root.
    /// Only untracked (`?`) and conflicted (`U`) files are taken from it; ordinary changes come
    /// from `parseNameStatus` (the comparison with HEAD).
    static func parseStatus(_ out: String, prefix: String) -> (entries: [Entry], branch: String?, head: String?, unborn: Bool) {
        var entries: [Entry] = [], branch: String?, head: String?, unborn = false
        let fields = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < fields.count {
            let line = fields[i]; i += 1
            if line.hasPrefix("# branch.oid ") {
                let oid = String(line.dropFirst("# branch.oid ".count))
                if oid == "(initial)" { unborn = true } else { head = oid }
            } else if line.hasPrefix("# branch.head ") {
                let name = String(line.dropFirst("# branch.head ".count))
                if name != "(detached)" { branch = name }
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") || line.hasPrefix("u ") {
                // 1 XY sub mH mI mW hH hI path | 2 XY sub mH mI mW hH hI Xscore path \0 orig | u XY sub m1 m2 m3 mW h1 h2 h3 path
                let kind = line.first!
                let skip = kind == "1" ? 8 : kind == "2" ? 9 : 10
                let parts = line.split(separator: " ", maxSplits: skip, omittingEmptySubsequences: false)
                if kind == "2", i < fields.count { i += 1 }   // the rename's source
                guard kind == "u", parts.count == skip + 1, let rel = relative(String(parts[skip]), prefix: prefix) else { continue }
                entries.append(Entry(path: rel, status: "U"))
            } else if line.hasPrefix("? ") {
                let repoPath = String(line.dropFirst(2))
                guard let rel = relative(repoPath, prefix: prefix) else { continue }
                var entry = Entry(path: rel, status: "?")
                if rel.hasSuffix("/") { entry.dir = true; entry.path = String(rel.dropLast()) }
                entries.append(entry)
            }
        }
        return (entries, branch, head, unborn)
    }

    /// `git diff --name-status -z -M <base>`: `X\0path\0`, or `R<score>\0old\0new\0` (and `C` for a
    /// copy). M and T (type change) are `M`, a copy is `A`, a rename whose source is outside the
    /// session's folder is `A`; `U` (a conflict) is left to `parseStatus`.
    static func parseNameStatus(_ out: String, prefix: String) -> [Entry] {
        var entries: [Entry] = []
        let fields = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < fields.count {
            let field = fields[i]; i += 1
            guard let letter = field.first, field.count <= 4 else { continue }
            let pair = letter == "R" || letter == "C"
            guard i + (pair ? 1 : 0) < fields.count else { break }
            let source = pair ? fields[i] : nil
            let repoPath = fields[i + (pair ? 1 : 0)]
            i += pair ? 2 : 1
            guard let rel = relative(repoPath, prefix: prefix) else { continue }
            switch letter {
            case "M", "T": entries.append(Entry(path: rel, status: "M"))
            case "A", "C": entries.append(Entry(path: rel, status: "A"))
            case "D": entries.append(Entry(path: rel, status: "D"))
            case "R":
                var entry = Entry(path: rel, status: "R")
                if let source, let old = relative(source, prefix: prefix) { entry.oldPath = old } else { entry.status = "A" }
                entries.append(entry)
            default: continue   // U: from status; X: unknown
            }
        }
        return entries
    }

    /// `git diff --numstat -z`: `added\tremoved\tpath\0`, or for a rename `added\tremoved\t\0old\0new\0`;
    /// `-\t-\t` for binary files. Keyed by the (new) path relative to the repository root.
    static func parseNumstat(_ out: String) -> [String: (added: Int?, removed: Int?, binary: Bool)] {
        var counts: [String: (added: Int?, removed: Int?, binary: Bool)] = [:]
        let fields = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < fields.count {
            let field = fields[i]; i += 1
            let parts = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var path = String(parts[2])
            if path.isEmpty, i + 1 < fields.count { path = fields[i + 1]; i += 2 }
            let binary = parts[0] == "-" && parts[1] == "-"
            counts[path] = (binary ? nil : Int(parts[0]), binary ? nil : Int(parts[1]), binary)
        }
        return counts
    }

    /// An untracked file's lines (a regular file ≤ 1 MiB, opened without following links); nil
    /// when it is something else or too large.
    static func lineCount(_ abs: String) -> (lines: Int, binary: Bool)? {
        let fd = open(abs, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= countBytes else { return nil }
        let size = Int(st.st_size)
        var data = [UInt8](repeating: 0, count: size)
        var got = 0
        while got < size {
            let offset = got
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, size - offset) }
            if n <= 0 { break }
            got += n
        }
        let bytes = data[..<got]
        if bytes.prefix(8192).contains(0) { return (0, true) }
        var lines = bytes.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        if let last = bytes.last, last != 10 { lines += 1 }
        return (lines, false)
    }

    // MARK: git_diff

    /// One file's unified diff against HEAD (`oldPath`: a rename's source, both below `cwd`).
    /// Single files only: a folder is refused (a folder pathspec would take in every file below
    /// it), except a submodule's own entry; a file not on disk (deleted, a rename's source) is
    /// fine. `secret(rel)`: a path below `cwd` that file browsing refuses. Before any text is
    /// returned, every `diff --git` header in the output must be one of these files' own.
    public static func diff(cwd: String, path: String, oldPath: String?, git: String? = executable(),
                            limit: Int = diffLimit, secret: (String) -> Bool) throws -> [String: Any] {
        guard let git else { throw HostError("git_unavailable", "这台 Mac 上没有找到 git", "host") }
        if secret(path) || oldPath.map(secret) == true { throw HostError("sensitive", "该位置含密钥或凭证，手机上不提供", "host") }
        var runner = Runner(git: git, cwd: cwd)
        let inside = try runner.run(["rev-parse", "--is-inside-work-tree", "--show-prefix"], outputLimit: 1 << 16)
        guard inside.code == 0, inside.out.hasPrefix("true\n") else { throw HostError("not_a_repo", "会话目录不是 git 仓库", "host") }
        let prefix = inside.out.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().first.map(String.init) ?? ""
        try runner.guardLazyFetch()
        let paths = [path] + (oldPath.map { [$0] } ?? [])
        for p in paths {
            var st = stat()
            guard lstat(cwd + "/" + p, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            guard try runner.isGitlink(p) else { throw HostError("is_a_directory", "这是文件夹", "host") }
        }
        let top = try runner.run(["rev-parse", "--verify", "-q", "HEAD"], outputLimit: 1 << 12)
        try runner.disableFilters()
        var base = "HEAD"
        if top.code != 0 {
            let empty = try runner.run(["hash-object", "-t", "tree", "/dev/null"], outputLimit: 1 << 12)
            base = empty.out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard empty.code == 0, !base.isEmpty else { throw HostError("git_failed", "git diff 失败", "host") }
        }
        // The prefixes stated (a repository's diff.srcPrefix / dstPrefix would change the headers).
        var args = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "-U3", "--ignore-submodules=dirty",
                    "--src-prefix=a/", "--dst-prefix=b/", base, "--"]
        args += paths
        var result: [String: Any] = ["path": path]
        if let oldPath { result["old_path"] = oldPath }
        let r: CommandResult
        do { r = try runner.run(args, outputLimit: 16 << 20) }
        catch let e as HostError where e.code == "output_too_large" {
            result["diff"] = ""; result["truncated"] = true; result["binary"] = false; result["bytes"] = 16 << 20
            return result
        }
        guard r.code == 0 else { throw HostError("git_failed", "git diff 失败", "host") }
        // Every file the diff speaks of is one asked for (and so checked above); anything else,
        // whatever moved in the meantime, refuses the whole answer.
        guard onlyHeaders(r.out, headers(prefix + path, oldPath.map { prefix + $0 })) else {
            throw HostError("git_failed", "git diff 失败", "host", detail: "unexpected_path")
        }
        let (text, truncated) = cut(r.out, limit: limit)
        result["diff"] = text
        result["truncated"] = truncated
        result["bytes"] = r.out.utf8.count
        let binary = Array("Binary files ".utf8), differ = Array(" differ".utf8)
        result["binary"] = lines(r.out).prefix(9).contains { $0.starts(with: binary) && $0.reversed().starts(with: differ.reversed()) }
        return result
    }

    /// `text`'s lines as git ends them, at LF bytes only. Swift's `split(separator: "\n")` would
    /// not split at a CRLF ("\r\n" is one Character), so a content line ending in CRLF would
    /// swallow the next file's header. A CR stays part of its line.
    static func lines(_ text: String) -> [ArraySlice<UInt8>] {
        ArraySlice(text.utf8).split(separator: 10, omittingEmptySubsequences: false)
    }

    /// Every `diff ` line in `text` is byte for byte one of `allowed` (no Unicode equivalence:
    /// a name in another normalization is another file). A header followed by a CR is not one.
    static func onlyHeaders(_ text: String, _ allowed: Set<String>) -> Bool {
        let accepted = Set(allowed.map { Array($0.utf8) }), start = Array("diff ".utf8)
        return lines(text).allSatisfy { !$0.starts(with: start) || accepted.contains(Array($0)) }
    }

    /// The `diff --git` headers a diff of `path` (and a rename's `old`, repository-relative) can
    /// have: the file itself, the rename, or (no rename found) the source's deletion.
    static func headers(_ path: String, _ old: String?) -> Set<String> {
        var pairs = [(path, path)]
        if let old { pairs += [(old, path), (old, old)] }
        return Set(pairs.map { "diff --git " + quoted("a/" + $0.0) + " " + quoted("b/" + $0.1) })
    }

    /// A name as git writes it in a header with `core.quotePath=false`: in double quotes, C-style,
    /// when it has a control character, a double quote or a backslash; otherwise as it is.
    static func quoted(_ name: String) -> String {
        let bytes = Array(name.utf8)
        guard bytes.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C || $0 == 0x7F }) else { return name }
        var out: [UInt8] = [0x22]
        let letters: [UInt8: UInt8] = [7: 0x61, 8: 0x62, 9: 0x74, 10: 0x6E, 11: 0x76, 12: 0x66, 13: 0x72, 0x22: 0x22, 0x5C: 0x5C]
        for b in bytes {
            if let letter = letters[b] { out += [0x5C, letter] }
            else if b < 0x20 || b == 0x7F { out += [0x5C] + Array(String(format: "%03o", b).utf8) }
            else { out.append(b) }
        }
        out.append(0x22)
        return String(decoding: out, as: UTF8.self)
    }

    /// At most `limit` bytes of `text`, ending at a line end (a single longer line is cut at a
    /// character boundary).
    static func cut(_ text: String, limit: Int) -> (String, Bool) {
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return (text, false) }
        var end = limit
        if let newline = bytes[..<limit].lastIndex(of: 10) { end = newline + 1 }
        else { while end > 0, bytes[end] & 0xC0 == 0x80 { end -= 1 } }   // not inside a character
        return (String(decoding: bytes[..<end], as: UTF8.self), true)
    }
}

extension HostService {
    /// `git_changes {id, root?}` and `git_diff {id, path, old_path?, root?}` (helper 0.16.6). The
    /// session's folder is resolved exactly as for file browsing (`sessionRoot`): not `/`, not a
    /// secret place. `root` (helper 0.16.7, hello feature `git_root_check`): the folder the phone
    /// checked (the home-folder question, docs/GIT_CHANGES.md) as `fs_roots` gave it; when the
    /// session's folder resolves to anything else now, `root_changed` before git runs. Without
    /// `root` (older Apps) nothing changes.
    func gitRPC(_ op: String, _ params: [String: Any]) throws -> [String: Any] {
        let host = try hostID()
        let cwd = try sessionRoot(try sessionRecord(params["id"]))
        if let root = params["root"] {
            // The same canonical path `fs_roots` returned, byte for byte (String's == would take
            // another Unicode normalization as equal): a folder that now resolves elsewhere (a
            // link re-pointed, a folder replaced by a link) is not the one checked.
            guard let root = root as? String, root.utf8.elementsEqual(cwd.utf8) else {
                throw HostError("root_changed", "会话目录已改变，请重新读取改动", "host")
            }
        }
        let protected = protectedFilePaths
        func secret(_ rel: String) -> Bool { Files.sensitive(rel: rel, abs: cwd + "/" + rel, protected: protected) }
        var result: [String: Any]
        switch op {
        case "git_changes":
            result = try GitChanges.changes(cwd: cwd, secret: secret)
        case "git_diff":
            guard let path = params["path"] as? String, GitChanges.validRelative(path) else {
                throw HostError("invalid_path", "路径须为会话目录内的相对路径", "host")
            }
            if params["old_path"] != nil && !(params["old_path"] is String) { throw HostError("invalid_path", "路径须为会话目录内的相对路径", "host") }
            let old = params["old_path"] as? String
            if let old, !GitChanges.validRelative(old) { throw HostError("invalid_path", "路径须为会话目录内的相对路径", "host") }
            // A link on the way that leads out of the folder is refused as file browsing refuses it.
            for p in [path] + (old.map { [$0] } ?? []) where Files.escapes(cwd + "/" + p, cwd) {
                throw HostError("outside_root", "路径不在会话目录内", "host")
            }
            result = try GitChanges.diff(cwd: cwd, path: path, oldPath: old, secret: secret)
        default: throw HostError("unknown_op", "未知操作：\(op)")
        }
        result["host_id"] = host
        result["cwd"] = cwd
        return result
    }
}
