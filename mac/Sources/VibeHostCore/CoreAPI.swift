import CryptoKit
import Darwin
import Foundation

// The library face of the helper (VibeHostCore as a product, C2): what Kitestring for Mac calls
// in-process. Everything here is the code the command line runs; nothing has a second
// implementation in the App.

/// A HostError's text (the App cannot see the internal type).
public func hostErrorMessage(_ error: Error) -> String {
    (error as? HostError)?.message ?? String(describing: error)
}
/// A HostError's code ("tailscale", "remote_login", "sessions_running", …), nil for other errors.
public func hostErrorCode(_ error: Error) -> String? { (error as? HostError)?.code }

// MARK: pairing

public struct PairingOffer: Sendable {
    /// The `vibeterm://pair?…` link (holds the single-use key's private half: show it, never log it).
    public let link: String
    public let expiry: Date
    public let macName: String
    public let address: String
}

public enum PairingProgress: Equatable, Sendable {
    case waiting
    case redeemed(device: String?)
    case expired
    case cancelled
}

/// One pairing: a throw-away key that sshd only lets run `pair-redeem` until `expiry` (ten
/// minutes), and the link the phone scans. `vibeterm pair` and the App both drive one of these.
/// Only one exists at a time on a Mac (pair.lock, held for the session's lifetime).
public final class PairingSession: @unchecked Sendable {
    let host: HostService
    let lockFD: Int32
    public let offer: PairingOffer
    let ownKey: String
    private var done = false
    private let mutex = NSLock()

    /// What the phone needs to reach this Mac: the Tailscale IPv4 address, nil when Tailscale is
    /// not running or not logged in.
    public static func tailscaleAddress() -> String? { HostService().tailscaleIPv4() }
    /// Remote Login is on for this user (sshd loaded in launchd, the user allowed).
    public static func remoteLoginOn() -> Bool { HostService().remoteLoginStatus() == .on }
    /// Remote Login with the reason when it is not usable.
    public static func remoteLogin() -> RemoteLoginStatus { HostService().remoteLoginStatus() }

    /// Checks Tailscale and Remote Login, starts the session service if needed, then creates
    /// the key and the link. Throws HostError codes "tailscale", "remote_login" (detail: off,
    /// not_allowed, port_in_use, unconfirmed), "pairing_busy".
    public convenience init(startServer: Bool = true) throws {
        let host = HostService()
        let installation = Installer(home: host.paths.home).installationStamp
        guard let ip = host.tailscaleIPv4() else {
            throw HostError("tailscale", "没有读到本机 Tailscale IP：请打开 Mac 上的 Tailscale 并登录")
        }
        let ssh = host.remoteLoginStatus()
        guard ssh == .on else {
            throw ssh.pairingError
        }
        try self.init(host: host, address: ip, installation: installation, startServer: startServer)
    }

    init(host: HostService, address ip: String, installation: Installer.InstallationStamp?, startServer: Bool) throws {
        self.host = host
        let hostKey = try host.hostKeyLine()
        // One pairing at a time: a second run would replace this run's key and state, and either
        // run's cleanup would then invalidate the other's QR code.
        try makeDir(host.paths.state)
        let fd = open(host.paths.state + "/pair.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { _ = close(fd) }
            throw HostError("pairing_busy", "另一个 vibeterm pair 正在运行；请先在那个窗口完成或按 Ctrl-C 取消")
        }
        lockFD = fd
        do {
            // Removal has the same lock. A long wait for Remote Login may
            // have outlived the installation that started this pairing.
            let current = Installer(home: host.paths.home)
            guard !current.interruptedRemoval else {
                throw HostError("uninstall_incomplete", "卸载未完成。请重试卸载或修复助手。", "host")
            }
            guard current.installationStamp == installation,
                  installation == nil || (access(current.helperPath, X_OK) == 0 && current.configIsOurs(current.configPath)) else {
                throw HostError("install_busy", "助手安装状态已变化，请重新检查助手。", "host", detail: "install_changed")
            }
            if startServer, !host.serverRunning() { try host.serverStart() }
            let key = Curve25519.Signing.PrivateKey()
            let expiry = Date().addingTimeInterval(600)
            let pubBase64 = sshEd25519Blob(key.publicKey.rawRepresentation).base64EncodedString()
            try host.savePairing(PairingState(keyBase64: pubBase64, expires: expiry.timeIntervalSince1970, redeemed: false))
            try host.authorizePairingKey(pubBase64, expiry: expiry)
            let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            var link = URLComponents()
            link.scheme = PairScheme.configured(host.paths); link.host = "pair"
            let hostKeyBlob = Data(base64Encoded: String(hostKey.dropFirst("ssh-ed25519 ".count))) ?? Data()
            link.queryItems = [
                .init(name: "v", value: "1"), .init(name: "h", value: ip), .init(name: "p", value: "22"),
                .init(name: "u", value: NSUserName()), .init(name: "n", value: name),
                .init(name: "hk", value: base64URL(hostKeyBlob)), .init(name: "k", value: base64URL(key.rawRepresentation)),
            ]
            guard let url = link.url?.absoluteString else { throw HostError("internal", "无法生成配对链接") }
            ownKey = pubBase64
            offer = PairingOffer(link: url, expiry: expiry, macName: name, address: ip)
        } catch {
            _ = flock(fd, LOCK_UN); _ = close(fd)
            throw error
        }
    }

    /// Redeemed by the phone, expired (the key is voided), or still waiting.
    public func poll() -> PairingProgress {
        mutex.lock(); defer { mutex.unlock() }
        if done { return .cancelled }
        if let state = host.loadPairing(), state.keyBase64 == ownKey, state.redeemed {
            try? FileManager.default.removeItem(atPath: host.pairingStatePath)
            done = true
            return .redeemed(device: state.device)
        }
        if Date() >= offer.expiry {
            host.cleanupPairing(ownKey: ownKey)
            done = true
            return .expired
        }
        return .waiting
    }

    /// Voids the code now (window closed, user cancelled). Safe to call twice.
    public func cancel() {
        mutex.lock(); defer { mutex.unlock() }
        guard !done else { return }
        host.cleanupPairing(ownKey: ownKey)
        done = true
    }

    deinit {
        // The key stays valid until it is redeemed, cancelled or expires (sshd enforces the
        // expiry itself); only the run lock goes with the session.
        _ = flock(lockFD, LOCK_UN); _ = close(lockFD)
    }
}

/// Remote Login as `PairingSession.remoteLogin()` reports it.
public enum RemoteLoginStatus: String, Sendable {
    case unconfirmed
    case on
    /// sshd is not loaded: Remote Login is off.
    case off
    /// On, but "Only these users" leaves this user out.
    case notAllowed = "not_allowed"
    /// Something answers on port 22, but it is not the system's sshd.
    case portInUse = "port_in_use"

    var pairingError: HostError {
        HostError("remote_login", HostText.remoteLoginReasons[rawValue]?.0 ?? "无法确认远程登录", detail: rawValue)
    }
}

/// The URL scheme of the pairing link (DB6): the iPhone App the QR code must open. Kitestring for
/// Mac writes its identity's KITE_URL_SCHEME into `<state>/config.json` (`pair_scheme`) when it
/// installs or takes over the helper; `vibeterm pair` reads the same file. Without it (a
/// command-line install): `vibeterm`, which every build of the iPhone App also registers.
/// The App writes `pair_scheme` again at every launch, so a user whose iPhone App is another build
/// than this Mac App (the self-use one accepts only `vibeterm`) sets `pair_scheme_override` in the
/// same file: it wins, and the App never writes it.
public enum PairScheme {
    public static let fallback = "vibeterm"
    static func file(_ paths: Paths) -> String { paths.state + "/config.json" }
    public static func valid(_ scheme: String) -> Bool {
        scheme.range(of: #"\A[a-z][a-z0-9+.-]{0,31}\z"#, options: .regularExpression) != nil
    }
    static func configured(_ paths: Paths) -> String {
        guard let data = FileManager.default.contents(atPath: file(paths)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scheme = [object["pair_scheme_override"], object["pair_scheme"]].lazy
                  .compactMap({ $0 as? String }).first(where: valid) else { return fallback }
        return scheme
    }
    /// The configured scheme (`vibeterm` when none).
    public static var current: String { configured(Paths()) }
    /// Records `scheme`, keeping the file's other keys. Writes nothing when the value is already
    /// in effect (no file and `vibeterm`: a personal install stays exactly as it was).
    public static func set(_ scheme: String) throws {
        let paths = Paths()
        guard valid(scheme) else { throw HostError("bad_request", "URL scheme 无效：\(scheme)", "host", detail: scheme) }
        var object: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file(paths)) {
            guard let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HostError("state_corrupt", "\(file(paths)) 不是 JSON 对象", "host", detail: file(paths))
            }
            object = existing
        } else if scheme == fallback { return }
        if object["pair_scheme"] as? String == scheme { return }
        object["pair_scheme"] = scheme
        try makeDir(paths.state)
        try atomicWrite(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]), to: file(paths))
    }
}

/// The phone's name as the tailnet knows it, recorded when a phone redeems a pairing code, keyed
/// by its public key (not secret). Shown by the App's device list; `vibeterm devices` prints it.
struct DeviceNames {
    let paths: Paths
    var file: String { paths.state + "/devices.json" }
    struct Entry: Codable { var name: String?; var pairedAt: String }
    func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return [:] }
        return (try? decoder().decode([String: Entry].self, from: data)) ?? [:]
    }
    func record(key: String, name: String?) {
        var all = load()
        all[key] = Entry(name: name, pairedAt: now())
        if let data = try? encoder().encode(all) { try? atomicWrite(data, to: file) }
    }
    func forget(keys: Set<String>) {
        var all = load()
        guard !keys.isDisjoint(with: all.keys) else { return }
        for key in keys { all.removeValue(forKey: key) }
        if let data = try? encoder().encode(all) { try? atomicWrite(data, to: file) }
    }
}

public struct PairedDevice: Sendable, Identifiable {
    public var id: String { fingerprint }
    /// The `vibeterm:<label>` of its line ("iphone" for every phone paired by QR code).
    public let label: String
    /// `SHA256:…` of the public key, as ssh-keygen -l prints it.
    public let fingerprint: String
    public let name: String?
    public let pairedAt: Date?
    /// The key only logs in from Tailscale addresses (`from=`, keys paired by QR code).
    public let tailnetOnly: Bool
}

func sshFingerprint(keyBase64: String) -> String? {
    guard let blob = Data(base64Encoded: keyBase64) else { return nil }
    return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
}

extension HostService {
    /// The phone's tailnet name from the SSH client address (`tailscale whois`), nil when unknown.
    func tailnetDeviceName() -> String? {
        guard let connection = ProcessInfo.processInfo.environment["SSH_CONNECTION"],
              let ip = connection.split(separator: " ").first.map(String.init),
              let ts = tailscaleExecutable(),
              let r = try? command(ts, ["whois", "--json", ip], timeout: 3), r.code == 0,
              let data = r.out.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let node = obj["Node"] as? [String: Any] else { return nil }
        let hostinfo = node["Hostinfo"] as? [String: Any]
        let candidates = [hostinfo?["Hostname"] as? String, node["ComputedName"] as? String,
                          (node["Name"] as? String)?.split(separator: ".").first.map(String.init)]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.count <= 64 }
    }

    func pairedDevices() -> [PairedDevice] {
        let text = (try? String(contentsOfFile: paths.authorizedKeys, encoding: .utf8)) ?? ""
        let names = DeviceNames(paths: paths).load()
        let iso = ISO8601DateFormatter()
        return text.split(separator: "\n").compactMap { raw -> PairedDevice? in
            guard let line = AuthorizedKeyLine.parse(String(raw)), let label = line.vibetermLabel, label != "pairing",
                  line.forcedGate == "ssh-gate", let fingerprint = sshFingerprint(keyBase64: line.key) else { return nil }
            let entry = names[line.key]
            return PairedDevice(label: label, fingerprint: fingerprint, name: entry?.name,
                                pairedAt: entry.flatMap { iso.date(from: $0.pairedAt) }, tailnetOnly: line.hasFrom)
        }
    }

    /// Removes the one key with this fingerprint (our lines only); other phones stay paired.
    func deauthorize(fingerprint: String) throws {
        guard fingerprint.hasPrefix("SHA256:") else { throw HostError("bad_request", "指纹格式错误（应为 SHA256:…）") }
        var removed: Set<String> = []
        try withKeysLock {
            let file = URL(fileURLWithPath: paths.authorizedKeys).resolvingSymlinksInPath().path
            let old: Data
            do { old = try Data(contentsOf: URL(fileURLWithPath: file)) } catch {
                // Missing file: nothing is paired. Anything else (permissions, I/O) is not "no such device".
                if !FileManager.default.fileExists(atPath: file) { throw HostError("not_found", "没有这台设备") }
                throw HostError("permission_denied", "无法读取 \(file)：\(error.localizedDescription)", "host", detail: file)
            }
            let lines = old.split(separator: 10, omittingEmptySubsequences: false)
            let kept = lines.filter { bytes in
                guard let parsed = AuthorizedKeyLine.parse(String(decoding: bytes, as: UTF8.self)), parsed.vibetermLabel != nil,
                      sshFingerprint(keyBase64: parsed.key) == fingerprint else { return true }
                removed.insert(parsed.key)
                return false
            }
            guard !removed.isEmpty else { throw HostError("not_found", "没有这台设备") }
            var new = Data()
            for (index, line) in kept.enumerated() {
                if index > 0 { new.append(10) }
                new.append(contentsOf: line)
            }
            let dir = paths.home + "/.local/share/vibeterm/backup"
            try makeDir(dir)
            try atomicWrite(old, to: dir + "/authorized_keys-" + String(Int(Date().timeIntervalSince1970)) + "-" + uuid())
            try atomicWrite(new, to: file)
            _ = chmod(file, 0o600)
        }
        DeviceNames(paths: paths).forget(keys: removed)
    }
}

// MARK: the App's view of the helper

public struct SessionSummary: Sendable, Identifiable {
    public init(id: String, number: Int, agent: String, title: String, state: String, cwd: String, activity: String? = nil) {
        self.id = id; self.number = number; self.agent = agent; self.title = title; self.state = state; self.cwd = cwd; self.activity = activity
    }
    public let id: String
    public let number: Int
    public let agent: String
    public let title: String
    public let state: String
    public let cwd: String
    /// working | waiting | done, as its hooks last said.
    public var activity: String? = nil
}

public struct ServerSummary: Sendable {
    public let running: Bool
    /// "running", "stopped", "failed", "timed_out".
    public let status: String
    public let tmuxVersion: String?
    public let startedByApp: Bool
    public let socketMissing: Bool
    public var knownStopped: Bool { !running && status == "stopped" }
    public func canStop(sessions: [SessionSummary]?) -> Bool {
        running && status == "running" && sessions?.contains(where: { $0.state == "running" }) == false
    }
    public init(running: Bool, status: String, tmuxVersion: String?, startedByApp: Bool, socketMissing: Bool = false) {
        self.running = running; self.status = status; self.tmuxVersion = tmuxVersion; self.startedByApp = startedByApp
        self.socketMissing = socketMissing
    }
}

/// Everything Kitestring for Mac does with the helper, in-process. Reads `HOME` and
/// `VIBETERM_STATE_DIR` from the environment like the command line does.
public enum KiteHelper {
    public static var version: String { helperVersion }

    public static func installer() -> Installer { Installer() }

    /// The probe carries the PID. Confirm its process identity before attributing the launcher.
    public static func server() -> ServerSummary {
        let host = HostService()
        let probe = host.probeServer()
        let byApp = probe.pid.flatMap { ServerOriginRecord.verified(state: host.paths.state, pid: $0) }?.launcher == "app"
        return ServerSummary(running: probe.running, status: probe.status, tmuxVersion: probe.version, startedByApp: byApp, socketMissing: probe.error?.code == "server_unreachable")
    }

    /// Starts the session service from this process: the App is then the responsible process of
    /// tmux and every session (keychain and folder access as the App, DECISIONS 5.11).
    /// `automatic`: not asked for by anyone just now; false when the owner stopped the service.
    @discardableResult public static func startServer(automatic: Bool = false, asked: Date? = nil) throws -> Bool {
        HostLauncher.isApp = true
        return try HostService().serverStart(automatic: automatic, asked: asked)
    }
    public static func stopServer() throws { try HostService().stopServer() }

    public static func sessions() throws -> [SessionSummary] {
        try parsedSessions(HostService().execute("list", params: [:], requestId: nil))
    }
    static func parsedSessions(_ result: [String: Any]) throws -> [SessionSummary] {
        guard (result["server"] as? [String: Any])?["running"] as? Bool == true,
              let rows = result["sessions"] as? [[String: Any]] else {
            throw HostError("server_unreachable", "未能确认会话列表", "host")
        }
        return try rows.map { row in
            guard let id = row["id"] as? String, !id.isEmpty, let number = row["number"] as? Int,
                  let state = row["state"] as? String, ["running", "exited", "gone"].contains(state) else {
                throw HostError("server_unreachable", "未能确认会话状态", "host")
            }
            return SessionSummary(id: id, number: number, agent: row["agent"] as? String ?? "?", title: row["title"] as? String ?? "",
                                  state: state, cwd: row["cwd"] as? String ?? "", activity: row["activity"] as? String)
        }
    }
    /// `vibeterm show <n>`: a Terminal window attached to the session.
    public static func show(sessionID: String) throws {
        let host = HostService()
        let s = try host.resolve(sessionID)
        guard host.tmux.livePane(s, try host.tmux.panes()) != nil else { throw HostError("session_gone", "会话 \(display(s.number)) 已消失") }
        _ = try host.showInTerminal(s)
    }

    public static func devices() -> [PairedDevice] { HostService().pairedDevices() }
    /// Claude Code / Codex visible to the user's login (or interactive) shell, as hello reports.
    public static func agents() -> (claude: Bool, codex: Bool) {
        let all = agentAvailabilityAll()
        return (all["claude"]?.found == true, all["codex"]?.found == true)
    }
    /// Removes the device's key from authorized_keys. Takes effect at the device's next connection:
    /// sshd checks keys only when a connection is made, and which sshd child belongs to which key is
    /// not visible to the user's processes, so a connection that is open now stays open until it
    /// ends (D1 应修 8; the App says so).
    public static func revoke(fingerprint: String) throws { try HostService().deauthorize(fingerprint: fingerprint) }
    /// The pairing link scheme (DB6): see PairScheme.
    public static func setPairScheme(_ scheme: String) throws { try PairScheme.set(scheme) }

    /// `vibeterm doctor`, one line per check, as the terminal prints it (copyable text), with the
    /// SSH host key fingerprints the iPhone asks the user to compare. `language`: the messages'
    /// wording (the App passes `HostLanguage.app`; ids, statuses and values stay as they are).
    public static func diagnostics(port: Int = 22, language: HostLanguage = .current) -> String {
        HostService().doctor(port: port, hostKeys: true, language: language).map { "[\($0["status"] ?? "info")] \($0["id"] ?? "?"): \($0["message"] ?? "")" }
            .joined(separator: "\n")
    }
    /// Where the phone's voice input on this Mac is recognised (the helper's dictation.json, as
    /// `vibeterm dictation` shows it): nil when dictation is off. The App's 本机听写 (DECISIONS 5.19)
    /// points it at its own service and clears it again.
    public static var dictationEndpoint: String? { Dictation.configured(HostService().paths) }
    /// This Mac's own service, as `vibeterm dictation local` sets it.
    public static var localDictationBase: String { Dictation.localBase }
    /// A malformed or inaccessible setting is not proof that local
    /// recognition is disconnected. A different service is left alone.
    public static var localDictationDisconnected: Bool {
        let paths = HostService().paths
        if let endpoint = Dictation.configured(paths) { return endpoint != Dictation.localBase }
        var entry = stat()
        return lstat(Dictation.endpointFile(paths), &entry) != 0 && errno == ENOENT
    }
    public static func useLocalDictation() throws {
        let host = HostService()
        try host.saveDictationEndpoint(Dictation.localBase, to: Dictation.endpointFile(host.paths))
    }
    public static func turnOffDictation() throws { try HostService().clearDictationEndpoint() }
    public static var inboxPath: String { Inbox.root(HostService().paths) }
    public static var feedbackPath: String { FeedbackStore.root(HostService().paths) }
    public static var feedbackCount: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: feedbackPath)) ?? []).filter { $0.hasSuffix(".json") }.count
    }

    /// The keychain as the session service sees it (M1's open item: requests while locked). Runs
    /// read-only checks inside the running server (tmux run-shell), so they execute in exactly
    /// the security session the agents get: `security show-keychain-info` on the login keychain
    /// and, when installed, `claude auth status` (logged in or not, never the credentials).
    public static func keychainProbe(includeAgent: Bool = true) -> (keychainOK: Bool?, claudeLoggedIn: Bool?) {
        let host = HostService()
        guard host.serverRunning() else { return (nil, nil) }
        let keychain = host.paths.home + "/Library/Keychains/login.keychain-db"
        let script = "/usr/bin/security show-keychain-info " + shellQuoted(keychain) + " >/dev/null 2>&1; echo vt-keychain:$?"
        var ok: Bool? = nil
        if let r = try? host.tmux.run(["run-shell", "-c", host.paths.home, script], timeout: 10), r.code == 0,
           let line = r.out.split(separator: "\n").first(where: { $0.hasPrefix("vt-keychain:") }) {
            ok = line == "vt-keychain:0"
        }
        guard includeAgent else { return (ok, nil) }
        let cli = host.probeAgentAuth("claude")
        if let gui = ToolBoard(home: host.paths.home).agentSample().confirmed("claude"), gui != cli {
            return (ok, nil)
        }
        return (ok, cli)
    }
}
