import AppKit
import Combine
import Foundation
import notify
import Sparkle
import VibeHostCore

/// Sparkle 2. Feed and public key come from Info.plist (SUFeedURL / SUPublicEDKey, filled from
/// mac/App/Identity.xcconfig). Without both, the updater never starts and the menu item says
/// "not configured". System profiling stays off (SUEnableSystemProfiling is not set): the privacy
/// policy says update checks carry no system information.
///
/// Build 80 (docs/MAC_APP.md §4b): SUEnableAutomaticChecks and SUAutomaticallyUpdate are YES, so
/// by default Sparkle checks on its own schedule and downloads updates in the background without
/// asking; a choice the user made before (Sparkle's permission prompt of earlier builds, or the
/// menu's 自动更新) is kept in the App's defaults and wins over the Info.plist. The downloaded
/// update is installed as soon as the App is idle (UpdateInstallGate) instead of at the next quit;
/// Sparkle then relaunches the App quietly (QuietRelaunch: no setup assistant). The phone can ask
/// for a check now (`app_update`, AppUpdateSignal). After an update the new App's first launch
/// updates the helper itself (AppModel.launch → HelperLaunch); sessions keep running throughout.
final class UpdaterModel: NSObject, ObservableObject, SPUUpdaterDelegate {
    let configured: Bool
    /// Sparkle's own answer (false while a check or an update is under way).
    @Published var canCheck = true
    /// Automatic checks and automatic download + install, both on (the menu's 自动更新).
    @Published private(set) var automatic = false
    private var controller: SPUStandardUpdaterController?
    private var observations: [AnyCancellable] = []
    private var gate = UpdateInstallGate()
    private var installHandler: (() -> Void)?
    private var retryTimer: Timer?
    private var notifyToken: Int32 = NOTIFY_TOKEN_INVALID

    override init() {
        let key = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").trimmingCharacters(in: .whitespaces)
        let feed = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "").trimmingCharacters(in: .whitespaces)
        configured = !key.isEmpty && feed.hasPrefix("https://")
        super.init()
        guard configured else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        controller.startUpdater()
        let updater = controller.updater
        observations = [
            updater.publisher(for: \.canCheckForUpdates).receive(on: DispatchQueue.main)
                .sink { [weak self] value in self?.canCheck = value },
            updater.publisher(for: \.automaticallyChecksForUpdates)
                .combineLatest(updater.publisher(for: \.automaticallyDownloadsUpdates))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] checks, downloads in self?.automatic = checks && downloads },
        ]
        observePhone()
        observeActivity()
        // Started by the helper for a phone's request (`open -g … --args --kite-check-for-updates`).
        if CommandLine.arguments.contains(AppUpdateSignal.launchArgument) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.phoneRequested() }
        }
    }

    deinit {
        if notifyToken != NOTIFY_TOKEN_INVALID { notify_cancel(notifyToken) }
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func check() { controller?.checkForUpdates(nil) }

    /// The menu's 自动更新: on = check automatically and download + install automatically; off =
    /// no automatic checks at all (检查更新… still works). Sparkle stores both in the App's defaults.
    func setAutomatic(_ on: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = on
        updater.automaticallyDownloadsUpdates = on
        if on { attemptInstall() }
    }

    // MARK: SPUUpdaterDelegate

    /// An update was downloaded in the background: take over installing it (YES), as soon as the
    /// App is idle. Sparkle would otherwise install it only at the next quit.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        installHandler = immediateInstallHandler
        gate.updateReady()
        AppModel.writeLog(["app update \(AppInfo.version) (\(AppInfo.build)) → \(item.displayVersionString) (\(item.versionString)) downloaded; installs when idle"])
        attemptInstall()
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { QuietRelaunch.mark() }

    /// The cycle ended with an error (the installer connection was lost, the user cancelled an
    /// authorization): Sparkle let go of the update, so its install handler does nothing now. Forget
    /// it, so the retry timer stops and the next phone request starts a fresh check. A cycle that
    /// ends without an error keeps a prepared update waiting (Sparkle installs it on quit too).
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { abandonPreparedUpdate(error) }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if let error { abandonPreparedUpdate(error) }
    }
    private func abandonPreparedUpdate(_ error: Error) {
        let code = (error as NSError).code
        guard installHandler != nil, code != Int(SUError.noUpdateError.rawValue) else { return }
        installHandler = nil
        gate.updateAbandoned()
        stopRetry()
        AppModel.writeLog(["app update: Sparkle ended the update (\((error as NSError).domain) \(code)); the next check starts again"])
    }

    // MARK: installing when idle

    private func attemptInstall() {
        // Read live: the published `automatic` follows Sparkle a run-loop turn later.
        guard installHandler != nil, controller?.updater.automaticallyDownloadsUpdates == true else { stopRetry(); return }
        switch gate.decide(currentActivity(), at: Date()) {
        case .nothing:
            stopRetry()
        case .install:
            AppModel.writeLog(["app update: installing now (the App relaunches; sessions keep running)"])
            QuietRelaunch.mark()
            installHandler?()
            scheduleRetry()   // only matters if the quit Sparkle started was cancelled
        case .wait:
            scheduleRetry()
        }
    }

    private func currentActivity() -> UpdateInstallGate.Activity {
        MainActor.assumeIsolated {
            let windowOpen = NSApp.modalWindow != nil
                || NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
            let dictation = DictationController.shared
            return UpdateInstallGate.Activity(windowOpen: windowOpen, menuOpen: AppModel.shared.menuOpen,
                                              appBusy: AppModel.shared.busy,
                                              dictationBusy: dictation.working || dictation.download != nil,
                                              installLocked: Installer().installLockHeld)
        }
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        let timer = Timer(timeInterval: UpdateInstallGate.retryInterval, repeats: true) { [weak self] _ in self?.attemptInstall() }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }
    private func stopRetry() { retryTimer?.invalidate(); retryTimer = nil }

    /// A window closing or the menu closing restarts the quiet period.
    private func observeActivity() {
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification, NSMenu.didEndTrackingNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.gate.noteActivity(at: Date()) }
        }
    }

    // MARK: the phone's request (`app_update`)

    /// Both channels carry the same fixed name; delivered immediately even though a menu bar App is
    /// almost never the active one (distributed notifications are held for inactive Apps otherwise).
    private func observePhone() {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(phoneNotification(_:)),
                                                            name: Notification.Name(AppUpdateSignal.name), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
        notify_register_dispatch(AppUpdateSignal.name, &notifyToken, DispatchQueue.main) { [weak self] _ in self?.phoneRequested() }
    }
    @objc private func phoneNotification(_ notification: Notification) { phoneRequested() }

    /// Check in the background now (no window; with automatic updates on, Sparkle downloads and
    /// the gate installs). An update already waiting is installed instead, when the App is idle.
    func phoneRequested() {
        guard gate.acceptRequest(at: Date()) else { return }   // both channels arrive: one check
        if installHandler != nil { attemptInstall(); return }
        guard let updater = controller?.updater, !updater.sessionInProgress else { return }
        updater.checkForUpdatesInBackground()
    }
}
