import CoreServices
import Darwin
import Foundation
import notify

/// `app_update` (helper 0.16.7, build 80): the phone asks Kitestring for Mac to check for updates
/// now (docs/MAC_APP.md §4b, docs/ARCHITECTURE.md RPC table). The helper only signals; Sparkle in
/// the App does the check and, with automatic updates on, downloads and installs when the App is
/// idle. Reply: `requested` (Bool), `app` ("running" | "not_running" | "not_installed"), and
/// `launched` (Bool) only with "not_running"; `updates: "not_configured"` (optional) when the
/// App was built without an update feed, so nothing was asked. Names are fixed: the iPhone and
/// Android call them.
public enum AppUpdateSignal {
    /// Fixed and identity-independent: every build and bundle ID of the App listens to this name,
    /// as a distributed notification (no userInfo) and as a Darwin notification of the same name
    /// (notifyd is reachable from an SSH login as well as from the desktop session).
    public static let name = "kitestring.mac.check-for-updates"
    /// Passed when the helper has to start the App first: check right after launch, no setup window.
    public static let launchArgument = "--kite-check-for-updates"

    /// The name actually posted. Tests set VIBETERM_TEST_APP_UPDATE_NAME, accepted only under
    /// `kitestring.test.`, so a test run never makes the user's own App check.
    public static func postedName(_ env: [String: String]) -> String {
        if let test = env["VIBETERM_TEST_APP_UPDATE_NAME"], test.hasPrefix("kitestring.test."), test.count <= 128 { return test }
        return name
    }
    static func post(_ name: String) {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name(name), object: nil, userInfo: nil, deliverImmediately: true)
        _ = notify_post(name)
    }
}

/// The Kitestring for Mac bundle that installed or adopted this helper:
/// `~/.local/share/vibeterm/.app-bundle.json` `{bundle_id?, executable, path}`. Written by
/// `install --from-bundle` and by the App at launch (HelperLaunch); the command-line install
/// (`scripts/install.sh`, `--from-dir`) never writes it, uninstall removes it. No record = the
/// helper came from the command line.
public struct AppRecord: Equatable, Sendable {
    public var path: String
    public var bundleID: String?
    public var executable: String

    /// From the bundle's own Info.plist (CFBundleIdentifier, CFBundleExecutable; the executable
    /// falls back to the bundle's name).
    public static func of(bundle path: String) -> AppRecord {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        let info = infoPlist(path)
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let executable = (info["CFBundleExecutable"] as? String).flatMap { $0.isEmpty || $0.contains("/") ? nil : $0 } ?? name
        let id = (info["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return AppRecord(path: path, bundleID: id, executable: executable)
    }
    static func infoPlist(_ bundle: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: bundle + "/Contents/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
        return plist
    }
    var json: String {
        var object: [String: Any] = ["path": path, "executable": executable]
        if let bundleID { object["bundle_id"] = bundleID }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }
    static func parse(_ text: String) -> AppRecord? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let path = object["path"] as? String, path.hasPrefix("/"),
              let executable = object["executable"] as? String, !executable.isEmpty, !executable.contains("/") else { return nil }
        return AppRecord(path: path, bundleID: (object["bundle_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }, executable: executable)
    }
    /// The App was built with an update feed and key (Info.plist SUFeedURL / SUPublicEDKey, the
    /// same test as the App's own UpdaterModel): only then does it act on the request.
    static func updatesConfigured(_ bundle: String) -> Bool {
        let info = infoPlist(bundle)
        let feed = (info["SUFeedURL"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let key = (info["SUPublicEDKey"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return feed.hasPrefix("https://") && !key.isEmpty
    }
    /// The bundle at `path` is this App (same bundle ID when the record has one).
    var bundleAtPath: Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path + "/Contents/MacOS/" + executable, isDirectory: &isDir), !isDir.boolValue else { return false }
        guard let bundleID else { return true }
        return Self.infoPlist(path)["CFBundleIdentifier"] as? String == bundleID
    }
}

extension Installer {
    public var appRecordPath: String { share + "/.app-bundle.json" }
    /// The command-line install's own record (0.16.9, build 82): `scripts/install.sh` writes where
    /// it was run from (`.source.json`) and copies `scripts/update.sh` beside it. Both there = the
    /// phone can run the update in a terminal session (`app_update` `update_command`).
    public var sourceRecordPath: String { share + "/.source.json" }
    public var updateScriptPath: String { share + "/update.sh" }
    /// The clone `update.sh` keeps at the newest release tag (its marker file says it is ours).
    public var updateClonePath: String { share + "/source" }
    public var updateCommand: String? {
        guard isRegular(sourceRecordPath), isRegular(updateScriptPath) else { return nil }
        return "sh " + shellQuoted(updateScriptPath)
    }
    public var appRecord: AppRecord? {
        guard isRegular(appRecordPath), let text = try? String(contentsOfFile: appRecordPath, encoding: .utf8) else { return nil }
        return AppRecord.parse(text)
    }
    /// Records `bundle` as the App that manages this helper; writes only when it changed, never a
    /// disk image or a translocated copy (a path that goes away). Errors are ignored (the record
    /// only serves `app_update`).
    public func recordApp(bundle: String) {
        let record = AppRecord.of(bundle: bundle)
        guard !record.path.hasPrefix("/Volumes/"), !record.path.contains("/AppTranslocation/"),
              appRecord != record, isDirectory(share) else { return }
        try? writeAtomically(record.json, to: appRecordPath, mode: 0o644)
    }
    func isDirectory(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR }
}

/// The `app_update` RPC.
struct AppUpdateRequest {
    var installer = Installer()
    var environment = ProcessInfo.processInfo.environment

    func run() -> [String: Any] {
        guard let record = installer.appRecord else { return notInstalled }
        let name = AppUpdateSignal.postedName(environment)
        if let bundle = Self.runningBundle(record) {
            // A build without an update feed (a local or personal build) has no updater to ask.
            guard AppRecord.updatesConfigured(bundle) else { return ["requested": false, "app": "running", "updates": "not_configured"] }
            AppUpdateSignal.post(name)
            return ["requested": true, "app": "running"]
        }
        // Not running: start it in the background with the check argument (it is not listening
        // yet), then post as well. Without the bundle at its recorded place, LaunchServices looks
        // the bundle ID up; nothing found = the App is gone.
        let open = environment["VIBETERM_TEST_OPEN_BIN"] ?? "/usr/bin/open"
        let target: [String]
        if record.bundleAtPath {
            guard AppRecord.updatesConfigured(record.path) else { return ["requested": false, "app": "not_running", "launched": false, "updates": "not_configured"] }
            target = [record.path]
        } else if let id = record.bundleID, let moved = Self.bundleURL(id, environment: environment) {
            // Moved: the bundle Launch Services would open, checked the same way (a local or
            // personal build with that bundle ID has no updater to ask).
            guard AppRecord.updatesConfigured(moved) else { return ["requested": false, "app": "not_running", "launched": false, "updates": "not_configured"] }
            target = [moved]
        } else { return notInstalled }
        let result = try? command(open, ["-g"] + target + ["--args", AppUpdateSignal.launchArgument], timeout: 15)
        let launched = result?.code == 0
        if !launched && !record.bundleAtPath { return notInstalled }
        if launched { AppUpdateSignal.post(name) }
        return ["requested": launched, "app": "not_running", "launched": launched]
    }

    /// No Kitestring for Mac: a command-line install. 0.16.9: with its update record, the command
    /// the phone types into a new terminal session (`update_command`, optional, add-only).
    var notInstalled: [String: Any] {
        var reply: [String: Any] = ["requested": false, "app": "not_installed"]
        if let command = installer.updateCommand { reply["update_command"] = command }
        return reply
    }

    /// Where Launch Services finds the App by its bundle ID (it was moved since it was recorded).
    /// Tests name it with VIBETERM_TEST_APP_URL ("-" = none).
    static func bundleURL(_ id: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let test = environment["VIBETERM_TEST_APP_URL"] { return test == "-" ? nil : test }
        // Launch Services' own order (the first is what `open -b` opens); no AppKit in the helper.
        let urls = LSCopyApplicationURLsForBundleIdentifier(id as CFString, nil)?.takeRetainedValue() as? [URL]
        return urls?.first?.path
    }

    /// The bundle of a process of this user that runs the App: its executable is the recorded one,
    /// or one with the same name inside a bundle with the recorded bundle ID (the App was moved).
    static func runningBundle(_ record: AppRecord) -> String? {
        let expected = URL(fileURLWithPath: record.path + "/Contents/MacOS/" + record.executable).resolvingSymlinksInPath().path
        let tail = "/Contents/MacOS/" + record.executable
        for pid in Reaper.userPIDs() where pid != getpid() {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let path = String(cString: buffer)
            guard path.hasSuffix(".app" + tail) else { continue }
            let bundle = String(path.dropLast(tail.count))
            if path == expected { return bundle }
            if let id = record.bundleID, AppRecord.infoPlist(bundle)["CFBundleIdentifier"] as? String == id { return bundle }
        }
        return nil
    }
}
