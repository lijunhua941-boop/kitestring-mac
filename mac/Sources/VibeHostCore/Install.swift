import Darwin
import Foundation

/// `vibe-host install` / `vibe-host uninstall` (helper 0.11.0, C2; 0.11.1: install-in-progress
/// marker, byte-identical files count as ours, an unanswering helper is "unknown"/"broken" and
/// repairable instead of foreign, versioned bundled tmux, install lock): what scripts/install.sh and
/// scripts/uninstall.sh did, in Swift, so Kitestring for Mac can install from its own bundle on a
/// Mac without python3 or the command line tools. The installed layout is the 0.10.x one, byte
/// for byte (paths, tmux.conf, hooks JSON, zsh files, marker): phones paired with an older
/// install keep working, because their forced command names ~/.local/share/vibeterm/bin/vibe-host.
/// The System Events login item of the command-line install stays in the shell scripts (the App
/// uses SMAppService instead).

public let installMarkerText = "VibeTerm install v1"
/// Written before the first file of an install and removed after the marker: a half-done install
/// (interrupted, a disk error) is then recognised as ours and repaired instead of refused.
public let installInProgressText = "VibeTerm install in progress v1"

/// The managed tmux.conf (v3). Kept identical to what scripts/install.sh wrote up to 0.10.12.
public let managedTmuxConfig = #"""
# VibeTerm managed tmux config v3
# Config version marker: the helper reads it (tmuxConfigMarkerLine in mac/Sources/VibeHostCore/State.swift).
set -g @vibeterm-config 3
set -g default-terminal "tmux-256color"
# A fixed array entry makes reloading/upgrading idempotent while preserving tmux's defaults.
set -s terminal-features[100] "xterm-256color:RGB"
set -g history-limit 50000
set -g remain-on-exit on
set -g exit-empty off
# Smallest attached client: with the phone attached, a Mac window (vibeterm show / attach) never
# takes the size back — "latest" switched sizes on a mere focus change of the Mac window, and
# every switch made the agent redraw mid-typing (jumping cursor, blank rows, ghost lines).
set -g window-size smallest
set -g mouse on
set -g status off
set -g escape-time 10
set -g focus-events on
set -g set-clipboard off
set -g allow-passthrough off
set -g allow-rename off
set -g set-titles off
unbind C-b
set -g prefix C-]
bind C-] send-prefix
bind d detach-client
# One pane per session: the phone's history scroll and live key address the session's pane.
unbind '"'
unbind %
# One line per wheel step in copy-mode (tmux default: 5), so a phone drag moves the scrollback
# with the finger; the phone sends one wheel event per line. No select-pane: a wheel step never
# moves the input focus. Entering copy-mode scrolls its first line too (tmux's default binding
# only enters), so every step is one line both ways. Only the active pane scrolls: the pane the
# keys go to is the only one the phone can leave in copy-mode, and its live key reaches it.
bind -T root WheelUpPane if -F "#{pane_active}" { if -F "#{||:#{alternate_on},#{||:#{pane_in_mode},#{mouse_any_flag}}}" { send-keys -M } { copy-mode -e ; send-keys -X scroll-up } }
bind -T root WheelDownPane if -F "#{pane_active}" { send-keys -M }
bind -T copy-mode WheelUpPane send-keys -X scroll-up
bind -T copy-mode WheelDownPane send-keys -X scroll-down
bind -T copy-mode-vi WheelUpPane send-keys -X scroll-up
bind -T copy-mode-vi WheelDownPane send-keys -X scroll-down
# No paste guessing: fast input followed by a key would bypass key bindings and reach the program
# raw (the live key below included). The phone strips control characters from pastes itself.
set -g assume-paste-time 0
# The phone's "back to live" key: leaves copy-mode exactly, whatever the scroll position. Unbound
# outside copy-mode, so tmux drops it there and it never reaches the program.
set -s user-keys[0] "\e[57300~"
bind -T copy-mode User0 send-keys -X cancel
bind -T copy-mode-vi User0 send-keys -X cancel

"""#

/// Python's shlex.quote, which the 0.10.x installer used for the hooks file: kept so the file
/// stays byte-identical (and HookConfiguration accepts both apostrophe spellings anyway).
public func pythonShellQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    if s.range(of: #"\A[A-Za-z0-9_@%+=:,./-]+\z"#, options: .regularExpression) != nil { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
}

/// A JSON string as Python's json.dumps(ensure_ascii=False) writes it.
func pythonJSONString(_ s: String) -> String {
    var out = "\""
    for scalar in s.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case "\u{08}": out += "\\b"
        case "\u{0C}": out += "\\f"
        default:
            if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
        }
    }
    return out + "\""
}

/// The Claude hooks file: preserve the Python generator's escaping and layout.
/// Both failed API turns and user interruptions end the "working" indication.
public func claudeHooksJSON(helper: String) -> String {
    let events: [(String, String?)] = [
        ("SessionStart", "^(startup|resume|clear|fork)$"), ("UserPromptSubmit", nil), ("PermissionRequest", nil),
        ("PostToolUse", nil), ("Notification", "^(permission_prompt|elicitation_dialog|elicitation_url_dialog|idle_prompt)$"),
        ("Stop", nil), ("StopFailure", nil), ("Interrupt", nil),
    ]
    var out = "{\n  \"hooks\": {\n"
    for (index, (event, matcher)) in events.enumerated() {
        let command = pythonShellQuote(helper) + " notify --agent claude --event " + event
        out += "    \(pythonJSONString(event)): [\n      {\n        \"hooks\": [\n          {\n"
        out += "            \"type\": \"command\",\n            \"command\": \(pythonJSONString(command))\n          }\n        ]"
        if let matcher { out += ",\n        \"matcher\": \(pythonJSONString(matcher))" }
        out += "\n      }\n    ]" + (index == events.count - 1 ? "\n" : ",\n")
    }
    return out + "  }\n}\n"
}

/// What an install copies from: the App bundle (Kitestring for Mac) or a directory laid out the
/// same way without the bundle wrapper (scripts/install.sh stages one from the repository).
public struct InstallSource: Sendable {
    public enum Kind: String, Sendable { case bundle, directory }
    public let kind: Kind
    public let root: String
    public let helper: String
    /// nil: no bundled tmux (command-line install from the repository; tmux comes from PATH).
    public let tmux: String?
    public let startCommand: String
    public let zshDir: String
    public static let zshFiles = [".zshenv", ".zprofile", ".zshrc", ".zlogin"]

    /// <App>/Contents/Helpers/{vibe-host,tmux}, <App>/Contents/Resources/helper/{vibeterm-start.command,zsh/}.
    public static func bundle(_ app: String) throws -> InstallSource {
        let app = URL(fileURLWithPath: app).standardizedFileURL.path
        let source = InstallSource(kind: .bundle, root: app, helper: app + "/Contents/Helpers/vibe-host",
                                   tmux: app + "/Contents/Helpers/tmux",
                                   startCommand: app + "/Contents/Resources/helper/vibeterm-start.command",
                                   zshDir: app + "/Contents/Resources/helper/zsh")
        try source.validate()
        return source
    }
    /// <dir>/vibe-host, optional <dir>/tmux, <dir>/vibeterm-start.command, <dir>/zsh/.
    public static func directory(_ dir: String) throws -> InstallSource {
        let dir = URL(fileURLWithPath: dir).standardizedFileURL.path
        let tmux = dir + "/tmux"
        let source = InstallSource(kind: .directory, root: dir, helper: dir + "/vibe-host",
                                   tmux: access(tmux, X_OK) == 0 ? tmux : nil,
                                   startCommand: dir + "/vibeterm-start.command", zshDir: dir + "/zsh")
        try source.validate()
        return source
    }
    func validate() throws {
        func regular(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        var missing = [helper, startCommand] + Self.zshFiles.map { zshDir + "/" + $0 }
        if let tmux { missing.append(tmux) }
        missing = missing.filter { !regular($0) }
        guard missing.isEmpty else { throw HostError("install_source", "安装来源不完整，缺少：\(missing.joined(separator: "、"))", "host", detail: missing.joined(separator: ", ")) }
        guard access(helper, X_OK) == 0 else { throw HostError("install_source", "安装来源里的 vibe-host 不可执行", "host", detail: helper) }
    }
    /// The bundled helper's version (`vibe-host version`), nil when it does not answer.
    public var helperVersion: String? { Installer.version(of: helper) }
}

/// One thing an install did (the CLI prints them; the App shows them localized).
public enum InstallStep: Equatable, Sendable {
    case removedLaunchAgent
    case helper(changed: Bool)
    case tmux(changed: Bool)
    case config(changed: Bool)
    case hooks, startCommand, zsh, link, marker
    case reloadedServer(ok: Bool)
    case sizeSync(ok: Bool)
    case postInstallHook(path: String, ok: Bool)
}

/// Something an install or uninstall wants the user to know, worded by the caller (the command
/// line in its language, the App from its string catalog).
public enum InstallNotice: Equatable, Sendable {
    /// The running session service did not re-read the configuration.
    case reloadFailed
    /// Phone window sizing (size-sync --install) is not back on.
    case sizeSyncFailed
    /// A post-install hook exited non-zero (its file name).
    case hookFailed(name: String)
    /// Some clients already attached have no phone size registration (an iPhone that connected
    /// through an older helper and never disconnected cannot be told apart): `size-sync --install`
    /// reports it by `code` (0.13.0) so each caller words it in its own language.
    case sizeClientsUnregistered
    /// A line another program printed (a hook's stderr, other size-sync output), passed on as is.
    case output(String)
    /// Uninstall: files that could not be removed; the marker stays so a retry is possible.
    case filesRemaining([String])
    /// Uninstall: the phones' keys could not be removed.
    case keysNotRemoved
}

extension InstallNotice {
    /// Set to `code` for `size-sync --install` run by the installer: its advice is printed as
    /// `notice:<code>` instead of words.
    static let formatVariable = "VIBETERM_NOTICE_FORMAT"
    static let sizeClientsUnregisteredCode = "notice:size_clients_unregistered"
    /// A line of the installer's own `size-sync --install`.
    init(line: String) {
        self = line.trimmingCharacters(in: .whitespaces) == Self.sizeClientsUnregisteredCode ? .sizeClientsUnregistered : .output(line)
    }
}

public struct InstallReport: Sendable {
    public var upgraded = false
    public var previousVersion: String?
    public var installedVersion: String?
    public var steps: [InstallStep] = []
    public var notices: [InstallNotice] = []
    /// The notices as the command line prints them (HostLanguage.current).
    public var warnings: [String] { notices.map { HostText.notice($0, .current) } }
    public var helperPath = ""
}

/// What is installed for one HOME, read without changing anything.
public struct InstallStatus: Sendable {
    /// none: nothing installed. managed: ours (marker), the helper answered or is merely slow
    /// (`versionUnknown`). incomplete: an install that did not finish (in-progress marker, or our
    /// files without the marker) — repair by installing again. broken: the marker is there but the
    /// helper is missing or does not run — repair by installing again. foreign: a file that is not
    /// ours is in the way; nothing is touched.
    public enum State: String, Sendable { case none, managed, incomplete, broken, foreign }
    public var state: State
    /// The installed helper's version (managed installs only).
    public var version: String?
    /// managed: the helper did not answer `version` in time (busy Mac); its version is unknown,
    /// it is not refused. The App offers "Repair" and does not auto-update.
    public var versionUnknown = false
    public var hasBundledTmux: Bool
    /// The App may take this install over as it is: marker present and the helper answers.
    public var adoptable: Bool { state == .managed && version != nil }
    /// Installing again fixes it (half-done install, missing or broken helper, unknown version).
    public var repairable: Bool { state == .incomplete || state == .broken || (state == .managed && versionUnknown) }
    /// Why the install is not ours (.foreign) or not working (.broken, .incomplete), as the command
    /// line words it.
    public var problem: String?
    /// The machine-readable reason: foreign_file (with `problemPath`), install_incomplete,
    /// helper_missing, helper_broken, helper_unresponsive, uninstall_incomplete.
    public var problemCode: String?
    public var problemPath: String?
    public init(state: State, version: String?, hasBundledTmux: Bool, problem: String? = nil,
                problemCode: String? = nil, problemPath: String? = nil, versionUnknown: Bool = false) {
        self.state = state; self.version = version; self.hasBundledTmux = hasBundledTmux; self.problem = problem
        self.problemCode = problemCode; self.problemPath = problemPath; self.versionUnknown = versionUnknown
    }
}

/// The answer of `<helper> version`, cached per file (device, inode, size, mtime): the App asks
/// at every refresh, the helper only runs again when the file changed (D1 应修 15).
public enum HelperVersionProbe: Equatable, Sendable {
    case version(String)
    /// No answer within the timeout.
    case timeout
    /// Not executable, a non-zero exit, or an answer that is not a version.
    case failed
}

public struct Installer {
    public var home: String
    /// --prefix-home: an isolated test home. Never contacts launchd or the real session server.
    public var testMode: Bool
    public var stateDir: String
    public var log: (String) -> Void
    public var warn: (String) -> Void

    public init(home: String? = nil, testMode: Bool = false, log: @escaping (String) -> Void = { _ in }, warn: @escaping (String) -> Void = { _ in }) {
        let env = ProcessInfo.processInfo.environment
        self.home = home ?? env["HOME"] ?? NSHomeDirectory()
        self.testMode = testMode
        self.stateDir = env["VIBETERM_STATE_DIR"] ?? self.home + "/.local/state/vibeterm"
        self.log = log; self.warn = warn
    }

    var share: String { home + "/.local/share/vibeterm" }
    public var helperPath: String { share + "/bin/vibe-host" }
    public var tmuxPath: String { share + "/bin/tmux" }
    var configPath: String { share + "/tmux.conf" }
    var markerPath: String { share + "/.installed-by-vibeterm" }
    /// Every completed install, even a same-version repair from Terminal,
    /// replaces the marker atomically. A receipt belongs to just one install.
    public struct InstallationStamp: Equatable, Sendable {
        private let device: dev_t, inode: ino_t, seconds: Int, nanoseconds: Int
        fileprivate init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
        }
    }
    public var installationStamp: InstallationStamp? {
        var info = stat()
        guard lstat(markerPath, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return InstallationStamp(info)
    }
    var inProgressPath: String { share + "/.install-in-progress" }
    // Kept in state, not share. A read-only share must not make a
    // partial removal look like a healthy, pairable installation.
    private var removingPath: String { stateDir + "/uninstall-in-progress" }
    var removing: Bool {
        var info = stat()
        return lstat(removingPath, &info) == 0 || errno != ENOENT
    }
    private var removalMarkerOK: Bool {
        isRegular(removingPath) && BriefStore.readFile(removingPath, limit: 32) == Data("uninstall-v1\n".utf8)
    }
    private func beginRemoving() throws {
        if !removing { try atomicWrite(Data("uninstall-v1\n".utf8), to: removingPath) }
        guard removalMarkerOK else { throw HostError("install_failed", "无法记录卸载进度", "host", detail: removingPath) }
    }
    private func endRemoving() throws {
        guard removing else { return }
        guard removalMarkerOK, unlink(removingPath) == 0 || errno == ENOENT else {
            throw HostError("install_failed", "无法清除卸载进度", "host", detail: removingPath)
        }
    }
    var interruptedRemoval: Bool { removing || ServiceStart.stoppedForRemoval(state: stateDir) }
    var linkPath: String { home + "/.local/bin/vibeterm" }
    var plistPath: String { home + "/Library/LaunchAgents/dev.vibeterm.tmux-server.plist" }
    var managedFiles: [String] { [share + "/claude-hooks.json", share + "/vibeterm-start.command", share + "/.login-item-installed"] }
    /// Written by Kitestring for Mac while its SMAppService login item is on (doctor reads it).
    public var appLoginItemMarker: String { share + "/.login-item-app" }

    // MARK: inspection

    static func version(of binary: String) -> String? {
        if case .version(let v) = versionProbe(of: binary) { return v }
        return nil
    }
    /// Set to false to measure the uncached cost (the refresh benchmark in the App's tests).
    nonisolated(unsafe) public static var versionCacheEnabled = true
    private struct FileKey: Equatable { let dev: Int32; let ino: UInt64; let size: Int64; let mtime: Int; let mtimeNS: Int }
    nonisolated(unsafe) private static var versionCache: [String: (key: FileKey, probe: HelperVersionProbe, at: Date)] = [:]
    private static let versionLock = NSLock()
    /// `<binary> version`, at most once per file content (a timeout is retried after a minute).
    public static func versionProbe(of binary: String, timeout: TimeInterval = 10) -> HelperVersionProbe {
        var info = stat()
        guard stat(binary, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(binary, X_OK) == 0 else { return .failed }
        let key = FileKey(dev: info.st_dev, ino: UInt64(info.st_ino), size: Int64(info.st_size),
                          mtime: info.st_mtimespec.tv_sec, mtimeNS: info.st_mtimespec.tv_nsec)
        if versionCacheEnabled {
            versionLock.lock()
            let cached = versionCache[binary]
            versionLock.unlock()
            if let cached, cached.key == key, cached.probe != .timeout || Date().timeIntervalSince(cached.at) < 60 { return cached.probe }
        }
        let probe: HelperVersionProbe
        if let r = try? command(binary, ["version"], timeout: timeout) {
            let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if r.code == commandTimeoutExitCode { probe = .timeout }
            else if r.code == 0, text.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil { probe = .version(text) }
            else { probe = .failed }
        } else { probe = .failed }
        versionLock.lock()
        versionCache[binary] = (key, probe, Date())
        versionLock.unlock()
        return probe
    }
    /// "0.10.12" < "0.11.0": numeric, component by component.
    public static func isOlder(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }
    func exists(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 }
    func isRegular(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG }
    func isSymlink(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK }
    /// `[ -f path ]`: a regular file, following a symlink (the scripts' checks did).
    func isFile(_ path: String) -> Bool { var info = stat(); return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG }
    var markerOK: Bool { isRegular(markerPath) && (try? String(contentsOfFile: markerPath, encoding: .utf8)) == installMarkerText + "\n" }
    var inProgressOK: Bool { isRegular(inProgressPath) && (try? String(contentsOfFile: inProgressPath, encoding: .utf8)) == installInProgressText + "\n" }
    /// Ours by a marker: finished (the install marker) or started (the in-progress marker).
    var ownedByMarker: Bool { markerOK || inProgressOK }
    /// The versioned bundled tmux files next to the helper (`bin/tmux-3.6b`).
    var versionedTmuxFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: share + "/bin")) ?? [])
            .filter { $0.hasPrefix("tmux-") && !$0.contains(".tmp-") }.sorted().map { share + "/bin/" + $0 }
    }
    /// `bin/tmux` as 0.11.1 writes it: a symlink to a sibling `tmux-<version>` regular file (or, as
    /// 0.11.0 wrote it, a regular file).
    func tmuxIsOursShape(_ path: String) -> Bool {
        if isRegular(path) { return true }
        guard isSymlink(path), let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path),
              !target.contains("/"), target.hasPrefix("tmux-") else { return false }
        return isRegular(share + "/bin/" + target)
    }
    func sameBytes(_ a: String, _ b: String?) -> Bool {
        guard let b, isFile(a), isFile(b) else { return false }
        // contentsEqual compares a symlink's target path, not the bytes behind it: resolve first.
        return FileManager.default.contentsEqual(atPath: Self.realPath(a), andPath: Self.realPath(b))
    }
    static let configHeader = #"^# VibeTerm managed tmux config v[123]$"#
    func configIsOurs(_ path: String) -> Bool {
        guard isFile(path), let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .contains { $0.range(of: Self.configHeader, options: .regularExpression) != nil }
    }
    func plistLabel(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["Label"] as? String
    }

    /// Every check the scripts made before touching anything: each existing file must be ours.
    /// Ours means: an install marker (finished or in progress) is there, or — for a half-done
    /// install from 0.11.0 that wrote files before its marker — the file is byte for byte what
    /// `source` would write. The helper's answer to `version` no longer decides (a busy Mac made
    /// a good install look foreign). `removing`: the wording for uninstall.
    func checkOwnership(removing: Bool, source: InstallSource? = nil) throws {
        let verb = removing ? "拒绝删除" : "拒绝覆盖"
        func foreign(_ path: String) -> HostError { HostError("foreign_file", "\(verb)非 VibeTerm 文件：\(path)", "host", detail: path) }
        let owned = ownedByMarker
        if removing {
            // Do not confuse an inaccessible directory with an empty one,
            // or unlink through an unexpected redirection of the binaries.
            var info = stat()
            for directory in [share, share + "/bin"] {
                if lstat(directory, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFDIR, access(directory, R_OK | X_OK) == 0,
                          (try? FileManager.default.contentsOfDirectory(atPath: directory)) != nil else {
                        throw HostError("uninstall_failed", "无法检查助手目录", "host", detail: "helper_directory")
                    }
                } else if errno != ENOENT { throw HostError("uninstall_failed", "无法检查助手目录", "host", detail: "helper_directory") }
            }
            if lstat(linkPath, &info) != 0 && errno != ENOENT {
                throw HostError("uninstall_failed", "无法检查命令行链接", "host", detail: "helper_link")
            }
        }
        if !removing {
            let expected: [String: String?] = [share + "/claude-hooks.json": nil, share + "/vibeterm-start.command": source?.startCommand]
            for managed in managedFiles where exists(managed) {
                if isSymlink(managed) || !isRegular(managed) { throw foreign(managed) }
                if owned { continue }
                let identical = managed.hasSuffix("/claude-hooks.json")
                    ? (try? String(contentsOfFile: managed, encoding: .utf8)) == claudeHooksJSON(helper: helperPath)
                    : sameBytes(managed, expected[managed] ?? nil)
                if !identical { throw foreign(managed) }
            }
        }
        if exists(helperPath) {
            if !isFile(helperPath) || access(helperPath, X_OK) != 0 {
                // A non-executable or odd helper under our marker is broken, not foreign.
                if !owned { throw foreign(helperPath) }
            } else if !owned && !sameBytes(helperPath, source?.helper) { throw foreign(helperPath) }
        }
        if exists(tmuxPath) {
            if !tmuxIsOursShape(tmuxPath) || (!owned && !sameBytes(tmuxPath, source?.tmux)) { throw foreign(tmuxPath) }
        }
        for file in versionedTmuxFiles where !isRegular(file) || (!owned && !sameBytes(file, source?.tmux)) { throw foreign(file) }
        if exists(configPath), !configIsOurs(configPath) { throw foreign(configPath) }
        if exists(plistPath), !isFile(plistPath) || plistLabel(plistPath) != "dev.vibeterm.tmux-server" {
            throw HostError("foreign_file", "拒绝删除非 VibeTerm LaunchAgent：\(plistPath)", "host", detail: plistPath)
        }
        if exists(linkPath) {
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
            if !isSymlink(linkPath) || target != helperPath { throw foreign(linkPath) }
        }
    }

    /// `source`: the bundle the caller would install from (the App passes its own), so a
    /// half-done install of the same files counts as ours.
    public func status(source: InstallSource? = nil) -> InstallStatus {
        let bundledTmux = access(tmuxPath, X_OK) == 0
        do { try checkOwnership(removing: false, source: source) } catch {
            let e = error as? HostError
            return InstallStatus(state: .foreign, version: nil, hasBundledTmux: false, problem: e?.message,
                                 problemCode: e?.code, problemPath: e?.detail)
        }
        if interruptedRemoval {
            return InstallStatus(state: .incomplete, version: nil, hasBundledTmux: bundledTmux,
                                 problem: "卸载未完成。请重试卸载或修复助手。", problemCode: "uninstall_incomplete")
        }
        if inProgressOK || (markerOK && !configIsOurs(configPath)) {
            return InstallStatus(state: .incomplete, version: nil, hasBundledTmux: bundledTmux,
                                 problem: "上次安装没有完成", problemCode: "install_incomplete")
        }
        if !markerOK {
            let ours = [helperPath, tmuxPath, share + "/claude-hooks.json", share + "/vibeterm-start.command"].contains { exists($0) }
            return ours ? InstallStatus(state: .incomplete, version: nil, hasBundledTmux: bundledTmux,
                                        problem: "上次安装没有完成", problemCode: "install_incomplete")
                        : InstallStatus(state: .none, version: nil, hasBundledTmux: false)
        }
        guard isFile(helperPath) else {
            return InstallStatus(state: .broken, version: nil, hasBundledTmux: bundledTmux, problem: "助手文件不见了", problemCode: "helper_missing")
        }
        let timeout = Double(ProcessInfo.processInfo.environment["VIBETERM_VERSION_TIMEOUT"] ?? "") ?? 10
        switch Self.versionProbe(of: helperPath, timeout: timeout) {
        case .version(let v): return InstallStatus(state: .managed, version: v, hasBundledTmux: bundledTmux)
        case .timeout: return InstallStatus(state: .managed, version: nil, hasBundledTmux: bundledTmux,
                                            problem: "助手没有及时回答版本号", problemCode: "helper_unresponsive", versionUnknown: true)
        case .failed: return InstallStatus(state: .broken, version: nil, hasBundledTmux: bundledTmux, problem: "助手无法运行", problemCode: "helper_broken")
        }
    }

    /// One install or uninstall at a time per state directory (the App's automatic update and a
    /// terminal's install.sh could otherwise interleave their renames). Waits up to `wait` seconds.
    func withInstallLock<T>(wait: TimeInterval = 30, _ body: () throws -> T) throws -> T {
        try makeDir(stateDir)
        let fd = open(stateDir + "/install.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostError("install_failed", "无法打开安装锁", "host", detail: stateDir + "/install.lock") }
        defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
        let requested = Double(ProcessInfo.processInfo.environment["VIBETERM_INSTALL_LOCK_WAIT"] ?? "") ?? wait
        let limit = requested.isFinite ? min(max(0, requested), wait) : wait
        let deadline = ProcessInfo.processInfo.systemUptime + limit
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if (errno != EWOULDBLOCK && errno != EINTR) || ProcessInfo.processInfo.systemUptime >= deadline { throw HostError("install_busy", "另一个安装或卸载正在进行；请等它结束后重试", "host") }
            usleep(50_000)
        }
        return try body()
    }

    /// Another install or uninstall holds install.lock right now. Kitestring for Mac does not
    /// install an App update meanwhile (build 80); nothing waits and nothing is created.
    public var installLockHeld: Bool {
        let fd = open(stateDir + "/install.lock", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }

    // MARK: install

    /// Copies `source` over `target` only when the bytes differ: temporary file in the same
    /// directory, then rename(2), so a running process keeps its old inode and a reader never sees
    /// a half-written binary. Returns whether anything changed. `backup`: keep the replaced file.
    @discardableResult
    func replaceAtomically(_ source: String, _ target: String, mode: mode_t, backup: String? = nil) throws -> Bool {
        let fm = FileManager.default
        if isRegular(target), fm.contentsEqual(atPath: source, andPath: target) {
            _ = chmod(target, mode)
            return false
        }
        if let backup, isRegular(target) {
            try makeDir(share + "/backup", mode: 0o755)
            try? fm.removeItem(atPath: backup)
            try fm.copyItem(atPath: target, toPath: backup)
        }
        let temp = target + ".tmp-\(getpid())-" + String(uuid().prefix(8))
        try? fm.removeItem(atPath: temp)
        do {
            try fm.copyItem(atPath: source, toPath: temp)
            // A copy from a downloaded DMG carries its quarantine flag; sshd and tmux run these
            // files directly, so they must not.
            _ = removexattr(temp, "com.apple.quarantine", XATTR_NOFOLLOW)
            guard chmod(temp, mode) == 0, rename(temp, target) == 0 else { throw HostError("install_failed", "无法写入 \(target)", "host", detail: target) }
        } catch {
            try? fm.removeItem(atPath: temp)
            throw (error as? HostError) ?? HostError("install_failed", "无法写入 \(target)：\(error.localizedDescription)", "host", detail: target)
        }
        return true
    }
    func writeAtomically(_ text: String, to target: String, mode: mode_t) throws {
        let temp = target + ".tmp-\(getpid())-" + String(uuid().prefix(8))
        guard FileManager.default.createFile(atPath: temp, contents: Data(text.utf8)), chmod(temp, mode) == 0, rename(temp, target) == 0 else {
            try? FileManager.default.removeItem(atPath: temp)
            throw HostError("install_failed", "无法写入 \(target)", "host", detail: target)
        }
    }
    static func timestamp() -> String { String(Int(Date().timeIntervalSince1970)) + "-" + String(getpid()) }

    /// The install itself (also the repair of an incomplete or broken one). Throws before
    /// touching anything when a file is not ours. One at a time (install lock).
    public func install(from source: InstallSource) throws -> InstallReport {
        guard home.hasPrefix("/") else { throw HostError("bad_request", "HOME 必须是绝对路径") }
        return try withInstallLock { try installLocked(from: source) }
    }
    private func installLocked(from source: InstallSource) throws -> InstallReport {
        try checkOwnership(removing: false, source: source)
        var report = InstallReport(helperPath: helperPath)
        report.upgraded = markerOK && isFile(helperPath) && access(helperPath, X_OK) == 0
        if report.upgraded { report.previousVersion = Self.version(of: helperPath) }
        let fm = FileManager.default
        // First thing written: from here on, a half-done install is recognisably ours.
        try fm.createDirectory(atPath: share, withIntermediateDirectories: true)
        if !inProgressOK { try writeAtomically(installInProgressText + "\n", to: inProgressPath, mode: 0o644) }

        if exists(plistPath) {
            if !testMode, let uid = Optional(getuid()),
               (try? command("/bin/launchctl", ["print", "gui/\(uid)/dev.vibeterm.tmux-server"], timeout: 10))?.code == 0 {
                guard (try? command("/bin/launchctl", ["bootout", "gui/\(uid)/dev.vibeterm.tmux-server"], timeout: 20))?.code == 0 else {
                    throw HostError("install_failed", "无法卸载旧 LaunchAgent", "host")
                }
            }
            try fm.removeItem(atPath: plistPath)
            report.steps.append(.removedLaunchAgent)
        }
        for dir in [share + "/bin", home + "/.local/bin", share + "/backup"] { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        try fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        _ = chmod(stateDir, 0o700)

        let helperBackup = share + "/backup/vibe-host-" + Self.timestamp()
        if isSymlink(helperPath) {
            // As before: a symlinked helper is replaced by a real file, its target's bytes kept as the backup.
            if isFile(helperPath) { try? fm.copyItem(atPath: URL(fileURLWithPath: helperPath).resolvingSymlinksInPath().path, toPath: helperBackup) }
            try fm.removeItem(atPath: helperPath)
        }
        let helperChanged = try replaceAtomically(source.helper, helperPath, mode: 0o755, backup: helperBackup)
        report.steps.append(.helper(changed: helperChanged))
        if let tmux = source.tmux {
            report.steps.append(.tmux(changed: try installTmux(tmux)))
        }

        let currentConfig = isRegular(configPath) ? try? String(contentsOfFile: configPath, encoding: .utf8) : nil
        if currentConfig != managedTmuxConfig {
            if isFile(configPath) { try? fm.copyItem(atPath: URL(fileURLWithPath: configPath).resolvingSymlinksInPath().path, toPath: share + "/backup/tmux.conf-" + Self.timestamp()) }
            if isSymlink(configPath) { try fm.removeItem(atPath: configPath) }
            try writeAtomically(managedTmuxConfig, to: configPath, mode: 0o644)
            report.steps.append(.config(changed: true))
        } else { report.steps.append(.config(changed: false)) }

        try writeAtomically(claudeHooksJSON(helper: helperPath), to: share + "/claude-hooks.json", mode: 0o644)
        report.steps.append(.hooks)
        if isSymlink(share + "/vibeterm-start.command") { try fm.removeItem(atPath: share + "/vibeterm-start.command") }
        try replaceAtomically(source.startCommand, share + "/vibeterm-start.command", mode: 0o755)
        report.steps.append(.startCommand)
        try fm.createDirectory(atPath: share + "/zsh", withIntermediateDirectories: true)
        for name in InstallSource.zshFiles {
            try replaceAtomically(source.zshDir + "/" + name, share + "/zsh/" + name, mode: 0o644)
        }
        report.steps.append(.zsh)
        // Window sizing back on after an uninstall that kept sessions (vibe-host size-reset).
        _ = unlink(stateDir + "/size/disabled")

        // A running session server keeps its sessions; it only re-reads the (idempotent) config.
        let env = ProcessInfo.processInfo.environment
        let socket = env["VIBETERM_TMUX_SOCKET"] ?? stateDir + "/tmux/vt.sock"
        if !testMode, isSocket(socket),
           let tmux = Paths.resolveTmux(home: home, state: stateDir),
           (try? command(tmux, ["-S", socket, "show-options", "-gqv", "exit-empty"], timeout: 5))?.code == 0 {
            let reloaded = (try? command(tmux, ["-S", socket, "source-file", configPath], timeout: 10))?.code == 0
            report.steps.append(.reloadedServer(ok: reloaded))
            if !reloaded { report.notices.append(.reloadFailed) }
        }
        // Restore sizing for clients that stayed attached through uninstall/reinstall. A test home
        // uses only its isolated socket (or the explicit override), never the real user's server.
        let sizeSocket = env["VIBETERM_TMUX_SOCKET"] ?? stateDir + "/tmux/vt.sock"
        if isSocket(sizeSocket) {
            var sizeEnvironment = childEnvironment()
            sizeEnvironment[InstallNotice.formatVariable] = "code"
            let result = try? command(helperPath, ["size-sync", "--install"], environment: sizeEnvironment, timeout: 25)
            // Its advice comes as a notice code (worded by the CLI or the App); anything else as is.
            report.notices += Self.lines(result?.err).map(InstallNotice.init(line:))
            let synced = result?.code == 0
            report.steps.append(.sizeSync(ok: synced))
            if !synced { report.notices.append(.sizeSyncFailed) }
        }
        if !isSymlink(linkPath) { try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: helperPath); report.steps.append(.link) }
        try writeAtomically(installMarkerText + "\n", to: markerPath, mode: 0o644)
        try ServiceStart.finishRemoval(state: stateDir)
        try endRemoving()
        _ = unlink(inProgressPath)
        report.steps.append(.marker)
        // Build 80: which App manages this helper (`app_update`); the command-line install leaves
        // an existing record alone (the App may still be there and records itself at launch).
        if source.kind == .bundle { recordApp(bundle: source.root) }
        runPostInstallHooks(&report)
        report.installedVersion = Self.version(of: helperPath)
        return report
    }

    /// The bundled tmux as `bin/tmux-<version>` (never rewritten while a server runs it: a new
    /// version gets a new name) and `bin/tmux` → that file, switched by rename(2). Older versioned
    /// copies go unless the running server was started from one. Returns whether anything changed.
    func installTmux(_ source: String) throws -> Bool {
        let name = Self.tmuxFileName(source)
        let versioned = share + "/bin/" + name
        var changed = try replaceAtomically(source, versioned, mode: 0o755)
        let current = isSymlink(tmuxPath) ? try? FileManager.default.destinationOfSymbolicLink(atPath: tmuxPath) : nil
        if current != name {
            let temp = tmuxPath + ".tmp-\(getpid())-" + String(uuid().prefix(8))
            guard symlink(name, temp) == 0 else { throw HostError("install_failed", "无法写入 \(tmuxPath)", "host", detail: tmuxPath) }
            guard rename(temp, tmuxPath) == 0 else {
                _ = unlink(temp)
                throw HostError("install_failed", "无法写入 \(tmuxPath)", "host", detail: tmuxPath)
            }
            changed = true
        }
        let inUse = Set(ServerOriginRecord.runningBinaries(state: stateDir).map(Self.realPath))
        for file in versionedTmuxFiles where file != versioned && !inUse.contains(Self.realPath(file)) { _ = unlink(file) }
        return changed
    }
    /// `tmux-3.6b` from `tmux -V` ("tmux 3.6b"); `tmux-bundled` when it does not answer.
    static func tmuxFileName(_ binary: String) -> String {
        let out = ((try? command(binary, ["-V"], timeout: 5))?.out ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let version = out.hasPrefix("tmux ") ? String(out.dropFirst(5)) : ""
        let safe = version.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }
        return !version.isEmpty && safe && version.count <= 16 ? "tmux-" + version : "tmux-bundled"
    }
    public static func realPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(path, &buffer) != nil ? String(cString: buffer) : path
    }
    static func lines(_ text: String?) -> [String] {
        (text ?? "").split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    func isSocket(_ path: String) -> Bool { var info = stat(); return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK }
    func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        return env
    }

    /// Other software on this Mac that builds on the helper (e.g. a local dictation service that
    /// wants `vibeterm dictation local`) installs its own hook; the helper names none of them.
    /// $VIBETERM_POST_INSTALL_HOOK, then every executable regular file the user owns in
    /// post-install.d/ (sorted), with VIBETERM_BIN and VIBETERM_STATE_DIR set. Failures only warn.
    func runPostInstallHooks(_ report: inout InstallReport) {
        var env = childEnvironment()
        env["VIBETERM_BIN"] = helperPath
        env["VIBETERM_STATE_DIR"] = stateDir
        var hooks: [String] = []
        if let hook = ProcessInfo.processInfo.environment["VIBETERM_POST_INSTALL_HOOK"], !hook.isEmpty { hooks.append(hook) }
        let dir = share + "/post-install.d"
        var info = stat()
        if lstat(dir, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
                let path = dir + "/" + name
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), access(path, X_OK) == 0 else { continue }
                hooks.append(path)
            }
        }
        for hook in hooks {
            let result = try? command(hook, [], environment: env, timeout: 120)
            for line in Self.lines(result?.out) { log(line) }
            report.notices += Self.lines(result?.err).map(InstallNotice.output)
            let ok = result?.code == 0
            report.steps.append(.postInstallHook(path: hook, ok: ok))
            if !ok { report.notices.append(.hookFailed(name: hook)) }
        }
    }

    // MARK: uninstall

    public struct UninstallOptions: Sendable {
        /// Keep the phones' keys in authorized_keys (an upgrade path or a reinstall).
        public var keepKeys = false
        /// Leave running sessions (and the server) alone.
        public var forceKeepSessions = false
        public init(keepKeys: Bool = false, forceKeepSessions: Bool = false) { self.keepKeys = keepKeys; self.forceKeepSessions = forceKeepSessions }
    }
    public struct UninstallReport: Sendable {
        public var keysRemoved = true
        public var managedInstall = false
        public private(set) var previousInstallation: InstallationStamp?
        fileprivate init(previousInstallation: InstallationStamp?) { self.previousInstallation = previousInstallation }
        public var notices: [InstallNotice] = []
        /// Files that could not be removed (the marker then stays: retry the uninstall).
        public var remaining: [String] = []
        public var warnings: [String] { notices.map { HostText.notice($0, .current) } }
    }
    /// Sessions that block an uninstall: number, agent, title.
    public func runningSessions() throws -> [(number: Int, agent: String, title: String)] {
        let host = HostService()
        let store = try host.state.locked { $0 }
        let panes = try host.tmux.panes()
        return store.sessions.filter { panes[$0.tmuxName]?.hasLivePanes == true }.map { ($0.number, $0.agent, $0.title) }
    }

    /// Removes the helper, its configuration and (unless kept) the phones' keys; the state
    /// directory and backups stay. Fails before removing anything while sessions run (unless
    /// forced) or when the session state cannot be confirmed.
    public func uninstall(_ options: UninstallOptions = UninstallOptions()) throws -> UninstallReport {
        guard home.hasPrefix("/") else { throw HostError("bad_request", "HOME 必须是绝对路径") }
        return try withRemovalLock { try uninstallLocked(options) }
    }

    /// A pairing window owns pair.lock for the lifetime of its code. Never
    /// touch sessions or keys if a CLI or app pairing is still in progress.
    private func withRemovalLock<T>(_ body: () throws -> T) throws -> T {
        try withInstallLock {
            let fd = open(stateDir + "/pair.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if fd >= 0 { close(fd) }
                throw HostError("uninstall_failed", "请先关闭配对窗口再重试卸载。", "host", detail: "pairing_active")
            }
            defer { _ = flock(fd, LOCK_UN); close(fd) }
            return try body()
        }
    }

    /// The app has a receipt for removal of *all* installed files. Do
    /// not require the bundled tmux, stop a retained server, or uninstall
    /// a newer installation when retrying keys or app-only cleanup.
    public func retryAfterFileRemoval(revokeKeys: Bool) throws -> Bool {
        try withRemovalLock {
            try checkOwnership(removing: true)
            for path in [helperPath, tmuxPath, markerPath, inProgressPath, configPath, linkPath] {
                var info = stat()
                guard lstat(path, &info) != 0 && errno == ENOENT else {
                    throw HostError("uninstall_failed", "安装状态已变化。请重新检查助手。", "host", detail: "install_changed")
                }
            }
            guard !revokeKeys || Self.revokeForUninstall(HostService()) else { return false }
            try endRemoving()
            return true
        }
    }

    private static func revokeForUninstall(_ host: HostService) -> Bool {
        do {
            try host.withKeysLock {
                // Invalidate any interrupted pairing under the redemption
                // lock as well as revoking its entry in authorized_keys.
                let cleared = unlink(host.pairingStatePath) == 0 || errno == ENOENT
                try host.deauthorizeUnlocked(label: nil)
                guard cleared else { throw HostError("internal", "未能清除配对记录") }
            }
            return true
        } catch { return false }
    }

    private func uninstallLocked(_ options: UninstallOptions) throws -> UninstallReport {
        try checkOwnership(removing: true)
        var report = UninstallReport(previousInstallation: installationStamp)
        report.managedInstall = ownedByMarker
        let installed = isFile(helperPath) && access(helperPath, X_OK) == 0
        let monitor = GuardAgent(home: home, isolated: testMode)
        let usage = GuardStore(root: stateDir + "/usage")
        guard installed || exists(monitor.plist) || exists(usage.root) else {
            return try prepareUninstall(options, installed: installed, monitor: nil, report: report)
        }
        do {
            return try usage.configuring {
                try usage.excludingRedemption {
                    // A manual reset leaves a redeem.lock without any login job.
                    let hasJob = exists(monitor.plist) || exists(usage.root + "/monitor.lock")
                        || (try? usage.settings().monitor) == true
                    // Ownership must be known before stopping a server or disabling
                    // phone sizing. remove() checks it again at the point of use.
                    if hasJob { try monitor.verifyRemoval(helperPath) }
                    // Hold both locks until the executable is gone. A concurrent
                    // enable cannot re-register the job during removal.
                    return try prepareUninstall(options, installed: installed, monitor: hasJob ? monitor : nil, report: report)
                }
            }
        } catch let error as HostError where error.code == "usage_busy" {
            throw HostError("uninstall_failed", "卸载已取消。额度重置正在进行，请等它结束后重试。助手和授权已保留。", "host", detail: "usage_busy")
        } catch let error as HostError where error.code == "usage_agent" {
            throw HostError("uninstall_failed", "卸载已取消。无法核实或停用额度监控，请登录 Mac 并检查后台任务。助手和授权已保留。", "host", detail: "usage_monitor")
        } catch let error as HostError where error.code == "lock_timeout" {
            throw HostError("install_busy", "另一个安装或设置操作正在进行，请稍后重试。", "host")
        }
    }

    private func prepareUninstall(_ options: UninstallOptions, installed: Bool, monitor: GuardAgent?,
                                  report: UninstallReport) throws -> UninstallReport {
        let host = HostService()
        if installed && !options.forceKeepSessions {
            let running: [(number: Int, agent: String, title: String)]
            do { running = try runningSessions() } catch {
                throw HostError("uninstall_unconfirmed", "无法确认会话状态（\((error as? HostError)?.message ?? "\(error)")）；卸载已取消。可先运行 vibeterm doctor / vibeterm repair，或使用 --force-keep-sessions。", "host")
            }
            if !running.isEmpty {
                let names = running.map { "\(display($0.number)) \($0.agent) \($0.title)" }.joined(separator: "\n")
                throw HostError("sessions_running", names + "\n仍有运行中的受管会话（见上）；卸载已取消。请先用 vibeterm close <编号> 关闭，或使用 --force-keep-sessions。", "host",
                                detail: running.map { "\(display($0.number)) \($0.agent) \($0.title)" }.joined(separator: ", "))
            }
            // Under the helper's state lock: a session may have been created since the check.
            do { try host.stopServer(forRemoval: true) } catch {
                throw HostError("uninstall_unconfirmed", "\((error as? HostError)?.message ?? "\(error)")\n会话服务未能安全停止，卸载已取消；请检查上面的提示。", "host")
            }
        }
        if !options.forceKeepSessions, exists(plistPath), !testMode,
           (try? command("/bin/launchctl", ["print", "gui/\(getuid())/dev.vibeterm.tmux-server"], timeout: 10))?.code == 0 {
            guard (try? command("/bin/launchctl", ["bootout", "gui/\(getuid())/dev.vibeterm.tmux-server"], timeout: 20))?.code == 0 else {
                throw HostError("uninstall_failed", "无法卸载旧 LaunchAgent", "host", detail: "launch_agent")
            }
        }
        let sizing = WindowSizing(paths: host.paths, tmux: host.tmux)
        let marker = host.paths.state + "/size/disabled"
        let restore = installed && !exists(marker)
        let alreadyRemoving = removing
        try beginRemoving()
        do {
            if installed && !sizing.reset() {
                throw HostError("uninstall_failed", "卸载已取消：尺寸清理未完成，助手、配置与会话已保留；请稍后重新运行本卸载命令。", "host", detail: "size_reset")
            }
            try monitor?.remove(helperPath)
        } catch {
            // reset writes the disabled marker before removing hooks. Undo
            // only this uninstall's marker and reinstall hooks on a live server.
            if restore {
                // The App and the CLI both call this code. Only the installed
                // helper may name itself in the restored tmux hook. Its install
                // probe also distinguishes a stale socket from a live server.
                guard unlink(marker) == 0 || errno == ENOENT,
                      !exists(host.paths.socket) ||
                        (try? command(helperPath, ["size-sync", "--install"], environment: childEnvironment(), timeout: 25))?.code == 0 else {
                    throw HostError("uninstall_failed", "卸载已取消。助手和授权已保留，未能恢复窗口尺寸同步，请重新安装助手。", "host", detail: "size_restore")
                }
            }
            if !alreadyRemoving { try endRemoving() }
            throw error
        }
        return finishUninstall(options, host: host, prior: report)
    }

    private func finishUninstall(_ options: UninstallOptions, host: HostService, prior: UninstallReport) -> UninstallReport {
        var report = prior
        if !options.keepKeys && !Self.revokeForUninstall(host) {
            report.keysRemoved = false
            report.notices.append(.keysNotRemoved)
        }
        // Only a managed checkout may be removed recursively. Unexpected
        // folders at file paths must be reported, never emptied. The marker
        // is retained until *all* known files are gone, so a retry owns them.
        func leftover(_ path: String) {
            if !report.remaining.contains(path) { report.remaining.append(path) }
        }
        func removeLeaf(_ path: String) {
            if unlink(path) != 0 && errno != ENOENT { leftover(path); return }
            var info = stat()
            if lstat(path, &info) == 0 || errno != ENOENT { leftover(path) }
        }
        if report.managedInstall { for file in managedFiles { removeLeaf(file) } }
        for file in [plistPath, configPath, appLoginItemMarker, appRecordPath, sourceRecordPath, updateScriptPath] {
            removeLeaf(file)
        }
        // Keep the checkout's own marker until every other child is
        // gone. A partially removed checkout must still be identifiable.
        let fm = FileManager.default, cloneMarker = ".kitestring-update-clone"
        var root = stat()
        if lstat(updateClonePath, &root) == 0 {
            if root.st_mode & S_IFMT == S_IFDIR {
                let marker = updateClonePath + "/" + cloneMarker
                var entry = stat()
                if lstat(marker, &entry) == 0 {
                    if entry.st_mode & S_IFMT == S_IFREG {
                        do {
                            for name in try fm.contentsOfDirectory(atPath: updateClonePath) where name != cloneMarker {
                                try fm.removeItem(atPath: updateClonePath + "/" + name)
                            }
                            removeLeaf(marker)
                            if rmdir(updateClonePath) != 0 && errno != ENOENT { leftover(updateClonePath) }
                        } catch { leftover(updateClonePath) }
                    } else { leftover(updateClonePath) }
                } else if errno != ENOENT { leftover(updateClonePath) }
                else if report.managedInstall {
                    // The last operation may have stopped after unlinking
                    // the marker. A nonempty unmarked folder is never ours.
                    do {
                        if try fm.contentsOfDirectory(atPath: updateClonePath).isEmpty,
                           rmdir(updateClonePath) != 0 && errno != ENOENT { leftover(updateClonePath) }
                    } catch { leftover(updateClonePath) }
                }
            } else if report.managedInstall { leftover(updateClonePath) }
        } else if errno != ENOENT { leftover(updateClonePath) }
        // Never follow a redirected zsh directory to someone else's files.
        let shellDir = share + "/zsh"
        var info = stat()
        if lstat(shellDir, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFDIR {
                for name in InstallSource.zshFiles { removeLeaf(shellDir + "/" + name) }
                // Unrelated files in this folder belong to the user.
                _ = rmdir(shellDir)
            } else { leftover(shellDir) }
        } else if errno != ENOENT { leftover(shellDir) }
        // Check the whole set before breaking the working alias. A locked
        // helper or versioned binary must not strand a retained live server
        // without its only tmux client. Real unlink failures still count.
        let binaries = versionedTmuxFiles
        if report.remaining.isEmpty {
            for file in [helperPath, tmuxPath] + binaries {
                var info = stat()
                if lstat(file, &info) == 0 {
                    // access follows symlinks. Only use it on the real files.
                    if info.st_mode & S_IFMT == S_IFREG {
                        if access(file, _DELETE_OK) != 0 { leftover(file) }
                    } else if info.st_mode & S_IFMT != S_IFLNK ||
                                info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) != 0 {
                        leftover(file)
                    }
                } else if errno != ENOENT { leftover(file) }
            }
        }
        // Keep the modern entry point and its tmux when settings or
        // auxiliary files remain. scripts/uninstall.sh calls it on retry.
        if report.remaining.isEmpty, isSymlink(linkPath) { removeLeaf(linkPath) }
        if !report.remaining.isEmpty {
            report.notices.append(.filesRemaining(report.remaining))
            return report
        }
        // A running server started from this tmux keeps its inode. If the
        // alias cannot be removed, keep its target valid for checkOwnership
        // on the next try instead of leaving a broken alias.
        removeLeaf(tmuxPath)
        if !report.remaining.contains(tmuxPath) {
            for file in binaries { removeLeaf(file) }
        } else {
            for file in binaries { leftover(file) }
        }
        if report.remaining.isEmpty { removeLeaf(helperPath) }
        if report.remaining.isEmpty {
            do { try ServiceStart.finishRemoval(state: host.paths.state) }
            catch { leftover(host.paths.state + ServiceStart.stoppedName) }
        }
        if report.remaining.isEmpty {
            if markerOK { removeLeaf(markerPath) }
            if inProgressOK { removeLeaf(inProgressPath) }
        }
        if report.remaining.isEmpty && report.keysRemoved {
            do { try endRemoving() } catch { leftover(removingPath) }
        }
        if !report.remaining.isEmpty { report.notices.append(.filesRemaining(report.remaining)) }
        return report
    }
}

extension Installer {
    /// `vibe-host install …` / `vibe-host uninstall …` / `vibe-host status`.
    static func cli(_ args: [String]) -> Int32 {
        var rest = Array(args.dropFirst())
        var home: String? = nil, testMode = false
        let l = HostLanguage.current
        if let i = rest.firstIndex(of: "--prefix-home") {
            guard i + 1 < rest.count else {
                stderr(l.pick("--prefix-home 后面缺少目录", "--prefix-home needs a directory", "Falta la carpeta después de --prefix-home")); return 2
            }
            home = rest[i + 1]; testMode = true
            rest.removeSubrange(i...(i + 1))
            guard home!.hasPrefix("/") else { stderr(l.pick("HOME 必须是绝对路径", "HOME must be an absolute path", "HOME debe ser una ruta absoluta")); return 2 }
            // Everything below (HostService, child processes) sees the test home.
            setenv("HOME", home!, 1)
        }
        let installer = Installer(home: home, testMode: testMode, log: { stdout($0) }, warn: { stderr($0) })
        switch args.first {
        case "install":
            if rest == ["--print-tmux-conf"] { FileHandle.standardOutput.write(Data(managedTmuxConfig.utf8)); return 0 }
            if rest == ["--probe"] { return 0 }
            let source: InstallSource
            do {
                if rest.count == 2, rest[0] == "--from-bundle" { source = try .bundle(rest[1]) }
                else if rest.count == 2, rest[0] == "--from-dir" { source = try .directory(rest[1]) }
                else {
                    stderr(l.pick("用法：vibe-host install --from-bundle <App.app> | --from-dir <目录> [--prefix-home 目录]",
                                  "Usage: vibe-host install --from-bundle <App.app> | --from-dir <DIR> [--prefix-home DIR]",
                                  "Uso: vibe-host install --from-bundle <App.app> | --from-dir <CARPETA> [--prefix-home CARPETA]"))
                    return 2
                }
                let report = try installer.install(from: source)
                for warning in report.warnings { stderr(warning) }
                let path = report.helperPath
                stdout(report.upgraded ? l.pick("已更新：\(path)", "Updated: \(path)", "Actualizado: \(path)")
                                       : l.pick("已安装：\(path)", "Installed: \(path)", "Instalado: \(path)"))
                return 0
            } catch {
                stderr(cliErrorText(error, fallback: l.pick("安装失败：\(error)", "The install failed: \(error)", "La instalación falló: \(error)")))
                return 1
            }
        case "uninstall":
            if rest == ["--probe"] { return 0 }
            var options = Installer.UninstallOptions()
            for flag in rest {
                switch flag {
                case "--keep-keys": options.keepKeys = true
                case "--force-keep-sessions": options.forceKeepSessions = true
                default:
                    stderr(l.pick("用法：vibe-host uninstall [--keep-keys] [--force-keep-sessions] [--prefix-home 目录]",
                                  "Usage: vibe-host uninstall [--keep-keys] [--force-keep-sessions] [--prefix-home DIR]",
                                  "Uso: vibe-host uninstall [--keep-keys] [--force-keep-sessions] [--prefix-home CARPETA]"))
                    return 2
                }
            }
            do {
                let report = try installer.uninstall(options)
                for warning in report.warnings { stderr(warning) }
                // 5: files removed, keys not (the scripts report it); 6: files left (marker kept); 0: done.
                if !report.remaining.isEmpty { return 6 }
                return report.keysRemoved ? 0 : 5
            } catch {
                stderr(cliErrorText(error, fallback: l.pick("卸载失败：\(error)", "The uninstall failed: \(error)", "La desinstalación falló: \(error)")))
                return 1
            }
        default:
            let s = installer.status()
            // `problem` is for a person (an installing agent shows it): in the terminal's language
            // (0.14.0); `problem_code` and the paths stay as they are for programs.
            let problem = s.problem.map { HostText.error(HostError(s.problemCode ?? "internal", $0, detail: s.problemPath), l) }
            emitJSON(["state": s.state.rawValue, "version": s.version.map { $0 as Any } ?? NSNull(), "bundled_tmux": s.hasBundledTmux,
                      "adoptable": s.adoptable, "repairable": s.repairable, "version_unknown": s.versionUnknown,
                      "helper": installer.helperPath, "problem": problem.map { $0 as Any } ?? NSNull(),
                      "problem_code": s.problemCode.map { $0 as Any } ?? NSNull()])
            return 0
        }
    }
}
