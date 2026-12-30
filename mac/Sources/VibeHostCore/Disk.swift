import CryptoKit
import Darwin
import Foundation

/// What fills this Mac's disk, and what of it can go (helper 0.35.0, feature `disk`, docs/DISK.md).
///
/// A look (`scan`) runs apart from the asking phone and leaves a plan; cleaning takes ids of that plan and
/// nothing else. Each one is checked again right before it goes: the same rule still names it, it is the same
/// folder, unused since, and no program has anything in it open. What is made again by itself (`safe`) may go
/// unasked once a week, when the owner turned that on. For the rest it says what it would do and why (`pick`, `why`):
/// the phone ticks those, and one confirmation is all there is. The owner's own files go to the Trash, and leave it
/// with a later cleaning once they lay there for a week.
enum Disk {
    static let day = 86400.0, planLife = 3 * day, shown = 800, autoEvery = 7 * day
    enum Action: String, Codable { case delete, trash, erase }
    struct Item: Codable, Equatable {
        var id: String, rule: String, name: String, path: String
        /// What the disk gets back: blocks no other file shares. A copy made by cloning counts almost nothing.
        var bytes: Int64
        var used: Int, action: Action, safe: Bool
        /// Advised to go, and the reason either way (a word the phone has a sentence for).
        var pick: Bool, why: String
        /// For a copy: the same file that stays.
        var note: String?
        var inode: UInt64?
        /// The newest change anywhere in it: anything later, and it stays.
        var stamp: Int?
        var changed: Change?
    }
    struct Change: Codable, Equatable, Comparable {
        var seconds: Int, nanos: Int
        static func < (a: Self, b: Self) -> Bool { (a.seconds, a.nanos) < (b.seconds, b.nanos) }
    }
    struct Folder: Codable, Equatable { var path: String; var bytes: Int64; var was: Int64? }
    struct Plan: Codable { var v = 2; var id: String; var at: Int; var total: Int64; var free: Int64; var items: [Item]; var folders: [Folder]; var limited: Bool }
    struct Outcome: Codable { var id: String?; var name: String; var rule: String; var bytes: Int64; var state: String }
    struct Entry: Codable { var at: Int; var auto: Bool; var freed: Int64; var before: Int64; var after: Int64; var items: [Outcome]; var job: String?; var partial: Bool? }
    struct Progress: Codable { var mode: String; var done: Int; var count: Int; var name: String?; var at: Int; var job: String?; var state: String? }
    struct Request: Codable { var id: String; var mode: String; var order: Order? }
    struct Attempt: Codable { var at: Int; var cleaning: Bool; var failures: Int }
    struct Order: Codable { var plan: String; var ids: [String] }
    struct Sample: Codable { var at: Int; var free: Int64; var folders: [String: Int64]? }

    static func file(_ paths: Paths, _ name: String) -> String { paths.state + "/disk-" + name + ".json" }
    static func read<T: Decodable>(_ type: T.Type, _ paths: Paths, _ name: String) -> T? {
        BriefStore.readFile(file(paths, name), limit: 8 << 20).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    static func save<T: Encodable>(_ value: T, _ paths: Paths, _ name: String) throws {
        try makeDir(paths.state)
        let data = try JSONEncoder().encode(value)
        guard data.count <= 8 << 20 else { throw HostError("internal", "硬盘记录太长") }
        if ["auto-attempt", "auto-last", "partial", "log", "settings", "keep", "guard"].contains(name) {
            try atomicWrite(data, to: file(paths, name))
        } else {
            try BriefStore.write(data, to: file(paths, name))
        }
    }
    static func space(_ path: String) -> (total: Int64, free: Int64) {
        var s = statfs()
        guard statfs(path, &s) == 0, s.f_bsize > 0, s.f_blocks > 0, s.f_bavail <= s.f_blocks,
              s.f_blocks <= UInt64(Int64.max) / UInt64(s.f_bsize) else { return (0, 0) }
        return (Int64(s.f_blocks) * Int64(s.f_bsize), Int64(s.f_bavail) * Int64(s.f_bsize))
    }

    // MARK: measuring

    /// Updated only when work advances, including during a single long walk or digest.
    /// The workers measuring folders share one writer. No timer can conceal a blocked read.
    final class ScanPulse: @unchecked Sendable {
        private let lock = NSLock()
        private var last = -Double.infinity
        private var step = 0
        private let emit: (Int) -> Void
        init(_ emit: @escaping (Int) -> Void) { self.emit = emit }
        func tick(step next: Int? = nil, uptime: Double = ProcessInfo.processInfo.systemUptime) {
            lock.lock(); defer { lock.unlock() }
            guard next != nil || uptime - last >= 15 else { return }
            if let next { step = next }
            last = uptime
            emit(step)
        }
    }

    /// Blocks that only this file has.
    static func own(_ path: String) -> Int64? { path.withCString { own($0) } }
    static func own(_ path: UnsafePointer<CChar>) -> Int64? {
        var list = attrlist(); list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT); list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer: (Int64, Int64, Int64, Int64) = (0, 0, 0, 0)
        guard getattrlist(path, &list, &buffer, 32, UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
        return withUnsafeBytes(of: &buffer) { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }
    /// Every entry under `root`, itself included; links are not followed and other disks not entered. Millions of
    /// files pass here, so a path stays C until somebody needs it.
    @discardableResult static func walk(_ root: String, pulse: ScanPulse? = nil, _ visit: (Int32, UnsafePointer<stat>, UnsafeMutablePointer<FTS>, UnsafeMutablePointer<FTSENT>) -> Void) -> Bool {
        guard let name = strdup(root) else { return false }
        defer { free(name) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [name, nil]
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return false }
        defer { fts_close(tree) }
        var visited = 0, complete = true, device: dev_t?
        while true {
            errno = 0
            guard let e = fts_read(tree) else { return complete && visited > 0 && errno == 0 }
            visited &+= 1
            if visited & 1023 == 0 { pulse?.tick() }
            let kind = Int32(e.pointee.fts_info)
            guard kind == FTS_F || kind == FTS_D || kind == FTS_DP || kind == FTS_SL || kind == FTS_DEFAULT, let s = e.pointee.fts_statp else {
                complete = false // Includes unreadable descendants, cycles and failed stat calls.
                continue
            }
            if device == nil { device = s.pointee.st_dev }
            guard s.pointee.st_dev == device else { complete = false; continue }
            visit(kind, s, tree, e)
        }
    }
    /// What somebody may still want out of a build folder: a finished package, or something to sign it with.
    static let finished: Set<String> = ["ipa", "apk", "aab", "dmg", "pkg", "xcarchive", "keystore", "jks", "p12", "p8", "mobileprovision", "pem", "key", "cer", "p7b", "asc", "gpg", "kdbx", "sqlite", "db", "sql"]
    static func measure(_ root: String, products: Bool = false, tree: Bool = false, cache: Bool = false, pulse: ScanPulse? = nil) -> (bytes: Int64, newest: Double, came: Double, product: Bool, git: Bool, synced: Bool, written: Double, changed: Change, complete: Bool) {
        var bytes: Int64 = 0, newest = 0.0, came = 0.0, product = false, git = false, shared = false, written = 0.0, linked = Set<UInt64>()
        var changed = Change(seconds: .min, nanos: 0)
        let complete = walk(root, pulse: pulse) { kind, s, _, e in
            guard kind != FTS_DP, let path = e.pointee.fts_path else { return }
            let ct = s.pointee.st_ctimespec
            changed = max(changed, Change(seconds: ct.tv_sec, nanos: ct.tv_nsec))
            // Unpacked files keep the date they were made: when they came here counts too.
            newest = max(newest, Double(s.pointee.st_mtimespec.tv_sec)); came = max(came, Double(s.pointee.st_ctimespec.tv_sec))
            let name = UnsafePointer(path + Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen)), first = name.pointee
            // A repository of its own: work that may be nowhere else. What package managers fetched is not.
            // uv plants an empty .git file in its cache. A directory or a worktree pointer still protects the cache.
            if !git, first == 46 && strcmp(name, ".git") == 0 && !(tree && e.pointee.fts_level == 1)
                && !(cache && kind == FTS_F && s.pointee.st_size == 0) || first == 72 && strcmp(name, "HEAD") == 0 {
                git = strstr(path, "/SourcePackages/") == nil && strstr(path, "/.build/checkouts/") == nil && strstr(path, "/.build/repositories/") == nil && strstr(path, "/node_modules/") == nil
            }
            if !shared, first == 46, marks.contains(where: { strcmp(name, $0) == 0 }), kind == FTS_F || strcmp(name, ".dropbox") != 0 { shared = true }
            if products, !product, let dot = strrchr(path + Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen), 46), finished.contains(String(cString: dot + 1).lowercased()) || strncmp(name, ".env", 4) == 0, strcmp(path + Int(e.pointee.fts_pathlen) - Int(e.pointee.fts_namelen), "build.db") != 0 { product = true }
            guard kind == FTS_F else { return }
            // Not what macOS notes down about a simulator by itself.
            if Double(s.pointee.st_mtimespec.tv_sec) > written, strcmp(name, "device.plist") != 0, strstr(path, "/data/var/run/") == nil { written = Double(s.pointee.st_mtimespec.tv_sec) }
            if s.pointee.st_nlink > 1, !linked.insert(s.pointee.st_ino).inserted { return }
            // Asking what a file shares with its copies is slow, and small ones hardly count.
            let n = Int64(s.pointee.st_blocks) * 512; bytes += n < 262_144 ? n : own(path) ?? n
        }
        return (bytes, newest, came, product, git, shared, written, changed, complete)
    }

    // MARK: rules

    struct Candidate { var rule: String; var path: String; var name: String; var action: Action; var safe: Bool; var idle: Double; var why = "remade"; var note: String? = nil }
    static let clouds = ["亿方云", "fangcloud", "dropbox", "onedrive", "google drive", "googledrive", "坚果云", "nutstore", "百度网盘", "baidunetdisk", "icloud", "cloudstorage", "mobile documents", "box sync", "synologydrive", "syncthing"]
    /// A synced folder: what is deleted here is deleted for everybody.
    static func synced(_ path: String) -> Bool {
        let p = path.lowercased(); if clouds.contains(where: p.contains) || roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        // Whatever it is called: what the sync programs leave in the folders they keep.
        var up = path
        while up.count > 1 {
            // ~/.dropbox is Dropbox's own settings; in a folder it keeps, it is a file.
            if marks.contains(where: { var s = stat(); return lstat(up + "/" + $0, &s) == 0 && ($0 != ".dropbox" || s.st_mode & S_IFMT == S_IFREG) }) || getxattr(up, "com.apple.file-provider-domain-id", nil, 0, 0, XATTR_NOFOLLOW) >= 0 { return true }
            up = (up as NSString).deletingLastPathComponent
        }
        return false
    }
    static let marks = [".stfolder", ".stignore", ".dropbox", ".dropbox.cache", ".SyncID", ".SyncIgnore", ".nextcloudsync.log", ".owncloudsync.log", ".tmp.drivedownload", ".849C9593-D756-4E56-8D6E-42412F2A707B"]
    /// Folders Syncthing and Dropbox are set to keep in step.
    static let roots: [String] = {
        let home = NSHomeDirectory(); var out: [String] = []
        for f in ["/Library/Application Support/Syncthing/config.xml", "/.config/syncthing/config.xml", "/.local/state/syncthing/config.xml", "/.dropbox/info.json"] {
            guard let text = try? String(contentsOfFile: home + f, encoding: .utf8), let re = try? NSRegularExpression(pattern: #"(?:<folder [^>]*\bpath=|"path": *)"([^"]+)""#) else { continue }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) { if let range = Range(m.range(at: 1), in: text) { let p = (String(text[range]) as NSString).expandingTildeInPath; if p.count > home.count { out.append(Files.realPath(p).path ?? p) } } }
        }
        return out
    }()
    static func children(_ dir: String) -> [String] {
        // The folder itself, not what a link points to.
        var s = stat(); guard lstat(dir, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { dir + "/" + $0 }
    }
    static func folder(_ path: String) -> Bool { var s = stat(); return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR }
    /// Folders macOS guards. Read only when this process may (no question pops up on the Mac's screen).
    static let lookLimit: UInt32 = 3600
    static func full(_ home: String) -> Bool {
        let fd = open(home + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC); if fd >= 0 { close(fd) }
        return fd >= 0
    }
    /// Downloads that tools fetch again, and what compilers make again.
    static let caches: [(String, String)] = [
        ("Library/Caches/Homebrew", "Homebrew"), (".npm/_cacache", "npm"), (".npm/_npx", "npx"), ("Library/Caches/pip", "pip"), (".cache/pip", "pip"), (".cache/uv", "uv"),
        ("Library/Caches/pypoetry/cache", "Poetry"), ("Library/Caches/pypoetry/artifacts", "Poetry"), ("Library/Caches/CocoaPods", "CocoaPods"), ("Library/Caches/Yarn", "Yarn"),
        ("Library/Caches/go-build", "Go"), ("Library/Caches/node-gyp", "node-gyp"), ("Library/Caches/electron", "Electron"), (".gradle/caches/build-cache-1", "Gradle"), (".gradle/daemon", "Gradle")]
    static func safe(_ home: String, temp: [String]) -> [Candidate] {
        var out: [Candidate] = []
        for p in children(home + "/Library/Developer/Xcode/DerivedData") where folder(p) {
            let name = (p as NSString).lastPathComponent
            out.append(.init(rule: "derived", path: p, name: name.range(of: "-[a-z]{28}$", options: .regularExpression).map { String(name[..<$0.lowerBound]) } ?? name, action: .delete, safe: true, idle: 7 * day))
        }
        for kind in ["iOS", "watchOS", "tvOS", "visionOS"] {
            for p in children(home + "/Library/Developer/Xcode/\(kind) DeviceSupport") where folder(p) { out.append(.init(rule: "device_support", path: p, name: (p as NSString).lastPathComponent, action: .delete, safe: true, idle: 60 * day)) }
        }
        for (rel, name) in caches where folder(home + "/" + rel) { out.append(.init(rule: "cache", path: home + "/" + rel, name: name, action: .delete, safe: true, idle: 0)) }
        for p in children(home + "/Library/Logs") { out.append(.init(rule: "log", path: p, name: (p as NSString).lastPathComponent, action: .delete, safe: true, idle: 30 * day)) }
        let mine = leftovers(home)
        for dir in temp {
            for p in children(dir) {
                let name = (p as NSString).lastPathComponent
                // Coding tools keep one folder for each project and in it one for each conversation.
                if name.hasPrefix("claude-") { for q in children(p).flatMap(children) { out.append(.init(rule: "temp", path: q, name: name + "/" + (q as NSString).lastPathComponent, action: .delete, safe: false, idle: 14 * day, why: "temp_old")) } }
                // Sockets, locks and pipes belong to whatever is running.
                else if !name.hasPrefix("com.apple."), !name.hasPrefix("tmux-") {
                    // Without asking only what is known to be rubbish; somebody may have worked in the others.
                    let known = name.range(of: rubbish, options: .regularExpression) != nil
                    let named = mine.contains { name.hasPrefix($0) }
                    out.append(.init(rule: "temp", path: p, name: name, action: .delete, safe: known || named, idle: named ? 3 * day : 7 * day, why: known || named ? "remade" : "temp_old"))
                }
            }
            // A browser's signed copy of itself, one for each start.
            for p in children((dir as NSString).deletingLastPathComponent + "/X") where p.hasSuffix(".code_sign_clone") {
                for q in children(p) { out.append(.init(rule: "temp", path: q, name: (p as NSString).lastPathComponent, action: .delete, safe: true, idle: 2 * day)) }
            }
        }
        return out
    }
    static let rubbish = #"^(flutter_tools\..+|.*CFNetworkDownload_\w+\.tmp|\.com\.openai\.codex\..+|\.bun-.+\.node|vt-test\.\w+|xcrun_db.*|node-compile-cache|TemporaryDirectory\.\w+|swift-generated-sources.*|v8-compile-cache.*)$"#
    static let made: Set<String> = ["node_modules", ".build", "deriveddata", ".dart_tool", ".next", "pods", "target", ".gradle", "build", "dist"]
    static func asked(_ home: String, git: String?, full: Bool, pulse: ScanPulse? = nil) -> [Candidate] {
        var out: [Candidate] = []
        if full {
            for p in children(home + "/.Trash") where (p as NSString).lastPathComponent != ".DS_Store" { out.append(.init(rule: "trash", path: p, name: (p as NSString).lastPathComponent, action: .delete, safe: false, idle: 0)) }
            for p in children(home + "/Downloads") where ["dmg", "pkg", "xip", "iso", "ipa", "apk"].contains((p as NSString).pathExtension.lowercased()) {
                out.append(.init(rule: "installer", path: p, name: (p as NSString).lastPathComponent, action: .trash, safe: false, idle: 30 * day, why: "installer"))
            }
        }
        guard let git else { return out }
        for root in repositories(home, full: full, pulse: pulse) { pulse?.tick(); out += project(root, home: home, git: git, pulse: pulse) }
        return out
    }
    /// Repositories and worktrees up to three folders down.
    static func repositories(_ home: String, full: Bool, pulse: ScanPulse?) -> [String] {
        var out: [String] = [], queue = [(home, 0)], index = 0
        while index < queue.count, index < 6000, out.count < 400 {
            let (dir, level) = queue[index]; index += 1; pulse?.tick()
            if level > 0, access(dir + "/.git", F_OK) == 0 { out.append(dir); continue }
            guard level < 3 else { continue }
            for p in children(dir) where folder(p) {
                let name = (p as NSString).lastPathComponent.lowercased()
                if !full, asksFirst(String(p.dropFirst(home.count + 1))) { continue }
                if !name.hasPrefix("."), !Projects.skipped.contains(name) || name == "worktrees", !synced(p) { queue.append((p, level + 1)) }
            }
        }
        return out
    }
    static func project(_ root: String, home: String, git: String, pulse: ScanPulse?) -> [Candidate] {
        let base = ["-C", root, "--no-pager"] + GitChanges.hardening, env = GitChanges.environment()
        func run(_ args: [String]) -> CommandResult? { defer { pulse?.tick() }; return try? command(git, base + args, environment: env, timeout: 20, outputLimit: 4 << 20) }
        let short = root.hasPrefix(home + "/") ? String(root.dropFirst(home.count + 1)) : root
        var s = stat()
        // A worktree nobody touched for a month, with nothing of its own: all committed, and on the remote too.
        if lstat(root + "/.git", &s) == 0, s.st_mode & S_IFMT == S_IFREG, let place = run(["rev-parse", "--absolute-git-dir"])?.out.trimmingCharacters(in: .whitespacesAndNewlines),
           place.contains("/worktrees/"), access(place + "/locked", F_OK) != 0,
           // What Git leaves out must be builds; anything else exists only here.
           let ignored = run(["status", "--porcelain", "--ignored", "--untracked-files=normal", "-z"]), ignored.code == 0,
           ignored.out.split(separator: "\0").allSatisfy({ made.contains(($0.dropFirst(3).split(separator: "/").last ?? "").lowercased()) || $0.hasSuffix(".DS_Store") }),
           let status = run(["status", "--porcelain", "--untracked-files=normal"]), status.code == 0, status.out.isEmpty,
           let there = run(["branch", "-r", "--contains", "HEAD"]), there.code == 0, !there.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let files = try? Projects.configFiles(root, git: git), files.files.isEmpty, !files.truncated {
            return [.init(rule: "worktree", path: root, name: short, action: .delete, safe: false, idle: 30 * day, why: "pushed")]
        }
        var found: [String] = [], queue = [(root, 0)], index = 0
        while index < queue.count, index < 3000 {
            let (dir, level) = queue[index]; index += 1; pulse?.tick()
            for p in children(dir) where folder(p) {
                let name = (p as NSString).lastPathComponent.lowercased()
                if made.contains(name) { found.append(p) }
                else if level < 3, !name.hasPrefix("."), access(p + "/.git", F_OK) != 0 { queue.append((p, level + 1)) }
            }
        }
        return found.flatMap { p -> [Candidate] in
            let rel = String(p.dropFirst(root.count + 1)), name = (p as NSString).lastPathComponent.lowercased()
            // Git leaves it out, and holds nothing of it.
            guard run(["check-ignore", "-q", "--", rel])?.code == 0, let kept = run(["ls-files", "--", rel]), kept.code == 0, kept.out.isEmpty else { return [] }
            let whole = Candidate(rule: "build", path: p, name: short + "/" + rel, action: .delete, safe: false, idle: 14 * day, why: "build_idle")
            // Still built in: what earlier rounds left there.
            return [whole] + (["build", "dist", "deriveddata"].contains(name) ? children(p).filter(folder).map { .init(rule: "build", path: $0, name: short + "/" + rel + "/" + ($0 as NSString).lastPathComponent, action: .delete, safe: false, idle: 14 * day, why: "build_idle") } : [])
        }
    }
    struct Simulator { var id: String, name: String, path: String, booted: Bool, available: Bool }
    static func simulators(_ home: String) -> [Simulator] {
        // Without a simulator's folder there is none, and asking would offer to install Apple's tools.
        guard children(home + "/Library/Developer/CoreSimulator/Devices").contains(where: { access($0 + "/device.plist", F_OK) == 0 }),
              let r = try? command("/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], timeout: 60, outputLimit: 8 << 20), r.code == 0,
              let all = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any])?["devices"] as? [String: [[String: Any]]] else { return [] }
        return all.flatMap { runtime, rows in
            rows.compactMap { d -> Simulator? in
                guard let id = d["udid"] as? String, UUID(uuidString: id) != nil, let name = d["name"] as? String else { return nil }
                let system = (runtime.components(separatedBy: ".").last ?? "").replacingOccurrences(of: "-", with: " ", range: (runtime.components(separatedBy: ".").last ?? "").range(of: "-")).replacingOccurrences(of: "-", with: ".")
                return Simulator(id: id, name: name + " · " + system, path: home + "/Library/Developer/CoreSimulator/Devices/" + id, booted: d["state"] as? String != "Shutdown", available: d["isAvailable"] as? Bool != false)
            }
        }
    }
    static func id(_ rule: String, _ path: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325; for b in (rule + "|" + path).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }
    /// Nothing outside the home folder and the temporary ones, no home folder itself, nothing synced or secret, and no way in through a link.
    static func allowed(_ c: Candidate, home: String, temp: [String]) -> Bool {
        // lsof escapes control characters and backslashes even with NUL field delimiters.
        guard c.path.rangeOfCharacter(from: .controlCharacters) == nil, !c.path.contains("\\") else { return false }
        let inTemp = temp.contains { c.path.hasPrefix($0 + "/") || c.path.hasPrefix(($0 as NSString).deletingLastPathComponent + "/X/") }
        guard c.path.hasPrefix(home + "/") || inTemp, !c.path.contains("/../"), c.path.split(separator: "/").count > 2 else { return false }
        let parent = (c.path as NSString).deletingLastPathComponent
        guard Files.realPath(parent).path == parent else { return false }
        var s = stat(), volume = stat()
        let root = c.path.hasPrefix(home + "/") ? home : parent
        guard lstat(c.path, &s) == 0, s.st_uid == getuid(), lstat(root, &volume) == 0, volume.st_dev == s.st_dev else { return false }
        if s.st_mode & S_IFMT != S_IFDIR, s.st_mode & S_IFMT != S_IFREG { return c.rule == "trash" && s.st_mode & S_IFMT == S_IFLNK }
        return c.rule == "trash" || !synced(c.path)
    }
    static func temporary(_ home: String) -> [String] {
        // Another home (a test's) has no say over this account's temporary files.
        guard let account = getpwuid(getuid()), Files.realPath(String(cString: account.pointee.pw_dir)).path == home else { return [] }
        var b = [CChar](repeating: 0, count: 1024)
        let own = confstr(_CS_DARWIN_USER_TEMP_DIR, &b, b.count) > 0 ? String(cString: b) : ""
        return ["/private/tmp", own].compactMap { $0.isEmpty ? nil : Files.realPath($0).path }
    }
    /// The item as it is now, or nil: gone, used lately, or not to be touched.
    static func item(_ c: Candidate, home: String, temp: [String], now: Double, pulse: ScanPulse? = nil) -> Item? {
        guard allowed(c, home: home, temp: temp), !touches(c.path, guarded(home)) else { return nil }
        var s = stat(); guard lstat(c.path, &s) == 0 else { return nil }
        if c.idle > 0, now - Double(s.st_mtimespec.tv_sec) < c.idle { return nil }
        let m = measure(c.path, products: ["build", "worktree"].contains(c.rule), tree: c.rule == "worktree", cache: c.rule == "cache", pulse: pulse)
        guard m.complete, !(c.safe && m.git && c.rule != "temp") else { return nil }
        // In the Trash the time that counts is when it was put there.
        let used = c.rule == "trash" ? Double(s.st_ctimespec.tv_sec) : m.newest
        guard c.idle == 0 || now - max(m.newest, ["temp", "build", "installer"].contains(c.rule) ? m.came : 0) >= c.idle else { return nil }
        var pick = true, why = c.why, safe = c.safe
        if c.rule == "trash" { pick = now - used >= 7 * day; why = pick ? "trash_old" : "trash_new" }
        if c.rule == "build" || c.rule == "worktree", m.product { pick = false; why = "product" }
        if m.git { if ["build", "worktree", "derived"].contains(c.rule) { return nil }; if c.rule == "temp" { safe = false; pick = false; why = "repo" } }
        if m.synced, c.rule != "trash" { return nil }
        if c.rule == "big" { pick = false; why = "big_old" }
        if c.rule == "same" { pick = spare(c.path); why = "same" }
        return Item(id: id(c.rule, c.path), rule: c.rule, name: c.name, path: c.path, bytes: m.bytes, used: Int(used), action: c.action, safe: safe, pick: pick, why: why, note: c.note, inode: UInt64(s.st_ino), stamp: Int(max(m.newest, m.came)), changed: m.changed)
    }
    private final class Gathered: @unchecked Sendable { let lock = NSLock(); var out: [Item] = [] }
    static func each<T: Sendable>(_ list: [T], _ body: @escaping @Sendable (T) -> Item?) -> [Item] {
        let box = Gathered(), queue = OperationQueue(); queue.maxConcurrentOperationCount = 4
        for one in list { queue.addOperation { if let i = body(one) { box.lock.lock(); box.out.append(i); box.lock.unlock() } } }
        queue.waitUntilAllOperationsAreFinished()
        return box.out
    }
    /// Folders macOS asks the owner about before a program without Full Disk Access may open them. The question waits
    /// on the screen of a Mac nobody sits at, and the look with it (0.35.1), so they are left out. `path` is below home.
    static func asksFirst(_ path: String) -> Bool {
        if path.hasSuffix(".photoslibrary") || path.hasSuffix(".musiclibrary") || path.hasSuffix(".tvlibrary") { return true }
        let parts = path.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
        guard let first = parts.first else { return false }
        if parts.count == 1 { return ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", ".Trash"].contains(first) }
        guard first == "Library" else { return false }
        if parts.count == 2 {
            return parts[1].hasPrefix("com.apple.") || ["Accounts", "Assistant", "Autosave Information", "Biome", "Calendars", "CloudStorage", "Contacts", "Containers", "Cookies", "CoreFollowUp", "Daemon Containers", "Group Containers", "HomeKit", "IdentityServices", "IntelligencePlatform", "Mail", "Messages", "Metadata", "Mobile Documents", "Photos", "Reminders", "Safari", "Sharing", "Shortcuts", "StatusKit", "Suggestions", "Trial", "Weather"].contains(parts[1])
        }
        guard parts.count == 3, ["Application Support", "Caches"].contains(parts[1]) else { return false }
        return parts[2].hasPrefix("com.apple.") || ["AddressBook", "Calendars", "CallHistoryDB", "CallHistoryTransactions", "CloudDocs", "FaceTime", "FileProvider", "Knowledge", "MobileSync", "Music", "Photos"].contains(parts[2])
    }

    // MARK: looking

    /// Whole folders by size, and big files nobody changed for three months.
    static func survey(_ home: String, full: Bool, pulse: ScanPulse) -> (folders: [String: Int64], big: [Candidate]) {
        var alike: [Int64: [String]] = [:]
        var sizes: [String: Int64] = [:], big: [Candidate] = [], linked = Set<UInt64>()
        let old = Date().timeIntervalSince1970 - 90 * day
        // What lies below each folder on the way down to where the walk is.
        var below = [Int64](repeating: 0, count: 2048)
        walk(home, pulse: pulse) { kind, s, tree, e in
            let level = Int(e.pointee.fts_level); guard level >= 0, level < below.count - 1 else { return }
            if kind == FTS_D {
                below[level] = 0
                if !full, let p = e.pointee.fts_path, asksFirst(String(String(cString: p).dropFirst(home.count + 1))) { fts_set(tree, e, FTS_SKIP) }
                return
            }
            if kind == FTS_DP {
                if level > 0 { below[level - 1] += below[level] }
                if (1...3).contains(level), below[level] >= 1_000_000_000, let p = e.pointee.fts_path { sizes[String(String(cString: p).dropFirst(home.count + 1))] = below[level] }
                return
            }
            guard kind == FTS_F, level > 0 else { return }
            if s.pointee.st_nlink > 1, !linked.insert(s.pointee.st_ino).inserted { return }
            let n = Int64(s.pointee.st_blocks) * 512; guard n > 0 else { return }
            below[level - 1] += n
            if n >= 50_000_000, let p = e.pointee.fts_path {
                let path = String(cString: p)
                let rel = String(path.dropFirst(home.count + 1)), whole = rel.split(separator: "/")
                let inside = whole.dropLast().contains { p in p.hasPrefix(".") || ["app", "photoslibrary", "fcpbundle", "imovielibrary", "bundle", "framework", "vmwarevm", "utm", "sparsebundle"].contains((p as NSString).pathExtension.lowercased()) }
                if !inside, whole.first != "Library", !(whole.first ?? "").hasPrefix("."), !synced(path) {
                    alike[Int64(s.pointee.st_size), default: []].append(path)
                    if n >= 500_000_000, Double(s.pointee.st_mtimespec.tv_sec) < old { big.append(.init(rule: "big", path: path, name: rel, action: .trash, safe: false, idle: 90 * day)) }
                }
            }
        }
        var copies: [Candidate] = []
        for list in alike.values where list.count > 1 {
            for same in Dictionary(grouping: list, by: { digest($0, pulse: pulse) ?? $0 }).values where same.count > 1 {
                // The one that stays: not in Downloads, not called a copy, the shortest way to it.
                let order = same.sorted { (spare($0) ? 1 : 0, $0.count, $0) < (spare($1) ? 1 : 0, $1.count, $1) }
                // Only what looks like a spare: the same file inside programs and builds is there for a reason.
                for p in order.dropFirst() where spare(p) { copies.append(.init(rule: "same", path: p, name: String(p.dropFirst(home.count + 1)), action: .delete, safe: false, idle: 0, why: "same", note: order[0])) }
            }
        }
        let paired = Set(copies.map(\.path))
        return (sizes, big.filter { !paired.contains($0.path) } + copies)
    }
    static func spare(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return path.contains("/Downloads/") || name.range(of: #"( \(\d+\)| \d| copy| copia|副本|拷贝)(\.[a-z0-9]+)?$"#, options: .regularExpression) != nil
    }
    /// Which file it is, and which state of it.
    static func mark(_ s: stat) -> String { "\(s.st_dev).\(s.st_ino).\(s.st_size).\(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec).\(s.st_ctimespec.tv_sec).\(s.st_ctimespec.tv_nsec)" }
    static func mark(_ path: String) -> String? { var s = stat(); return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG ? mark(s) : nil }
    static func digest(_ path: String, pulse: ScanPulse? = nil) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var sum = SHA256(), count = 0, before = stat(); guard fstat(file.fileDescriptor, &before) == 0 else { return nil }
        // Half a file is no proof of anything.
        do { while let part = try file.read(upToCount: 4 << 20), !part.isEmpty { sum.update(data: part); count += part.count; pulse?.tick() } } catch { return nil }
        guard count == Int(before.st_size), mark(path) == mark(before) else { return nil }
        return sum.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func simulatorItem(_ d: Simulator, idle limit: Double = 14 * day, pulse: ScanPulse? = nil) -> Item? {
        guard !d.booted, folder(d.path) else { return nil }
        // The device's own settings change whenever it runs.
        var s = stat(); let settings = [d.path + "/data/Library/Preferences", d.path + "/device.plist"].first { lstat($0, &s) == 0 } != nil ? Int(s.st_mtimespec.tv_sec) : 0
        // Anything written in it counts as use, also while it was shut down.
        let m = measure(d.path, pulse: pulse), bytes = m.bytes, seen = max(settings, Int(m.written)), idle = Date().timeIntervalSince1970 - Double(seen) > limit
        guard m.complete else { return nil }
        return bytes < 200_000_000 && d.available ? nil : Item(id: id("simulator", d.path), rule: d.available ? "simulator" : "simulator_gone", name: d.name, path: d.path, bytes: bytes, used: seen, action: d.available ? .erase : .delete, safe: false, pick: idle, why: !d.available ? (idle ? "simulator_gone" : "simulator_lost") : idle ? "simulator_idle" : "simulator_used", note: nil, inode: nil, changed: m.changed)
    }
    // MARK: how much always stays free (0.36.0)

    /// The owner's floor for the built-in disk, in GB. Cleared by hand or 0: none. Kept apart from `settings`, which older helpers read.
    static let keepRange = 20...1000
    static func keep(_ paths: Paths) -> Int { read([String: Int].self, paths, "keep")?["gb"].flatMap { keepRange.contains($0) ? $0 : nil } ?? 0 }
    static func floor(_ paths: Paths) -> Int64 { Int64(keep(paths)) * 1_000_000_000 }
    /// How short it is, in steps of the owner's floor: 1 below it (clean), 2 under 60% (no new builds), 3 under 30% (shut what stands idle).
    static func level(free: Int64, floor: Int64) -> Int {
        guard floor > 0, free >= 0 else { return 0 }
        return free >= floor ? 0 : free >= floor / 10 * 6 ? 1 : free >= floor / 10 * 3 ? 2 : 3
    }
    static func level(_ paths: Paths) -> Int { let v = space(paths.home); return v.total > floor(paths) ? level(free: v.free, floor: floor(paths)) : 0 }
    /// Below the floor: the automatic cleaning may come every hour, and may take more than the caches.
    static func short(_ paths: Paths) -> Bool {
        let least = floor(paths); guard least > 0, automatic(paths) else { return false }
        let now = space(paths.home); return now.total > least && now.free < least
    }
    static let shortEvery = 50 * 60.0   // asked hourly by the App
    /// What may go without asking when space is short: only what a build, a test or a simulator makes again. Project folders, installers, the Trash and large files still wait for a yes.
    static let spareRules: Set<String> = ["derived", "temp", "simulator", "simulator_gone"]
    static func sooner(_ c: Candidate) -> Candidate {
        var c = c
        if c.rule == "derived" || c.rule == "temp", c.idle == 7 * day { c.idle = 3 * day }
        return c
    }
    /// Simulator data goes after this long when space is short.
    static let simulatorSooner = 3 * day
    /// From the programs that run (paths, not arguments: a shell that only mentions one is no test).
    static func testing(_ programs: String) -> Bool {
        programs.split(separator: "\n").contains { $0.hasSuffix("/xcodebuild") || $0.hasSuffix("/simctl") || $0.contains("-Runner.app/") || $0.hasSuffix("/dart") || $0.hasSuffix("/dartvm") }
    }
    /// Simulators that run while nothing tests on them: their data stays, only the memory and what it swaps out come back.
    static func restSimulators(_ home: String) {
        guard let all = try? command("/bin/ps", ["-axo", "comm="], timeout: 10, outputLimit: 8 << 20), all.code == 0, !testing(all.out) else { return }
        for d in simulators(home) where d.booted && d.available { _ = try? command("/usr/bin/xcrun", ["simctl", "shutdown", d.id], timeout: 60) }
    }

    // MARK: what the cleaning must not disturb (0.36.1)

    /// Folders the owner named, one path a line: neither they nor anything around them is ever offered or cleaned.
    static func guarded(_ home: String) -> [String] {
        guard let text = BriefStore.readFile(home + "/.config/kitestring/disk-protect", limit: 65536).flatMap({ String(data: $0, encoding: .utf8) }) else { return [] }
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }.map { line in
            let path = line.hasPrefix("~/") ? home + line.dropFirst(1) : line
            return Files.realPath(path).path ?? path
        }.filter { $0.hasPrefix("/") && $0.count > 1 }
    }
    /// How the owner's own tests name what they leave in the temporary folder, one beginning a line (0.36.1).
    static func leftovers(_ home: String) -> [String] {
        guard let text = BriefStore.readFile(home + "/.config/kitestring/disk-temp", limit: 65536).flatMap({ String(data: $0, encoding: .utf8) }) else { return [] }
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 5 && $0.hasSuffix("-") && !$0.hasPrefix("#") && !$0.contains("/") && !$0.hasPrefix("com.") && !$0.hasPrefix("claude-") && !$0.hasPrefix("tmux-") }
    }
    /// The list leaves out what is under 1 MB, but tests leave thousands of those. Same rules, each looked at again
    /// right before it goes; one line in the log for all of them.
    static func crumbs(_ home: String, temp: [String], short: Bool, now: Double = Date().timeIntervalSince1970, open look: () -> OpenFiles? = open_) -> (count: Int, bytes: Int64) {
        let list = safe(home, temp: temp).filter { $0.rule == "temp" && $0.safe }.map { short ? sooner($0) : $0 }
        let small = each(list) { c in item(c, home: home, temp: temp, now: now).flatMap { $0.bytes < 1_000_000 && $0.safe && $0.pick ? $0 : nil } }
        var rules: [String: Candidate] = [:]; for c in list { rules[id(c.rule, c.path)] = c }
        var used: OpenFiles?, asked = 0.0, count = 0, bytes: Int64 = 0
        for old in small {
            let up = ProcessInfo.processInfo.systemUptime
            if used == nil || up - asked > 4 { used = look(); asked = up }
            guard let used else { break }   // what is open cannot be told
            guard !used.contains(old.path), let c = rules[old.id], let fresh = item(c, home: home, temp: temp, now: now),
                  fresh.inode == old.inode, fresh.changed == old.changed, fresh.stamp == old.stamp, fresh.safe, fresh.pick, remove(fresh, home: home, git: nil) else { continue }
            count += 1; bytes += fresh.bytes
        }
        return (count, bytes)
    }
    static func touches(_ path: String, _ list: [String]) -> Bool { list.contains { path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") } }
    /// The owner's login services that are running: label to process. Read from launchd, nothing is started.
    static func services(_ home: String) -> [String: Int]? {
        let own = Set(children(home + "/Library/LaunchAgents").filter { $0.hasSuffix(".plist") }.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension })
        guard let r = try? command("/bin/launchctl", ["list"], timeout: 10, outputLimit: 4 << 20), r.code == 0 else { return nil }
        return services(r.out, own: own)
    }
    static func services(_ list: String, own: Set<String>) -> [String: Int] {
        var out: [String: Int] = [:]
        for line in list.split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            if f.count == 3, own.contains(f[2]), let pid = Int(f[0]) { out[f[2]] = pid }
        }
        return out
    }
    /// Those that ran before and do not now, or came back as another process after failing.
    static func fallen(_ before: [String: Int], _ after: [String: Int], failed: Set<String>) -> [String] {
        before.keys.filter { after[$0] == nil ? failed.contains($0) : after[$0] != before[$0] && failed.contains($0) }.sorted()
    }
    static func failures(_ own: Set<String>) -> Set<String> {
        guard let r = try? command("/bin/launchctl", ["list"], timeout: 10, outputLimit: 4 << 20), r.code == 0 else { return [] }
        return failures(r.out, own: own)
    }
    /// Whose last exit was a failure. -15 is a service that was asked to stop (an update of it, say), not one that fell.
    static func failures(_ list: String, own: Set<String>) -> Set<String> {
        Set(list.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t").map(String.init)
            return f.count == 3 && own.contains(f[2]) && f[1] != "0" && f[1] != "-15" ? f[2] : nil
        })
    }
    struct Hurt: Codable { var at: Int; var services: [String] }
    /// The last automatic cleaning after which a service was down. Kept until the owner turns the cleaning on again.
    static func hurt(_ paths: Paths) -> Hurt? { read(Hurt.self, paths, "guard").flatMap { $0.services.isEmpty ? nil : $0 } }
    /// The harmless first, then the rest, simulators last and the longest unused of them first.
    static func order(_ items: [Item]) -> [Item] {
        func rank(_ i: Item) -> Int { i.safe ? 0 : i.rule.hasPrefix("simulator") ? 2 : 1 }
        return items.filter { $0.safe || ($0.pick && spareRules.contains($0.rule)) }
            .sorted { rank($0) != rank($1) ? rank($0) < rank($1) : rank($0) == 2 ? ($0.used, $0.path) < ($1.used, $1.path) : ($0.bytes, $1.path) > ($1.bytes, $0.path) }
    }
    static func scan(_ paths: Paths, onlySafe: Bool = false, short: Bool = false, job: String) throws -> Plan {
        // In a detached runner only. Cover the permission probe too. Never time out a deletion.
        signal(SIGALRM, SIG_DFL)
        alarm(lookLimit); defer { alarm(0) }
        let home = Files.realPath(paths.home).path ?? paths.home
        guard space(home).total > 0 else { throw HostError("internal", "无法确认硬盘容量") }
        let temp = temporary(home), now = Date().timeIntervalSince1970, full = full(home)
        let pulse = ScanPulse { step in
            try? save(Progress(mode: "scan", done: step, count: 3, name: nil, at: clock, job: job, state: "active"), paths, "run")
        }
        pulse.tick(step: 0)
        let git = onlySafe ? nil : GitChanges.executable(), wide = onlySafe ? ([:], []) : survey(home, full: full, pulse: pulse)
        pulse.tick(step: 1)
        let list = safe(home, temp: temp).filter { !onlySafe || $0.safe || (short && spareRules.contains($0.rule)) }.map { short ? sooner($0) : $0 } + (onlySafe ? [] : asked(home, git: git, full: full, pulse: pulse) + wide.1)
        var items = each(list) { pulse.tick(); return item($0, home: home, temp: temp, now: now, pulse: pulse) }
        pulse.tick(step: 2)
        items += each(onlySafe && !short ? [] : simulators(home)) { pulse.tick(); return simulatorItem($0, idle: short ? simulatorSooner : 14 * day, pulse: pulse) }
        // Crumbs only make the list long; in the Trash everything is shown.
        let whole = Set(items.map(\.path))
        func inside(_ p: String) -> Bool { var up = (p as NSString).deletingLastPathComponent; while up.count > 1 { if whole.contains(up) { return true }; up = (up as NSString).deletingLastPathComponent }; return false }
        // The same large installer may also match a duplicate rule. A path is never offered twice.
        var seen = Set<String>()
        items = items.sorted { ($0.rule == "installer" ? 0 : 1, $0.rule) < ($1.rule == "installer" ? 0 : 1, $1.rule) }
            .filter { seen.insert($0.path).inserted && ($0.rule == "trash" || $0.bytes >= 1_000_000) && !inside($0.path) }.sorted { ($0.bytes, $1.path) > ($1.bytes, $0.path) }
        let volume = space(home), samples = history(paths)
        guard volume.total > 0 else { throw HostError("internal", "无法确认硬盘容量") }
        let before = samples.last { $0.folders != nil && now - Double($0.at) > 20 * 3600 }?.folders
        let folders = wide.0.map { one in Folder(path: one.key, bytes: one.value, was: before.map { $0[one.key] ?? 0 }) }.sorted { $0.bytes > $1.bytes }.prefix(80)
        let plan = Plan(id: uuid(), at: Int(now), total: volume.total, free: volume.free, items: Array(items.prefix(shown)), folders: Array(folders), limited: !full)
        guard valid(plan, at: clock) else { throw HostError("internal", "无法确认硬盘清单") }
        return plan
    }
    /// Do not lose a day after a clock adjustment. Only observations in the past can be compared.
    static func history(_ paths: Paths) -> [Sample] {
        (read([Sample].self, paths, "days") ?? []).compactMap { sample -> Sample? in
            guard sample.at > 0, sample.at < 253402300800, sample.free >= 0 else { return nil }
            var copy = sample
            if copy.folders?.values.contains(where: { $0 < 0 }) == true { copy.folders = nil }
            return copy
        }.sorted { $0.at < $1.at }
    }
    /// One reading of the free space a day, and the folders whenever they were looked at.
    static func note(_ paths: Paths, folders: [Folder]? = nil) {
        let now = clock
        var all = history(paths)
        if folders == nil, let last = all.last(where: { $0.at <= now }), now - last.at < Int(day) { return }
        let volume = space(paths.home)
        guard volume.total > 0 else { return }
        all = Array(all.suffix(179))
        all.append(Sample(at: now, free: volume.free, folders: folders.map { Dictionary($0.map { ($0.path, $0.bytes) }, uniquingKeysWith: max) }))
        // Preserve a recent comparison even if some timestamps are ahead.
        let keep = Set(all.indices.filter { all[$0].folders != nil && all[$0].at <= now }.suffix(6))
            .union(all.indices.filter { all[$0].folders != nil && all[$0].at > now }.prefix(6))
        for i in all.indices where !keep.contains(i) { all[i].folders = nil }
        try? save(Array(all.suffix(180)), paths, "days")
    }

    // MARK: cleaning

    /// Everything the owner's programs have open, working folders included. nil: not known, and then nothing goes.
    struct OpenFiles {
        private let paths: [String]
        init(_ files: [String]) { paths = Array(Set(files)).sorted() }
        func contains(_ path: String) -> Bool {
            // One snapshot may cover hundreds of items and tens of thousands of open paths.
            func first(_ key: String) -> String? {
                var lo = 0, hi = paths.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if paths[mid] < key { lo = mid + 1 } else { hi = mid }
                }
                return lo == paths.count ? nil : paths[lo]
            }
            let prefix = path + "/"
            return first(path) == path || first(prefix)?.hasPrefix(prefix) == true
        }
    }
    static func open_() -> OpenFiles? {
        let env = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { _, forced in forced }
        guard let r = try? command("/usr/sbin/lsof", ["-n", "-P", "-w", "-F0n", "-u", String(getuid())], environment: env, timeout: 60, outputLimit: 64 << 20), r.code == 0 else { return nil }
        // Separate fields rather than lines. An empty or unrecognised reading grants nothing.
        let paths = r.out.split(separator: "\0").compactMap { $0.hasPrefix("n/") ? String($0.dropFirst()) : nil }
        return paths.isEmpty ? nil : OpenFiles(paths)
    }
    /// The copy that is to stay does not go in the same round, by itself or with a folder.
    static func keeps(_ other: String, leaving: [String]) -> Bool { !leaving.contains { other == $0 || other.hasPrefix($0 + "/") } }
    static func busy(_ path: String, _ open: [String]) -> Bool { OpenFiles(open).contains(path) }
    /// The folder it lies in, held open: whatever becomes of the path meanwhile, this is where it is.
    static func hold<T>(_ i: Item, _ body: (Int32, String) -> T?) -> T? {
        let fd = Darwin.open((i.path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY); guard fd >= 0 else { return nil }
        defer { close(fd) }
        let name = (i.path as NSString).lastPathComponent; var s = stat()
        guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0, UInt64(s.st_ino) == i.inode, s.st_uid == getuid() else { return nil }
        return body(fd, name)
    }
    static func remove(_ i: Item, home: String, git: String?) -> Bool {
        switch i.action {
        case .delete:
            if i.rule == "simulator_gone" { return (try? command("/usr/bin/xcrun", ["simctl", "delete", (i.path as NSString).lastPathComponent], timeout: 120))?.code == 0 }
            if i.rule == "worktree" {
                // Git takes it out of its own books, and refuses when there is anything to lose.
                guard let git, let common = try? command(git, ["-C", i.path] + GitChanges.hardening + ["rev-parse", "--path-format=absolute", "--git-common-dir"], environment: GitChanges.environment(), timeout: 20), common.code == 0 else { return false }
                return (try? command(git, ["--git-dir", common.out.trimmingCharacters(in: .whitespacesAndNewlines)] + GitChanges.hardening + ["worktree", "remove", i.path], environment: GitChanges.environment(), timeout: 300))?.code == 0
            }
            return hold(i) { fd, name in removefileat(fd, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 } ?? false
        case .erase: return (try? command("/usr/bin/xcrun", ["simctl", "erase", (i.path as NSString).lastPathComponent], timeout: 300))?.code == 0
        case .trash:
            guard folder(home + "/.Trash") else { return false }
            let bin = Darwin.open(home + "/.Trash", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY); guard bin >= 0 else { return false }
            defer { close(bin) }
            return hold(i) { fd, name in
                for n in 0..<50 {
                    if renameatx_np(fd, name, bin, n == 0 ? name : name + " \(n + 1)", UInt32(RENAME_EXCL)) == 0 { return true }
                    if errno != EEXIST { return false }
                }
                return false
            } ?? false
        }
    }
    static func clean(_ items: [Item], paths: Paths, auto: Bool, until enough: Int64? = nil, job: String, progress: (Int, Int, String?) -> Void) throws -> [String: String] {
        let home = Files.realPath(paths.home).path ?? paths.home, temp = temporary(home), volume = space(home), git = GitChanges.executable()
        guard volume.total > 0 else { throw HostError("internal", "无法确认硬盘容量") }
        let before = volume.free
        // What is open changes all the time: never more than a few seconds old.
        var used: OpenFiles?, asked_ = 0.0, blind = false
        // What each rule names now.
        var rules: [String: Candidate] = [:]
        for c in safe(home, temp: temp) { rules[id(c.rule, c.path)] = enough == nil ? c : sooner(c) }
        if items.contains(where: { !$0.safe && !["big", "same", "simulator"].contains($0.rule) }) { for c in asked(home, git: git, full: full(home)) { rules[id(c.rule, c.path)] = c } }
        var out: [Outcome] = [], freed: Int64 = 0; let leaving = items.map(\.path)
        func entry(partial: Bool) -> Entry {
            Entry(at: clock, auto: auto, freed: freed, before: before, after: space(home).free,
                  items: out.prefix(shown).map { var o = $0; o.id = nil; return o }, job: job, partial: partial)
        }
        // An interruption cannot turn a previously confirmed list into a second instruction.
        try save(entry(partial: true), paths, "partial")
        for (n, old) in items.enumerated() {
            // Space is short: more than the caches goes only until there is enough again.
            if let enough, !old.safe, before + freed >= enough { break }
            progress(n, items.count, old.name)
            var now = old, state = "changed", pair: [String: String] = [:]
            // What is open cannot be told: nothing more goes, and nobody waits for it either.
            if blind { state = "failed" }
            else if old.rule.hasPrefix("simulator") {
                // As it is this moment: not started since, and not used.
                if let d = simulators(home).first(where: { id("simulator", $0.path) == old.id }), !d.booted, let fresh = simulatorItem(d, idle: enough == nil ? 14 * day : simulatorSooner), fresh.used == old.used, fresh.changed == old.changed, fresh.action == old.action { now = fresh; state = "ok" }
            } else {
                var c = rules[old.id]
                if old.rule == "big" { c = .init(rule: "big", path: old.path, name: old.name, action: .trash, safe: false, idle: 90 * day) }
                // The other one is still there, and still the same.
                if old.rule == "same", let other = old.note, keeps(other, leaving: leaving), !synced(old.path), Files.realPath(other).path == other, let x = mark(old.path), let y = mark(other), let a = digest(old.path), a == digest(other) {
                    pair = [old.path: x, other: y]
                    c = .init(rule: "same", path: old.path, name: old.name, action: .delete, safe: false, idle: 0, note: other) }
                if let c, c.path == old.path, c.action == old.action, let fresh = item(c, home: home, temp: temp, now: Date().timeIntervalSince1970), fresh.inode == old.inode,
                   // A cache may be active again too. Compare full-resolution change time, including descendants.
                   fresh.changed == old.changed, fresh.stamp == old.stamp, fresh.pick || !old.pick, fresh.safe || !auto || (enough != nil && fresh.pick && spareRules.contains(fresh.rule)) { now = fresh; state = "ok" }
            }
            if state == "ok" {
                if used == nil || ProcessInfo.processInfo.systemUptime - asked_ > 4 { used = open_(); asked_ = ProcessInfo.processInfo.systemUptime }
                blind = used == nil
                if let used { state = pair.contains { mark($0.key) != $0.value } ? "changed" : used.contains(old.path) ? "in_use" : remove(now, home: home, git: git) ? "done" : "failed" } else { state = "failed" }
            }
            // In the Trash it still takes its space.
            if state == "done", old.action != .trash { freed += now.bytes }
            out.append(.init(id: old.id, name: old.name, rule: old.rule, bytes: now.bytes, state: state == "done" && old.action == .trash ? "trashed" : state))
            // Keep each confirmed result, even if power is lost before the next item.
            // Stop if the journal cannot be written. Never resume an interrupted list.
            try save(entry(partial: true), paths, "partial")
        }
        try archive(entry(partial: false), paths)
        return Dictionary(out.map { ($0.id ?? "", $0.state) }, uniquingKeysWith: { a, _ in a })
    }

    static func archive(_ e: Entry, _ paths: Paths) throws {
        var log = read([Entry].self, paths, "log") ?? []
        if !log.contains(where: { $0.job == e.job }) {
            log.append(e)
            var bytes = 0
            // Keep recent records within the reader's size limit, including long file names.
            let kept = try log.suffix(40).reversed().prefix { item in
                bytes += try JSONEncoder().encode(item).count + 1
                return bytes < 8 << 20
            }
            try save(Array(kept.reversed()), paths, "log")
        }
        unlink(file(paths, "partial"))
    }

    // MARK: running apart

    static var clock: Int { Int(Date().timeIntervalSince1970) }
    static func lock(_ paths: Paths) -> String { paths.state + "/disk.lock" }
    /// A reader must never steal another reader's lock. A writer waits briefly for probes.
    static func running(_ paths: Paths) -> Bool? {
        let fd = Darwin.open(lock(paths), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? false : nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return nil }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        return errno == EWOULDBLOCK ? true : nil
    }
    static func valid(_ plan: Plan, at: Int) -> Bool {
        guard at > 0, plan.v == 2, validUUID(plan.id), plan.at > 0, plan.at <= at, plan.at > at - Int(planLife),
              plan.total > 0, plan.free >= 0, plan.free <= plan.total, plan.items.count <= shown,
              plan.folders.allSatisfy({ $0.bytes >= 0 && ($0.was ?? 0) >= 0 }) else { return false }
        var seen = Set<String>(), bytes: Int64 = 0
        for item in plan.items {
            guard item.bytes >= 0, item.bytes <= Int64.max - bytes, seen.insert(item.id).inserted else { return false }
            bytes += item.bytes
        }
        return true
    }
    static func checked(_ order: Order, paths: Paths) throws -> Plan {
        guard let plan = read(Plan.self, paths, "plan"), plan.id == order.plan, valid(plan, at: clock),
              Set(order.ids).isSubset(of: Set(plan.items.map(\.id))) else {
            throw HostError("plan_changed", "清单已经变了，请重新查看一次再清理")
        }
        return plan
    }
    static func start(_ paths: Paths, _ mode: String, helper: String, order: Order? = nil) throws {
        try makeDir(paths.state)
        // One launcher at a time, including the check of the exact list being confirmed.
        // The second, short lock makes withdrawal on timeout atomic with the runner's acknowledgement.
        let handoff = paths.state + "/disk-handoff.lock"
        let request = Request(id: uuid(), mode: mode, order: order)
        do { try withFileLock(paths.state + "/disk-launch.lock", timeout: 0) {
            try withFileLock(handoff) {
                guard running(paths) == false else { throw HostError("busy", "正在查看或清理，请等它做完") }
                if let order {
                    guard space(paths.home).total > 0, observe(paths).issue == nil else { throw HostError("plan_changed", "请重新查看一次再清理") }
                    _ = try checked(order, paths: paths)
                }
                if mode == "auto", !due(paths) { throw HostError("busy", "尚未到清理时间") }
                try save(request, paths, "request")
            }
            let worker: AuthProcess
            do { worker = try AuthProcess(helper, ["disk-runner", mode, request.id], detached: true) }
            catch { unlink(file(paths, "request")); throw HostError("internal", "硬盘任务没有启动") }
            func accepted() -> Bool { read(Progress.self, paths, "run")?.job == request.id }
            for _ in 0..<80 {
                if accepted() { return }
                if worker.pollExit() != nil { break }
                usleep(25_000)
            }
            try withFileLock(handoff) {
                if accepted() { return }
                unlink(file(paths, "request"))
                throw HostError("internal", "硬盘任务没有启动")
            }
        } } catch let error as HostError where error.code == "lock_timeout" {
            throw HostError("busy", "正在查看或清理，请等它做完")
        }
    }
    static func run(_ paths: Paths, _ mode: String, _ id: String) -> Int32 {
        guard validUUID(id), ["auto", "scan", "clean"].contains(mode) else { return 2 }
        do {
            try withFileLock(lock(paths), timeout: 0.5) {
                let request = try withFileLock(paths.state + "/disk-handoff.lock") {
                    guard let r = read(Request.self, paths, "request"), r.id == id, r.mode == mode,
                          unlink(file(paths, "request")) == 0 else { throw HostError("busy", "任务已取消") }
                    try save(Progress(mode: mode, done: 0, count: 0, name: nil, at: clock, job: id, state: "active"), paths, "run")
                    return r
                }
                do {
                    if let unfinished = read(Entry.self, paths, "partial") { try archive(unfinished, paths) }
                    try perform(request, paths: paths)
                    try save(Progress(mode: mode, done: 0, count: 0, name: nil, at: clock, job: id, state: "done"), paths, "run")
                } catch {
                    try? save(Progress(mode: mode, done: 0, count: 0, name: nil, at: clock, job: id, state: "failed"), paths, "run")
                    throw error
                }
            }
            return 0
        } catch { return 1 }
    }
    static func perform(_ request: Request, paths: Paths) throws {
        let mode = request.mode
        if mode == "auto" { setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG) }
        else { setpriority(PRIO_PROCESS, 0, 10); setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_UTILITY) }
        var last = 0.0
        func progress(_ mode: String) -> (Int, Int, String?) -> Void {
            { done, count, name in
                let now = ProcessInfo.processInfo.systemUptime; guard now - last > 0.5 || done == 0 else { return }
                last = now; try? save(Progress(mode: mode, done: done, count: count, name: name, at: clock, job: request.id, state: "active"), paths, "run")
            }
        }
        if mode == "clean" {
            guard let order = request.order else { throw HostError("bad_request", "缺少清理清单") }
            let plan = try checked(order, paths: paths), ids = Set(order.ids)
            try invalidate(paths)
            let went = try clean(plan.items.filter { ids.contains($0.id) }, paths: paths, auto: false, job: request.id, progress: progress("clean"))
            saveRemainder(plan, went: went, paths: paths)
            return
        }
        if mode == "auto" {
            guard due(paths) else { throw HostError("busy", "尚未到清理时间") }
            let prior = read(Attempt.self, paths, "auto-attempt")
            let failed = prior.flatMap { !$0.cleaning && $0.at > clock - Int(autoEvery) ? min(3, max(0, $0.failures)) : nil } ?? 0
            try save(Attempt(at: clock, cleaning: false, failures: failed + 1), paths, "auto-attempt")
            let short = short(paths), home = Files.realPath(paths.home).path ?? paths.home
            if level(paths) == 3 { restSimulators(home) }
            let plan = try scan(paths, onlySafe: true, short: short, job: request.id)
            guard automatic(paths) else { return }
            let running = services(home) ?? [:]
            // From here on, no retry of a deletion, even across a crash or power loss.
            try save(Attempt(at: clock, cleaning: true, failures: 0), paths, "auto-attempt")
            try invalidate(paths)
            let room = space(home).free, small = crumbs(home, temp: temporary(home), short: short)
            if small.count > 0 {
                try archive(Entry(at: clock, auto: true, freed: small.bytes, before: room, after: space(home).free,
                                  items: [Outcome(name: "\(small.count) × temp", rule: "temp", bytes: small.bytes, state: "done")], job: uuid(), partial: false), paths)
            }
            _ = try clean(short ? order(plan.items) : plan.items.filter(\.safe), paths: paths, auto: true, until: short ? floor(paths) / 10 * 11 : nil, job: request.id, progress: progress("auto"))
            try save(["at": clock], paths, "auto-last")
            // What the owner runs on this Mac must be as it was. Otherwise nothing more is cleaned by itself.
            Thread.sleep(forTimeInterval: running.isEmpty ? 0 : 5)
            if let now = services(home) {
                let down = fallen(running, now, failed: failures(Set(running.keys)))
                if !down.isEmpty { try save(Hurt(at: clock, services: down), paths, "guard"); try save(["auto": false], paths, "settings") }
            }
        }
        let next = try scan(paths, job: request.id)
        try save(next, paths, "plan"); note(paths, folders: next.folders)
    }
    /// Cleanup is already journaled and the old list withdrawn. Missing measurements or
    /// a failed cache write should leave no next list, not turn that receipt into a failure.
    static func saveRemainder(_ plan: Plan, went: [String: String], paths: Paths) {
        var rest = plan
        rest.items.removeAll { ["done", "trashed", "changed"].contains(went[$0.id] ?? "") }
        let volume = space(paths.home)
        guard volume.total > 0 else { return }
        rest.free = volume.free; rest.total = volume.total; rest.id = uuid()
        for i in rest.items.indices where went[rest.items[i].id] != nil { rest.items[i].pick = false }
        let home = Files.realPath(paths.home).path ?? paths.home, now = Date().timeIntervalSince1970
        rest.items.removeAll { $0.rule == "trash" }
        let allowed = full(home)
        rest.limited = rest.limited || !allowed
        rest.items += each(asked(home, git: nil, full: allowed).filter { $0.rule == "trash" }) { item($0, home: home, temp: temporary(home), now: now) }
        rest.items.sort { ($0.bytes, $1.path) > ($1.bytes, $0.path) }
        rest.items = Array(rest.items.prefix(shown))
        guard valid(rest, at: clock) else { return }
        try? save(rest, paths, "plan")
    }
    static func invalidate(_ paths: Paths) throws {
        guard unlink(file(paths, "plan")) == 0 || errno == ENOENT else { throw HostError("internal", "无法撤销旧清单") }
    }
    static func automatic(_ paths: Paths) -> Bool { read([String: Bool].self, paths, "settings")?["auto"] == true }
    static func due(_ paths: Paths) -> Bool {
        guard automatic(paths) else { return false }
        let last = read([String: Int].self, paths, "auto-last")?["at"] ?? 0
        let every = short(paths) ? shortEvery : autoEvery
        guard last <= clock - Int(every) else { return false }
        guard let attempt = read(Attempt.self, paths, "auto-attempt") else {
            return access(file(paths, "auto-attempt"), F_OK) != 0 && errno == ENOENT
        }
        // At most three looks before waiting a week. Cleaning itself is never retried.
        return attempt.at <= clock - (attempt.cleaning || attempt.failures >= 3 ? Int(every) : 6 * 3600)
    }
    static func tidy(_ paths: Paths, helper: String) {
        note(paths)
        if due(paths) { try? start(paths, "auto", helper: helper) }
    }

    /// What the last look would clean, for the Mac's card. nil: never looked.
    static func advised(_ paths: Paths) -> Int64? {
        let state = observe(paths)
        guard !state.running, state.issue == nil, let plan = read(Plan.self, paths, "plan"), valid(plan, at: clock) else { return nil }
        return plan.items.filter { $0.pick && $0.action != .trash }.reduce(0) { $0 + $1.bytes }
    }
    struct Observation {
        var running: Bool
        var progress: Progress?
        var issue: String?
    }
    static func observe(_ paths: Paths) -> Observation {
        // This also runs on the tool board's list path. Never block on a special file
        // or allocate a plan's worth of memory for a one-line progress record.
        let path = file(paths, "run")
        func progress() -> Progress? {
            BriefStore.readFile(path, limit: 65536).flatMap { try? JSONDecoder().decode(Progress.self, from: $0) }
        }
        // Read the generation on both sides of the lock check. A launch or exit in between
        // must not turn a new task into an interruption, or a previous one into a stalled task.
        for _ in 0..<3 {
            let before = progress()
            guard let going = running(paths) else { break }
            let after = progress()
            guard before?.job == after?.job, before?.state == after?.state else { continue }
            guard let p = after else {
                var info = stat()
                return Observation(running: going, issue: lstat(path, &info) != 0 && errno == ENOENT ? nil : "unknown")
            }
            guard ["scan","clean","auto"].contains(p.mode), p.at > 0,
                  (p.state == nil && p.job == nil) ||
                  (["active","done","failed"].contains(p.state ?? "") && validUUID(p.job ?? "")) else {
                return Observation(running: going, issue: "unknown")
            }
            if going {
                if p.state == "done" || p.state == "failed" { return Observation(running: true) }
                let late = p.at < clock - 600 || p.at > clock + 30
                return Observation(running: true, progress: p, issue: late ? (p.mode == "scan" ? "stalled" : "slow") : nil)
            }
            if p.state == "active" { return Observation(running: false, issue: "interrupted") }
            if p.state == "failed" { return Observation(running: false, issue: "failed") }
            return Observation(running: false) // Older helpers left progress without a terminal state.
        }
        return Observation(running: false, issue: "unknown")
    }

    // MARK: asked by a phone

    static func json<T: Encodable>(_ value: T) -> Any? { (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } }
    static func status(_ paths: Paths) -> [String: Any] {
        note(paths)
        let volume = space(paths.home), state = observe(paths), going = state.running
        var out: [String: Any] = ["total": Int(volume.total), "free": Int(volume.free), "auto": automatic(paths), "running": going, "keep": keep(paths), "level": level(paths)]
        if let h = hurt(paths) { out["stopped"] = h.services }
        if let warning = state.issue { out["issue"] = warning }
        else if volume.total == 0 { out["issue"] = "unknown" }
        if let p = state.progress { out["progress"] = json(p) }
        if let plan = read(Plan.self, paths, "plan"), valid(plan, at: clock), out["issue"] == nil {
            // Paths as the owner knows them, and only so many rows as a phone can show.
            let home = Files.realPath(paths.home).path ?? paths.home
            func short(_ i: Item) -> Item { var i = i; if i.path.hasPrefix(home + "/") { i.path = "~" + i.path.dropFirst(home.count) }; if let n = i.note, n.hasPrefix(home + "/") { i.note = "~" + n.dropFirst(home.count) }; i.inode = nil; i.changed = nil; return i }
            out["plan"] = ["id": plan.id, "at": plan.at, "limited": plan.limited, "items": json(plan.items.prefix(shown).map(short)) ?? [], "folders": json(plan.folders) ?? []]
        }
        var log = read([Entry].self, paths, "log") ?? []
        if !going, let e = read(Entry.self, paths, "partial"), !log.contains(where: { $0.job == e.job }) { log.append(e) }
        if !log.isEmpty { out["log"] = json(log.suffix(10).reversed().map { e -> Entry in var e = e; e.items = Array(e.items.sorted { $0.bytes > $1.bytes }.prefix(60)); return e }) }
        let now = clock, days = history(paths).filter { $0.at <= now }
        if !days.isEmpty { out["days"] = days.suffix(60).map { ["at": $0.at, "free": Int($0.free)] } }
        return out
    }
    static func call(_ params: [String: Any], paths: Paths, helper: String) throws -> [String: Any] {
        switch params["action"] as? String ?? "status" {
        case "status": break
        case "scan": try start(paths, "scan", helper: helper)
        case "auto":
            guard let on = params["on"] as? Bool else { throw HostError("bad_request", "缺少参数 on") }
            try save(["auto": on], paths, "settings")
            if on { try save(Hurt(at: 0, services: []), paths, "guard") }
        case "keep":   // 0.36.0: GB of the built-in disk that stay free; 0 for none. It works through the automatic cleaning.
            guard let gb = params["gb"] as? Int, gb == 0 || keepRange.contains(gb) else { throw HostError("bad_request", "缺少参数 gb") }
            try save(["gb": gb], paths, "keep")
            if gb > 0 { try save(["auto": true], paths, "settings") }
        case "clean":
            guard let plan = params["plan"] as? String, let ids = params["ids"] as? [String], !ids.isEmpty, ids.count <= shown else { throw HostError("bad_request", "缺少参数 plan 或 ids") }
            try start(paths, "clean", helper: helper, order: Order(plan: plan, ids: ids))
        default: throw HostError("bad_request", "不支持的操作")
        }
        return status(paths)
    }
}

public enum DiskProbe {
    public static func capacity(_ free: Int64, _ total: Int64) -> String { ToolBoard.capacity(free: free, total: total) }
    public static func pulse(_ times: [Double]) -> [Double] {
        var result: [Double] = [], at = 0.0
        let pulse = Disk.ScanPulse { _ in result.append(at) }
        for time in times { at = time; pulse.tick(uptime: time) }
        return result
    }
    public static func asksFirst(_ path: String) -> Bool { Disk.asksFirst(path) }
    public static func synced(_ path: String) -> Bool { Disk.synced(path) }
    public static func own(_ path: String) -> Int64? { Disk.own(path) }
    public static func keeps(_ other: String, leaving: [String]) -> Bool { Disk.keeps(other, leaving: leaving) }
    public static func rubbish(_ name: String) -> Bool { name.range(of: Disk.rubbish, options: .regularExpression) != nil }
    public static func busy(_ path: String, _ open: [String]) -> Bool { Disk.busy(path, open) }
    public static func testing(_ programs: String) -> Bool { Disk.testing(programs) }
    public static func restSimulators() { Disk.restSimulators(NSHomeDirectory()) }
    public static func crumbs(_ home: String, temp: String, open: [String]?) -> Int { Disk.crumbs(home, temp: [temp], short: true, now: Date().timeIntervalSince1970 + 4 * 86400, open: { open.map { Disk.OpenFiles($0) } }).count }
    public static func level(_ free: Int64, _ floor: Int64) -> Int { Disk.level(free: free, floor: floor) }
    public static func touches(_ path: String, _ list: [String]) -> Bool { Disk.touches(path, list) }
    public static func fallen(_ before: String, _ after: String, own: Set<String>) -> [String] {
        Disk.fallen(Disk.services(before, own: own), Disk.services(after, own: own), failed: Disk.failures(after, own: own))
    }
}
