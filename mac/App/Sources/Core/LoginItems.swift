import AppKit
import Foundation
import ServiceManagement
import VibeHostCore

/// "Open at Login" (SMAppService.mainApp) behind a protocol, so every status can be tested
/// (D1 应修 4 / D4 应修 7, 14).
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
    func openSettings()
}

struct SystemLoginItem: LoginItemService {
    var status: SMAppService.Status { SMAppService.mainApp.status }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// The toggle's state as the menu shows it.
enum LoginItemState: Equatable {
    case off, on
    /// Registered, waiting for the user's approval in System Settings › General › Login Items.
    case needsApproval
}

/// Keeps `~/.local/share/vibeterm/.login-item-app` (what `vibeterm doctor` reads) in step with
/// the system's own state, at every refresh: switched off in System Settings, the marker goes.
struct LoginItemController {
    let service: LoginItemService
    let marker: String
    let bundlePath: String

    @discardableResult
    func sync(updateMarker: Bool = true) -> LoginItemState {
        let fm = FileManager.default
        switch service.status {
        case .enabled:
            let want = bundlePath + "\n"
            if updateMarker, (try? String(contentsOfFile: marker, encoding: .utf8)) != want, fm.fileExists(atPath: (marker as NSString).deletingLastPathComponent) {
                try? want.write(toFile: marker, atomically: true, encoding: .utf8)
            }
            return .on
        case .requiresApproval:
            if updateMarker { _ = unlink(marker) }
            return .needsApproval
        default:
            if updateMarker { _ = unlink(marker) }
            return .off
        }
    }

    /// Turns it on or off. Returns the state and, on failure, the message to show.
    func set(_ on: Bool) -> (LoginItemState, String?) {
        var message: String?
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            message = on ? String(localized: "没能打开「登录时启动」。请在「系统设置 › 通用 › 登录项」里允许 \(AppName.value)。")
                         : String(localized: "没能关闭「登录时启动」。请在「系统设置 › 通用 › 登录项」里关闭。")
        }
        let state = sync()
        if on && state == .needsApproval {
            message = String(localized: "请在「系统设置 › 通用 › 登录项」里允许 \(AppName.value)，「登录时启动」才会生效。")
        } else if !on && state != .off {
            message = String(localized: "没能关闭「登录时启动」。请在「系统设置 › 通用 › 登录项」里关闭。")
        } else if on && state != .on {
            message = String(localized: "没能打开「登录时启动」。请在「系统设置 › 通用 › 登录项」里允许 \(AppName.value)。")
        }
        return (state, message)
    }

    /// Uninstall has already removed the marker. Never recreate it here.
    func removeForUninstall() -> Bool {
        switch service.status {
        case .notRegistered, .notFound: break
        default:
            do { try service.unregister() } catch { return false }
            let current = service.status
            guard current == .notRegistered || current == .notFound else { return false }
        }
        return unlink(marker) == 0 || errno == ENOENT
    }
}

/// The App's name from Info.plist (available to the shared code without AppInfo).
enum AppName {
    static var value: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Kitestring" }
}

/// Build 109 (M6a, Astra r1): whether the setup assistant turns 登录时启动 on by itself — once
/// (`key` keeps that it was decided), and only on a genuinely new install: nothing of an earlier
/// helper install was there when this launch began (`freshInstall`), the person never touched the
/// toggle (`userSetKey`), the system has no login item for the App in any state (`.notRegistered`:
/// an opt-out or a pending approval is left alone), and the App sits in an Applications folder.
enum LoginItemDefault {
    static let key = "KiteLoginItemDefaultApplied"
    /// Set whenever the person changes the toggle (menu or setup assistant).
    static let userSetKey = "KiteLoginItemUserSet"

    /// The verdict of this account's first launch of a build that knows it (Astra r2): taken once,
    /// first thing at launch, and kept, so nothing a launch creates later (the desktop or helper
    /// state folder, the install itself) can turn a new install into an "upgrade".
    static let firstLaunchKey = "KiteFirstLaunchFresh"
    @discardableResult
    static func recordFirstLaunch(_ defaults: UserDefaults = .standard, home: String = NSHomeDirectory(),
                                  stateDir: String = Installer().stateDir) -> Bool {
        if let kept = defaults.object(forKey: firstLaunchKey) as? Bool { return kept }
        let fresh = freshInstall(home: home, stateDir: stateDir)
        defaults.set(fresh, forKey: firstLaunchKey)
        return fresh
    }

    /// No trace of an earlier install for this account, judged only by files an earlier install
    /// (never a launch's own startup) leaves: the helper's install marker, the App record an
    /// earlier App launch wrote, paired devices, a Kitestring key in authorized_keys. Folders do
    /// not count (Astra r2: the desktop service creates the state folder at startup).
    static func freshInstall(home: String, stateDir: String) -> Bool {
        let fm = FileManager.default
        let share = home + "/.local/share/vibeterm"
        for path in [share + "/.installed-by-vibeterm", share + "/.app-bundle.json", stateDir + "/devices.json"]
            where fm.fileExists(atPath: path) { return false }
        if let keys = try? String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8), keys.contains("vibeterm:") { return false }
        return true
    }

    static func shouldTurnOn(freshInstall: Bool, userSet: Bool, status: SMAppService.Status, location: InstallLocation) -> Bool {
        freshInstall && !userSet && status == .notRegistered && location == .applications
    }
}
