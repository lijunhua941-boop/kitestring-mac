import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The two macOS grants as DesktopService sees them (docs/DESKTOP.md §3).
public struct DesktopPermissions: Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var postEvents: Bool
    public init(screenRecording: Bool, accessibility: Bool, postEvents: Bool) {
        self.screenRecording = screenRecording; self.accessibility = accessibility; self.postEvents = postEvents
    }
    /// Whether input may be posted at all (either grant lets CGEvent through).
    public var canPostInput: Bool { accessibility || postEvents }
    var json: [String: Any] { ["screen_recording": screenRecording, "accessibility": accessibility, "post_events": postEvents] }
}

public struct DesktopDisplay: Equatable, Sendable {
    public let id: CGDirectDisplayID
    /// Global, top-left origin, points.
    public let frame: CGRect
    public let scale: Double
    public let main: Bool
    public init(id: CGDirectDisplayID, frame: CGRect, scale: Double, main: Bool) { self.id = id; self.frame = frame; self.scale = scale; self.main = main }
}

/// Whether the Mac can be seen and operated at all (docs/DESKTOP.md §5「Mac 已锁定」): locked,
/// at the login window (another user, or nobody logged in on the console), or its display asleep.
/// While it is not, nothing is captured and no input is accepted.
public struct DesktopMacState: Equatable, Sendable {
    public var locked: Bool
    /// `screen_locked`, `login_window`, `display_asleep` (nil when not locked).
    public var reason: String?
    public init(locked: Bool, reason: String? = nil) { self.locked = locked; self.reason = locked ? reason : nil }
    public static let unlocked = DesktopMacState(locked: false)

    /// From the session dictionary (`CGSessionCopyCurrentDictionary`) and the main display.
    public static func current() -> DesktopMacState {
        classify(session: CGSessionCopyCurrentDictionary() as? [String: Any], displayAsleep: { CGDisplayIsAsleep(CGMainDisplayID()) != 0 })
    }

    /// The state from a session dictionary (checks feed their own).
    public static func classify(session: [String: Any]?, displayAsleep: () -> Bool) -> DesktopMacState {
        guard let session else { return DesktopMacState(locked: true, reason: "login_window") }
        // Off the console wins over the lock flag: a locked session another user switched away from
        // (fast user switching) is not this user's lock screen on the display.
        if (session[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue == false { return DesktopMacState(locked: true, reason: "login_window") }
        if (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true { return DesktopMacState(locked: true, reason: "screen_locked") }
        if displayAsleep() { return DesktopMacState(locked: true, reason: "display_asleep") }
        return .unlocked
    }
}

/// Whether a window still exists, for the frame journal (review 3 #2): `unknown` when that cannot
/// be established (the window list unavailable, its entry incomplete), never taken as "gone".
public enum DesktopWindowPresence: Equatable {
    /// There, owned by the asked-for process.
    case present(DesktopWindows.Info)
    /// Not in a complete window list (or owned by another process now); `processGone`: the asked-for
    /// process no longer exists either.
    case absent(processGone: Bool)
    case unknown
}

public struct DesktopThumbnail: Sendable {
    public let jpeg: Data
    public let width: Int
    public let height: Int
    public init(jpeg: Data, width: Int, height: Int) { self.jpeg = jpeg; self.width = width; self.height = height }
}

/// Everything DesktopService touches on the Mac, so a session runs in tests without any grant
/// (desktop-host-tests) and the dev host can confine input to its own windows.
/// Build 103 (P0-4): what a close of a window did.
/// `blocked`: `allowed()` said no right before the press (the Mac locked or the phone left); never sent.
/// Build 105: `requested`: the press was sent but the app did not confirm it in time (a napped or
/// busy app); the phone treats it as sent and checks the list (iPhone builds 103+ already read it).
public enum DesktopCloseResult: String, Sendable { case closed, requested, noCloseButton = "no_close_button", failed, refused, blocked }
/// Build 103 (P0-4): what a quit of an app did (`requested`: the app was asked; it may still ask to save).
public enum DesktopQuitResult: String, Sendable { case requested, refused, notRunning = "not_running", failed, blocked }

public protocol DesktopEnvironment: AnyObject {
    func permissions() -> DesktopPermissions
    func displays() -> [DesktopDisplay]
    /// Front to back (docs/DESKTOP.md §4.4 `windows`).
    func windows() -> [DesktopWindows.Info]
    func window(_ id: CGWindowID) -> DesktopWindows.Info?
    /// 64 × 64 px PNG of the app's icon.
    func icon(bundleID: String) -> Data?
    /// Review 4 (#1): `mayCapture` is asked right before the screenshot starts, after every await
    /// that comes before it (the window enumeration); false: no screenshot is taken (the Mac
    /// locked, or the batch was cancelled, meanwhile).
    func thumbnail(window: CGWindowID, width: Int, mayCapture: @escaping @Sendable () -> Bool) async -> DesktopThumbnail?
    /// A capture source for the target, or nil when Screen Recording is not allowed.
    func makeSource(target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) -> DesktopFrameSource?
    /// Called on every window watch (P1: un-minimize, activate, raise).
    func bringForward(_ window: DesktopWindows.Info)
    /// The dev host allows its own windows only; the App allows every target.
    func allowsInput(_ window: DesktopWindows.Info?) -> Bool
    /// Right before an event for a watched window: makes sure it reaches that window and no other
    /// app's (review H4). `.hid`: the window's app is activated and the window raised when it is
    /// not front-most; `.pid`: for keys and text, the window is made its app's key window (AX,
    /// the app stays in the background). False: it could not be made sure; the event is dropped.
    func prepareInput(_ window: DesktopWindows.Info?, keyboard: Bool, delivery: DesktopInput.Delivery) -> Bool
    /// Before a pointer event at `point`: a click, press or scroll needs the watched window
    /// topmost there (and its app active, for a click); false = drop it.
    func prepareInput(_ window: DesktopWindows.Info?, event: DesktopInputEvent, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool
    /// Build 97 (A2/B1): for a pointer move or scroll, whether `window` receives it at `point`
    /// now; one check, never bringing anything forward or waiting (the session activates the
    /// window off its queue when this says no).
    func motionReady(_ window: DesktopWindows.Info?, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool
    func post(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery)
    /// Build 107 (Astra r4 #3, #9): `post` that says whether anything was posted (false: an event
    /// could not be made, or the environment refused it).
    @discardableResult func postChecked(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool
    /// false: nothing was posted (an event could not be made).
    @discardableResult func text(_ text: String, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool
    /// Build 99 diagnostics (desktop.log, never content): in one word, why `prepareInput` or
    /// `motionReady` just said no for `window` (`at`: a pointer event's point; nil: keys, text).
    func inputRefusal(_ window: DesktopWindows.Info?, keyboard: Bool, at point: CGPoint?, delivery: DesktopInput.Delivery) -> String
    /// Build 110: another window of the watched window's own app on top at `point` (a sign-in
    /// popup, a dialog or a bubble the single-window picture does not show), or nil.
    func coveringWindow(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID?
    /// 0.28.0: the same for a window of another app (a system question, a reminder): told in a field
    /// of its own, older phones follow `cover_window_id` without asking.
    func coveringOtherApp(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID?
    /// The Mac's sound can be sent (the dev host never captures it).
    var offersAudio: Bool { get }
    /// The cursor, global top-left points.
    func cursorLocation() -> CGPoint?

    // P2 (docs/DESKTOP.md §4.3): defaults below for environments that have none of it.
    /// Installed regular apps (`apps`).
    func installedApps() -> [DesktopApp]
    /// Launches the installed app with this (already validated) bundle id; never anything else.
    func launch(bundleID: String, activate: Bool, completion: @escaping (Result<pid_t, DesktopLaunchError>) -> Void)
    /// Opens one System Settings pane of the fixed list.
    func open(settings pane: DesktopSettingsPane) -> Bool
    /// The usable part (no menu bar, no Dock) of the display a frame is on, global top-left points.
    func visibleFrame(containing rect: CGRect) -> CGRect?
    /// Moves and resizes a window (Accessibility); its frame afterwards (an app may refuse a size),
    /// nil when it cannot be done.
    func setFrame(_ window: DesktopWindows.Info, to frame: CGRect) -> CGRect?
    /// Un-minimizes a window without activating its app or raising it (watch with `raise: false`).
    func unminimize(_ window: DesktopWindows.Info)
    /// Whether this window's app takes only events to the front app ("activate, then post").
    func needsFront(_ window: DesktopWindows.Info) -> Bool
    /// The focused text element of the window's app, global points (Accessibility).
    func focusedTextRect(_ window: DesktopWindows.Info) -> CGRect?
    /// P0-5 (build 99): the text element at a point of the window (a click just went there), when
    /// the app does not report its focused element; nil: not text.
    func textRect(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect?
    /// System prompts on screen, and the watched app's sheets and dialogs.
    func dialogs(watching: DesktopWindows.Info?) -> [DesktopDialog]
    /// Build 103 (P0-1): the focused text element with what the check saw (content-free), and the
    /// same for the element at a point; `watchBegan` / `watchEnded` expose a Chromium app's page.
    func focusProbe(_ window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?)
    func textProbe(at point: CGPoint, in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?)
    func focusWatchBegan(_ window: DesktopWindows.Info)
    func focusWatchEnded(pid: pid_t)
    /// Build 129: the window a click at a point of a whole display went to (nil: not known).
    func windowUnder(_ point: CGPoint) -> DesktopWindows.Info?
    /// Astra r11: what typed text is going into right now, for the phone's echo (`text_done.field`):
    /// "plain" (the app's focused element is known and is no password field, secure keyboard entry
    /// off), "secure" (a password field, or secure keyboard entry on), "unknown".
    /// Astra r14: every read within `deadline` (host µs); not answered by then: "unknown".
    func typedField(_ window: DesktopWindows.Info, deadline: UInt64) -> String
    /// Build 129: the app's own focused element is a password field (its subrole, read by `deadline`;
    /// not answered by then: false).
    func inPasswordField(_ window: DesktopWindows.Info, deadline: UInt64) -> Bool
    /// Secure keyboard entry is on (a password field has the keyboard somewhere on this Mac).
    func secureInputOn() -> Bool
    /// A whole display's typing goes to the front app: "secure" when its focused element is a
    /// password field (or secure keyboard entry is on), otherwise "unverified".
    func frontTypedField(deadline: UInt64) -> String
    /// Build 103 (P0-4): presses the window's own close button (its app may ask to save first).
    /// Codex b103 r2 #1: `allowed()` is asked immediately before the press (nothing pressed when false).
    func closeWindow(_ window: DesktopWindows.Info, allowed: () -> Bool) -> DesktopCloseResult
    /// Build 103 (P0-4): asks the app that owns `pid` to quit (as ⌘Q: it may ask to save, or refuse).
    func quitApp(pid: pid_t, allowed: () -> Bool) -> DesktopQuitResult
    /// Build 105 (Codex b105 r4 #1): when `pid`'s process started (the identity of one launch); nil
    /// when there is no such process. Close and quit act only when this matches the offered launch.
    func processStart(_ pid: pid_t) -> Double?
    /// The pasteboard `paste` and `copy` use.
    func pasteboard() -> DesktopPasteboard?

    // Review 2 and the P2 additions (docs/DESKTOP.md §4.3, §6).
    /// Whether this target may be watched at all (the dev host: its own windows only). Asked on
    /// every watch, retargets included (review 2 B2).
    func allowsWatch(_ target: DesktopTarget, window: DesktopWindows.Info?) -> Bool
    /// Whether a key posted now would reach `window` (its app's focused window, by window id; for
    /// `.hid` also the front app). Unknown counts as no (review 2 B3). Asked again before every
    /// chunk of a long text.
    func isRecipient(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool
    /// Astra r2 #4: cheap, right before a key: by HID, the window's app is still the one in front.
    func stillFront(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool
    /// No key or mouse press on the Mac other than ones this service posted since `micros` (host
    /// clock): a pasteboard change after the ⌘C is then that ⌘C's (review 2 B8).
    func inputQuiet(since micros: UInt64) -> Bool
    /// Locked, login window, display asleep (docs/DESKTOP.md §5).
    func macState() -> DesktopMacState
    /// Calls `changed` (any thread) when the lock or display state may have changed; the returned
    /// object keeps the observation alive. nil: none (the session also checks once a second).
    /// Review 4 (#2): the event carries the state it means (locked on a lock, unlocked on an
    /// unlock, asleep on display sleep); nil when it implies none (wake, session switch): the
    /// state is then read when the event comes, never later on the session queue.
    func observeMacState(_ changed: @escaping (DesktopMacState?) -> Void) -> AnyObject?
    /// Keeps the display from sleeping while true (a phone is watching).
    func holdDisplayAwake(_ hold: Bool)

    // Review 3
    /// Whether window `id` of process `pid` still exists (the frame journal's recovery).
    func windowPresence(_ id: CGWindowID, pid: pid_t) -> DesktopWindowPresence

    // 远程解锁 (docs/DESKTOP.md §5「远程解锁」)
    /// The lock screen to type the owner's password into, one per attempt; nil: this host never
    /// unlocks (the dev host, older environments), and `unlock` is not advertised.
    func lockScreen() -> DesktopLockScreen?
    /// Build 107 (R1-B): the window is a remote-desktop client's (`DesktopApps.remoteClients`).
    func isRemoteClient(_ window: DesktopWindows.Info) -> Bool
    /// Build 107 (R1-B): the Mac's keyboard layout, reversed (nil: none readable).
    func keyLayout() -> DesktopKeyLayout?
    /// Astra r12 #3: the input source's generation (changes whenever the layout may have).
    func keyLayoutGeneration() -> Int
    /// Build 107 (R1-B): characters as real key presses (`DesktopInput.keys`).
    @discardableResult func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool
    /// Build 107 (R1-C): the Mac's cursor now.
    func cursorShape() -> DesktopCursorShape
    /// 0.28.0: the Mac's cursor as a picture; answers on any thread, later, nil when there is none.
    func cursorImage(_ done: @escaping @Sendable (DesktopCursorImage?) -> Void)
    /// 0.28.0: the Mac's sound; nil: this environment has none.
    func makeAudio() -> DesktopAudioSource?
    /// 0.28.0: one of the desktop's own gestures; false: it could not be done.
    func perform(_ action: DesktopSystemAction) -> Bool
    /// Build 108 (R2-B): whether input may be posted (`permissions().canPostInput`, cheaper).
    func canPostInput() -> Bool
    /// Build 108 (R2-B): right before a press is posted (its window checked ready already): false
    /// when it would land elsewhere now (another app in front; a window at the point other than the
    /// watched one and `authorized`, the window its check found taking the press).
    func pressStillReceives(_ window: DesktopWindows.Info, at point: CGPoint, authorized: CGWindowID?) -> Bool
    /// Build 108 (R2-B): the bundle id of the app in front (nil: not known).
    func frontBundleID() -> String?
}

public extension DesktopEnvironment {
    func installedApps() -> [DesktopApp] { [] }
    func launch(bundleID: String, activate: Bool, completion: @escaping (Result<pid_t, DesktopLaunchError>) -> Void) { completion(.failure(.notFound)) }
    func open(settings pane: DesktopSettingsPane) -> Bool { false }
    func visibleFrame(containing rect: CGRect) -> CGRect? { displays().first { $0.frame.intersects(rect) }?.frame }
    func setFrame(_ window: DesktopWindows.Info, to frame: CGRect) -> CGRect? { nil }
    func prepareInput(_ window: DesktopWindows.Info?, event: DesktopInputEvent, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        if case .key = event { return prepareInput(window, keyboard: true, delivery: delivery) }
        return prepareInput(window, keyboard: false, delivery: delivery)
    }
    func unminimize(_ window: DesktopWindows.Info) {}
    func motionReady(_ window: DesktopWindows.Info?, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        prepareInput(window, event: .move, at: point, delivery: delivery)
    }
    func needsFront(_ window: DesktopWindows.Info) -> Bool { false }
    func focusedTextRect(_ window: DesktopWindows.Info) -> CGRect? { nil }
    func textRect(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect? { nil }
    func focusProbe(_ window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) { (focusedTextRect(window), nil) }
    func textProbe(at point: CGPoint, in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) { (textRect(at: point, in: window), nil) }
    func focusWatchBegan(_ window: DesktopWindows.Info) {}
    func focusWatchEnded(pid: pid_t) {}
    func windowUnder(_ point: CGPoint) -> DesktopWindows.Info? { nil }
    func typedField(_ window: DesktopWindows.Info, deadline: UInt64) -> String { "unknown" }
    func inPasswordField(_ window: DesktopWindows.Info, deadline: UInt64) -> Bool { false }
    func secureInputOn() -> Bool { false }
    func frontTypedField(deadline: UInt64) -> String { secureInputOn() ? "secure" : "unverified" }
    func closeWindow(_ window: DesktopWindows.Info, allowed: () -> Bool) -> DesktopCloseResult { .failed }
    func quitApp(pid: pid_t, allowed: () -> Bool) -> DesktopQuitResult { .refused }
    func processStart(_ pid: pid_t) -> Double? { DesktopFocus.processStart(pid) }
    func dialogs(watching: DesktopWindows.Info?) -> [DesktopDialog] { [] }
    func pasteboard() -> DesktopPasteboard? { nil }
    func allowsWatch(_ target: DesktopTarget, window: DesktopWindows.Info?) -> Bool { true }
    func isRecipient(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool { true }
    func stillFront(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool { true }
    func inputQuiet(since micros: UInt64) -> Bool { true }
    func macState() -> DesktopMacState { .unlocked }
    func observeMacState(_ changed: @escaping (DesktopMacState?) -> Void) -> AnyObject? { nil }
    func holdDisplayAwake(_ hold: Bool) {}
    func windowPresence(_ id: CGWindowID, pid: pid_t) -> DesktopWindowPresence {
        if let w = window(id), w.pid == pid { return .present(w) }
        return .absent(processGone: false)
    }
    func lockScreen() -> DesktopLockScreen? { nil }
    func isRemoteClient(_ window: DesktopWindows.Info) -> Bool { DesktopApps.isRemoteClient(bundleID: window.bundleID) }
    func keyLayout() -> DesktopKeyLayout? { nil }
    func keyLayoutGeneration() -> Int { 0 }
    func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool { false }
    func postChecked(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        post(event, at: point, window: window, delivery: delivery); return true
    }
    func cursorShape() -> DesktopCursorShape { .unknown }
    func cursorImage(_ done: @escaping @Sendable (DesktopCursorImage?) -> Void) { done(nil) }
    func makeAudio() -> DesktopAudioSource? { nil }
    func perform(_ action: DesktopSystemAction) -> Bool { false }
    func canPostInput() -> Bool { permissions().canPostInput }
    func pressStillReceives(_ window: DesktopWindows.Info, at point: CGPoint, authorized: CGWindowID?) -> Bool { true }
    func frontBundleID() -> String? { nil }
    func inputRefusal(_ window: DesktopWindows.Info?, keyboard: Bool, at point: CGPoint?, delivery: DesktopInput.Delivery) -> String { "not_ready" }
    func coveringWindow(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID? { nil }
    func coveringOtherApp(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID? { nil }
    var offersAudio: Bool { true }
}

/// The real Mac. Input goes as the session asks (`.hid` after the watched window's app is
/// activated, or `postToPid`); the dev host subclasses it and forces `postToPid` on its own windows.
open class SystemDesktopEnvironment: DesktopEnvironment {
    /// Set: every event goes this way whatever the session asks (the dev host: `.pid`).
    public var forcedDelivery: DesktopInput.Delivery?
    public init(forcedDelivery: DesktopInput.Delivery? = nil) { self.forcedDelivery = forcedDelivery }
    private func effective(_ d: DesktopInput.Delivery) -> DesktopInput.Delivery { forcedDelivery ?? d }

    open func permissions() -> DesktopPermissions {
        DesktopPermissions(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
                           postEvents: CGPreflightPostEventAccess())
    }

    open func displays() -> [DesktopDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = mode.map { bounds.width > 0 ? Double($0.pixelWidth) / Double(bounds.width) : 1 } ?? 1
            return DesktopDisplay(id: id, frame: bounds, scale: scale, main: CGDisplayIsMain(id) != 0)
        }
    }

    open func windows() -> [DesktopWindows.Info] { DesktopWindows.list() }
    open func window(_ id: CGWindowID) -> DesktopWindows.Info? { DesktopWindows.info(id) }
    open func windowPresence(_ id: CGWindowID, pid: pid_t) -> DesktopWindowPresence { DesktopWindows.presence(id, pid: pid) }

    private static let iconLock = NSLock()
    private static var iconCache: [String: Data] = [:]

    open func icon(bundleID: String) -> Data? {
        Self.iconLock.lock()
        if let hit = Self.iconCache[bundleID] { Self.iconLock.unlock(); return hit }
        Self.iconLock.unlock()
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        let side = 64
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        Self.iconLock.lock(); Self.iconCache[bundleID] = png; Self.iconLock.unlock()
        return png
    }

    open func thumbnail(window id: CGWindowID, width: Int, mayCapture: @escaping @Sendable () -> Bool) async -> DesktopThumbnail? {
        guard CGPreflightScreenCaptureAccess(), mayCapture(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let window = content.windows.first(where: { $0.windowID == id }), window.frame.width > 0 else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let (w, h) = desktopFit(width: window.frame.width * Double(filter.pointPixelScale), height: window.frame.height * Double(filter.pointPixelScale),
                                boxWidth: max(16, min(width, 640)), boxHeight: 4096)
        config.width = w; config.height = h
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        // Review 4 (#1): asked again after the enumeration's await, right before the screenshot:
        // a lock (or a cancel) that came while the windows were listed starts no capture.
        guard !Task.isCancelled, mayCapture() else { return nil }
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        // In memory only: never written to disk (docs/DESKTOP.md §6).
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return DesktopThumbnail(jpeg: data as Data, width: image.width, height: image.height)
    }

    open func makeSource(target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) -> DesktopFrameSource? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        return SCKFrameSource(target: target, boxWidth: boxWidth, boxHeight: boxHeight, fps: fps)
    }

    open func bringForward(_ window: DesktopWindows.Info) { DesktopWindows.bringForward(window) }
    open func allowsInput(_ window: DesktopWindows.Info?) -> Bool { true }
    /// Build 98: a window the inventory does not offer (a hidden helper window: untitled, ordered
    /// out, unknown to Accessibility, or fully transparent) is refused even when a stale phone
    /// names it; displays and windows that are not list candidates (system prompts) are allowed.
    open func allowsWatch(_ target: DesktopTarget, window: DesktopWindows.Info?) -> Bool {
        guard case .window(let id) = target else { return true }
        return DesktopWindows.watchable(id)
    }

    open func prepareInput(_ window: DesktopWindows.Info?, keyboard: Bool, delivery: DesktopInput.Delivery) -> Bool {
        guard let window else { return true }   // a display: whatever is under the pointer
        let front = { NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid }
        // The focused window is known by its window id, never by its frame; a timeout or no
        // answer means "not known", and the key is not posted (review 2 B3).
        let focused = { DesktopWindows.isFocused(window) == true }
        switch effective(delivery) {
        case .pid:
            guard keyboard else { return true }   // a mouse event names its window
            if focused() { return true }
            DesktopWindows.focusWithinApp(window)
            return focused()
        case .hid:
            if !front() || (keyboard && !focused()) {
                DesktopWindows.bringForward(window)
                // At most 15 checks and one second (each focus check may wait for a slow app).
                let until = desktopHostMicros() &+ 1_000_000
                for _ in 0..<15 where desktopHostMicros() < until && !(front() && (!keyboard || focused())) { usleep(20_000) }
            }
            guard front() else { return false }
            // Astra r3 #4: the app in front read again after the AX query.
            return !keyboard || (focused() && front())
        }
    }

    open func stillFront(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        guard let window, effective(delivery) == .hid else { return true }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
    }

    open func isRecipient(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        guard let window else { return true }
        switch effective(delivery) {
        case .pid: return DesktopWindows.isFocused(window) == true
        // Astra r2 #4: the app in front read again after the AX query (up to 0.25 s), so a switch
        // of apps during it is seen.
        case .hid:
            let front = { NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid }
            return front() && DesktopWindows.isFocused(window) == true && front()
        }
    }

    open func inputQuiet(since micros: UInt64) -> Bool {
        // Seconds since the last press of each kind, across every source (this service's own HID
        // events included): a press after `micros` that is not ours means someone at the Mac.
        let elapsed = Double(desktopHostMicros() &- micros) / 1e6
        let kinds: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let latest = kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        // Our own ⌘C (when posted through HID) is the press at `micros` itself.
        return latest >= elapsed - 0.03
    }

    open func macState() -> DesktopMacState { DesktopMacState.current() }

    /// Kitestring for Mac: the real lock screen (the dev host overrides this with nil).
    open func lockScreen() -> DesktopLockScreen? { SystemLockScreen() }

    open func observeMacState(_ changed: @escaping (DesktopMacState?) -> Void) -> AnyObject? { DesktopMacStateObserver(changed) }

    private let awakeLock = NSLock()
    private var awakeAssertion: IOPMAssertionID?
    open func holdDisplayAwake(_ hold: Bool) {
        awakeLock.lock(); defer { awakeLock.unlock() }
        if hold, awakeAssertion == nil {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Kitestring: a phone is watching this Mac" as CFString, &id) == kIOReturnSuccess { awakeAssertion = id }
        } else if !hold, let id = awakeAssertion {
            IOPMAssertionRelease(id)
            awakeAssertion = nil
        }
    }

    open func prepareInput(_ window: DesktopWindows.Info?, event: DesktopInputEvent, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        switch event {
        case .key: return prepareInput(window, keyboard: true, delivery: delivery)
        case .click, .clickPair, .down:
            // A press reaches AppKit only through the HID tap, in the active app, on the window
            // topmost at the point (postToPid presses arrive without a window and are dropped):
            // the window is brought forward for it whatever the watch's `raise` (§6).
            guard let window else { return true }   // a display: whatever is under the pointer
            return DesktopWindows.ensureFront(window, at: point, bring: { self.bringForward($0) })
        case .scroll, .move:
            return effective(delivery) == .pid || window == nil || DesktopWindows.ensureFront(window!, at: point, bring: { self.bringForward($0) })
        case .drag, .up:
            // The rest of a press the session validated (review 2 B6), and only while the window's
            // app is still the front one (review 3 #5): the press's recipient has not changed.
            guard let window else { return true }
            return DesktopWindows.continues(window, frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
    }

    open func motionReady(_ window: DesktopWindows.Info?, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        guard let window, effective(delivery) == .hid else { return true }
        return DesktopWindows.ready(window, at: point)
    }

    open func post(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) {
        postChecked(event, at: point, window: window, delivery: delivery)
    }
    @discardableResult
    open func postChecked(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        DesktopInput.post(event, at: point, window: window, delivery: effective(delivery))
    }

    open func text(_ text: String, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        DesktopInput.text(text, window: window, delivery: effective(delivery))
    }

    open func isRemoteClient(_ window: DesktopWindows.Info) -> Bool { DesktopApps.isRemoteClient(bundleID: window.bundleID) }
    open func keyLayout() -> DesktopKeyLayout? { DesktopKeyLayout.current() }
    open func keyLayoutGeneration() -> Int { DesktopKeyLayout.generation }
    open func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        DesktopInput.keys(strokes, window: window, delivery: effective(delivery))
    }
    open func cursorShape() -> DesktopCursorShape { DesktopCursorShape.current() }
    open func cursorImage(_ done: @escaping @Sendable (DesktopCursorImage?) -> Void) { DispatchQueue.main.async { done(DesktopCursorShape.image()) } }
    open func makeAudio() -> DesktopAudioSource? { SCKAudioSource() }
    open func perform(_ action: DesktopSystemAction) -> Bool {
        // The dev host acts on its own windows only, never on the Mac's desktop.
        guard forcedDelivery != .pid else { return false }
        if let arguments = action.missionControlArgument {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control")
            p.arguments = arguments
            p.standardOutput = nil; p.standardError = nil
            do { try p.run() } catch { return false }
            return true
        }
        guard canPostInput(), let events = action.events() else { return false }
        for e in events { e.post(tap: .cghidEventTap) }
        return true
    }
    /// Build 108 (R2-B): Accessibility is a local check; the post-event grant (a TCC query of a few
    /// ms, measured 2–4 ms, up to 10) is asked only without it. Same answer as `permissions()`.
    open func canPostInput() -> Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }
    open func pressStillReceives(_ window: DesktopWindows.Info, at point: CGPoint, authorized: CGWindowID?) -> Bool {
        DesktopWindows.stillReceives(window, at: point, authorized: authorized)
    }
    open func frontBundleID() -> String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    open func inputRefusal(_ window: DesktopWindows.Info?, keyboard: Bool, at point: CGPoint?, delivery: DesktopInput.Delivery) -> String {
        guard let window else { return "not_ready" }
        return DesktopWindows.refusal(window, at: point, keyboard: keyboard, byProcess: effective(delivery) == .pid)
    }

    open func coveringWindow(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID? {
        cover(of: window, at: point, sameApp: true)
    }
    open func coveringOtherApp(_ window: DesktopWindows.Info, at point: CGPoint) -> CGWindowID? {
        // On B every tap of a visit was refused under one, and the phone showed nothing of it.
        cover(of: window, at: point, sameApp: false)
    }
    open var offersAudio: Bool { true }
    private func cover(of window: DesktopWindows.Info, at point: CGPoint, sameApp: Bool) -> CGWindowID? {
        guard let top = DesktopWindows.topmost(at: point), top.id != window.id, (top.pid == window.pid) == sameApp else { return nil }
        let bounds = (CGWindowListCopyWindowInfo([.optionIncludingWindow], top.id) as? [[String: Any]])?.first
            .flatMap { $0[kCGWindowBounds as String] as? NSDictionary }
            .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        return DesktopWindows.isCover(layer: top.layer, frame: bounds, over: window.frame) ? top.id : nil
    }

    open func cursorLocation() -> CGPoint? { CGEvent(source: nil)?.location }

    // MARK: P2

    open func installedApps() -> [DesktopApp] { DesktopApps.installed() }

    open func launch(bundleID: String, activate: Bool, completion: @escaping (Result<pid_t, DesktopLaunchError>) -> Void) {
        guard DesktopApps.isValidBundleID(bundleID), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              url.pathExtension == "app" else { completion(.failure(.notFound)); return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        config.arguments = []
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            if let app, error == nil { completion(.success(app.processIdentifier)) } else { completion(.failure(.failed)) }
        }
    }

    open func open(settings pane: DesktopSettingsPane) -> Bool {
        // The URL comes from the fixed list (DesktopSettingsPane), never from the phone. Not on the
        // main thread: the App's main thread may be waiting for this session (Disconnect).
        NSWorkspace.shared.open(pane.url)
    }

    open func visibleFrame(containing rect: CGRect) -> CGRect? {
        // Read off the main thread (see `open(settings:)`); NSScreen's geometry is safe to read.
        do {
            guard let primary = NSScreen.screens.first else { return nil }
            func topLeft(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: primary.frame.maxY - r.maxY, width: r.width, height: r.height) }
            let best = NSScreen.screens.max { a, b in
                topLeft(a.frame).intersection(rect).width * topLeft(a.frame).intersection(rect).height
                    < topLeft(b.frame).intersection(rect).width * topLeft(b.frame).intersection(rect).height
            }
            return best.map { topLeft($0.visibleFrame) }
        }
    }

    open func setFrame(_ window: DesktopWindows.Info, to frame: CGRect) -> CGRect? {
        // Build 103: AXEnhancedUserInterface (set while a phone watches a Chromium app) makes the
        // app animate AX moves and resizes; it is off for the resize, back on after.
        DesktopFocus.withoutEnhanced(pid: window.pid) { DesktopWindows.setFrame(window, to: frame) }
    }
    open func unminimize(_ window: DesktopWindows.Info) { DesktopWindows.unminimize(window) }

    private static let frontLock = NSLock()
    private static var frontCache: [String: Bool] = [:]
    open func needsFront(_ window: DesktopWindows.Info) -> Bool {
        guard let bundle = window.bundleID else { return false }
        if let hit = Self.frontLock.withLock({ Self.frontCache[bundle] }) { return hit }
        let path = NSRunningApplication(processIdentifier: window.pid)?.bundleURL?.path
        let answer = DesktopApps.needsFront(bundleID: bundle, bundlePath: path)
        Self.frontLock.withLock { Self.frontCache[bundle] = answer }
        return answer
    }

    open func focusedTextRect(_ window: DesktopWindows.Info) -> CGRect? { DesktopFocus.focusedText(in: window) }
    open func textRect(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect? { DesktopFocus.textElement(at: point, in: window) }
    open func focusProbe(_ window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) { DesktopFocus.focusedTextProbe(in: window) }
    open func textProbe(at point: CGPoint, in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        DesktopFocus.textElementProbe(at: point, in: window)
    }
    open func inPasswordField(_ window: DesktopWindows.Info, deadline: UInt64) -> Bool { DesktopFocus.typedFieldKind(pid: window.pid, deadline: deadline) == "secure" }
    open func secureInputOn() -> Bool { DesktopKeyLayout.secureInputOn() }
    open func typedField(_ window: DesktopWindows.Info, deadline: UInt64) -> String {
        if secureInputOn() { return "secure" }
        // Astra r12: a few bounded reads of the app's focused element itself (whatever window it is
        // in: that is where keys go); no geometry, no ancestry.
        let kind = DesktopFocus.typedFieldKind(pid: window.pid, deadline: deadline)
        return kind == "plain" && secureInputOn() ? "secure" : kind
    }
    open func frontTypedField(deadline: UInt64) -> String {
        if secureInputOn() { return "secure" }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "unverified" }
        if DesktopFocus.typedFieldKind(pid: pid, deadline: deadline) == "secure" { return "secure" }
        return secureInputOn() ? "secure" : "unverified"
    }
    open func focusWatchBegan(_ window: DesktopWindows.Info) {
        guard AXIsProcessTrusted() else { return }
        DesktopFocus.watchBegan(pid: window.pid, bundleID: window.bundleID)
    }
    open func focusWatchEnded(pid: pid_t) { DesktopFocus.watchEnded(pid: pid) }
    open func windowUnder(_ point: CGPoint) -> DesktopWindows.Info? { DesktopWindows.topmost(at: point).flatMap { window($0.id) } }
    open func closeWindow(_ window: DesktopWindows.Info, allowed: () -> Bool) -> DesktopCloseResult {
        // Codex b103 r1: never this process's, Kitestring's or system UI windows (Finder's may close).
        // Build 105: the app as the offered list knew it (no LaunchServices query on the way to the
        // press); the press itself is on that pid's AX window with this id.
        guard DesktopApps.mayClose(bundleID: window.bundleID, pid: window.pid) else { return .refused }
        return DesktopWindows.close(window, allowed: allowed)
    }
    open func quitApp(pid: pid_t, allowed: () -> Bool) -> DesktopQuitResult { DesktopApps.quit(pid: pid, allowed: allowed) }
    open func dialogs(watching: DesktopWindows.Info?) -> [DesktopDialog] { DesktopDialogs.list(watching: watching) }

    /// Tests set a private named pasteboard; the App uses the general one.
    public var pasteboardOverride: DesktopPasteboard?
    open func pasteboard() -> DesktopPasteboard? { pasteboardOverride ?? SystemPasteboard() }
}

/// The lock and display notifications (docs/DESKTOP.md §5「Mac 已锁定」): the screen locked or
/// unlocked, the displays slept or woke, the console session switched away and back. Review 4
/// (#2): each carries the state it means, so a lock followed at once by an unlock is two
/// transitions, never two reads that both see "unlocked".
final class DesktopMacStateObserver {
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    static func meaning(_ name: Notification.Name) -> DesktopMacState? {
        switch name.rawValue {
        case "com.apple.screenIsLocked": return DesktopMacState(locked: true, reason: "screen_locked")
        case "com.apple.screenIsUnlocked": return .unlocked
        case NSWorkspace.screensDidSleepNotification.rawValue: return DesktopMacState(locked: true, reason: "display_asleep")
        case NSWorkspace.sessionDidResignActiveNotification.rawValue: return DesktopMacState(locked: true, reason: "login_window")
        default: return nil   // woke, session back: the state is read now
        }
    }
    init(_ changed: @escaping (DesktopMacState?) -> Void) {
        let distributed = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            tokens.append((distributed, distributed.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { n in changed(Self.meaning(n.name)) }))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            tokens.append((workspace, workspace.addObserver(forName: name, object: nil, queue: nil) { n in changed(Self.meaning(n.name)) }))
        }
    }
    deinit { for (center, token) in tokens { center.removeObserver(token) } }
}
