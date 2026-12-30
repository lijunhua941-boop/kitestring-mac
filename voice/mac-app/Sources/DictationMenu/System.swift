import AVFoundation
import AppKit
import DictationMenuCore

func log(_ message: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    // The throwing write: a full disk or a closed stdout must not take the process down
    // (the non-throwing `write(_:)` raises an ObjC exception Swift cannot catch).
    try? FileHandle.standardOutput.write(contentsOf: Data("\(stamp) \(message)\n".utf8))
}

/// Persisted user settings.
struct Settings {
    private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: ["lang": "zh", "polish": true, "waitForPolish": false])
    }

    var lang: String {
        get { DictateClient.languages.contains(defaults.string(forKey: "lang") ?? "") ? defaults.string(forKey: "lang")! : "zh" }
        nonmutating set { defaults.set(newValue, forKey: "lang") }
    }
    var polish: Bool {
        get { defaults.bool(forKey: "polish") }
        nonmutating set { defaults.set(newValue, forKey: "polish") }
    }
    /// Target language for Shift + Right Option dictation: "en" or "es".
    var translateTarget: String {
        get { defaults.string(forKey: "translateTarget") ?? "en" }
        nonmutating set { defaults.set(newValue, forKey: "translateTarget") }
    }

    /// Apps where pasted text could not be read back (learned, see PolishStrategy).
    var noReplaceStrikes: [String: Int] {
        get { (defaults.dictionary(forKey: "noReplaceStrikes") as? [String: Int]) ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: "noReplaceStrikes") }
    }

    var noReplaceApps: Set<String> {
        get { Set(defaults.stringArray(forKey: "noReplaceApps") ?? []) }
        nonmutating set { defaults.set(Array(newValue).sorted(), forKey: "noReplaceApps") }
    }

    var waitForPolish: Bool {
        get { defaults.bool(forKey: "waitForPolish") }
        nonmutating set { defaults.set(newValue, forKey: "waitForPolish") }
    }
}

enum Permissions {
    static var microphone: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    static var microphoneGranted: Bool { microphone == .authorized }

    static func describe(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    static func openSettings(_ pane: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        NSWorkspace.shared.open(url)
    }
}

/// The per-user LaunchAgent that starts DictationMenu at login.
enum LaunchAgent {
    static let label = "org.kitestring.dictationmenu"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var installedExecutable: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DictationMenu.app/Contents/MacOS/DictationMenu").path
    }
    private static var domain: String { "gui/\(getuid())" }

    static func write(executable: String = installedExecutable) throws {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("sample-stack/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], // restart after a crash, not after 退出
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logs.appendingPathComponent("dictationmenu.out.log").path,
            "StandardErrorPath": logs.appendingPathComponent("dictationmenu.err.log").path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static var isDisabled: Bool {
        let out = launchctl(["print-disabled", domain]).output
        guard let line = out.split(separator: "\n").first(where: { $0.contains("\"\(label)\"") }) else { return false }
        return line.contains("disabled") || line.contains("true")
    }

    /// 开机启动: plist present and not disabled in launchd.
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) && !isDisabled }

    /// Enabling/disabling only changes whether launchd loads the agent at login; the running app keeps running.
    static func setEnabled(_ on: Bool) {
        if on {
            if !FileManager.default.fileExists(atPath: plistURL.path) {
                let exe = FileManager.default.isExecutableFile(atPath: installedExecutable)
                    ? installedExecutable : (Bundle.main.executablePath ?? installedExecutable)
                try? write(executable: exe)
            }
            launchctl(["enable", "\(domain)/\(label)"])
        } else {
            launchctl(["disable", "\(domain)/\(label)"])
        }
    }
}

func frontmostBundleID() -> String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
