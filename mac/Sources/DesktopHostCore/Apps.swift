import AppKit
import Foundation

/// An installed app the phone may pick as a favourite and launch (docs/DESKTOP.md §4.3 `apps`).
public struct DesktopApp: Equatable, Sendable {
    public let bundleID: String
    public let name: String
    public let path: String
    public init(bundleID: String, name: String, path: String) { self.bundleID = bundleID; self.name = name; self.path = path }
}

/// Installed apps, launching by bundle id, and the System Settings panes the phone may open. Only
/// an installed app is ever launched, by its bundle id; never a path, a URL or arguments from the phone.
public enum DesktopApps {
    /// Where apps are looked for (one level of folders below each, as /Applications/Utilities).
    public static func defaultRoots(home: String = NSHomeDirectory()) -> [String] {
        ["/Applications", "/System/Applications", "/System/Applications/Utilities", home + "/Applications"]
    }

    /// At most this many apps in one `apps` answer.
    public static let maxListed = 600

    /// A bundle identifier as the phone may send it: letters, digits, `.`, `-`, `_`, at most 255,
    /// not starting or ending with a dot (no path, no URL, no whitespace).
    public static func isValidBundleID(_ s: String) -> Bool {
        guard (1...255).contains(s.utf8.count), !s.hasPrefix("."), !s.hasSuffix("."), !s.contains("..") else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "." || c == "-" || c == "_"
        }
    }

    /// Regular apps under `roots` (and one folder deeper), by bundle id (the first found wins),
    /// sorted by name. Agents and background-only apps are left out.
    public static func installed(roots: [String] = defaultRoots(), fileManager: FileManager = .default) -> [DesktopApp] {
        var seen = Set<String>(), out: [DesktopApp] = []
        func visit(_ dir: String, depth: Int) {
            guard out.count < maxListed, let names = try? fileManager.contentsOfDirectory(atPath: dir) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                let path = dir + "/" + name
                if name.hasSuffix(".app") {
                    if let app = read(path), !seen.contains(app.bundleID) { seen.insert(app.bundleID); out.append(app) }
                } else if depth == 0 {
                    var isDir: ObjCBool = false
                    if fileManager.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { visit(path, depth: 1) }
                }
            }
        }
        for root in roots { visit(root, depth: 0) }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// An app bundle's id and name from its Info.plist; nil for agents and background-only apps.
    public static func read(_ path: String) -> DesktopApp? {
        guard let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist") as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, isValidBundleID(id) else { return nil }
        if (info["LSUIElement"] as? Bool) == true || (info["LSUIElement"] as? String) == "1" || (info["LSBackgroundOnly"] as? Bool) == true { return nil }
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
            ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return DesktopApp(bundleID: id, name: name, path: path)
    }

    /// Apps known not to take events posted to their process while in the background (Chromium
    /// and Electron): they get "activate, then post" (docs/DESKTOP.md §5 不抢前台). Unverified on a
    /// Mac with the grants; the list errs on the side of activating.
    public static let frontOnly: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.anthropic.claudefordesktop", "com.tinyspeck.slackmacgap",
    ]

    /// Build 107 (R1-B): remote-desktop clients, whose window shows another computer. Typed text
    /// goes to them as real key events (a client forwards key codes, not Unicode strings) through
    /// the system event stream with the client in front, and what is focused inside cannot be read
    /// by AX (focus answers `unknown`). Data, by bundle id; the sources of the ids are in the build
    /// 107 notes (docs/releases/1.0.6-107-mac-0.21.11.md).
    public static let remoteClients: Set<String> = [
        "com.apple.ScreenSharing",                                     // Apple Screen Sharing (on this Mac)
        "com.p5sys.jump.mac.viewer.web", "com.p5sys.jump.mac.viewer",  // Jump Desktop (direct, App Store)
        "com.edovia.screens.5", "com.edovia.screens4.mac",             // Screens 5 (likely), Screens 4
        "com.realvnc.vncviewer", "com.realvnc.rvncconnect",            // RealVNC Viewer 7, Connect Viewer 8
        "com.carriez.rustdesk",                                        // RustDesk
        "com.teamviewer.TeamViewer", "com.teamviewer.TeamViewerQS",    // TeamViewer, QuickSupport
        "com.philandro.anydesk",                                       // AnyDesk
        "tv.parsec.www",                                               // Parsec
        "com.microsoft.rdc.macos",                                     // Microsoft Remote Desktop / Windows App
        "com.netease.uuremote",                                        // UU远程
        "com.youqu.todesk.mac",                                        // ToDesk
        "com.oray.remote",                                             // 向日葵控制端
        "com.splashtop.stb.macosx", "com.splashtop.stp.macosx",        // Splashtop Business, Personal
    ]
    /// AX roles that are another computer's screen drawn in a window (Apple's Screen Sharing).
    public static let remoteScreenRoles: Set<String> = ["AXSharedScreen"]

    public static func isRemoteClient(bundleID: String?) -> Bool { bundleID.map(remoteClients.contains) ?? false }

    /// `frontOnly`, a remote-desktop client (`remoteClients`), or a Chromium-family app (`isChromium`).
    public static func needsFront(bundleID: String?, bundlePath: String?) -> Bool {
        if let bundleID, frontOnly.contains(bundleID) || remoteClients.contains(bundleID) { return true }
        guard let bundlePath else { return false }
        return isChromium(bundleID: nil, bundlePath: bundlePath)
    }

    /// Build 103 (P0-4): apps the phone never quits: Kitestring itself, Finder, the login window
    /// and the system's own UI (Dock, menu bar, Control Center, Notification Center, Spotlight,
    /// window manager, system prompts). Only regular apps (Dock icon) are quit at all.
    public static let neverQuit: Set<String> = [
        "sh.kitestring.mac", "com.apple.finder", "com.apple.loginwindow", "com.apple.dock", "com.apple.systemuiserver",
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.Spotlight", "com.apple.WindowManager",
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent", "com.apple.coreservices.uiagent",
        "com.apple.wifi.WiFiAgent", "com.apple.screencaptureui", "com.apple.TextInputMenuAgent",
    ]

    /// Whether the phone may close this app's windows: not this process, Kitestring or the system
    /// UI in `neverQuit` (Finder's windows may: closing one loses nothing).
    public static func mayClose(bundleID: String?, pid: pid_t, own: pid_t = getpid(), ownBundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard pid > 0, pid != own else { return false }
        guard let bundleID else { return true }
        if bundleID == ownBundleID { return false }
        return bundleID == "com.apple.finder" || !neverQuit.contains(bundleID)
    }

    /// Whether the phone may ask this app to quit (`neverQuit`, this process, agents: no).
    public static func mayQuit(bundleID: String?, pid: pid_t, regular: Bool, own: pid_t = getpid(), ownBundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard pid > 0, pid != own, regular else { return false }
        guard let bundleID else { return false }
        if neverQuit.contains(bundleID) || bundleID == ownBundleID { return false }
        return true
    }

    /// Asks the app to quit, as ⌘Q would (`terminate()`, never a force quit); it may ask to save
    /// first or refuse. `requested`: the request went out.
    public static func quit(pid: pid_t, allowed: () -> Bool = { true }) -> DesktopQuitResult {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return .notRunning }
        guard mayQuit(bundleID: app.bundleIdentifier, pid: pid, regular: app.activationPolicy == .regular) else { return .refused }
        guard allowed() else { return .blocked }
        return app.terminate() ? .requested : .failed
    }

    /// Build 103 (P0-1): a Chromium-family app by its bundle's shape, not its name: the Electron
    /// framework; or a framework whose helpers include a renderer process app (`… (Renderer).app`),
    /// as Chrome, Edge, Brave and ChatGPT for Mac (bundle id com.openai.codex, its Chromium
    /// framework is called "Codex Framework") have; or an Electron-style renderer helper next to
    /// the frameworks. `frontOnly` counts too.
    public static func isChromium(bundleID: String?, bundlePath: String?) -> Bool {
        if let bundleID, frontOnly.contains(bundleID) { return true }
        guard let bundlePath else { return false }
        let fm = FileManager.default
        let frameworks = bundlePath + "/Contents/Frameworks"
        if fm.fileExists(atPath: frameworks + "/Electron Framework.framework") { return true }
        guard let items = try? fm.contentsOfDirectory(atPath: frameworks) else { return false }
        func renderer(_ dir: String) -> Bool {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).contains { $0.hasSuffix("(Renderer).app") }
        }
        if items.contains(where: { $0.hasSuffix("(Renderer).app") }) { return true }
        for item in items where item.hasSuffix(".framework") {
            let base = frameworks + "/" + item
            if renderer(base + "/Helpers") || renderer(base + "/Versions/Current/Helpers") { return true }
        }
        return false
    }
}

/// The System Settings panes the phone may open (`open_settings{pane}`): a fixed list, each an
/// `x-apple.systempreferences:` link; nothing else is ever opened.
public enum DesktopSettingsPane: String, CaseIterable, Sendable {
    case screenRecording = "screen_recording", accessibility, sharing, displays, lockScreen = "lock_screen"
    case loginItems = "login_items", softwareUpdate = "software_update", general

    public var url: URL {
        let s: String
        switch self {
        case .screenRecording: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .accessibility: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .sharing: s = "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
        case .displays: s = "x-apple.systempreferences:com.apple.Displays-Settings.extension"
        case .lockScreen: s = "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension"
        case .loginItems: s = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        case .softwareUpdate: s = "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"
        case .general: s = "x-apple.systempreferences:com.apple.systempreferences.GeneralSettings"
        }
        return URL(string: s)!
    }

    /// System Settings' bundle id: its window is what the phone attaches to after `open_settings`.
    public static let settingsBundleID = "com.apple.systempreferences"
}

public enum DesktopLaunchError: Error, Equatable {
    /// No installed app with that bundle id (or not an app bundle).
    case notFound
    case failed
}
