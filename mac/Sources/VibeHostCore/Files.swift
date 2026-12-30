import CryptoKit
import Darwin
import Foundation
import ImageIO

/// Remote files for the phone (docs/REMOTE_FILES.md): browse, preview, search, save and upload
/// inside a session's directory or a directory the user authorized. Every request names its root;
/// every path is resolved here (realpath, prefix check, O_NOFOLLOW + F_GETPATH after open), never
/// passed to a shell, and never logged.
enum Files {
    static let maxRoots = 20
    static let maxTransfer = 200 * 1024 * 1024
    static let maxHash = 64 * 1024 * 1024
    static let maxPage = 500
    static var listCap: Int { testOverride("VIBETERM_TEST_FILES_LIST_CAP") ?? 20_000 }
    static var searchEntries: Int { testOverride("VIBETERM_TEST_FILES_SEARCH_ENTRIES") ?? 100_000 }
    static var searchSeconds: Double { Double(testOverride("VIBETERM_TEST_FILES_SEARCH_SECONDS") ?? 8) }
    static let searchDepth = 16
    static let contentFileMax = 1024 * 1024
    static let contentBudget = 64 * 1024 * 1024
    static let searchReplyBytes = 2_000_000
    /// A transfer that makes no progress for this long is abandoned (the phone went away).
    static var idleSeconds: Int32 { Int32(testOverride("VIBETERM_TEST_FILES_IDLE_SECONDS") ?? 120) }
    /// Whole-transfer limit: generous for a slow uplink (16 KiB/s), never unbounded.
    static func transferSeconds(_ size: Int) -> Double { 120 + Double(size) / (16 * 1024) }
    static let tempPrefix = ".kitestring-"
    static let tempMarker = "com.kitestring.temp"
    static func isTempName(_ name: String) -> Bool {
        name.range(of: "\\A\\.kitestring-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.tmp\\z", options: .regularExpression) != nil
    }
    static func stamp() -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
    static let skipDirectories: Set<String> = [".git", ".hg", ".svn", "node_modules", ".build", "DerivedData", "Pods", ".venv", "venv",
                                               "__pycache__", ".next", ".nuxt", ".cache", ".gradle", ".tox", ".mypy_cache",
                                               ".pytest_cache", ".swiftpm", "Carthage"]
    static func testOverride(_ key: String) -> Int? {
        ProcessInfo.processInfo.environment[key].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
    }

    // MARK: Sensitive files (refused even inside an authorized root; see the doc)

    static let sensitiveDirectories: Set<String> = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", "keychains", ".password-store",
                                                    ".zsh_sessions", ".bash_sessions", ".gcloud", ".oci", ".terraform.d"]
    static let sensitiveNames: Set<String> = [".env", ".netrc", ".npmrc", ".pypirc", ".git-credentials", "credentials", "credentials.json",
                                              ".pgpass", ".my.cnf", ".s3cfg", ".boto", ".claude.json", ".yarnrc", ".gem-credentials",
                                              "application_default_credentials.json", "legacy_credentials", "access_tokens.db", "credentials.db",
                                              // Shell and REPL histories: commands typed with tokens and passwords in them.
                                              ".zsh_history", ".bash_history", ".sh_history", ".history", ".histfile", ".ksh_history",
                                              "fish_history", ".python_history", ".node_repl_history", ".psql_history", ".mysql_history",
                                              ".sqlite_history", ".irb_history", ".rediscli_history", ".lesshst"]
    /// A directory or file that is a secret only below a particular parent (S-5): the CLIs'
    /// own login files. `*` stands for anything below that parent.
    static let sensitivePairs: [(parent: String, child: String)] = [
        (".codex", "auth.json"), (".claude", ".credentials.json"),
        // Kimi Code and MiniMax Code keep provider keys in their settings files too.
        (".kimi-code", "credentials"), (".kimi-code", "config.toml"), (".minimax", "auth"), (".minimax", "config.yaml"),
        (".config", "gh"), (".config", "hub"),
        (".config", "gcloud"), (".config", "op"), (".config", "doctl"), (".config", "heroku"), ("gh", "hosts.yml"),
        (".local", "share/fish"),
    ]
    static func sensitivePair(_ components: [String]) -> Bool {
        let lowered = components.map { $0.lowercased() }
        for (parent, child) in sensitivePairs {
            let tail = child.split(separator: "/").map(String.init)
            for index in lowered.indices where lowered[index] == parent {
                let next = Array(lowered[(index + 1)...].prefix(tail.count))
                if next == tail { return true }
            }
        }
        return false
    }
    static let envExamples: Set<String> = [".env.example", ".env.sample", ".env.template"]
    static func sensitiveName(_ raw: String) -> Bool {
        let name = raw.lowercased()
        if sensitiveDirectories.contains(name) || sensitiveNames.contains(name) { return true }
        if name.hasPrefix(".env."), !envExamples.contains(name) { return true }
        if ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"].contains(where: { name.hasPrefix($0) }) { return true }
        if [".pem", ".key", ".p12", ".pfx", ".keystore", ".jks", ".tfstate"].contains(where: { name.hasSuffix($0) }) { return true }
        if name.contains(".tfstate.") { return true }
        return false
    }
    /// Any component of the path below the root (directory or file), or the helper's own files.
    static func sensitive(rel: String, abs: String, protected: [String]) -> Bool {
        if protected.contains(where: { abs == $0 || abs.hasPrefix($0 + "/") }) { return true }
        // The whole path counts for parent/child pairs: a root at ~/.codex still hides auth.json.
        if sensitivePair(abs.split(separator: "/").map(String.init)) { return true }
        return rel.split(separator: "/").contains { sensitiveName(String($0)) }
    }

    // MARK: Paths

    static func realPath(_ path: String) -> (path: String?, errno: Int32) {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard realpath(path, &buffer) != nil else { return (nil, errno) }
        return (string(buffer), 0)
    }
    /// "." and ".." resolved on the text alone (no file system access).
    static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }
    /// Where a path that does not fully exist would lead: its deepest existing prefix decides,
    /// and a dangling link on the way is followed by its text (at most 16 hops; more counts as out).
    static func escapes(_ candidate: String, _ root: String, hops: Int = 0) -> Bool {
        guard hops < 16 else { return true }
        var prefix = candidate, rest: [String] = []
        while true {
            var st = stat()
            if lstat(prefix, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK, realPath(prefix).path == nil {
                    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                    let n = readlink(prefix, &buffer, Int(PATH_MAX))
                    guard n > 0 else { return true }
                    let target = string(Array(buffer[0..<n]) + [0])
                    let base = target.hasPrefix("/") ? target : (prefix as NSString).deletingLastPathComponent + "/" + target
                    return escapes(([base] + rest).joined(separator: "/"), root, hops: hops + 1)
                }
                guard let real = realPath(prefix).path else { return false }
                // "missing/../.." below an existing folder: walk the normalized remainder again.
                if rest.contains("..") || rest.contains(".") {
                    return escapes(lexical(([real] + rest).joined(separator: "/")), root, hops: hops + 1)
                }
                return !inside(real, root)
            }
            let parent = (prefix as NSString).deletingLastPathComponent
            guard parent != prefix, !parent.isEmpty else { return false }
            rest.insert((prefix as NSString).lastPathComponent, at: 0)
            prefix = parent
        }
    }
    static func inside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }
    static func pathError(_ code: Int32) -> HostError {
        switch code {
        case ENOENT, ENOTDIR: return HostError("not_found", "文件或文件夹不存在", "host")
        case EACCES, EPERM: return HostError("permission_denied", "没有权限访问（Mac 上的文件权限或隐私设置）", "host")
        case ELOOP: return HostError("invalid_path", "路径里的符号链接循环", "host")
        case ENAMETOOLONG: return HostError("invalid_path", "路径过长", "host")
        default: return HostError("internal", "无法访问该路径", "host")
        }
    }
    static func validPathText(_ s: String) -> Bool {
        s.utf8.count <= 4096 && !s.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.controlCharacters.contains($0) })
    }
    static func mtimeNS(_ st: stat) -> Int { Int(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int(st.st_mtimespec.tv_nsec) }
    static func mtime(_ st: stat) -> JSONDouble { JSONDouble(Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9) }
    static func kind(_ mode: mode_t) -> String {
        switch mode & S_IFMT {
        case S_IFREG: return "file"
        case S_IFDIR: return "dir"
        case S_IFLNK: return "symlink"
        default: return "other"
        }
    }
    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    static func validDigest(_ s: Any?) -> String? {
        guard let s = s as? String, s.range(of: "\\A[0-9a-f]{64}\\z", options: .regularExpression) != nil else { return nil }
        return s
    }
    /// SHA-256 of an open file from its start, bounded by `size`.
    static func digest(_ fd: Int32, size: Int) throws -> String {
        var hasher = SHA256(), offset = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while offset < size {
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, min($0.count, size - offset), off_t(offset)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw HostError("changed", "读取期间文件被修改", "host") }
            hasher.update(data: Data(buffer[0..<n])); offset += n
        }
        return hex(hasher.finalize())
    }
    /// A NUL-terminated C buffer (F_GETPATH, realpath) as a String.
    static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    /// The real path of an open descriptor.
    static func path(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(fd, F_GETPATH, &buffer) == -1 ? nil : string(buffer)
    }
    /// A name from readdir (nil when it is not valid UTF-8).
    static func name(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingCString: $0) }
        }
    }
    /// Bytes a string costs in the JSON reply (escapes included; see Transcript.escapedCost).
    static func jsonCost(_ s: String) -> Int { s.utf8.reduce(2) { $0 + Transcript.escapedCost($1) } }
    /// At most `characters` characters and `bytes` UTF-8 bytes, cut on a character boundary.
    static func clip(_ s: String, characters: Int, bytes: Int) -> String {
        var out = "", used = 0
        for c in s.prefix(characters) {
            let n = String(c).utf8.count
            guard used + n <= bytes else { break }
            out.append(c); used += n
        }
        return out
    }
    static func readPrefix(_ fd: Int32, _ count: Int) -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, 0) }
        return n > 0 ? Data(buffer[0..<n]) : Data()
    }
}

/// A floating point JSON number (JSONValue keeps every other number an integer, as before).
struct JSONDouble { let value: Double; init(_ value: Double) { self.value = value } }

struct FileRootRecord: Codable { var path: String; var label: String; var addedAt: String }
struct FileRootsStore: Codable { var schema = 1; var roots: [FileRootRecord] = [] }

/// The root of one request (already realpath'd) and how to name things inside it.
struct FileScope {
    let root: String
    let protected: [String]
    /// 0.17.2 `{"file": path}`: one file a conversation linked to, opened read-only on a tap
    /// (no folder to browse, search or write into). Every component of its path is checked.
    var linked = false
    func rel(_ abs: String) -> String { abs == root ? "" : String(abs.dropFirst(root == "/" ? 1 : root.count + 1)) }
    func sensitive(_ abs: String) -> Bool { Files.sensitive(rel: linked ? abs : rel(abs), abs: abs, protected: protected) }
}

extension HostService {
    // MARK: Roots

    var fileRootsPath: String { paths.state + "/file-roots.json" }
    func loadFileRoots() -> FileRootsStore {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: fileRootsPath)),
              let store = try? decoder().decode(FileRootsStore.self, from: data), store.schema == 1 else { return FileRootsStore() }
        return store
    }
    func withFileRoots<T>(_ body: (inout FileRootsStore) throws -> T) throws -> T {
        try makeDir(paths.state)
        return try withFileLock(paths.state + "/file-roots.lock") {
            var store = loadFileRoots()
            let before = try encoder().encode(store)
            let result = try body(&store)
            let after = try encoder().encode(store)
            if after != before { try atomicWrite(after, to: fileRootsPath) }
            return result
        }
    }
    /// The helper's own files: never readable through a root, whatever the user authorized.
    var protectedFilePaths: [String] {
        let env = ProcessInfo.processInfo.environment
        // The agents' own login files wherever their configuration points (S-5).
        var paths = [self.paths.state, self.paths.home + "/.local/share/vibeterm"]
        if let codex = env["CODEX_HOME"], codex.hasPrefix("/") { paths.append(codex + "/auth.json") }
        if let claude = env["CLAUDE_CONFIG_DIR"], claude.hasPrefix("/") { paths.append(claude + "/.credentials.json") }
        // The default folders too: a link into a folder of dotfiles is protected where it leads.
        for kimi in [self.paths.home + "/.kimi-code", env["KIMI_CODE_HOME"] ?? ""] where kimi.hasPrefix("/") { paths += [kimi + "/credentials", kimi + "/config.toml"] }
        for minimax in [self.paths.home + "/.minimax", env["MINIMAX_DATA_DIR"] ?? ""] where minimax.hasPrefix("/") { paths += [minimax + "/auth", minimax + "/config.yaml"] }
        if let gh = env["GH_CONFIG_DIR"], gh.hasPrefix("/") { paths.append(gh) }
        if let gcloud = env["CLOUDSDK_CONFIG"], gcloud.hasPrefix("/") { paths.append(gcloud) }
        if let history = env["HISTFILE"], history.hasPrefix("/") { paths.append(history) }
        return paths.compactMap { Files.realPath($0).path ?? Files.lexical($0) }
    }
    func hostID() throws -> String { try state.locked { $0.hostId } }
    func rootInfo(_ r: FileRootRecord) -> [String: Any] {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: r.path, isDirectory: &isDir) && isDir.boolValue
        return ["path": r.path, "label": r.label, "added_at": r.addedAt, "exists": exists]
    }
    func addFileRoot(_ raw: String) throws -> [String: Any] {
        guard raw.hasPrefix("/"), Files.validPathText(raw) else { throw HostError("invalid_path", "目录须为绝对路径", "host") }
        let resolved = Files.realPath(raw)
        guard let path = resolved.path else { throw Files.pathError(resolved.errno) }
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw HostError("not_a_directory", "不是文件夹", "host") }
        guard path != "/" else { throw HostError("root_not_allowed", "不能授权整个磁盘", "host") }
        let protected = protectedFilePaths
        guard !Files.sensitive(rel: path, abs: path, protected: protected),
              !protected.contains(where: { Files.inside(path, $0) }) else {
            throw HostError("sensitive", "该目录含密钥或凭证，不能授权给手机", "host")
        }
        return try withFileRoots { store in
            if let existing = store.roots.first(where: { $0.path == path }) { return rootInfo(existing) }
            guard store.roots.count < Files.maxRoots else { throw HostError("too_many_roots", "最多授权 \(Files.maxRoots) 个目录", "host") }
            let record = FileRootRecord(path: path, label: (path as NSString).lastPathComponent, addedAt: now())
            store.roots.append(record)
            return rootInfo(record)
        }
    }
    func removeFileRoot(_ raw: String) throws -> Bool {
        let resolved = Files.realPath(raw).path
        return try withFileRoots { store in
            let before = store.roots.count
            store.roots.removeAll { $0.path == raw || $0.path == resolved }
            return store.roots.count != before
        }
    }
    func sessionRecord(_ id: Any?) throws -> SessionRecord {
        guard let id = id as? String, validUUID(id) else { throw HostError("invalid_id", "无效的会话 UUID") }
        return try state.locked { store in
            guard let s = store.sessions.first(where: { $0.id == id.lowercased() }) else { throw HostError("session_not_found", "会话不存在") }
            return s
        }
    }
    func sessionRoot(_ s: SessionRecord) throws -> String {
        let resolved = Files.realPath(s.cwd)
        guard let path = resolved.path else { throw Files.pathError(resolved.errno) }
        // A session started at / would expose the whole disk: only a narrower folder is a root.
        guard path != "/" else { throw HostError("root_not_allowed", "会话目录是整个磁盘，不提供文件浏览", "host") }
        // Same rule as an authorized folder: a session inside ~/.ssh (or the helper's own files)
        // would otherwise expose them under ordinary names.
        if Files.sensitive(rel: path, abs: path, protected: protectedFilePaths) {
            throw HostError("sensitive", "会话目录含密钥或凭证，不提供文件浏览", "host")
        }
        return path
    }
    func fileScope(_ params: [String: Any]) throws -> FileScope {
        guard let scope = params["scope"] as? [String: Any], scope.count == 1 else {
            throw HostError("bad_request", "scope 须为 {session} 或 {root}", "host")
        }
        if let file = scope["file"] { return try linkedFileScope(file) }
        if let session = scope["session"] {
            return FileScope(root: try sessionRoot(try sessionRecord(session)), protected: protectedFilePaths)
        }
        guard let raw = scope["root"] as? String, raw.hasPrefix("/"), Files.validPathText(raw) else {
            throw HostError("bad_request", "scope 须为 {session} 或 {root}", "host")
        }
        let real = Files.realPath(raw).path
        guard let record = loadFileRoots().roots.first(where: { $0.path == raw || $0.path == real }) else {
            throw HostError("root_not_allowed", "该目录没有授权给手机", "host")
        }
        let resolved = Files.realPath(record.path)
        guard let path = resolved.path, path == record.path else {
            // The authorized folder was moved or replaced by a link: never follow it elsewhere.
            throw resolved.path == nil ? Files.pathError(resolved.errno) : HostError("root_not_allowed", "授权目录已变化，请重新授权", "host")
        }
        return FileScope(root: path, protected: protectedFilePaths)
    }
    /// `{"file": "/abs/path"}` (0.17.2, feature `file_link`): a file path the agent wrote in a
    /// conversation, tapped on the phone. The paired phone already has a shell on this Mac, so
    /// asking it to authorize the folder first only got in the way (docs/DECISIONS.md 5.32);
    /// what stays: read-only, this one file, never a secret (any component of its path, the name
    /// it was asked by, the helper's and the agents' own files), nothing under ~/Library except
    /// iCloud Drive and cloud-storage folders. A folder answers `fs_stat` only (the phone then
    /// offers the browser, which keeps its authorization).
    func linkedFileScope(_ raw: Any) throws -> FileScope {
        guard let raw = raw as? String, Files.validPathText(raw) else { throw HostError("invalid_path", "路径格式错误", "host") }
        let expanded = raw == "~" ? paths.home : raw.hasPrefix("~/") ? paths.home + String(raw.dropFirst(1)) : raw
        guard expanded.hasPrefix("/") else { throw HostError("invalid_path", "路径格式错误", "host") }
        var protected = protectedFilePaths
        let lexical = Files.lexical(expanded)
        let resolved = Files.realPath(lexical)
        guard let real = resolved.path else { throw Files.pathError(resolved.errno) }
        guard real != "/" else { throw HostError("root_not_allowed", "不能授权整个磁盘", "host") }
        // 0.17.3: what the phone itself sent (the inbox, inside the helper's own state folder) opens
        // like any other file — the image the user attached, shown in the conversation. Only files
        // below the inbox, by where they really are: the state folder's other files stay protected (the
        // scope is this one file; a link in the inbox to host.json resolves outside it).
        let inbox = Files.realPath(Inbox.root(paths)).path ?? Files.lexical(Inbox.root(paths))
        if real != inbox, Files.inside(real, inbox) {
            protected.removeAll { Files.inside(inbox, $0) }
        }
        let library = (Files.realPath(paths.home).path ?? paths.home) + "/Library"
        let cloud = [library + "/Mobile Documents", library + "/CloudStorage"]
        let inLibrary = [real, lexical].contains { p in Files.inside(p, library) && !cloud.contains(where: { Files.inside(p, $0) }) }
        if inLibrary || Files.sensitive(rel: real, abs: real, protected: protected) || Files.sensitive(rel: lexical, abs: lexical, protected: protected) {
            throw HostError("sensitive", "该位置含密钥或凭证，手机上不提供", "host")
        }
        return FileScope(root: real, protected: protected, linked: true)
    }
    /// List, search and write need a folder the user authorized; a linked file is read-only.
    func requireFolderScope(_ scope: FileScope) throws {
        if scope.linked { throw HostError("root_not_allowed", "该目录没有授权给手机", "host") }
    }
    /// Secret by where it really is, or by the name it was asked for (a link named `.env` that
    /// points at an ordinary-looking file is still `.env` to the phone and to the listing).
    func isSensitive(_ scope: FileScope, _ abs: String, requested raw: Any?) -> Bool {
        if scope.sensitive(abs) { return true }
        guard let raw = raw as? String, !raw.isEmpty else { return false }
        let expanded = raw == "~" ? paths.home : raw.hasPrefix("~/") ? paths.home + String(raw.dropFirst(1)) : raw
        let lexical = Files.lexical(expanded.hasPrefix("/") ? expanded : scope.root + "/" + expanded)
        return Files.inside(lexical, scope.root) && scope.sensitive(lexical)
    }
    /// The real path of `raw` inside the scope's root. A path outside it (as written, or after
    /// following links) is `outside_root` whether or not it exists there.
    func resolveFile(_ scope: FileScope, _ raw: Any?) throws -> String {
        guard let raw = (raw ?? "") as? String, Files.validPathText(raw) else { throw HostError("invalid_path", "路径格式错误", "host") }
        // "~" is the Mac user's home: agents print such paths, and the phone does not know it.
        let expanded = raw == "~" ? paths.home : raw.hasPrefix("~/") ? paths.home + String(raw.dropFirst(1)) : raw
        let candidate = expanded.hasPrefix("/") ? expanded : (expanded.isEmpty ? scope.root : scope.root + "/" + expanded)
        let lexicallyInside = Files.inside(Files.lexical(candidate), scope.root)
        let resolved = Files.realPath(candidate)
        guard let real = resolved.path else {
            if !lexicallyInside { throw HostError("outside_root", "路径不在授权目录内", "host") }
            // A missing path below a link that leaves the root, or a dangling link pointing out of
            // it, is outside too: the same answer whether or not anything exists out there.
            // A loop of links leads nowhere at all (inside or out): reported as such.
            if resolved.errno == ELOOP { throw Files.pathError(ELOOP) }
            if Files.escapes(candidate, scope.root) { throw HostError("outside_root", "路径不在授权目录内（或符号链接指向目录外）", "host") }
            throw Files.pathError(resolved.errno)
        }
        guard Files.inside(real, scope.root) else { throw HostError("outside_root", "路径不在授权目录内（或符号链接指向目录外）", "host") }
        return real
    }
    /// Opens a path resolved by `resolveFile`; the last component cannot be a link (it was just
    /// resolved), and the opened file's own path is checked again (a swap in between is refused).
    func openInside(_ scope: FileScope, _ abs: String, _ flags: Int32) throws -> Int32 {
        let fd = open(abs, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw errno == ELOOP ? HostError("changed", "文件在打开时被替换", "host") : Files.pathError(errno) }
        guard let real = Files.path(of: fd), Files.inside(real, scope.root) else {
            _ = close(fd)
            throw HostError("outside_root", "路径不在授权目录内", "host")
        }
        // A folder above it swapped for a link into ~/.ssh after the check: refused by what was opened.
        if scope.sensitive(real) { _ = close(fd); throw HostError("sensitive", "该位置含密钥或凭证，手机上不提供", "host") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return fd
    }

    /// What an open descriptor is NOW (a folder can be moved while a body is received): still
    /// inside the root and not in a sensitive place, or the write is refused before it lands.
    func stillInside(_ fd: Int32, _ scope: FileScope) throws {
        guard let real = Files.path(of: fd), Files.inside(real, scope.root) else { throw HostError("outside_root", "目标已被移出授权目录，未写入", "host") }
        if scope.sensitive(real) { throw HostError("sensitive", "目标已在密钥或凭证位置，未写入", "host") }
    }

    // MARK: RPC

    /// `language`: the request envelope's `lang` (0.13.0), nil without one.
    func fileRPC(_ op: String, _ params: [String: Any], language: HostLanguage? = nil) throws -> [String: Any] {
        let host = try hostID()
        var result: [String: Any]
        switch op {
        case "fs_roots":
            // The resolved home, comparable with the (resolved) roots for ~-relative labels.
            result = ["roots": loadFileRoots().roots.map(rootInfo), "home": Files.realPath(paths.home).path ?? paths.home]
            if let session = params["session"] { result["session_root"] = ["path": try sessionRoot(try sessionRecord(session))] }
        case "fs_root_add":
            guard let path = params["path"] as? String else { throw HostError("bad_request", "缺少参数 path", "host") }
            result = ["root": try addFileRoot(path)]
        case "fs_root_remove":
            guard let path = params["path"] as? String else { throw HostError("bad_request", "缺少参数 path", "host") }
            result = ["removed": try removeFileRoot(path)]
        case "fs_list": result = try listFiles(params, language: language)
        case "fs_stat": result = try statFile(params)
        case "fs_search": result = try searchFiles(params)
        case "fs_thumb": result = try thumbFile(params)
        default: throw HostError("unknown_op", "未知操作：\(op)")
        }
        result["host_id"] = host
        return result
    }
    func intParam(_ params: [String: Any], _ key: String, default value: Int, _ range: ClosedRange<Int>) throws -> Int {
        guard let raw = params[key] else { return value }
        guard let v = jsonInteger(raw), range.contains(v) else { throw HostError("bad_request", "\(key) 须为 \(range.lowerBound)–\(range.upperBound) 的整数", "host") }
        return v
    }
    func boolParam(_ params: [String: Any], _ key: String) throws -> Bool {
        guard let raw = params[key] else { return false }
        guard let v = jsonBool(raw) else { throw HostError("bad_request", "\(key) 须为布尔值", "host") }
        return v
    }

    /// Sorted for `language` (0.14.0: the phone's, not the Mac's); without one, the Mac's own
    /// locale, as before.
    func listFiles(_ params: [String: Any], language: HostLanguage? = nil) throws -> [String: Any] {
        let scope = try fileScope(params)
        try requireFolderScope(scope)
        let offset = try intParam(params, "offset", default: 0, 0...Int.max - Files.maxPage)
        let limit = try intParam(params, "limit", default: 200, 1...Files.maxPage)
        let abs = try resolveFile(scope, params["path"])
        if isSensitive(scope, abs, requested: params["path"]) { throw HostError("sensitive", "该位置含密钥或凭证，手机上不提供", "host") }
        var info = stat()
        guard lstat(abs, &info) == 0 else { throw Files.pathError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw HostError("not_a_directory", "不是文件夹", "host") }
        let fd = try openInside(scope, abs, O_RDONLY | O_DIRECTORY)
        guard let dir = fdopendir(fd) else { _ = close(fd); throw Files.pathError(errno) }
        defer { closedir(dir) }
        var entries: [[String: Any]] = [], unreadable = 0, truncated = false, enumerated = 0
        let cap = Files.listCap
        let deadline = ProcessInfo.processInfo.systemUptime + Files.searchSeconds
        while let entry = readdir(dir) {
            let name = Files.name(entry)
            if name == "." || name == ".." { continue }
            // Every entry counts against the cap, readable or not; and the listing has a time limit.
            enumerated += 1
            if enumerated > cap || (enumerated % 256 == 0 && ProcessInfo.processInfo.systemUptime > deadline) { truncated = true; break }
            guard let name else { unreadable += 1; continue }
            var st = stat()
            guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { unreadable += 1; continue }
            let path = abs == "/" ? "/" + name : abs + "/" + name
            var item: [String: Any] = ["name": name, "kind": Files.kind(st.st_mode), "size": Int(st.st_size), "mtime": Files.mtime(st),
                                       "hidden": name.hasPrefix(".") || (st.st_flags & UInt32(UF_HIDDEN)) != 0]
            if (st.st_mode & S_IFMT) == S_IFLNK {
                var target = stat()
                if let real = Files.realPath(path).path, stat(real, &target) == 0 {
                    item["target_kind"] = Files.kind(target.st_mode)
                    if Files.inside(real, scope.root) {
                        item["size"] = Int(target.st_size); item["mtime"] = Files.mtime(target)
                        if scope.sensitive(real) { item["sensitive"] = true }
                    } else { item["outside"] = true }
                } else { item["broken"] = true }
            }
            if scope.sensitive(path) { item["sensitive"] = true }
            entries.append(item)
        }
        func isDir(_ e: [String: Any]) -> Bool { e["kind"] as? String == "dir" || (e["target_kind"] as? String == "dir" && e["outside"] == nil) }
        // Finder's order (what localizedStandardCompare does) in the phone's locale.
        let locale = language.map { Locale(identifier: $0.code) }
        func ascending(_ a: String, _ b: String) -> Bool {
            guard let locale else { return a.localizedStandardCompare(b) == .orderedAscending }
            return a.compare(b, options: [.caseInsensitive, .numeric, .widthInsensitive, .forcedOrdering], range: nil, locale: locale) == .orderedAscending
        }
        entries.sort { a, b in
            let da = isDir(a), db = isDir(b)
            if da != db { return da }
            return ascending(a["name"] as! String, b["name"] as! String)
        }
        let page = offset < entries.count ? Array(entries[offset..<min(entries.count, offset + limit)]) : []
        let next = offset + limit < entries.count ? offset + limit : nil
        return ["root": scope.root, "path": scope.rel(abs), "abs": abs, "entries": page, "total": entries.count, "offset": offset,
                "next_offset": next.map { $0 as Any } ?? NSNull(), "truncated": truncated, "unreadable": unreadable]
    }

    func statFile(_ params: [String: Any]) throws -> [String: Any] {
        let scope = try fileScope(params)
        let hash = try boolParam(params, "hash")
        let abs = try resolveFile(scope, params["path"])
        let sensitive = isSensitive(scope, abs, requested: params["path"])
        if sensitive && hash { throw HostError("sensitive", "该文件可能含密钥或凭证，手机上不提供内容", "host") }
        var st = stat()
        guard lstat(abs, &st) == 0 else { throw Files.pathError(errno) }
        var result: [String: Any] = ["root": scope.root, "path": scope.rel(abs), "abs": abs, "kind": Files.kind(st.st_mode),
                                     "size": Int(st.st_size), "mtime": Files.mtime(st), "mtime_ns": Files.mtimeNS(st), "ino": Int(st.st_ino),
                                     "mode": Int(st.st_mode & 0o7777), "writable": access(abs, W_OK) == 0, "nlink": Int(st.st_nlink)]
        if sensitive { result["sensitive"] = true }
        guard (st.st_mode & S_IFMT) == S_IFREG, !sensitive else { return result }
        let fd = try openInside(scope, abs, O_RDONLY)
        defer { _ = close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_ino == st.st_ino else { throw HostError("changed", "文件在读取时被替换", "host") }
        let head = Files.readPrefix(fd, 8192)
        // A UTF-16 text (BOM) is full of NUL bytes and still text.
        let utf16 = head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF])
        result["text_hint"] = opened.st_size == 0 ? "empty" : (head.contains(0) && !utf16) ? "binary" : "text"
        if hash, Int(opened.st_size) <= Files.maxHash {
            result["sha256"] = try Files.digest(fd, size: Int(opened.st_size))
        }
        return result
    }

    /// 0.17.3 `fs_thumb` (feature `fs_thumb`): a small JPEG of one image for the conversation's
    /// inline picture — at most `max` pixels on the long edge (64–640, default 360), a few tens of
    /// KB instead of the whole file over the link. Same scopes and refusals as `fs_stat`; the
    /// source is read through the opened descriptor (never the path again), at most 64 MB.
    static let maxThumbSource = 64 * 1024 * 1024
    func thumbFile(_ params: [String: Any]) throws -> [String: Any] {
        let scope = try fileScope(params)
        let maxPixel = try intParam(params, "max", default: 360, 64...640)
        let abs = try resolveFile(scope, params["path"])
        if isSensitive(scope, abs, requested: params["path"]) { throw HostError("sensitive", "该文件可能含密钥或凭证，手机上不提供内容", "host") }
        var st = stat()
        guard lstat(abs, &st) == 0 else { throw Files.pathError(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else { throw HostError("not_image", "不是图片", "host") }
        guard Int(st.st_size) <= Self.maxThumbSource else { throw HostError("too_large", "图片太大，不生成缩略图", "host") }
        let fd = try openInside(scope, abs, O_RDONLY)
        defer { _ = close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_ino == st.st_ino else { throw HostError("changed", "文件在读取时被替换", "host") }
        let size = min(Int(opened.st_size), Self.maxThumbSource)
        var bytes = Data(count: size), done = 0
        try bytes.withUnsafeMutableBytes { buffer in
            while done < size {
                let n = pread(fd, buffer.baseAddress! + done, size - done, off_t(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw HostError("changed", "文件在读取时被替换", "host") }
                done += n
            }
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw HostError("not_image", "不是图片", "host")
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { throw HostError("not_image", "不是图片", "host") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw HostError("not_image", "不是图片", "host") }
        return ["abs": abs, "width": image.width, "height": image.height, "size": Int(opened.st_size), "mtime": Files.mtime(opened),
                "data": (out as Data).base64EncodedString()]
    }

    func searchFiles(_ params: [String: Any]) throws -> [String: Any] {
        let scope = try fileScope(params)
        try requireFolderScope(scope)
        guard let rawQuery = params["query"] as? String else { throw HostError("bad_request", "缺少参数 query", "host") }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(query.count), Files.validPathText(query) else { throw HostError("bad_request", "搜索词须为 1–200 个字符", "host") }
        let mode = params["mode"] as? String ?? "name"
        guard ["name", "content"].contains(mode), params["mode"] == nil || params["mode"] is String else {
            throw HostError("bad_request", "mode 只能是 name 或 content", "host")
        }
        let limit = try intParam(params, "limit", default: 100, 1...200)
        let hidden = try boolParam(params, "hidden")
        let start = try resolveFile(scope, params["path"])
        if isSensitive(scope, start, requested: params["path"]) { throw HostError("sensitive", "该位置含密钥或凭证，手机上不提供", "host") }
        var info = stat()
        guard lstat(start, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw HostError("not_a_directory", "不是文件夹", "host") }

        let options: String.CompareOptions = [.caseInsensitive, .widthInsensitive, .diacriticInsensitive]
        let byPath = query.contains("/")
        let deadline = ProcessInfo.processInfo.systemUptime + Files.searchSeconds
        let entryCap = Files.searchEntries
        let parent = getppid()
        var results: [[String: Any]] = [], scanned = 0, bytesRead = 0, replyBytes = 0
        var stopped: String?
        var queue: [(path: String, depth: Int)] = [(start, 0)], head = 0
        func shouldStop() -> Bool {
            if scanned % 256 == 0 {
                // The phone closed the channel: sshd is gone and the helper was re-parented.
                if getppid() != parent || getppid() == 1 { stopped = "time"; return true }
                if ProcessInfo.processInfo.systemUptime > deadline { stopped = "time"; return true }
            }
            if scanned >= entryCap { stopped = "entries"; return true }
            return false
        }
        walk: while head < queue.count {
            if ProcessInfo.processInfo.systemUptime > deadline || getppid() != parent { stopped = "time"; break }
            let (queued, depth) = queue[head]; head += 1
            let fd = open(queued, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            // A folder swapped for a link to elsewhere (or into a secret folder) after it was queued
            // is not entered; names below are built from where it really is.
            guard let dirPath = Files.path(of: fd), Files.inside(dirPath, scope.root), !scope.sensitive(dirPath) else { _ = close(fd); continue }
            guard let dir = fdopendir(fd) else { _ = close(fd); continue }
            defer { closedir(dir) }
            while let entry = readdir(dir) {
                let decoded = Files.name(entry)
                if decoded == "." || decoded == ".." { continue }
                scanned += 1
                if shouldStop() { break walk }
                guard let name = decoded else { continue }
                if !hidden && name.hasPrefix(".") { continue }
                var st = stat()
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let path = dirPath == "/" ? "/" + name : dirPath + "/" + name
                let type = st.st_mode & S_IFMT
                if type == S_IFDIR && Files.skipDirectories.contains(name) { continue }
                let rel = scope.rel(path)
                let sensitive = scope.sensitive(path)
                var hit: [String: Any]?
                if mode == "name" {
                    if (byPath ? rel : name).range(of: query, options: options) != nil {
                        hit = ["path": rel, "name": name, "kind": Files.kind(st.st_mode), "size": Int(st.st_size), "mtime": Files.mtime(st)]
                        if sensitive { hit?["sensitive"] = true }
                    }
                } else if type == S_IFREG, !sensitive, Int(st.st_size) <= Files.contentFileMax, st.st_size > 0 {
                    if bytesRead + Int(st.st_size) > Files.contentBudget { stopped = "bytes"; break walk }
                    var file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                    // What was opened must still be a regular file inside the root and not secret
                    // (its folder may have been moved since it was listed).
                    var opened = stat()
                    if file >= 0, !(fstat(file, &opened) == 0 && (opened.st_mode & S_IFMT) == S_IFREG
                                     && Files.path(of: file).map({ Files.inside($0, scope.root) && !scope.sensitive($0) }) == true) {
                        _ = close(file); file = -1
                    }
                    if file >= 0 {
                        var data = Data(count: Int(st.st_size))
                        let n = data.withUnsafeMutableBytes { pread(file, $0.baseAddress, $0.count, 0) }
                        _ = close(file)
                        if n > 0 {
                            bytesRead += n
                            data.count = n
                            if !data.prefix(8192).contains(0) {
                                let text = String(decoding: data, as: UTF8.self)
                                if let range = text.range(of: query, options: options) {
                                    let lineStart = text[..<range.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
                                    let lineEnd = text[range.lowerBound...].firstIndex(of: "\n") ?? text.endIndex
                                    let line = text[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                                    // Around the match, at most 200 characters and 800 bytes (one
                                    // character can carry many combining marks).
                                    let before = text[lineStart..<range.lowerBound].suffix(60)
                                    let snippet = Files.clip((before + text[range.lowerBound..<lineEnd]).trimmingCharacters(in: .whitespaces),
                                                             characters: 200, bytes: 800)
                                    hit = ["path": rel, "name": name, "kind": "file", "size": Int(st.st_size), "mtime": Files.mtime(st),
                                           "line": line, "snippet": snippet]
                                }
                            }
                        }
                    }
                }
                if let hit {
                    // The reply stays far below the phone's 4 MiB limit whatever the names hold.
                    replyBytes += 160 + Files.jsonCost(hit["path"] as! String) + Files.jsonCost(hit["name"] as! String)
                        + Files.jsonCost(hit["snippet"] as? String ?? "")
                    if replyBytes > Files.searchReplyBytes { stopped = "bytes"; break walk }
                    results.append(hit)
                    if results.count >= limit { stopped = "limit"; break walk }
                }
                // Directories only; links are never followed (no loops), sensitive folders never opened.
                if type == S_IFDIR, depth + 1 < Files.searchDepth, !sensitive { queue.append((path, depth + 1)) }
            }
        }
        return ["root": scope.root, "results": results, "truncated": stopped != nil, "scanned": scanned,
                "stopped": stopped.map { $0 as Any } ?? NSNull()]
    }

    // MARK: Streams (gate commands file-get / file-put)

    /// `language`: the header's `lang` (0.13.0), Chinese without one.
    private func failStream(_ error: Error, _ language: HostLanguage) {
        let e = error as? HostError ?? Inbox.diskError(error)
        var body: [String: Any] = ["code": e.code, "message": HostText.error(e, language), "layer": e.layer]
        if let current = e.current { body["current"] = ["mtime_ns": current.mtimeNS, "size": current.size, "sha256": current.sha256] }
        emitJSON(["v": 1, "ok": false, "error": body])
    }
    private func lowPriority() {
        _ = setpriority(PRIO_PROCESS, 0, 10)
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)
        // A closed channel is an error to handle (and clean up after), not a silent death.
        _ = signal(SIGPIPE, SIG_IGN)
    }
    /// Writes to stdout, waiting at most `idle` for the reader each time and never past `deadline`.
    private func send(_ data: Data, deadline: TimeInterval) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { raw in
            while offset < raw.count {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { return false }
                var p = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&p, 1, max(1, min(Files.idleSeconds * 1000, Int32(min(left * 1000, Double(Int32.max))))))
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0, p.revents & Int16(POLLOUT) != 0 else { return false }
                let n = write(STDOUT_FILENO, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    /// `file-get`: a JSON header line in, a JSON header line and exactly `length` bytes out.
    func fileGet() -> Int32 {
        lowPriority()
        let fd: Int32, offset: Int, length: Int
        var language = HostLanguage.zh   // the header's `lang` (0.13.0)
        do {
            var input = InboxInput(fd: STDIN_FILENO)
            input.idle = Files.idleSeconds * 1000
            input.deadline = ProcessInfo.processInfo.systemUptime + Double(Files.idleSeconds)
            let request = try input.header()
            language = HostLanguage.rpc(request["lang"] as? String)
            guard jsonInteger(request["v"]) == 1 else { throw HostError("unsupported_version", "不支持的协议版本") }
            let scope = try fileScope(request)
            let abs = try resolveFile(scope, request["path"])
            if isSensitive(scope, abs, requested: request["path"]) { throw HostError("sensitive", "该文件可能含密钥或凭证，手机上不提供内容", "host") }
            let opened = try openInside(scope, abs, O_RDONLY)
            var st = stat()
            guard fstat(opened, &st) == 0 else { _ = close(opened); throw Files.pathError(errno) }
            switch st.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFDIR: _ = close(opened); throw HostError("is_a_directory", "这是文件夹", "host")
            default: _ = close(opened); throw HostError("not_regular", "不是普通文件", "host")
            }
            let size = Int(st.st_size)
            if let expect = request["expect"] {
                guard let e = expect as? [String: Any], let ns = jsonInteger(e["mtime_ns"]), let sz = jsonInteger(e["size"]) else {
                    _ = close(opened); throw HostError("bad_request", "expect 须含 mtime_ns 与 size", "host")
                }
                if ns != Files.mtimeNS(st) || sz != size { _ = close(opened); throw HostError("changed", "文件已在 Mac 上改动", "host") }
            }
            let from: Int, wanted: Int
            do {
                from = try intParam(request, "offset", default: 0, 0...Int.max)
                guard from <= size else { throw HostError("bad_request", "offset 超过文件大小", "host") }
                wanted = try intParam(request, "length", default: size - from, 0...Int.max)
                guard wanted <= Files.maxTransfer else { throw HostError("too_large", "单次读取超过 200 MB", "host") }
            } catch { _ = close(opened); throw error }
            fd = opened; offset = from; length = min(wanted, size - from)
            emitJSON(["v": 1, "ok": true, "result": ["host_id": try hostID(), "root": scope.root, "path": scope.rel(abs), "size": size,
                                                    "mtime": Files.mtime(st), "mtime_ns": Files.mtimeNS(st), "ino": Int(st.st_ino),
                                                    "offset": offset, "length": length]])
        } catch { failStream(error, language); return 0 }
        defer { _ = close(fd) }
        // A reader that stops reading (or a very slow one) is dropped: the helper never hangs.
        // Non-blocking while streaming (a blocking write could wait forever after poll said
        // "writable" for a few bytes); restored after, as stdout may be shared.
        let flags = fcntl(STDOUT_FILENO, F_GETFL)
        if flags >= 0 { _ = fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) }
        defer { if flags >= 0 { _ = fcntl(STDOUT_FILENO, F_SETFL, flags) } }
        let deadline = ProcessInfo.processInfo.systemUptime + Files.transferSeconds(length)
        var sent = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while sent < length {
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, min($0.count, length - sent), off_t(offset + sent)) }
            if n < 0 && errno == EINTR { continue }
            // Shorter than announced (the file shrank): stop with fewer bytes; the phone reports it.
            guard n > 0 else { return 3 }
            guard send(Data(buffer[0..<n]), deadline: deadline) else { return 3 }
            sent += n
        }
        return 0
    }

    /// `file-put`: a JSON header line, then `size` bytes. `save` replaces an existing file whose
    /// version still matches `expect`; `create` adds a new file and never overwrites.
    func filePut() -> Int32 {
        lowPriority()
        // The temporary file lives in the target folder, addressed through that folder's own
        // descriptor (checked inside the root), so a folder swapped mid-way cannot redirect it.
        // It is removed on every failure, before the reply, and on SIGHUP/SIGTERM/SIGINT too.
        var directory: Int32 = -1
        var temp: String?
        func discard() {
            if let temp, directory >= 0 { _ = unlinkat(directory, temp, 0) }
            temp = nil
            FileTempCleanup.clear()
        }
        defer { discard(); if directory >= 0 { _ = close(directory) } }
        var language = HostLanguage.zh   // the header's `lang` (0.13.0)
        do {
            var input = InboxInput(fd: STDIN_FILENO)
            input.idle = Files.idleSeconds * 1000
            let started = ProcessInfo.processInfo.systemUptime
            input.deadline = started + Double(Files.idleSeconds)   // the header line: one idle period in all
            let header = try input.header()
            language = HostLanguage.rpc(header["lang"] as? String)
            guard jsonInteger(header["v"]) == 1 else { throw HostError("unsupported_version", "不支持的协议版本") }
            guard let op = header["op"] as? String, ["save", "create"].contains(op) else { throw HostError("bad_request", "op 只能是 save 或 create", "host") }
            guard let size = jsonInteger(header["size"]), let digest = Files.validDigest(header["sha256"]) else {
                throw HostError("bad_request", "缺少大小或校验值", "host")
            }
            guard (0...Files.maxTransfer).contains(size) else { throw HostError("too_large", "文件超过 200 MB", "host") }
            input.deadline = started + Files.transferSeconds(size)
            let scope = try fileScope(header)
            try requireFolderScope(scope)
            let host = try hostID()

            /// Receives the body into a fresh temporary file in `directory`.
            func receive() throws -> Int32 {
                sweepStaleTemps(directory)
                let tempName = Files.tempPrefix + uuid() + ".tmp"
                FileTempCleanup.install()
                FileTempCleanup.set(directory: directory, name: tempName)
                let out = openat(directory, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard out >= 0 else {
                    FileTempCleanup.clear()
                    throw errno == EACCES || errno == EPERM ? HostError("permission_denied", "没有权限写入该文件夹", "host") : Inbox.diskError()
                }
                temp = tempName
                _ = flock(out, LOCK_EX | LOCK_NB)   // marks it as in use (see sweepStaleTemps)
                _ = fsetxattr(out, Files.tempMarker, "1", 1, 0, 0)   // and as ours: the sweep removes nothing else
                var hasher = SHA256(), received = 0
                do {
                    while received < size {
                        let chunk = try input.read(min(256 * 1024, size - received))
                        if chunk.isEmpty { break }
                        hasher.update(data: chunk)
                        try writeAll(chunk, to: out, onError: Inbox.diskError)
                        received += chunk.count
                    }
                    guard received == size else { throw HostError("incomplete", "传输中断（收到 \(received) / \(size) 字节）", "host") }
                    guard try input.read(1).isEmpty else { throw HostError("bad_request", "文件大小与文件头不符", "host") }
                    guard Files.hex(hasher.finalize()) == digest else { throw HostError("checksum_mismatch", "文件校验失败，请重试", "host") }
                } catch { _ = close(out); throw error }
                return out
            }

            if op == "save" {
                let abs = try resolveFile(scope, header["path"])
                if isSensitive(scope, abs, requested: header["path"]) { throw HostError("sensitive", "该文件可能含密钥或凭证，手机上不能修改", "host") }
                guard let expect = header["expect"] as? [String: Any], let ns = jsonInteger(expect["mtime_ns"]),
                      let expectedSize = jsonInteger(expect["size"]), let expectedHash = Files.validDigest(expect["sha256"]) else {
                    throw HostError("bad_request", "保存须带原文件版本（expect）", "host")
                }
                let name = (abs as NSString).lastPathComponent
                directory = try openInside(scope, (abs as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY)
                let original = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                guard original >= 0 else { throw errno == ELOOP ? HostError("changed", "文件在打开时被替换", "host") : Files.pathError(errno) }
                defer { _ = close(original) }
                var st = stat()
                guard fstat(original, &st) == 0 else { throw Files.pathError(errno) }
                guard (st.st_mode & S_IFMT) == S_IFREG else { throw HostError("not_regular", "不是普通文件", "host") }
                guard st.st_nlink <= 1 else { throw HostError("hard_linked", "该文件有多个硬链接，为免断开链接未保存", "host") }
                guard Int(st.st_size) <= Files.maxHash else { throw HostError("too_large", "超过 64 MB 的文件不能在手机上保存", "host") }
                /// The version of what is open now; the metadata must not move while it is hashed.
                func version(_ fd: Int32) throws -> FileVersion {
                    var before = stat(), after = stat()
                    guard fstat(fd, &before) == 0 else { throw Files.pathError(errno) }
                    let hash = Int(before.st_size) <= Files.maxHash ? try Files.digest(fd, size: Int(before.st_size)) : ""
                    guard fstat(fd, &after) == 0, Files.mtimeNS(after) == Files.mtimeNS(before), after.st_size == before.st_size else {
                        var e = HostError("conflict", "文件正在 Mac 上被改动，未覆盖", "host")
                        e.current = FileVersion(mtimeNS: Files.mtimeNS(after), size: Int(after.st_size), sha256: ""); throw e
                    }
                    return FileVersion(mtimeNS: Files.mtimeNS(before), size: Int(before.st_size), sha256: hash)
                }
                func matches(_ v: FileVersion) -> Bool { v.mtimeNS == ns && v.size == expectedSize && v.sha256 == expectedHash }
                /// The named file is still the one opened, and its version still the expected one.
                func check() throws {
                    try stillInside(directory, scope)
                    try stillInside(original, scope)
                    var now = stat(), named = stat()
                    guard fstat(original, &now) == 0, fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                          named.st_ino == now.st_ino, named.st_dev == now.st_dev else {
                        var replaced = stat()
                        var e = HostError("conflict", "文件已在 Mac 上被替换", "host")
                        if fstatat(directory, name, &replaced, AT_SYMLINK_NOFOLLOW) == 0 {
                            e.current = FileVersion(mtimeNS: Files.mtimeNS(replaced), size: Int(replaced.st_size), sha256: "")
                        }
                        throw e
                    }
                    guard now.st_nlink <= 1 else { throw HostError("hard_linked", "该文件有多个硬链接，为免断开链接未保存", "host") }
                    let v = try version(original)
                    guard matches(v) else { var e = HostError("conflict", "文件已在 Mac 上改动，未覆盖", "host"); e.current = v; throw e }
                    // Permissions changed on the Mac meanwhile: never restore the old ones.
                    guard now.st_mode == st.st_mode else {
                        var e = HostError("conflict", "文件权限已在 Mac 上改动，未覆盖", "host"); e.current = v; throw e
                    }
                }
                try check()
                let out = try receive()
                defer { _ = close(out) }
                // Same permissions and extended attributes as the file it replaces; a file whose
                // attributes cannot be carried over is left as it is.
                if fcopyfile(original, out, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) != 0, flistxattr(original, nil, 0, 0) != 0 {
                    throw HostError("internal", "无法保留原文件的扩展属性，未保存", "host")
                }
                _ = fremovexattr(out, Files.tempMarker, 0)
                guard fchmod(out, st.st_mode & 0o7777) == 0, fsync(out) == 0 else { throw Inbox.diskError() }
                // From here the temporary name may hold the Mac's version (after the swap): no signal
                // deletes it, and the commit is not interrupted halfway.
                FileTempCleanup.clear()
                let blocked = FileTempCleanup.blockSignals()
                defer { FileTempCleanup.restoreSignals(blocked) }
                // Saves from two phones of the same file one after the other: the second then sees
                // the first's file and reports a conflict.
                try lockForSave(original)
                try check()
                // Tests only: hold here so a folder can be moved between the checks and the swap.
                if let pause = ProcessInfo.processInfo.environment["VIBETERM_TEST_FILES_COMMIT_PAUSE_MS"].flatMap(Int.init), pause > 0, pause <= 5000 {
                    usleep(useconds_t(pause * 1000))
                }
                // The hash above can take a while: where the file is is checked again right before the swap.
                try stillInside(directory, scope)
                try stillInside(original, scope)
                // The commit runs under a name the stale sweep never removes: from the swap on it
                // may hold the Mac's version, which must survive anything (a kill included).
                let commit = Files.tempPrefix + "commit-" + uuid() + ".tmp"
                guard renameatx_np(directory, temp!, directory, commit, UInt32(RENAME_EXCL)) == 0 else { throw Inbox.diskError() }
                temp = commit
                // Swap instead of replace: what was swapped out must still be the version checked
                // (an editor writing in the last instant is caught here). A file system without an
                // atomic swap is refused: a plain rename could overwrite such a write silently.
                guard renameatx_np(directory, temp!, directory, name, UInt32(RENAME_SWAP)) == 0 else {
                    if errno == ENOTSUP || errno == EINVAL { throw HostError("unsupported", "该磁盘不支持安全替换，未保存（请在 Mac 上保存）", "host") }
                    throw Inbox.diskError()
                }
                var swapped = stat(), mine = stat(), after = stat()
                let same = fstatat(directory, temp!, &swapped, AT_SYMLINK_NOFOLLOW) == 0 && swapped.st_ino == st.st_ino && swapped.st_dev == st.st_dev
                let checked = try? version(original)
                // Links and permissions are read after the hash, so nothing added meanwhile slips by.
                let stated = fstat(original, &after) == 0
                let linked = stated && after.st_nlink > 1
                // Moved out of the root (or into a sensitive place) in the last instant: undone like a conflict.
                let moved = (try? stillInside(directory, scope)) == nil || (try? stillInside(original, scope)) == nil
                let unchanged = !moved && same && checked.map(matches) == true && stated && after.st_mode == st.st_mode && !linked
                if !unchanged {
                    // Put the Mac's version back, but only over our own upload; whatever the name
                    // holds otherwise stays, and the Mac's version is kept beside it, never deleted.
                    var named = stat()
                    let nameIsUpload = fstat(out, &mine) == 0 && fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0
                        && named.st_ino == mine.st_ino && named.st_dev == mine.st_dev
                    var e = moved ? HostError("outside_root", "目标已被移出授权目录，未保存", "host")
                          : linked ? HostError("hard_linked", "该文件有多个硬链接，为免断开链接未保存", "host")
                                   : HostError("conflict", "文件已在 Mac 上改动，未覆盖", "host")
                    // What the name held at the swap: the opened file's version, or (replaced as a
                    // whole) the other file's, without a hash.
                    e.current = same ? checked : FileVersion(mtimeNS: Files.mtimeNS(swapped), size: Int(swapped.st_size), sha256: "")
                    if nameIsUpload, renameatx_np(directory, temp!, directory, name, UInt32(RENAME_SWAP)) == 0 {
                        var back = stat()
                        if !(fstatat(directory, temp!, &back, AT_SYMLINK_NOFOLLOW) == 0 && back.st_ino == mine.st_ino && back.st_dev == mine.st_dev) { temp = nil }
                        throw e
                    }
                    // A unique, bounded visible name; failing that it stays under the commit name
                    // (never swept): either way it is kept.
                    let suffix = ".mac-" + Files.stamp() + "-" + String(uuid().prefix(8))
                    let keep = Files.clip(name, characters: Int.max, bytes: 255 - suffix.utf8.count) + suffix
                    let kept = renameatx_np(directory, temp!, directory, keep, UInt32(RENAME_EXCL)) == 0 ? keep : temp!
                    temp = nil
                    var keptError = HostError(e.code, e.message + "；Mac 上的版本已保留为 \(kept)", "host")
                    keptError.current = e.current
                    throw keptError
                }
                discard()   // the previous version, now under the temporary name
                _ = fsync(directory)
                var saved = stat()
                guard fstat(out, &saved) == 0 else { throw Inbox.diskError() }
                emitJSON(["v": 1, "ok": true, "result": ["host_id": host, "root": scope.root, "path": scope.rel(abs), "size": Int(saved.st_size),
                                                        "mtime_ns": Files.mtimeNS(saved), "sha256": digest]])
                return 0
            }

            // create
            guard let name = header["name"] as? String, validFileName(name) else {
                throw HostError("invalid_path", "文件名不能为空、不能含 / 或控制字符、不超过 255 字节", "host")
            }
            let onConflict = header["on_conflict"] as? String ?? "fail"
            guard ["fail", "rename"].contains(onConflict) else { throw HostError("bad_request", "on_conflict 只能是 fail 或 rename", "host") }
            let folder = try resolveFile(scope, header["path"])
            var info = stat()
            guard lstat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw HostError("not_a_directory", "目标不是文件夹", "host") }
            let target = folder == "/" ? "/" + name : folder + "/" + name
            if isSensitive(scope, folder, requested: header["path"]) || scope.sensitive(target) { throw HostError("sensitive", "不能写入密钥或凭证位置", "host") }
            directory = try openInside(scope, folder, O_RDONLY | O_DIRECTORY)
            let out = try receive()
            defer { _ = close(out) }
            let mask = umask(0); umask(mask)
            _ = fremovexattr(out, Files.tempMarker, 0)
            guard fchmod(out, 0o666 & ~mask) == 0, fsync(out) == 0 else { throw Inbox.diskError() }
            // Tests only: hold here so a folder can be moved between the checks and the publish.
            if let pause = ProcessInfo.processInfo.environment["VIBETERM_TEST_FILES_COMMIT_PAUSE_MS"].flatMap(Int.init), pause > 0, pause <= 5000 {
                usleep(useconds_t(pause * 1000))
            }
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            var published: String?
            for n in 1...(onConflict == "rename" ? 99 : 1) {
                let candidate = n == 1 ? name : stem + " \(n)" + (ext.isEmpty ? "" : "." + ext)
                guard candidate.utf8.count <= 255, !Files.sensitiveName(candidate) else { break }
                // The folder may have been moved while the body arrived: checked right before each publish.
                try stillInside(directory, scope)
                if renameatx_np(directory, temp!, directory, candidate, UInt32(RENAME_EXCL)) == 0 { published = candidate; temp = nil; break }
                if errno == ENOTSUP || errno == EINVAL {
                    // File systems without exclusive rename: link(2) never replaces either.
                    if linkat(directory, temp!, directory, candidate, 0) == 0 { published = candidate; break }
                }
                if errno != EEXIST { throw Inbox.diskError() }
            }
            guard let published else { throw HostError("exists", "同名文件已存在", "host") }
            // Moved in the last instant: take back exactly what this upload published (its own inode).
            if (try? stillInside(directory, scope)) == nil {
                var mine = stat(), named = stat()
                if fstat(out, &mine) == 0, fstatat(directory, published, &named, AT_SYMLINK_NOFOLLOW) == 0,
                   named.st_ino == mine.st_ino, named.st_dev == mine.st_dev { _ = unlinkat(directory, published, 0) }
                throw HostError("outside_root", "目标已被移出授权目录，未写入", "host")
            }
            discard()
            _ = fsync(directory)
            let path = folder == "/" ? "/" + published : folder + "/" + published
            emitJSON(["v": 1, "ok": true, "result": ["host_id": host, "root": scope.root, "path": scope.rel(path), "abs": path,
                                                    "size": size, "renamed": published != name]])
        } catch {
            discard()   // before the reply: the phone may close the channel as soon as it reads it
            failStream(error, language)
        }
        return 0
    }
    /// One save at a time per file across helper processes (advisory lock on the open file).
    private func lockForSave(_ fd: Int32) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { return }   // file systems without flock: best effort
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw HostError("conflict", "同一文件正在保存，请稍后重试", "host") }
            usleep(20_000)
        }
    }
    /// Temporary files left by a helper that was killed outright (SIGKILL): removed after a day.
    private func sweepStaleTemps(_ directory: Int32) {
        let copy = dup(directory)
        guard copy >= 0, let dir = fdopendir(copy) else { if copy >= 0 { _ = close(copy) }; return }
        defer { closedir(dir) }
        rewinddir(dir)
        let cutoff = Int(Date().timeIntervalSince1970) - 86_400
        var seen = 0
        while let entry = readdir(dir), seen < Files.listCap {
            seen += 1
            // Exactly our names (prefix + UUID), regular, a day old, and not held by a running
            // transfer or commit (they keep it locked).
            guard let name = Files.name(entry), Files.isTempName(name) else { continue }
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            var st = stat()
            if fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, Int(st.st_mtimespec.tv_sec) < cutoff,
               fgetxattr(fd, Files.tempMarker, nil, 0, 0, 0) >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                var named = stat()
                if fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_ino == st.st_ino { _ = unlinkat(directory, name, 0) }
            }
            _ = close(fd)
        }
    }
    func validFileName(_ name: String) -> Bool {
        !name.hasPrefix(Files.tempPrefix) && !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains("/")
            && !name.trimmingCharacters(in: .whitespaces).isEmpty && Files.validPathText(name)
    }

    // MARK: Local CLI (`vibeterm files …`)

    func filesCommand(_ args: [String]) throws -> Int32 {
        let l = HostLanguage.current
        switch args.count == 1 ? "list" : args[1] {
        case "list":
            guard args.count == 1 else { throw HostError("bad_request", "用法：vibeterm files [allow|revoke 目录]") }
            let roots = loadFileRoots().roots
            if roots.isEmpty {
                stdout(l.pick("手机只能访问各会话自己的工作目录；没有额外授权的目录。",
                              "The phone can only access each session’s own working folder; no extra folders are allowed.",
                              "El teléfono solo puede acceder a la carpeta de trabajo de cada sesión; no hay carpetas adicionales autorizadas."))
            }
            for r in roots { stdout(r.path) }
            return 0
        case "allow":
            guard args.count == 3 else { throw HostError("bad_request", "用法：vibeterm files allow <目录>") }
            let raw = args[2].hasPrefix("/") ? args[2] : FileManager.default.currentDirectoryPath + "/" + args[2]
            let root = try addFileRoot(raw)
            let path = root["path"] as? String ?? raw
            stdout(l.pick("已授权手机访问：\(path)", "The phone can now access: \(path)", "El teléfono ya puede acceder a: \(path)"))
            return 0
        case "revoke":
            guard args.count == 3 else { throw HostError("bad_request", "用法：vibeterm files revoke <目录>") }
            let raw = args[2].hasPrefix("/") ? args[2] : FileManager.default.currentDirectoryPath + "/" + args[2]
            stdout(try removeFileRoot(raw) ? l.pick("已撤销：\(raw)", "Revoked: \(raw)", "Revocado: \(raw)")
                                           : l.pick("该目录本来就没有授权：\(raw)", "This folder was not allowed in the first place: \(raw)",
                                                    "Esta carpeta no estaba autorizada: \(raw)"))
            return 0
        default: throw HostError("bad_request", "用法：vibeterm files [allow|revoke 目录]")
        }
    }
}

/// The version of a file as the phone last saw it (`conflict` reports the current one).
struct FileVersion: Sendable { let mtimeNS: Int; let size: Int; let sha256: String }

/// Removes the temporary file of an interrupted `file-put` when the helper is told to stop
/// (SIGHUP when the SSH channel goes, SIGTERM, SIGINT): relative to the target folder's own
/// descriptor (a renamed or replaced folder path cannot redirect it). Only async-signal-safe calls;
/// the state is changed with those signals blocked.
enum FileTempCleanup {
    nonisolated(unsafe) static var name: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) static var directory: Int32 = -1
    static func install() {
        guard name == nil else { return }
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: 256)
        buffer[0] = 0
        name = buffer
        let handler: @convention(c) (Int32) -> Void = { signal in
            if let n = FileTempCleanup.name, n[0] != 0, FileTempCleanup.directory >= 0 { _ = unlinkat(FileTempCleanup.directory, n, 0) }
            _exit(128 + signal)
        }
        for s in [SIGHUP, SIGTERM, SIGINT] { _ = Darwin.signal(s, handler) }
    }
    static func set(directory fd: Int32, name value: String) {
        guard let name else { return }
        let old = blockSignals(); defer { restoreSignals(old) }
        name[0] = 0
        directory = fd
        _ = value.withCString { strlcpy(name, $0, 256) }
    }
    static func clear() {
        let old = blockSignals(); defer { restoreSignals(old) }
        name?[0] = 0
    }
    static func blockSignals() -> sigset_t {
        var set = sigset_t(), old = sigset_t()
        sigemptyset(&set)
        for s in [SIGHUP, SIGTERM, SIGINT] { sigaddset(&set, s) }
        sigprocmask(SIG_BLOCK, &set, &old)
        return old
    }
    static func restoreSignals(_ old: sigset_t) { var old = old; sigprocmask(SIG_SETMASK, &old, nil) }
}
