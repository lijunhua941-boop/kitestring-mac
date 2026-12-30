import Foundation
import Darwin
import CoreFoundation

public let helperVersion = "0.36.2"
/// The managed tmux.conf's version, as tmux itself reports it (`set -g @vibeterm-config 3`): the
/// running server has loaded a config with the native-scroll bindings exactly when it says this
/// (or newer). Comparing `list-keys` output instead broke on tmux 3.7, which prints bindings
/// differently (M1).
public let tmuxConfigVersion = 3
public let tmuxConfigMarkerLine = "set -g @vibeterm-config \(tmuxConfigVersion)"
/// Installed-config lines the native history scroll depends on (see scripts/install.sh). A
/// config with the marker needs only the marker and the two option lines; an older one (no
/// marker) is checked line by line as before.
public let nativeScrollMarkedLines = [tmuxConfigMarkerLine, "set -s user-keys[0] \"\\e[57300~\"", "set -g assume-paste-time 0"]
public let nativeScrollConfigLines = [
    "set -s user-keys[0] \"\\e[57300~\"",
    "set -g assume-paste-time 0",
    "set -g window-size smallest",
    "bind -T copy-mode User0 send-keys -X cancel",
    "bind -T copy-mode-vi User0 send-keys -X cancel",
    nativeScrollWheelBinding,
    nativeScrollWheelDownBinding,
]
/// Entering copy-mode scrolls one line too, so wheel steps are symmetric; only the active pane
/// (the one keys go to) scrolls. Binary `||` only: tmux before 3.6 reads a third operand as part
/// of the second.
public let nativeScrollWheelBinding = "bind -T root WheelUpPane if -F \"#{pane_active}\" { if -F \"#{||:#{alternate_on},#{||:#{pane_in_mode},#{mouse_any_flag}}}\" { send-keys -M } { copy-mode -e ; send-keys -X scroll-up } }"
public let nativeScrollWheelDownBinding = "bind -T root WheelDownPane if -F \"#{pane_active}\" { send-keys -M }"
public let protocolVersion = 1

struct HostError: Error {
    let code: String
    let message: String
    let layer: String
    /// `conflict` only: the file's version on the Mac now.
    var current: FileVersion? = nil
    /// The variable part of the message (a path, session names, a reason word), for callers that
    /// word the error themselves: Kitestring for Mac (its string catalog) and the command line in
    /// English or Spanish (HostText). Never shown alone.
    var detail: String? = nil
    /// Internal: the tmux call behind this error ran out of time (tmux not answering), as opposed
    /// to tmux answering with an error. Such an error also carries `detail: "timeout"` (0.16.1,
    /// E-6), which the RPC reply sends, so the phone can retry instead of pointing at doctor.
    var timedOut = false
    init(_ code: String, _ message: String, _ layer: String = "session", detail: String? = nil) {
        self.code = code; self.message = message; self.layer = layer; self.detail = detail
    }
}

struct HostRecord: Codable { var hostId: String; var createdAt: String }
struct RequestRecord: Codable { var sessionId: String; var at: String }
struct SessionRecord: Codable {
    var id: String; var number: Int; var agent: String; var title: String; var cwd: String
    var createdAt: String; var tmuxName: String; var tmuxServerPid: Int
    var tmuxSessionCreated: Int; var panePid: Int; var closedAt: String?
    /// The agent pane's tmux id ("%3"). Identifies an exited pane once tmux 3.8+ blanks its
    /// `#{pane_pid}`; nil in records written before helper 0.10.10.
    var paneId: String? = nil
}
struct Store: Codable {
    var schema = 1; var hostId: String; var nextNumber = 1
    var sessions: [SessionRecord] = []; var requests: [String: RequestRecord] = [:]
    var recentDirs: [String] = []
}

func encoder() -> JSONEncoder {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.keyEncodingStrategy = .convertToSnakeCase
    return e
}
func decoder() -> JSONDecoder {
    let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d
}
func now() -> String { Date().ISO8601Format() }
/// NSNumber bridges JSON true to Int(1); protocol integer fields must reject booleans/fractions.
func jsonInteger(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          let integer = Int(number.stringValue) else { return nil }
    return integer
}
/// A JSON true/false only (NSNumber bridges 1/0 to Bool as well).
func jsonBool(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}
func uuid() -> String { UUID().uuidString.lowercased() }
func validUUID(_ id: String) -> Bool {
    id.range(of: #"\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}\z"#, options: .regularExpression) != nil
}
func display(_ n: Int) -> String { String(format: "%02d", n) }

struct Paths {
    let home: String; let state: String; let socket: String; let config: String; let authorizedKeys: String
    let tmux: String?
    init() {
        let env = ProcessInfo.processInfo.environment
        home = env["HOME"] ?? NSHomeDirectory()
        state = env["VIBETERM_STATE_DIR"] ?? home + "/.local/state/vibeterm"
        socket = env["VIBETERM_TMUX_SOCKET"] ?? state + "/tmux/vt.sock"
        config = home + "/.local/share/vibeterm/tmux.conf"
        authorizedKeys = env["VIBETERM_AUTHORIZED_KEYS"] ?? home + "/.ssh/authorized_keys"
        if let override = env["VIBETERM_TMUX_BIN"] { tmux = override }
        else { tmux = Self.resolveTmux(home: home, state: state) }
    }
    /// Where the bundled tmux is installed (Kitestring for Mac, `vibe-host install --from-bundle`).
    static func installedTmux(home: String) -> String { home + "/.local/share/vibeterm/bin/tmux" }
    static let packageManagerTmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux"]
    /// The tmux client to use (M8): the binary the running server was started with (recorded in
    /// server-origin.json from helper 0.11.0 on), so client and server stay the same build until the
    /// server restarts; then the bundled copy in ~/.local/share/vibeterm/bin; then PATH; then
    /// Homebrew / MacPorts. A record without a path (older helpers) or whose server is gone is skipped.
    static func resolveTmux(home: String, state: String) -> String? {
        if let recorded = ServerOriginRecord.runningTmux(state: state) { return recorded }
        let installed = installedTmux(home: home)
        if access(installed, X_OK) == 0 { return installed }
        return findExecutable("tmux") ?? packageManagerTmux.first(where: { access($0, X_OK) == 0 })
    }
}

func findExecutable(_ name: String) -> String? {
    for part in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
        let path = String(part) + "/" + name
        if access(path, X_OK) == 0 { return path }
    }
    return nil
}

func makeDir(_ path: String, mode: mode_t = 0o700) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    _ = chmod(path, mode)
}

func writeAll(_ data: Data, to fd: Int32, onError: (Int32) -> HostError) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw onError(errno) }
            offset += n
        }
    }
}

func atomicWrite(_ data: Data, to path: String, mode: mode_t = 0o600) throws {
    let temp = path + ".tmp-" + uuid()
    let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, mode)
    guard fd >= 0 else { throw HostError("internal", "无法创建临时文件") }
    defer { _ = close(fd); _ = unlink(temp) }
    try writeAll(data, to: fd) { _ in HostError("internal", "写入状态文件失败") }
    guard fsync(fd) == 0, rename(temp, path) == 0 else { throw HostError("internal", "提交状态文件失败") }
    let dir = (path as NSString).deletingLastPathComponent
    let dfd = open(dir, O_RDONLY)
    if dfd >= 0 { _ = fsync(dfd); _ = close(dfd) }
}

/// Use monotonic time: a clock adjustment must not extend a lock wait indefinitely.
func withFileLock<T>(_ path: String, timeout: TimeInterval = 5, _ body: () throws -> T) throws -> T {
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw HostError("internal", "无法打开状态锁") }
    defer { _ = close(fd) }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR else { throw HostError("internal", "无法获取状态锁") }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw HostError("lock_timeout", "等待状态锁超时") }
        usleep(20_000)
    }
    defer { _ = flock(fd, LOCK_UN) }
    return try body()
}

/// What hello and doctor report about the state files, read without the writer lock.
struct StateDiagnosis {
    var hostId: String?
    /// No state files at all: a first run, the identity is created under the lock.
    var fresh = false
    var error: HostError?
    var schema: Int?
    var readOnly = false
    var backups = 0
    /// `language`: the hello request's (0.14.0); Chinese keeps the message as it is.
    func report(_ language: HostLanguage = .zh) -> [String: Any] {
        var out: [String: Any] = ["ok": error == nil, "read_only": readOnly, "backups": backups,
                                  "schema_supported": State.currentSchema]
        if let schema { out["schema"] = schema }
        if let error { out["error_code"] = error.code; out["message"] = HostText.error(error, language) }
        return out
    }
}

final class State {
    static let currentSchema = 1
    /// Generations kept besides `sessions.json.bak`, newest first (M4).
    static let keptGenerations = 5
    let paths: Paths
    init(_ paths: Paths) { self.paths = paths }
    var file: String { paths.state + "/sessions.json" }
    var backupDir: String { paths.state + "/backups" }

    func locked<T>(_ body: (inout Store) throws -> T) throws -> T {
        try makeDir(paths.state)
        return try withFileLock(paths.state + "/state.lock") {
            let loaded = try loadChecked()
            var store = loaded.store
            let before = try encoder().encode(store)
            let result = try body(&store)
            let after = try encoder().encode(store)
            if after != before {
                // A newer helper wrote this state: read it, never write it back in an older shape.
                if loaded.newer { throw Self.newerError(loaded.schema) }
                try save(after)
            }
            return result
        }
    }
    static func newerError(_ schema: Int) -> HostError {
        HostError("state_newer", "会话状态由更新版本的助手写入（格式 \(schema)，本助手支持 \(currentSchema)）；只能查看，不能修改。请更新 Kitestring for Mac", "host")
    }
    /// Structure and invariants; `schema` may be newer than this helper's (then read-only).
    private func decodeStore(_ data: Data) -> Store? {
        guard let value = try? decoder().decode(Store.self, from: data), value.schema >= 1,
              value.nextNumber > 0, validUUID(value.hostId),
              value.sessions.allSatisfy({ $0.number > 0 && $0.number < value.nextNumber && validUUID($0.id) }),
              Set(value.sessions.map(\.id)).count == value.sessions.count,
              Set(value.sessions.map(\.number)).count == value.sessions.count else { return nil }
        return value
    }
    private func current(_ data: Data) -> Store? { decodeStore(data).flatMap { $0.schema == Self.currentSchema ? $0 : nil } }
    /// The schema a file claims, decodable or not.
    private func claimedSchema(_ data: Data) -> Int? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap { jsonInteger($0["schema"]) }
    }
    /// Backup generations, newest first: `backups/sessions-<UTC time>-<id>.json`.
    func generations() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupDir)) ?? []
        return names.filter { $0.hasPrefix("sessions-") && $0.hasSuffix(".json") }.sorted(by: >).map { backupDir + "/" + $0 }
    }
    /// Every backup, best first: the last good primary (`.bak`), then the generations.
    private func backupCandidates() -> [String] { [file + ".bak"] + generations() }

    /// Atomic files can be inspected without a writer lock. Diagnostics must not chmod the
    /// directory, create lock/identity files, or restore a missing primary from its backup.
    func inspect() throws -> Store? {
        guard ["sessions.json", "sessions.json.bak", "host.json", "backups"].contains(where: {
            FileManager.default.fileExists(atPath: paths.state + "/" + $0)
        }) else { return nil }
        return try load(readOnly: true).store
    }
    /// For hello and doctor (M3, M4): never locks, never writes.
    func diagnose() -> StateDiagnosis {
        var d = StateDiagnosis()
        d.backups = generations().count
        do {
            guard ["sessions.json", "sessions.json.bak", "host.json", "backups"].contains(where: {
                FileManager.default.fileExists(atPath: paths.state + "/" + $0)
            }) else { d.fresh = true; return d }
            let loaded = try load(readOnly: true)
            d.hostId = loaded.store.hostId; d.schema = loaded.schema; d.readOnly = loaded.newer
            if loaded.newer { d.error = Self.newerError(loaded.schema) }
        } catch {
            d.error = (error as? HostError) ?? HostError("state_corrupt", "无法读取会话状态文件")
            // The identity lives in host.json too: the phone still recognises this Mac.
            if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.state + "/host.json")),
               let host = try? decoder().decode(HostRecord.self, from: data), validUUID(host.hostId) { d.hostId = host.hostId }
            if let data = try? Data(contentsOf: URL(fileURLWithPath: file)) { d.schema = claimedSchema(data) }
        }
        return d
    }
    private func loadChecked() throws -> (store: Store, schema: Int, newer: Bool) { try load() }
    private func load(readOnly: Bool = false) throws -> (store: Store, schema: Int, newer: Bool) {
        let hostFile = paths.state + "/host.json"
        if let raw = try? Data(contentsOf: URL(fileURLWithPath: file)) {
            if let value = current(raw) { return (value, value.schema, false) }
            // Written by a newer helper: usable read-only when its shape still decodes; otherwise
            // it must not be "repaired" from an older backup behind that helper's back.
            if let schema = claimedSchema(raw), schema > Self.currentSchema {
                guard let value = decodeStore(raw) else { throw Self.newerError(schema) }
                return (value, schema, true)
            }
            for path in backupCandidates() {
                if let bak = try? Data(contentsOf: URL(fileURLWithPath: path)), let value = current(bak) { return (value, value.schema, false) }
            }
            throw HostError("state_corrupt", "会话状态文件及备份均损坏；请运行 vibeterm repair")
        }
        if FileManager.default.fileExists(atPath: file) { throw HostError("state_corrupt", "无法读取会话状态文件") }
        for path in backupCandidates() {
            if let bak = try? Data(contentsOf: URL(fileURLWithPath: path)), let value = current(bak) {
                if !readOnly { try atomicWrite(bak, to: file) }
                return (value, value.schema, false)
            }
        }
        // A bad/unreadable backup is evidence of existing state, never a fresh installation.
        if backupCandidates().contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            throw HostError("state_corrupt", "会话状态文件及备份均损坏；请运行 vibeterm repair")
        }
        let host: HostRecord
        if let data = try? Data(contentsOf: URL(fileURLWithPath: hostFile)) {
            guard let decoded = try? decoder().decode(HostRecord.self, from: data), validUUID(decoded.hostId) else { throw HostError("state_corrupt", "主机身份文件损坏") }
            host = decoded
        } else {
            guard !FileManager.default.fileExists(atPath: hostFile) else { throw HostError("state_corrupt", "主机身份文件损坏") }
            guard !readOnly else { throw HostError("state_corrupt", "无法读取会话状态文件") }
            host = HostRecord(hostId: uuid(), createdAt: now())
            try atomicWrite(encoder().encode(host), to: hostFile)
        }
        return (Store(hostId: host.hostId), Self.currentSchema, false)
    }
    private func save(_ data: Data) throws {
        if let old = try? Data(contentsOf: URL(fileURLWithPath: file)) {
            if current(old) != nil {
                try atomicWrite(old, to: file + ".bak")
                try addGeneration(old)
            } else {
                // A damaged primary (the store came from a backup) is kept beside the new file, as
                // repair does, instead of being overwritten without a trace (0.16.1, E-7).
                _ = rename(file, file + ".corrupt-" + uuid())
            }
        }
        try atomicWrite(data, to: file)
    }
    /// A timestamped copy of the last good state; only the newest `keptGenerations` stay.
    private func addGeneration(_ data: Data) throws {
        try makeDir(backupDir)
        if let newest = generations().first, (try? Data(contentsOf: URL(fileURLWithPath: newest))) == data { return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        try atomicWrite(data, to: backupDir + "/sessions-" + f.string(from: Date()) + "-" + String(uuid().prefix(8)) + ".json")
        for old in generations().dropFirst(Self.keptGenerations) { _ = unlink(old) }
    }
    /// Restores the newest good backup (`.bak`, then each generation) over a damaged or missing
    /// primary; the damaged file is kept beside it. A newer helper's state is left alone.
    func repair() throws {
        try makeDir(paths.state)
        try withFileLock(paths.state + "/state.lock") {
            let data = try? Data(contentsOf: URL(fileURLWithPath: file))
            if let data, current(data) != nil { return }
            if let data, let schema = claimedSchema(data), schema > Self.currentSchema { throw Self.newerError(schema) }
            let exists = FileManager.default.fileExists(atPath: file)
            let candidates = backupCandidates().filter { FileManager.default.fileExists(atPath: $0) }
            if !exists && candidates.isEmpty { return }
            guard let good = candidates.lazy.compactMap({ path -> Data? in
                guard let bak = try? Data(contentsOf: URL(fileURLWithPath: path)), self.current(bak) != nil else { return nil }
                return bak
            }).first else {
                throw HostError("state_corrupt", "状态及全部备份均损坏；为避免重置编号，文件保持原样，须人工恢复")
            }
            if exists {
                let dst = file + ".corrupt-" + uuid()
                guard rename(file, dst) == 0 else { throw HostError("internal", "无法保存损坏文件") }
            }
            try atomicWrite(good, to: file)
        }
    }
}
