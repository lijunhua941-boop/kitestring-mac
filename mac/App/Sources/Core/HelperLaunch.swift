import Foundation
import VibeHostCore

/// What the App does with the helper when it starts (docs/MAC_APP.md §4), outside the UI so the
/// tests run it as it is: take an existing install over as it is, update an older helper from
/// this bundle, record the pairing scheme, start the session service.
struct HelperLaunch {
    struct Options {
        var bundlePath: String
        /// KITE_URL_SCHEME of this build (Info.plist KiteURLScheme): the pairing link's scheme.
        var urlScheme: String
        /// Launched by the login item (not by the user).
        var atLogin = false
        /// D1 应修 16 (default on): at a login launch, when the command-line install's Terminal
        /// login item is there (`.login-item-installed`), leave starting the service to it, so the
        /// sessions keep Terminal as their responsible process (its folder grants) and Claude Code
        /// does not stop at a new folder prompt. The App then only shows the running service.
        var deferToTerminalLoginItem = true
    }

    struct Report {
        var statusBefore: InstallStatus
        var update: InstallReport?
        var updateError: Error?
        var schemeError: Error?
        var started = false
        var startError: Error?
        /// The owner stopped the service: it is not started by an App launch or an update.
        var keptStopped = false
        /// The service was left to the Terminal login item (Options.deferToTerminalLoginItem).
        var deferred = false
        var installed: Bool { update != nil }
    }

    let options: Options
    var installer = Installer()

    /// The command-line install's own login item (System Events, `vibeterm-start.command`).
    var terminalLoginItemPresent: Bool {
        LoginHealth.terminalRecorded(home: installer.home)
    }

    func run() -> Report {
        let source = try? InstallSource.bundle(options.bundlePath)
        let before = installer.status(source: source)
        var report = Report(statusBefore: before)
        // Update only an install that is ours and answers with an older version; anything else
        // (foreign, incomplete, broken, unknown version) waits for the user's "Repair" in step 3.
        if before.state == .managed, let version = before.version, Installer.isOlder(version, than: KiteHelper.version), let source {
            do { report.update = try installer.install(from: source) } catch { report.updateError = error }
        }
        let after = installer.status(source: source)
        guard after.state == .managed else { return report }
        // Adopting or updating: the pairing QR code must open this build's iPhone App.
        do { try KiteHelper.setPairScheme(options.urlScheme) } catch { report.schemeError = error }
        // Build 80: this App manages the helper (`app_update` finds it by this record), also for an
        // adopted command-line install (never from a disk image or a translocated copy).
        installer.recordApp(bundle: options.bundlePath)
        if options.atLogin && options.deferToTerminalLoginItem && terminalLoginItemPresent && !KiteHelper.server().running {
            report.deferred = true
            return report
        }
        do { report.started = try KiteHelper.startServer(automatic: true); report.keptStopped = !report.started } catch { report.startError = error }
        return report
    }

    /// A paired phone asked for the stopped service (`service_start`): true once per fresh request
    /// file. Someone's explicit wish, so it also ends an owner's stop.
    static func takeServiceRequest() -> Date? { ServiceStart.taken(state: ServiceStart.stateDirectory) }

    /// Install or repair from the bundle (step 3), then the scheme and the service.
    static func installNow(bundlePath: String, urlScheme: String, installer: Installer = Installer()) -> (InstallReport?, Error?) {
        do {
            let report = try installer.install(from: InstallSource.bundle(bundlePath))
            try? KiteHelper.setPairScheme(urlScheme)
            do { try KiteHelper.startServer(automatic: true) }
            catch { return (report, error) } // Installation completed. Only the start needs retrying.
            return (report, nil)
        } catch { return (nil, error) }
    }
}

/// A service transition resolves its own notice, never an unrelated update or device error.
struct ServiceNotices {
    enum Action { case start, stop, stopPending, other }
    private var action: String?, service: String?
    private var transition = Action.start, actionLast = false
    private var failedAt = Date.distantPast
    var message: String? { actionLast ? (action ?? service) : (service ?? action) }

    mutating func finish(_ kind: Action, error: String?, at now: Date = Date()) {
        if kind == .other { action = error }
        else { service = error; transition = kind; failedAt = now }
        if error != nil { actionLast = kind == .other }
    }
    mutating func observe(_ server: ServerSummary, sampledAt: Date, stoppedAt: Date?) {
        guard service != nil, sampledAt >= failedAt else { return }
        // An earlier stop is still on disk if a later explicit start failed.
        // Only a NEW stop (or a confirmed running service) resolves the error.
        if transition == .start && (server.running || (stoppedAt ?? .distantPast) > failedAt) { service = nil }
        if (transition == .stop || transition == .stopPending) && server.knownStopped { service = nil }
        if transition == .stopPending && server.running && stoppedAt == nil { service = nil }
    }
    static func describe(_ error: Error, kind: Action, stopRetained: Bool) -> (Action, String) {
        if kind == .stop && hostErrorDetail(error) == "timeout" && stopRetained {
            return (.stopPending, String(localized: "已保留停止请求，尚未确认服务已停止。"))
        }
        return (kind, HelperText.error(error))
    }
}
