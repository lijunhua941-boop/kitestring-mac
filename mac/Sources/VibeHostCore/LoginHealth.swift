import Foundation
import Darwin
import CoreFoundation

/// A login item starts work after macOS login. No marker proves a cold boot succeeded.
/// Only doctor queries launchd. The menu refresh only checks local files.
public enum LoginHealth {
    static let label = "sh.kitestring.login-start"
    static func plist(_ home: String) -> String { home + "/Library/LaunchAgents/" + label + ".plist" }
    static func script(_ home: String) -> String { home + "/.local/bin/kitestring-login.sh" }

    private static func owned(_ file: String) -> Bool {
        var s = stat()
        return lstat(file, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && s.st_nlink == 1
            && s.st_uid == getuid() && s.st_mode & 0o022 == 0
    }
    public static func terminalRecorded(home: String) -> Bool {
        let share = home + "/.local/share/vibeterm/", path = share + "vibeterm-start.command"
        return owned(share + ".login-item-installed") && owned(path) && access(path, X_OK) == 0
            && BriefStore.readFile(share + ".login-item-installed", limit: 4096) == Data((path + "\n").utf8)
    }
    static func nativeRecord(_ home: String) -> String? {
        let marker = home + "/.local/share/vibeterm/.login-item-app"
        guard owned(marker), let bytes = BriefStore.readFile(marker, limit: 4096),
              let value = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.hasPrefix("/"), value.hasSuffix(".app"), value == Installer(home: home).appRecord?.path,
              FileManager.default.fileExists(atPath: value) else { return nil }
        return value
    }

    enum State: String, CaseIterable {
        case absent, invalid, pending, unloaded, disabled, active, checking, failed, unknown, delegated
        case noAppRecord = "no_app_record"
        var severity: String {
            switch self {
            case .active, .checking, .pending, .delegated: return "info"
            case .absent, .invalid, .unloaded, .disabled, .failed, .unknown, .noAppRecord: return "warn"
            }
        }
    }

    /// The script stands down for any native marker, even an invalid one, or an explicit user choice.
    static func delegation(native: Bool?, preferenceCode: Int32?, terminal: Bool) -> State? {
        if let native { return native ? .delegated : .invalid }
        switch preferenceCode {
        case 0: return terminal ? .delegated : .noAppRecord
        case 1: return nil
        default: return .unknown
        }
    }
    public static func hasSeparateItem(home: String) -> Bool {
        var info = stat()
        return lstat(plist(home), &info) == 0 || errno != ENOENT
    }
    static func arguments(_ home: String) -> [String]? {
        let path = script(home)
        guard owned(plist(home)), owned(path), access(path, X_OK) == 0,
              let installed = BriefStore.readFile(path, limit: 65536),
              installed.starts(with: "#!/bin/zsh\n# Kitestring login check v2.".utf8),
              let data = BriefStore.readFile(plist(home), limit: 16384),
              let record = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              record["Label"] as? String == label, record["LimitLoadToSessionType"] as? String == "Aqua",
              let load = record["RunAtLoad"] as? NSNumber, CFGetTypeID(load) == CFBooleanGetTypeID(), load.boolValue,
              Set(record.keys).isSubset(of: ["ProgramArguments","RunAtLoad","Label","LimitLoadToSessionType","StandardOutPath","StandardErrorPath"]),
              let args = record["ProgramArguments"] as? [String],
              args == ["/bin/zsh", path] || args == ["/bin/zsh", path, "--terminal"],
              ((args.count == 2 && !FileManager.default.fileExists(atPath: home + "/.local/share/vibeterm/.login-item-installed")) || (args.count == 3 && terminalRecorded(home: home))) else { return nil }
        return args
    }

    static func registration(home: String, args: [String], result: CommandResult,
                             installed: Int? = nil, boot: Int = 0) -> State {
        // Read the job's own state, not the "state = active" lines in nested resource groups.
        if result.code == 113 && result.err.contains("Could not find service") {
            guard let installed, installed > 0, boot > 0 else { return .unknown }
            return installed < boot ? .unloaded : .pending
        }
        let lines = result.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard result.code == 0, lines.contains("path = " + plist(home)), lines.contains("program = /bin/zsh"),
              let at = lines.firstIndex(of: "arguments = {"),
              lines.dropFirst(at + 1).starts(with: args + ["}"]),
              lines.contains(where: { $0.hasPrefix("properties = ") && $0.dropFirst("properties = ".count).components(separatedBy: " | ").contains("runatload") }),
              let state = lines.first(where: { $0.hasPrefix("state = ") }) else { return .unknown }
        if state == "state = running" { return .checking }
        guard state == "state = not running" else { return .unknown }
        if lines.contains(where: { $0.hasPrefix("last terminating signal = ") }) { return .failed }
        guard let last = lines.first(where: { $0.hasPrefix("last exit code = ") }),
              let field = last.dropFirst("last exit code = ".count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first,
              let code = Int(field) else { return .unknown }
        return code == 0 ? .active : .failed
    }

    static func blockedByOverride(_ output: String, label: String = LoginHealth.label) -> State? {
        let key = "\"" + label + "\""
        let rows = output.split(separator: "\n").filter { $0.contains(key) }
        guard !rows.isEmpty else { return nil }
        guard rows.count == 1, let row = rows.first else { return .unknown }
        let parts = row.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts == [key, "=>", "disabled"] { return .disabled }
        return parts == [key, "=>", "enabled"] ? nil : .unknown
    }

    static func inspect(_ home: String) -> State {
        var info = stat()
        guard lstat(plist(home), &info) == 0 else { return errno == ENOENT ? .absent : .unknown }
        guard let args = arguments(home) else { return .invalid }
        // Test homes and an alternate prefix never stand for the logged-in user.
        guard let user = getpwuid(getuid()), String(cString: user.pointee.pw_dir) == home else { return .unknown }
        var marker = stat()
        let present = lstat(home + "/.local/share/vibeterm/.login-item-app", &marker) == 0
        guard present || errno == ENOENT else { return .unknown }
        let pref = present ? nil : try? command("/usr/bin/defaults", ["read", "sh.kitestring.mac", "KiteLoginItemUserSet"],
                                                timeout: 2, outputLimit: 4096)
        if let state = delegation(native: present ? nativeRecord(home) != nil : nil,
                                  preferenceCode: pref?.code, terminal: args.count == 3) { return state }
        let domain = "gui/\(getuid())"
        guard let overrides = try? command("/bin/launchctl", ["print-disabled", domain],
                                                         timeout: 2, outputLimit: 131072), overrides.code == 0 else { return .unknown }
        if let override = blockedByOverride(overrides.out) { return override }
        guard let job = try? command("/bin/launchctl", ["print", domain + "/" + label], timeout: 2, outputLimit: 65536) else { return .unknown }
        return registration(home: home, args: args, result: job, installed: info.st_mtimespec.tv_sec, boot: CPUHistory.boot())
    }
}

struct PowerObservation {
    let sleep, restart, wake: Int?
    init(_ output: String) {
        let rows = output.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
        func setting(_ key: String) -> Int? {
            let matches = rows.filter { $0.count >= 2 && $0[0] == key }
            guard matches.count == 1, let value = Int(matches[0][1]), value >= 0 else { return nil }
            return value
        }
        sleep = setting("sleep")
        restart = setting("autorestart").flatMap { (0...1).contains($0) ? $0 : nil }
        wake = setting("womp").flatMap { (0...1).contains($0) ? $0 : nil }
    }
    var risk: Bool { restart == 0 || (sleep ?? 0) > 0 }
}
