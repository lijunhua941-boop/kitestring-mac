import CoreServices
import Security
import Darwin
import Foundation

/// Remote windows (docs/DESKTOP.md §3): `vibe-host desktop` behind ssh-gate. sshd's processes
/// cannot hold the Screen Recording and Accessibility grants, so the helper never captures or
/// injects anything: it connects to the Unix socket that Kitestring for Mac's DesktopService
/// listens on (`<state>/desktop/desktop.sock`, the directory 0700, the socket 0600) and copies
/// bytes both ways. It never reads the stream. No service there: one protocol-v1 `error` frame,
/// exit 0 — `desktop_not_running` when the App turned the service on (its marker
/// `<state>/desktop/enabled`, or a socket file left behind), else `desktop_unavailable` (§4.2).
///
/// Build 95 feedback: with the marker there (a person turned the feature on at the Mac) but
/// nothing answering, the helper first opens Kitestring for Mac once in the background and waits
/// up to 5 s for its socket (`DesktopWake`). Without the marker it never opens anything.
enum DesktopRelay {
    static func socketPath(_ paths: Paths) -> String { paths.state + "/desktop/desktop.sock" }
    static func markerPath(_ paths: Paths) -> String { paths.state + "/desktop/enabled" }

    static func run(_ paths: Paths) -> Int32 {
        // 0.21.3 (`desktop_pty`, docs/DESKTOP.md §4.6): a phone that asks for a terminal gets sshd's
        // interactive treatment of the connection (TCP_NODELAY, the low-delay IPQoS): without one,
        // OpenSSH's no-pty exec is bulk, and small frames (acks' answers, the cursor, a small delta)
        // wait for Nagle behind the phone's delayed ACK (131–317 ms round trips on a LAN, build 98).
        // The terminal carries the binary stream: raw before the first byte goes either way.
        makeRaw(STDIN_FILENO)
        let env = ProcessInfo.processInfo.environment
        let installer = Installer(home: paths.home)
        let wake = DesktopWake(state: paths.state, appBundle: { DesktopWake.locatedApp(installer, environment: env) },
                               opener: DesktopWake.systemOpener(env), wait: DesktopWake.wait(env))
        let attempt = wake.attempt()
        guard let fd = attempt.fd else {
            let path = socketPath(paths)
            // The stream's first message says why, then the stream ends (§3).
            let failedFile = DesktopGate.listenFailedPath(state: paths.state)
            let listenFailed = attempt.reason == nil && DesktopWake.isMarker(failedFile)
            // A reason means the marker was there when the gate looked (Astra r1: the App the gate
            // opened may have removed it meanwhile because it could not listen): still "not running".
            let enabled = attempt.reason != nil || FileManager.default.fileExists(atPath: markerPath(paths))
                || FileManager.default.fileExists(atPath: path) || listenFailed
            let code = enabled ? "desktop_not_running" : "desktop_unavailable"
            let message = code == "desktop_unavailable"
                ? "Remote desktop is not enabled on this Mac (Kitestring for Mac is not serving it)."
                : "Kitestring for Mac is not running its remote desktop service."
            var frame: [String: Any] = ["t": "error", "code": code, "message": message]
            // Build 109: why, when the gate knows (add-only; a phone without it shows the general text).
            if code == "desktop_not_running", let reason = attempt.reason ?? (listenFailed ? DesktopWake.Reason.listenerFailed : nil) {
                frame["reason"] = reason.rawValue
            }
            writeFrame(control: frame)
            return 0
        }
        // Round 3 (R3-B): this process carries only the remote picture and its input (the phone's
        // desktop link is an SSH connection of its own); it runs below the terminal's relays and
        // tmux (nice 5; no I/O throttle: it only moves socket bytes), so a busy Mac schedules the
        // terminal first.
        _ = setpriority(PRIO_PROCESS, 0, desktopNice)
        return SessionPorts.relay(fd)
    }
    static let desktopNice: Int32 = 5

    /// A terminal on `fd` (sshd's pty when the phone asked for one) made 8-bit clean: no echo, no
    /// line editing, no signals, no flow control, no output processing (cfmakeraw). The phone asks
    /// for these modes in its pty request already; this is belt and braces (a client that did not).
    /// Not a terminal (the usual pipe): nothing to do. True when it is raw now.
    @discardableResult
    static func makeRaw(_ fd: Int32) -> Bool {
        guard isatty(fd) == 1 else { return false }
        var t = termios()
        guard tcgetattr(fd, &t) == 0 else { return false }
        cfmakeraw(&t)
        // Reads return as soon as one byte is there (VMIN 1, VTIME 0).
        withUnsafeMutableBytes(of: &t.c_cc) { cc in cc[Int(VMIN)] = 1; cc[Int(VTIME)] = 0 }
        return tcsetattr(fd, TCSANOW, &t) == 0
    }

    /// A connected stream socket, or nil (absent, refused, a path too long for sun_path, or a
    /// listener that runs as another user).
    static func connect(_ path: String) -> Int32? {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(fd); return nil }
        // Only a service of this same user (the directory is 0700 already; this is belt and braces).
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return nil }
        return fd
    }

    /// One protocol-v1 frame on stdout: type 0x01 (JSON control), 4-byte big-endian length, payload.
    static func writeFrame(control: [String: Any]) {
        guard let payload = try? JSONSerialization.data(withJSONObject: control, options: [.sortedKeys]) else { return }
        var frame = Data([0x01])
        let n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: n) { frame.append(contentsOf: $0) }
        frame.append(payload)
        FileHandle.standardOutput.write(frame)
    }
}

/// For the test executable: the socket the gate command connects to, under a given state directory.
public enum DesktopGate {
    public static func socketPath(state: String) -> String { state + "/desktop/desktop.sock" }
    /// Written by Kitestring for Mac while 「允许远程查看与操作」 is on (DesktopHosting).
    public static func markerPath(state: String) -> String { state + "/desktop/enabled" }
    /// Build 109: written by Kitestring for Mac when the setting is on but its listener could not
    /// start (DesktopHosting.enable); removed once it listens or the setting goes off.
    public static func listenFailedPath(state: String) -> String { state + "/desktop/listen_failed" }
}

/// The gate's way to the DesktopService socket (docs/DESKTOP.md §4.2, §6). Connects; when nothing
/// answers and — only then — the marker says a person turned the feature on at this Mac, opens
/// Kitestring for Mac once in the background and polls the socket until `wait` has passed since
/// the start. The App is the one that installed or adopted this helper: its own record
/// `~/.local/share/vibeterm/.app-bundle.json` (`Installer.appRecord`, the same record `app_update`
/// uses), accepted only when the record and the bundle are safe to trust (`recordedApp`). The
/// opener is injected: tests never open a real App.
public struct DesktopWake {
    /// Passed to the App the helper opens: a quiet launch (no setup window, no location alert).
    public static let launchArgument = "--kite-desktop-wake"
    /// The longest the gate waits for the App's socket after opening it.
    public static let maxWait: TimeInterval = 5

    public let socketPath: String
    public let markerPath: String
    /// The App bundle to open, or nil (none recorded, or not safe to open).
    public var appBundle: () -> String?
    /// Opens the bundle in the background; true when the open request succeeded.
    public var opener: (String) -> Bool
    public var wait: TimeInterval
    public var poll: TimeInterval

    public init(state: String, appBundle: @escaping () -> String?, opener: @escaping (String) -> Bool,
                wait: TimeInterval = DesktopWake.maxWait, poll: TimeInterval = 0.1) {
        socketPath = DesktopGate.socketPath(state: state)
        markerPath = DesktopGate.markerPath(state: state)
        self.appBundle = appBundle; self.opener = opener
        self.wait = min(max(wait, 0), Self.maxWait); self.poll = max(poll, 0.01)
    }

    /// Build 109: why the App's socket did not answer after the marker said it should (the
    /// `reason` of `desktop_not_running`, shared with the phone; add-only).
    public enum Reason: String {
        /// No Kitestring for Mac found to open (no usable record, none in the Applications folders).
        case noAppRecord = "no_app_record"
        /// `open` refused.
        case openFailed = "open_failed"
        /// Opened, but its socket did not answer in time.
        case appTimeout = "app_timeout"
        /// The App reported that its listener could not start.
        case listenerFailed = "listener_failed"
    }

    /// The connected socket (nil: nothing answers), and whether the App was opened for it.
    public func connect() -> (fd: Int32?, opened: Bool) {
        let r = attempt()
        return (r.fd, r.opened)
    }

    /// `connect`, with the reason when the marker was there and still nothing answers.
    public func attempt() -> (fd: Int32?, opened: Bool, reason: Reason?) {
        if let fd = DesktopRelay.connect(socketPath) { return (fd, false, nil) }
        // Off on this Mac (no marker): never open anything; the phone hears "off" (§6).
        guard Self.isMarker(markerPath) else { return (nil, false, nil) }
        let start = Date()
        guard let bundle = appBundle() else { return (nil, false, .noAppRecord) }
        guard opener(bundle) else { return (nil, false, .openFailed) }
        let deadline = start.addingTimeInterval(wait)
        while true {
            if let fd = DesktopRelay.connect(socketPath) { return (fd, true, nil) }
            // Astra r1: the App could not listen (it took its marker back and said so): no need to wait.
            if !Self.isMarker(markerPath) && Self.isMarker(listenFailedPath) { return (nil, true, .listenerFailed) }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return (nil, true, Self.isMarker(listenFailedPath) ? .listenerFailed : .appTimeout) }
            usleep(useconds_t(min(poll, left) * 1_000_000))
        }
    }
    var listenFailedPath: String { (markerPath as NSString).deletingLastPathComponent + "/listen_failed" }

    /// The marker DesktopHosting writes: a regular file of this user (not a link to elsewhere).
    static func isMarker(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid()
    }

    /// The recorded Kitestring for Mac bundle, when it is safe to open: the record is a regular
    /// file of this user that nobody else can write; the bundle is a real directory (no symlink),
    /// owned by this user (or root, an administrator's install in /Applications), writable by
    /// nobody else, never on a disk image or a translocated copy, with the recorded executable and
    /// bundle ID (`AppRecord.bundleAtPath`). Anything else: nil, and the gate opens nothing.
    public static func recordedApp(_ installer: Installer) -> String? {
        guard trusted(installer.appRecordPath, type: S_IFREG, rootAllowed: false),
              let record = installer.appRecord, record.bundleAtPath else { return nil }
        let path = record.path
        guard path.hasPrefix("/"), path.hasSuffix(".app"), !path.hasPrefix("/Volumes/"), !path.contains("/AppTranslocation/"),
              trusted(path, type: S_IFDIR, rootAllowed: true) else { return nil }
        return path
    }

    /// Build 109 (M5b): the recorded App (`recordedApp`), else — the record is missing, stale (the
    /// App was moved or reinstalled elsewhere) or not safe — Kitestring for Mac by its bundle ID,
    /// as Launch Services knows it (like `app_update`). The bundle ID comes from a trusted record or
    /// from the App's login item marker (`.login-item-app`, same trust rule). Only a copy in
    /// /Applications or ~/Applications (that order) passes, with the same checks as the record: a
    /// real directory of this user or root that nobody else can write, never a disk image or a
    /// translocated copy, the bundle ID and executable in place. Never a build folder.
    ///
    /// Astra r1: a copy found this way is opened only when its code signature is valid, names the
    /// expected bundle ID and comes from the same Developer team as this helper's own signature
    /// (`signedLikeMe`). A helper without a team (unsigned, ad hoc: a command-line or development
    /// build) never uses this fallback, only the recorded path. Tests inject `verify`.
    public static func locatedApp(_ installer: Installer, environment: [String: String] = ProcessInfo.processInfo.environment,
                                  verify: (String, String) -> Bool = DesktopWake.signedLikeMe) -> String? {
        if let recorded = recordedApp(installer) { return recorded }
        var ids: [String] = []
        if trusted(installer.appRecordPath, type: S_IFREG, rootAllowed: false), let id = installer.appRecord?.bundleID { ids.append(id) }
        if trusted(installer.appLoginItemMarker, type: S_IFREG, rootAllowed: false),
           let text = try? String(contentsOfFile: installer.appLoginItemMarker, encoding: .utf8) {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("/"), path.hasSuffix(".app"), let id = AppRecord.of(bundle: path).bundleID, !ids.contains(id) { ids.append(id) }
        }
        for id in ids {
            let candidates = launchServicesApps(id, environment: environment)
            for folder in ["/Applications/", installer.home + "/Applications/"] {
                if let path = candidates.first(where: { $0.hasPrefix(folder) && acceptable($0, bundleID: id) && verify($0, id) }) { return path }
            }
        }
        return nil
    }

    /// The Team ID of this process's own signature; nil when it has none (unsigned or ad hoc).
    public static let ownTeam: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return teamID(staticCode)
    }()

    public static func teamID(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }

    /// The bundle at `path` carries a valid signature (resources are not re-hashed: only who signed
    /// it counts here) for `bundleID`, from an Apple-issued certificate of this helper's own team.
    public static func signedLikeMe(_ path: String, _ bundleID: String) -> Bool {
        guard let team = ownTeam, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              bundleID.range(of: #"^[A-Za-z0-9.\-]+$"#, options: .regularExpression) != nil else { return false }
        return signed(path, bundleID: bundleID, team: team)
    }

    public static func signed(_ path: String, bundleID: String, team: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        let text = "identifier \"\(bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return false }
        return teamID(code) == team
    }

    /// Every copy Launch Services has for the bundle ID; tests name one with VIBETERM_TEST_APP_URL
    /// ("-" = none), as `app_update`.
    static func launchServicesApps(_ id: String, environment: [String: String]) -> [String] {
        if let test = environment["VIBETERM_TEST_APP_URL"] { return test == "-" ? [] : [test] }
        let urls = LSCopyApplicationURLsForBundleIdentifier(id as CFString, nil)?.takeRetainedValue() as? [URL]
        return (urls ?? []).map { $0.standardizedFileURL.path }
    }

    static func acceptable(_ path: String, bundleID: String) -> Bool {
        guard path.hasPrefix("/"), path.hasSuffix(".app"), !path.hasPrefix("/Volumes/"), !path.contains("/AppTranslocation/"),
              trusted(path, type: S_IFDIR, rootAllowed: true) else { return false }
        let record = AppRecord.of(bundle: path)
        return record.bundleID == bundleID && record.bundleAtPath
    }

    static func trusted(_ path: String, type: mode_t, rootAllowed: Bool) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == type else { return false }
        guard st.st_uid == getuid() || (rootAllowed && st.st_uid == 0) else { return false }
        return st.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    /// `/usr/bin/open -g <bundle> --args --kite-desktop-wake`: in the background, not activated.
    /// Tests name another executable with VIBETERM_TEST_OPEN_BIN (as `app_update`).
    public static func systemOpener(_ environment: [String: String]) -> (String) -> Bool {
        let open = environment["VIBETERM_TEST_OPEN_BIN"] ?? "/usr/bin/open"
        return { bundle in
            let result = try? command(open, ["-g", bundle, "--args", launchArgument], timeout: maxWait - 1)
            return result?.code == 0
        }
    }

    /// The wait: `maxWait`, or shorter for tests (VIBETERM_TEST_DESKTOP_WAIT_MS, 1…5000).
    public static func wait(_ environment: [String: String]) -> TimeInterval {
        guard let ms = environment["VIBETERM_TEST_DESKTOP_WAIT_MS"].flatMap(Int.init), ms > 0, ms <= 5000 else { return maxWait }
        return TimeInterval(ms) / 1000
    }
}
