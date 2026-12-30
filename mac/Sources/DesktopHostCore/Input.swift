// Adapted from OpenUU (MIT, https://github.com/onekb/OpenUU, v0.8.0):
// apps/macos/Sources/OpenUUApp/Host/InputInjector.swift — CGEvent mouse/scroll/key construction,
// `postToPid` delivery, and Unicode text in 16-UTF-16-unit chunks (keyboardSetUnicodeString);
// apps/macos/Sources/OpenUUApp/Host/AXWindowLookup.swift — finding a CGWindow's AX element by
// its frame; InputInjector.swift's click path — activate the app, raise the exact AX window, check
// that it is the topmost window at the click point, then warp the cursor, post `mouseMoved` and
// the click through the HID tap (postToPid mouse events reach AppKit without a window).
// The private `_AXUIElementGetWindow` (AX element → CGWindowID), as declared and used by
// Rectangle (MIT, https://github.com/rxhanson/Rectangle, Rectangle-Bridging-Header.h,
// Utilities/AXExtension.swift), to match the watched window exactly, minimized or not.
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// AX element → CGWindowID (private, long-stable; used by Rectangle, Hammerspoon, Amethyst).
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Windows for DesktopService. Window geometry comes from CGWindowList (global, top-left origin:
/// the same space CGEvent locations use), looked up at each event, so the phone's coordinates stay
/// "normalized inside the watched target" however the window moves (docs/DESKTOP.md §4.3).
public enum DesktopWindows {
    public struct Info: Equatable {
        public let id: CGWindowID
        public let pid: pid_t
        public let app: String
        public let bundleID: String?
        public let title: String?
        public let frame: CGRect
        public let onScreen: Bool
        public var minimized: Bool?
        public init(id: CGWindowID, pid: pid_t, app: String, bundleID: String?, title: String?, frame: CGRect, onScreen: Bool, minimized: Bool? = nil) {
            self.id = id; self.pid = pid; self.app = app; self.bundleID = bundleID; self.title = title; self.frame = frame
            self.onScreen = onScreen; self.minimized = minimized
        }
    }

    /// Normal (layer 0) windows of regular apps that a user would recognise as windows
    /// (`DesktopInventory`, build 98), front to back. Titles need Screen Recording. `minimized` is
    /// filled (with Accessibility) only for windows that are off screen.
    public static func list() -> [Info] {
        let (entries, apps, ax) = metadata()
        return DesktopInventory.select(entries, apps: apps, ax: ax)
    }

    /// Build 98: whether watching window `id` may go ahead: a hidden helper window the list no
    /// longer offers is refused even when a stale phone names it (system prompts and other
    /// non-candidates stay allowed: `system_dialog`). An on-screen window is judged alone; an
    /// off-screen one needs the whole picture (its process's AX windows, its app's other processes).
    public static func watchable(_ id: CGWindowID) -> Bool {
        if let one = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
           (one[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
           let entry = entry(one, onScreen: true) {
            return DesktopInventory.watchable(id, windows: [entry], apps: apps(for: [entry.pid]), ax: nil)
        }
        // Only this window's process and its app's other processes are asked (a watch stays quick).
        let (entries, apps, ax) = metadata(only: (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
            .flatMap { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value })
        return DesktopInventory.watchable(id, windows: entries, apps: apps, ax: ax)
    }

    static func entry(_ w: [String: Any], onScreen: Bool) -> DesktopInventory.CGEntry? {
        guard let number = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
        return DesktopInventory.CGEntry(id: number, pid: pid, layer: (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0, frame: bounds,
                                        alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                                        title: w[kCGWindowName as String] as? String, onScreen: onScreen)
    }

    static func apps(for pids: Set<pid_t>) -> [pid_t: DesktopInventory.App] {
        var out: [pid_t: DesktopInventory.App] = [:]
        for pid in pids {
            guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
            out[pid] = DesktopInventory.App(name: app.localizedName ?? "", bundleID: app.bundleIdentifier, regular: app.activationPolicy == .regular)
        }
        return out
    }

    /// The CGWindowList (layer-0 entries and the owners' facts) and, with Accessibility, the AX
    /// windows of every process the inventory asks about (`only`: of that process and its app's
    /// other processes).
    static func metadata(only: pid_t? = nil) -> ([DesktopInventory.CGEntry], [pid_t: DesktopInventory.App], [pid_t: [DesktopInventory.AXEntry]]?) {
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let visible = Set((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
        let entries = all.compactMap { w -> DesktopInventory.CGEntry? in
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0, let number = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
            return entry(w, onScreen: visible.contains(number))
        }
        let apps = apps(for: Set(entries.map(\.pid)))
        guard AXIsProcessTrusted() else { return (entries, apps, nil) }
        // One AX query per app that has off-screen windows, and per other process of those apps
        // (whether a process is a helper depends on its siblings).
        var asked = only.map { Set([$0]) } ?? DesktopInventory.needsAX(entries, apps: apps)
        for pid in asked {
            guard let app = apps[pid] else { continue }
            for (other, o) in apps where o.regular && (o.bundleID != nil && o.bundleID == app.bundleID || !o.name.isEmpty && o.name == app.name) { asked.insert(other) }
        }
        var ax: [pid_t: [DesktopInventory.AXEntry]] = [:]
        for pid in asked { ax[pid] = axInventory(pid) }
        return (entries, apps, ax)
    }

    /// An app's AX windows as the inventory needs them (id, subrole, minimized; no geometry), nil
    /// when its AX query failed or took too long (review r1: a stalled app is "unknown", never
    /// "has no windows", and never holds the caller (the session queue, on a watch) for more than
    /// about `budget` plus one attribute read).
    static func axInventory(_ pid: pid_t, budget: TimeInterval = 0.4) -> [DesktopInventory.AXEntry]? {
        let start = Date()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        var out: [DesktopInventory.AXEntry] = []
        for window in windows {
            guard Date().timeIntervalSince(start) < budget else { return nil }
            AXUIElementSetMessagingTimeout(window, 0.1)
            // A window AX lists but cannot name: the answer is incomplete, so unknown (review r2).
            guard let id = windowID(of: window) else { return nil }
            var subrole: CFTypeRef?, mini: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &mini)
            out.append(DesktopInventory.AXEntry(id: id, subrole: subrole as? String, minimized: (mini as? Bool) ?? false))
        }
        return out
    }

    public static func info(_ id: CGWindowID) -> Info? {
        // `optionIncludingWindow` leaves out a minimized window (its watch then failed with
        // window_not_found): then the full list, which has it (kCGWindowIsOnscreen absent = false).
        let included = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
        let all = { (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id } }
        guard let w = included ?? all(),
              let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        return Info(id: id, pid: pid, app: app?.localizedName ?? "", bundleID: app?.bundleIdentifier,
                    title: w[kCGWindowName as String] as? String, frame: bounds,
                    onScreen: (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
    }

    /// Review 3 (#2): whether a window exists, telling "gone" (absent from a complete list, or its
    /// process ended) from "cannot tell" (no list, or its entry incomplete).
    public static func presence(_ id: CGWindowID, pid: pid_t) -> DesktopWindowPresence {
        let processGone = kill(pid, 0) != 0 && errno == ESRCH
        guard let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]], !all.isEmpty else {
            return processGone ? .absent(processGone: true) : .unknown
        }
        guard let entry = all.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }) else {
            return .absent(processGone: processGone)
        }
        guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return processGone ? .absent(processGone: true) : .unknown }
        guard owner == pid else { return .absent(processGone: processGone) }
        guard let found = info(id), found.pid == pid else { return .unknown }
        return .present(found)
    }

    /// Review 3 (#5): the drags and the release of a validated press go on only while the
    /// window's app is still the front app (no one switched the recipient meanwhile).
    public static func continues(_ window: Info, frontPID: pid_t?) -> Bool { frontPID == window.pid }

    public static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    struct AXWindow { let element: AXUIElement; let frame: CGRect; let minimized: Bool; var id: CGWindowID? = nil }

    /// The AX window of a CGWindow, by its window id only (review 2: never by its frame, which two
    /// windows of an app can share); none when the id cannot be read.
    static func match(_ window: Info, in candidates: [AXWindow]) -> AXWindow? {
        candidates.first { $0.id == window.id }
    }

    /// An app's AX windows; a short timeout so a hung app never holds the service up.
    static func axWindows(_ pid: pid_t) -> [AXWindow] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        return windows.compactMap { window in
            AXUIElementSetMessagingTimeout(window, 0.5)   // a hung app never holds the service up
            var pos: CFTypeRef?, size: CFTypeRef?, mini: CFTypeRef?
            var p = CGPoint.zero, s = CGSize.zero
            guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pos) == .success,
                  AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
                  let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &mini)
            var id: CGWindowID = 0
            let known = _AXUIElementGetWindow(window, &id) == .success && id != 0
            return AXWindow(element: window, frame: CGRect(origin: p, size: s), minimized: (mini as? Bool) ?? false, id: known ? id : nil)
        }
    }

    /// Whether `window` is its app's focused window (AX), by window id (review 2 B3: two windows of
    /// one app can have the same frame); nil when that cannot be known (no Accessibility, the app
    /// does not answer, the id cannot be read). Callers treat nil as "no".
    public static func isFocused(_ window: Info) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        guard let id = windowID(of: element) else { return nil }
        if id == window.id { return true }
        // All of it within `sheetFocusLimit`: a slow app is a "no", never a held-up session.
        let deadline = desktopHostMicros() &+ sheetFocusLimit
        let chain = ancestry(element, limit: 4, deadline: deadline)
        if holdsFocus(chain, window.id) { return true }
        // Attached to another window of the app: that one has the keys, whatever else is reported.
        if attachedElsewhere(chain, id, window.id) { return false }
        // An authorization panel's own window may not name the window it is attached to: then the
        // focused element says it (what `click_focus` goes by). Only for a panel: with an ordinary
        // window of the app in focus, an element still reported in the watched one is out of date.
        /// One read of `e` within what is left of the limit (nil: no answer, or no time).
        func read(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            let now = desktopHostMicros()
            guard now &+ 2_000 < deadline else { return nil }
            AXUIElementSetMessagingTimeout(e, Float(min(0.1, Double(deadline - now) / 1_000_000)))
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        guard DesktopDialogs.isSheet(role: chain.first?.role, subrole: read(element, kAXSubroleAttribute) as? String) else { return false }
        guard let focused = read(app, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return holdsFocus(ancestry(focused as! AXUIElement, deadline: deadline), window.id)
    }
    /// Whether the focused window `own` (its ancestry `chain`) is attached to a window other than `windowID`.
    public static func attachedElsewhere(_ chain: [(id: CGWindowID?, role: String?)], _ own: CGWindowID, _ windowID: CGWindowID) -> Bool {
        chain.dropFirst().contains { $0.id != nil && $0.id != own && $0.id != windowID }
    }
    /// The most the sheet checks of `isFocused` may take, in all (µs).
    static let sheetFocusLimit: UInt64 = 250_000

    /// Build 129: whether the app's focused window or element (its AX ancestry, nearest first) is in
    /// the watched window, a sheet attached to it included (a password sheet has a window id of its
    /// own, and keys go to it while it is open). A sibling window's parent is the app: never counted.
    public static func holdsFocus(_ chain: [(id: CGWindowID?, role: String?)], _ windowID: CGWindowID) -> Bool {
        chain.contains { $0.id == windowID }
    }

    /// The CGWindowID of an AX window (or of any element: its window's).
    public static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// The window id and role of an element and of each of its ancestors (AX parents), nearest
    /// first, at most `limit`.
    /// `deadline` (host µs): nothing is asked after it; what was read by then is returned.
    static func ancestry(_ element: AXUIElement, limit: Int = 40, deadline: UInt64? = nil) -> [(id: CGWindowID?, role: String?)] {
        var out: [(id: CGWindowID?, role: String?)] = []
        var current: AXUIElement? = element
        while let e = current, out.count < limit {
            let now = desktopHostMicros()
            if let deadline, now &+ 2_000 >= deadline { break }
            AXUIElementSetMessagingTimeout(e, deadline.map { Float(min(0.1, Double($0 - now) / 1_000_000)) } ?? 0.25)
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
            out.append((windowID(of: e), role as? String))
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &parent) == .success, let parent,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            current = (parent as! AXUIElement)
        }
        return out
    }

    /// Roles of menus: they belong to no window; they count as the watched window's only while it
    /// is its app's focused window (a menu opened from it).
    static let menuRoles: Set<String> = ["AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem"]

    /// Review 2 B6: whether the element under a click belongs to `windowID`: the element or one of
    /// its ancestors is that window (a control in it, a sheet or popover attached to it), or it is
    /// a menu and the window is its app's focused window. A sibling window or panel of the same app
    /// is not.
    public static func belongs(_ chain: [(id: CGWindowID?, role: String?)], to windowID: CGWindowID, focused: () -> Bool?) -> Bool {
        if chain.contains(where: { $0.id == windowID }) { return true }
        if chain.contains(where: { $0.role.map(menuRoles.contains) ?? false }) { return focused() == true }
        return false
    }

    /// The decision of `ensureFront`, without the Mac: the window's app is in front, and the window
    /// topmost at the point is the watched one, or one of its app's whose element at the point
    /// `belongs` to it.
    public static func receives(_ window: Info, frontPID: pid_t?, top: (id: CGWindowID, pid: pid_t, layer: Int)?,
                                chain: () -> [(id: CGWindowID?, role: String?)], focused: () -> Bool?) -> Bool {
        guard frontPID == window.pid, let top else { return false }
        if top.id == window.id { return true }
        guard top.pid == window.pid else { return false }
        return belongs(chain(), to: window.id, focused: focused)
    }

    /// The AX element of an app at a point (global top-left points), with its ancestry.
    static func chain(at point: CGPoint, pid: pid_t) -> [(id: CGWindowID?, role: String?)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success, let element else { return [] }
        return ancestry(element)
    }

    public static func frame(of element: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        var p = CGPoint.zero, s = CGSize.zero
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// The AX element of a CGWindow (by its window id).
    public static func axElement(_ window: Info) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        return match(window, in: axWindows(window.pid))?.element
    }

    /// Build 108 (R2-B): the AX window of a CGWindow by its id alone, for the activation of a
    /// click: the app's window list is read once and each element is asked only its window id (no
    /// position, size or minimized reads of every window, each of which could take up to 0.5 s);
    /// the element found is remembered per window and used again while it still names that
    /// window. Nil when the id cannot be read (the caller then only activates the app).
    static func axWindowByID(_ window: Info) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        if let cached = elementCache.withLock({ elements[window.id] }), cached.pid == window.pid {
            AXUIElementSetMessagingTimeout(cached.element, 0.25)
            if windowID(of: cached.element) == window.id { return cached.element }
            _ = elementCache.withLock { elements.removeValue(forKey: window.id) }
        }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for element in windows {
            AXUIElementSetMessagingTimeout(element, 0.25)
            guard windowID(of: element) == window.id else { continue }
            elementCache.withLock {
                if elements.count > 32 { elements.removeAll() }
                elements[window.id] = (window.pid, element)
            }
            return element
        }
        return nil
    }
    private static let elementCache = NSLock()
    private static var elements: [CGWindowID: (pid: pid_t, element: AXUIElement)] = [:]

    /// Makes `window` its app's main and focused window without activating the app.
    public static func focusWithinApp(_ window: Info) {
        guard let element = axElement(window) else { return }
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    /// Moves and resizes the window (position, size, then position again: some apps clamp the
    /// size to the space left at the old position); answers the frame it ended up with.
    public static func setFrame(_ window: Info, to frame: CGRect) -> CGRect? {
        guard let element = axElement(window) else { return nil }
        var origin = frame.origin, size = frame.size
        guard let pos = AXValueCreate(.cgPoint, &origin), let sz = AXValueCreate(.cgSize, &size) else { return nil }
        let before = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, pos)
        let resized = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sz)
        let after = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, pos)
        // A timed-out write can still execute later. Even an apparently
        // matching frame cannot confirm such a restore: keep the journal.
        guard before != .cannotComplete, after != .cannotComplete,
              resized == .success || resized == .attributeUnsupported else { return nil }
        return self.frame(of: element)
    }

    /// Un-minimizes without activating the app or raising the window above others.
    /// Build 103 (P0-4): presses the window's close button (`AXCloseButton` → `AXPress`), as a click
    /// on the red button would: an app with unsaved work shows its own sheet. Matched by window id.
    public static func close(_ window: Info, allowed: () -> Bool = { true }) -> DesktopCloseResult {
        guard AXIsProcessTrusted() else { return .failed }
        // Build 105 (close timing): the AX reads before the press, and the press itself.
        let t0 = Date()
        var reads = 0.0, press = 0.0
        defer { Thread.current.threadDictionary[closeStatsKey] = CloseStats(readsMs: Int(reads * 1000), pressMs: Int(press * 1000)) }
        // Build 105: a napped or busy app answers Accessibility late. Each read waits up to 1 s and is
        // asked once more if it timed out; never more than that, and the app is never woken otherwise.
        func read(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?) {
            var value: CFTypeRef?
            var error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            if error == .cannotComplete { error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }
            return (error, value)
        }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, closeTimeout)
        // The window is this pid's AX window with this id (a stale list never closes another one).
        let (listed, windows) = read(app, kAXWindowsAttribute)
        // Codex b105 r4 #9: each candidate is bounded before its id is asked.
        guard listed == .success, let found = (windows as? [AXUIElement])?.first(where: { AXUIElementSetMessagingTimeout($0, closeTimeout); return windowID(of: $0) == window.id }) else {
            reads = Date().timeIntervalSince(t0); return .failed
        }
        AXUIElementSetMessagingTimeout(found, closeTimeout)
        let (hasButton, button) = read(found, kAXCloseButtonAttribute)
        guard hasButton == .success, let button, CFGetTypeID(button) == AXUIElementGetTypeID() else {
            reads = Date().timeIntervalSince(t0); return hasButton == .cannotComplete ? .failed : .noCloseButton
        }
        let element = button as! AXUIElement
        AXUIElementSetMessagingTimeout(element, closeTimeout)
        let (readEnabled, enabled) = read(element, kAXEnabledAttribute)
        if readEnabled == .success, (enabled as? Bool) == false { reads = Date().timeIntervalSince(t0); return .noCloseButton }
        // Codex b105 r4 #9: an app that did not answer twice is not pressed blind.
        if readEnabled == .cannotComplete { reads = Date().timeIntervalSince(t0); return .failed }
        reads = Date().timeIntervalSince(t0)
        guard allowed() else { return .blocked }
        let t1 = Date()
        // Pressed once only (a second press could act twice): no answer in time is "requested".
        let pressed = AXUIElementPerformAction(element, kAXPressAction as CFString)
        press = Date().timeIntervalSince(t1)
        switch pressed {
        case .success: return .closed
        case .cannotComplete: return .requested
        default: return .failed
        }
    }
    static let closeTimeout: Float = 1
    public struct CloseStats: Sendable { public let readsMs: Int, pressMs: Int }
    static let closeStatsKey = "kite.desktop.closeStats"
    /// The AX reads and the press of the last `close` on this thread (nil: it did not get that far).
    public static func takeCloseStats() -> CloseStats? {
        defer { Thread.current.threadDictionary.removeObject(forKey: closeStatsKey) }
        return Thread.current.threadDictionary[closeStatsKey] as? CloseStats
    }

    public static func unminimize(_ window: Info) {
        guard AXIsProcessTrusted() else { return }
        if let found = match(window, in: axWindows(window.pid)), found.minimized {
            AXUIElementSetAttributeValue(found.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    /// P1 policy for a watched window (docs/DESKTOP.md §4.3): un-minimize it when minimized,
    /// activate its app and raise it. Un-minimizing and raising need Accessibility; without it only
    /// the app is activated.
    /// Build 108 (R2-B): the window is found by its id alone (`axWindowByID`), not by reading every
    /// window's geometry; minimized is read only for it, and only when it is off screen.
    public static func bringForward(_ window: Info) {
        if let element = axWindowByID(window) {
            if !window.onScreen {
                var mini: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &mini)
                if (mini as? Bool) == true { AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
            }
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        NSRunningApplication(processIdentifier: window.pid)?.activate()
    }

    /// The window that takes a click at a point (global top-left points): WindowServer's own hit
    /// test when it answers (`DesktopHitTest.windowServer`: it skips click-through windows such as
    /// Notification Center's display-sized layer-21 window, build 101 P0-A), else the on-screen list
    /// read by `DesktopHitTest.topmost`. Windows above the normal level (menus, popovers, panels up
    /// to layer 105) count.
    public static func topmost(at point: CGPoint) -> (id: CGWindowID, pid: pid_t, layer: Int)? {
        topmost(at: point, hit: DesktopHitTest.windowServer(at: point))
    }

    /// `topmost` with WindowServer's answer already read (`hit`; nil: none).
    static func topmost(at point: CGPoint, hit: CGWindowID?) -> (id: CGWindowID, pid: pid_t, layer: Int)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        var bundles: [pid_t: String?] = [:]
        let windows = list.compactMap { w -> DesktopHitTest.Window? in
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // Only windows above the normal level need their owner's bundle id (the overlay rules).
            let bundle: String? = layer > 0 ? (bundles[pid] ?? {
                let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                bundles[pid] = b
                return b
            }()) : nil
            return DesktopHitTest.Window(id: id, pid: pid, layer: layer, alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                                         frame: bounds, bundleID: bundle, ownerName: w[kCGWindowOwnerName as String] as? String)
        }
        if let hit {
            if let w = windows.first(where: { $0.id == hit }) { return (w.id, w.pid, w.layer) }
            // Codex b101 r1: a window newer than the list (a panel that just appeared) is looked up
            // on its own; one that cannot be named takes the click (refused: never the window under it).
            if let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], hit) as? [[String: Any]])?.first,
               let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value {
                return (hit, pid, (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0)
            }
            return (hit, -1, 0)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        let displays = CGGetActiveDisplayList(16, &ids, &count) == .success ? ids.prefix(Int(count)).map(CGDisplayBounds) : []
        return DesktopHitTest.topmost(at: point, in: windows, displays: displays).map { ($0.id, $0.pid, $0.layer) }
    }

    /// For a click: the window's app is active and the window (or a sheet, popover or menu of it)
    /// is topmost at the point; otherwise it is brought forward and checked again, for up to
    /// `activationLimit` (0.8 s only for a window off screen: un-minimizing animates for about half
    /// a second). False: the click must not be posted (it would land elsewhere).
    ///
    /// Build 108 (R2-B): the check is WindowServer's own hit test first (`quick`, a few µs, no AX,
    /// no window list); the full check (`ready`: the list, and the AX ancestry of a sheet or popover
    /// at the point) only when the quick one cannot tell. After the window is brought forward the
    /// quick check runs every `activationPoll` (was 20 ms) and the full one at most every 40 ms.
    /// Build 110 (review): a window of the watched app on top at a press counts as covering it
    /// (a sign-in popup, a dialog, a bubble) only when it floats (layer above 0) or is clearly
    /// smaller than the watched window; a sibling document window of about the same size is not
    /// (the phone would bounce between the two).
    public static func isCover(layer: Int, frame: CGRect?, over watched: CGRect) -> Bool {
        if layer > 0 { return true }
        guard let frame, frame.width > 0, frame.height > 0, watched.width > 0, watched.height > 0 else { return false }
        return frame.width * frame.height <= 0.6 * watched.width * watched.height
    }

    public static func ensureFront(_ window: Info, at point: CGPoint, bring: (Info) -> Void = bringForward) -> Bool {
        let frontPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let hit = { DesktopHitTest.windowServer(at: point) }
        return ensureFront(window, check: { quick(window, frontPID: frontPID(), hit: hit()) }, full: { readyTarget(window, at: point) },
                           bring: bring, now: { desktopHostMicros() }, sleep: { usleep($0) })
    }

    /// The decision loop of `ensureFront`, without the Mac (the checks drive it). `full`: the
    /// window that takes the press at the point (the watched one, or its sheet, popover or menu);
    /// nil: not ready. The window found is noted (`takeAuthorized`) for the last-moment check.
    /// Astra b108 r1 #9: a success counts only within the limit (a slow full check that ends
    /// after it is a refusal).
    public static func ensureFront(_ window: Info, check: () -> QuickVerdict, full: () -> CGWindowID?, bring: (Info) -> Void,
                                   now: () -> UInt64, sleep: (UInt32) -> Void) -> Bool {
        noteAuthorized(nil)
        switch check() {
        case .yes: notePrepare(.fast); noteAuthorized(window.id); return true
        case .no: break
        case .unsure: if let id = full() { notePrepare(.full); noteAuthorized(id); return true }
        }
        notePrepare(.activated)
        bring(window)
        let start = now(), limit = window.onScreen ? activationLimit : hiddenActivationLimit
        var lastFull: UInt64 = 0
        while now() &- start < limit {
            sleep(activationPoll)
            // Astra b108 r2 #6: nothing more once the limit passed during the sleep.
            guard now() &- start < limit else { return false }
            switch check() {
            case .yes:
                guard now() &- start < limit else { return false }
                noteAuthorized(window.id); return true
            case .no: continue
            case .unsure:
                let t = now()
                // Astra b108 r2 #6: no full check (its AX reads) started in the last 60 ms of the limit.
                guard t &- lastFull >= 40_000, limit &- (t &- start) >= 60_000 else { continue }
                lastFull = t
                if let id = full() {
                    guard now() &- start < limit else { return false }
                    noteAuthorized(id); return true
                }
            }
        }
        return false
    }

    /// Astra b108 r1 #1: the window the last successful `ensureFront` on this thread found taking
    /// the press (the watched window, or its sheet, popover or menu); the last-moment check
    /// accepts only that window at the point.
    static let authorizedKey = "kite.desktop.authorized"
    static func noteAuthorized(_ id: CGWindowID?) {
        if let id { Thread.current.threadDictionary[authorizedKey] = NSNumber(value: id) } else { Thread.current.threadDictionary.removeObject(forKey: authorizedKey) }
    }
    public static func takeAuthorized() -> CGWindowID? {
        defer { Thread.current.threadDictionary.removeObject(forKey: authorizedKey) }
        return (Thread.current.threadDictionary[authorizedKey] as? NSNumber)?.uint32Value
    }

    /// Build 108 (R2-A): how the last `ensureFront` on this thread found its window ready, for the
    /// latency line: `fast` (WindowServer named it), `full` (the list or AX said so), `activated`
    /// (it had to be brought forward first). Nil: no window check ran (a key, a display).
    public enum Prepare: String, Sendable { case fast, full, activated }
    static let prepareKey = "kite.desktop.prepare"
    public static func notePrepare(_ p: Prepare?) {
        if let p { Thread.current.threadDictionary[prepareKey] = p.rawValue } else { Thread.current.threadDictionary.removeObject(forKey: prepareKey) }
    }
    public static func takePrepare() -> Prepare? {
        defer { Thread.current.threadDictionary.removeObject(forKey: prepareKey) }
        return (Thread.current.threadDictionary[prepareKey] as? String).flatMap(Prepare.init)
    }
    /// µs. Build 108: a window on screen gets 0.5 s to come forward; one off screen (minimized,
    /// another Space) 0.8 s as before.
    public static var activationLimit: UInt64 = 500_000
    public static var hiddenActivationLimit: UInt64 = 800_000
    /// µs between two quick checks while a window comes forward.
    public static var activationPoll: UInt32 = 4_000

    /// Build 108 (R2-B): the cheap check of a press: `yes` when the window's app is in front and
    /// WindowServer's hit test at the point names the watched window itself (window ids are unique:
    /// exactly the full check's first case, without the window list); `no` when another app is in
    /// front; `unsure` otherwise (another window at the point, maybe the watched one's sheet,
    /// popover or menu, or no hit test): the full check decides.
    public enum QuickVerdict: Equatable { case yes, no, unsure }
    public static func quick(_ window: Info, frontPID: pid_t?, hit: CGWindowID?) -> QuickVerdict {
        guard frontPID == window.pid else { return .no }
        return hit == window.id ? .yes : .unsure
    }

    /// Build 108 (R2-B): right before a press is posted, inside the post's critical section: false
    /// when it would land elsewhere: another app is in front now, or WindowServer names a window at
    /// the point other than the watched one and the one the check just authorized (`authorized`:
    /// its sheet, popover or menu). Astra b108 r1 #1: a sibling window or panel of the same app
    /// that moved over the point is refused too; so is no answer, unless WindowServer's hit test
    /// is not available on this Mac at all (then the earlier check stands).
    public static func stillReceives(_ window: Info, at point: CGPoint, authorized: CGWindowID?) -> Bool {
        stillReceives(window, frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      hit: DesktopHitTest.windowServer(at: point), authorized: authorized, hitTestAvailable: DesktopHitTest.available)
    }
    public static func stillReceives(_ window: Info, frontPID: pid_t?, hit: CGWindowID?, authorized: CGWindowID?, hitTestAvailable: Bool) -> Bool {
        guard frontPID == window.pid else { return false }
        guard let hit else { return !hitTestAvailable }
        return hit == window.id || hit == authorized
    }

    /// Build 99 diagnostics (P0-2): why a window does not receive input now, in one word, for
    /// desktop.log; no titles, no content. `byProcess`: keys go to the process (`.pid`), so only
    /// the focus within the app counts. "ok_now": it does now (it came forward after the wait).
    public static func refusal(_ window: Info, at point: CGPoint?, keyboard: Bool, byProcess: Bool) -> String {
        let focus = { () -> String? in
            switch isFocused(window) {
            case nil: return "focus_unknown"
            case false?: return "not_focused"
            case true?: return nil
            }
        }
        if keyboard, byProcess { return focus() ?? "ok_now" }
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "no_front_app" }
        if front != window.pid { return "not_front" }
        if keyboard { return focus() ?? "ok_now" }
        guard let point else { return "not_ready" }
        guard let top = topmost(at: point) else { return "nothing_at_point" }
        if top.id == window.id { return "ok_now" }
        if top.pid != window.pid { return "covered_by_other_app" }
        return chain(at: point, pid: window.pid).isEmpty ? "hit_test_no_ax" : "hit_test_other_window"
    }

    /// The check of `ensureFront`, once: the window itself, or a sheet, popover or menu of it above
    /// it, receives a pointer event at `point`; never a sibling window or a floating panel of the
    /// same app (review 2 B6).
    public static func ready(_ window: Info, at point: CGPoint) -> Bool { readyTarget(window, at: point) != nil }

    /// `ready`, and which window takes the press (the watched one, or its sheet, popover or menu).
    static func readyTarget(_ window: Info, at point: CGPoint) -> CGWindowID? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front == window.pid else { return nil }
        // Build 108 (R2-B): WindowServer naming the watched window itself is the answer (the list
        // is read only when it names another window, or does not answer).
        let hit = DesktopHitTest.windowServer(at: point)
        if hit == window.id { return window.id }
        let top = topmost(at: point, hit: hit)
        guard receives(window, frontPID: front, top: top, chain: { chain(at: point, pid: window.pid) }, focused: { isFocused(window) }) else { return nil }
        return top?.id
    }
}

/// Build 101 (P0-A): which window takes a click at a point. Build 100 counted Notification
/// Center's display-sized, click-through layer-21 window as covering every point, so every click
/// and press was refused (`covered_by_other_app`) on a real Mac. The live answer is WindowServer's
/// own hit test (it skips windows that ignore the mouse); the list rules are the fallback, pure and
/// tested with that exact window list.
public enum DesktopHitTest {
    public struct Window: Equatable {
        public let id: CGWindowID
        public let pid: pid_t
        public let layer: Int
        public let alpha: Double
        public let frame: CGRect
        public let bundleID: String?
        public let ownerName: String?
        public init(id: CGWindowID, pid: pid_t, layer: Int, alpha: Double = 1, frame: CGRect, bundleID: String? = nil, ownerName: String? = nil) {
            self.id = id; self.pid = pid; self.layer = layer; self.alpha = alpha; self.frame = frame; self.bundleID = bundleID; self.ownerName = ownerName
        }
    }

    /// Owners whose windows above the normal level can be click-through overlays: the Dock's and
    /// Stage Manager's, Notification Center's display-sized one (layer 21, alpha 1); see `topmost`.
    public static let clickThroughOwners: Set<String> = ["com.apple.dock", "com.apple.WindowManager", "com.apple.notificationcenterui"]

    /// The fallback when WindowServer does not answer: the front-most window at `point` in
    /// `windows` (front to back, as CGWindowList gives them) that takes clicks. Skipped: levels
    /// below 0 (the desktop), (nearly) transparent windows, WindowServer's own above level 0, and
    /// the Dock's, Stage Manager's and Notification Center's only in the verified shape: above
    /// level 0 and spanning a whole display. Any other window covers, an unknown display-sized
    /// one included (Codex b101 r1/r2: a press refused beats one landing on an overlay).
    public static func topmost(at point: CGPoint, in windows: [Window], displays: [CGRect]) -> Window? {
        for w in windows {
            // Codex b101 r2: windows above level 105 (an interactive panel, the screen saver) cover too.
            guard w.layer >= 0, w.alpha > 0.01 else { continue }
            if w.layer > 0 {
                if w.ownerName == "Window Server" { continue }
                // Codex b101 r2: the Dock's, Stage Manager's and Notification Center's windows are
                // skipped only in the display-sized shape; a smaller one (the Dock's icons, a
                // banner, Stage Manager's strip) covers.
                if let b = w.bundleID, clickThroughOwners.contains(b), displays.contains(where: { spans(w.frame, $0) }) { continue }
            }
            if w.frame.contains(point) { return w }
        }
        return nil
    }

    static func spans(_ frame: CGRect, _ display: CGRect) -> Bool {
        frame.minX <= display.minX + 1 && frame.minY <= display.minY + 1 && frame.maxX >= display.maxX - 1 && frame.maxY >= display.maxY - 1
    }

    /// WindowServer's hit test (SkyLight `SLSFindWindowAndOwner`, private, as yabai uses it): the
    /// window a click at `point` goes to, click-through windows skipped. Nil when the call is not
    /// there or fails (the list rules decide then).
    /// Whether WindowServer's hit test can be asked on this Mac.
    public static var available: Bool { skyLight != nil }
    public static func windowServer(at point: CGPoint) -> CGWindowID? {
        guard let fns = skyLight else { return nil }
        var p = point, local = CGPoint.zero, window: UInt32 = 0, owner: Int32 = 0
        guard fns.find(fns.connection(), 0, 1, 0, &p, &local, &window, &owner) == 0, window != 0 else { return nil }
        return window
    }

    private typealias FindFn = @convention(c) (Int32, Int32, Int32, Int32, UnsafePointer<CGPoint>, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias ConnectionFn = @convention(c) () -> Int32
    private static let skyLight: (connection: ConnectionFn, find: FindFn)? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let c = dlsym(h, "SLSMainConnectionID"), let f = dlsym(h, "SLSFindWindowAndOwner") else { return nil }
        return (unsafeBitCast(c, to: ConnectionFn.self), unsafeBitCast(f, to: FindFn.self))
    }()
}

/// One input event from the phone, before it is placed on the screen (docs/DESKTOP.md §4.3).
public enum DesktopInputEvent: Equatable {
    public enum Button: String { case left, right }
    /// `modifiers` (cmd, shift, alt, ctrl): held for a click, press or release (⌘-click, ⇧-click).
    case click(Button, count: Int, modifiers: [String])
    /// Build 107 (R1-E, feature `click_state`): one down/up pair with this click state (2: the
    /// second click of a double click whose first went as its own `click`); `count` keeps its meaning.
    case clickPair(Button, state: Int, modifiers: [String])
    case move
    case down(Button, modifiers: [String]), drag(Button, modifiers: [String]), up(Button, modifiers: [String])
    case scroll(dx: Int32, dy: Int32)
    case key(code: CGKeyCode, modifiers: [String])

    /// A pointer event (positioned in a window), not a key.
    public var isMouse: Bool { if case .key = self { return false }; return true }
    /// A button release (always let go of what was pressed).
    public var isRelease: Bool { if case .up = self { return true }; return false }

    /// The event and its normalized position from an `input` message; nil when malformed.
    public static func parse(_ m: [String: Any]) -> (event: DesktopInputEvent, x: Double, y: Double)? {
        func number(_ key: String) -> Double? { (m[key] as? NSNumber)?.doubleValue }
        let x = number("x") ?? 0.5, y = number("y") ?? 0.5
        guard x.isFinite, y.isFinite else { return nil }
        let button = Button(rawValue: m["button"] as? String ?? "left") ?? .left
        let modifiers = (m["modifiers"] as? [String] ?? []).filter { ["cmd", "shift", "alt", "ctrl"].contains($0) }
        let event: DesktopInputEvent
        switch m["kind"] as? String {
        case "click":
            if let state = (m["click_state"] as? NSNumber)?.intValue, CFGetTypeID(m["click_state"] as CFTypeRef) != CFBooleanGetTypeID() {
                event = .clickPair(button, state: max(1, min(state, 3)), modifiers: modifiers)
            } else {
                event = .click(button, count: max(1, min((m["count"] as? NSNumber)?.intValue ?? 1, 3)), modifiers: modifiers)
            }
        case "move": event = .move
        case "down": event = .down(button, modifiers: modifiers)
        case "drag": event = .drag(button, modifiers: modifiers)
        case "up": event = .up(button, modifiers: modifiers)
        case "scroll":
            func clamp(_ v: Double?) -> Int32 { let v = v ?? 0; return v.isFinite ? Int32(max(-10_000, min(10_000, v))) : 0 }
            event = .scroll(dx: clamp(number("dx")), dy: clamp(number("dy")))
        case "key":
            guard let code = (m["key_code"] as? NSNumber)?.intValue, (0...0xff).contains(code) else { return nil }
            event = .key(code: CGKeyCode(code), modifiers: modifiers)
        default: return nil
        }
        return (event, max(0, min(1, x)), max(0, min(1, y)))
    }
}

/// Build 110: the mouse event number of synthetic presses. On macOS 27 a posted press without a
/// number, or whose down, drags and up carry different numbers, is misread (Chromium remoting
/// commit 4e33c976af: "Every event from button-down to button-up uses the same event number";
/// Deskflow OSXComputer.mm `needsEventNumber`, majorVersion >= 27). Each press takes a new number,
/// greater than the system's own press count (Deskflow: "unique and greater (but in the same
/// ballpark) than the last event number used by the system") and than the last one given here;
/// its drags and release reuse it. macOS 26 and older: unchanged (no number set).
public enum DesktopMouseNumber {
    public static var needed: Bool = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    private static let lock = NSLock()
    private static var last: Int64 = 0
    /// The number of each button's press under way (review: a right click during a held left
    /// press must not change the left press's number).
    private static var held: [DesktopInputEvent.Button: Int64] = [:]
    /// The system's presses so far (all buttons).
    public static var systemCount: () -> Int64 = {
        Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown))
            + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown))
            + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown))
    }
    /// A new number for a press of `button` (a down, or a click's down/up pair).
    public static func press(_ button: DesktopInputEvent.Button = .left) -> Int64 {
        let system = systemCount()
        return lock.withLock { last = max(last, system) &+ 1; held[button] = last; return last }
    }
    /// The number of `button`'s press under way (its drags and release).
    public static func current(_ button: DesktopInputEvent.Button = .left) -> Int64 { lock.withLock { held[button] ?? last } }
}

/// Posting events. `.pid`: CGEvent.postToPid — the window's process only, the Mac's cursor and
/// front app untouched (the dev host, its own windows). `.hid`: the system event stream, after
/// the watched window's app was activated (P1).
public enum DesktopInput {
    public enum Delivery { case pid, hid }

    public static func point(in frame: CGRect, x: Double, y: Double) -> CGPoint {
        CGPoint(x: frame.minX + max(0, min(1, x)) * frame.width, y: frame.minY + max(0, min(1, y)) * frame.height)
    }

    /// `window`: the watched window (nil when a display is watched); `.pid` delivery needs one.
    static func flags(_ modifiers: [String]) -> CGEventFlags {
        var flags = CGEventFlags()
        for m in modifiers {
            switch m {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    /// Astra r4 #3: false when no event could be made (nothing posted).
    @discardableResult
    public static func post(_ event: DesktopInputEvent, at: CGPoint, window: DesktopWindows.Info?, delivery: Delivery) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        // Build 110 (macOS 27): every event of one press (down, drags, up) carries the same mouse
        // event number, a new one per press (`DesktopMouseNumber`); macOS 27 misreads synthetic
        // presses without it (Chromium remoting 4e33c976af, Deskflow `needsEventNumber`).
        func mouse(_ type: CGEventType, _ button: DesktopInputEvent.Button, clicks: Int64 = 1, modifiers: [String] = [], number: Int64? = nil) -> CGEvent? {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at,
                                  mouseButton: button == .right ? .right : .left) else { return nil }
            if DesktopMouseNumber.needed, let number { e.setIntegerValueField(.mouseEventNumber, value: number) }
            e.setIntegerValueField(.mouseEventClickState, value: clicks)
            e.flags = flags(modifiers)
            if let window {
                // Which window: AppKit routes a posted mouse event by these, not by the cursor.
                e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
            }
            return e
        }
        var events: [CGEvent] = []
        // A watched window's clicks and presses go through the HID tap with the cursor moved there
        // first (AppKit drops posted-to-pid mouse events: they arrive without a window, see the
        // header); `prepareInput` made the window topmost at the point before.
        var mouseByHID = false
        switch event {
        case .click, .clickPair, .down, .drag, .up: mouseByHID = window != nil
        case .scroll, .move: mouseByHID = window != nil && delivery == .hid   // raise-free: by process
        case .key: break
        }
        if mouseByHID {
            switch event {
            case .click, .clickPair, .down, .scroll:
                CGWarpMouseCursorPosition(at)
                if let m = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left) { m.post(tap: .cghidEventTap) }
            default: break
            }
        }
        let numbers = DesktopMouseNumber.needed
        switch event {
        case .click(let button, let count, let modifiers):
            for n in 1...max(1, count) {
                let number = numbers ? DesktopMouseNumber.press(button) : nil
                if let d = mouse(button == .right ? .rightMouseDown : .leftMouseDown, button, clicks: Int64(n), modifiers: modifiers, number: number),
                   let u = mouse(button == .right ? .rightMouseUp : .leftMouseUp, button, clicks: Int64(n), modifiers: modifiers, number: number) { events += [d, u] }
            }
        case .clickPair(let button, let state, let modifiers):
            let number = numbers ? DesktopMouseNumber.press(button) : nil
            if let d = mouse(button == .right ? .rightMouseDown : .leftMouseDown, button, clicks: Int64(state), modifiers: modifiers, number: number),
               let u = mouse(button == .right ? .rightMouseUp : .leftMouseUp, button, clicks: Int64(state), modifiers: modifiers, number: number) { events += [d, u] }
        case .move: if let e = mouse(.mouseMoved, .left) { events.append(e) }
        case .down(let b, let modifiers):
            if let e = mouse(b == .right ? .rightMouseDown : .leftMouseDown, b, modifiers: modifiers, number: numbers ? DesktopMouseNumber.press(b) : nil) { events.append(e) }
        case .drag(let b, let modifiers):
            if let e = mouse(b == .right ? .rightMouseDragged : .leftMouseDragged, b, modifiers: modifiers, number: numbers ? DesktopMouseNumber.current(b) : nil) { events.append(e) }
        case .up(let b, let modifiers):
            if let e = mouse(b == .right ? .rightMouseUp : .leftMouseUp, b, modifiers: modifiers, number: numbers ? DesktopMouseNumber.current(b) : nil) { events.append(e) }
        case .scroll(let dx, let dy):
            if let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                e.location = at
                if let window { e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id)) }
                events.append(e)
            }
        case .key(let code, let modifiers):
            let flags = flags(modifiers)
            if let d = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
               let u = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
                d.flags = flags; u.flags = flags; events += [d, u]
            }
        }
        for e in events {
            if mouseByHID { e.post(tap: .cghidEventTap) } else { deliver(e, window, delivery) }
        }
        return !events.isEmpty
    }

    /// Text as Unicode key events (any script; no input method involved), at most 16 UTF-16 units
    /// each, all of `string` at once (the session checks the recipient before each call, and hands
    /// over whole characters only).
    /// Astra r2 #13: every event made before any is posted; false (nothing posted) when one can't be.
    @discardableResult
    public static func text(_ string: String, window: DesktopWindows.Info?, delivery: Delivery) -> Bool {
        var events: [CGEvent] = []
        for var chunk in eventPieces(string) {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            events.append(down); events.append(up)
        }
        for e in events { deliver(e, window, delivery) }
        return true
    }

    /// Build 107 (R1-B): characters as real key presses (a remote-desktop client forwards key codes
    /// and modifier state, not the Unicode string): per character, Shift / Option pressed first as
    /// their own keys when it needs them, the key down and up with those flags (and the character
    /// as the events' Unicode string, for an app that reads it), then the modifiers released in
    /// reverse. The modifiers are always released, whatever happens in between.
    ///
    /// Astra r1 #4, #13: every event of every stroke is made before any is posted (one that cannot
    /// be made: nothing is posted, false), and nothing sleeps here: the session paces strokes one
    /// per turn of its queue, checking the recipient before each.
    @discardableResult
    public static func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: Delivery) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        var events: [CGEvent] = []
        for stroke in strokes {
            var modifiers: [(code: CGKeyCode, flag: CGEventFlags)] = []
            if stroke.command { modifiers.append((55, .maskCommand)) }
            if stroke.shift { modifiers.append((56, .maskShift)) }
            if stroke.option { modifiers.append((58, .maskAlternate)) }
            var flags = CGEventFlags()
            for m in modifiers {
                flags.insert(m.flag)
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: true) else { return false }
                e.flags = flags
                events.append(e)
            }
            var units = Array(stroke.character.utf16)
            guard let d = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: true),
                  let u = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: false) else { return false }
            d.flags = flags; u.flags = flags
            if !units.isEmpty {
                d.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                u.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            }
            events.append(d); events.append(u)
            for m in modifiers.reversed() {
                flags.remove(m.flag)
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: m.code, keyDown: false) else { return false }
                e.flags = flags
                events.append(e)
            }
        }
        // Astra r2 #15: marked as this service's (the dev harness's recorder takes only these).
        for e in events { e.setIntegerValueField(.eventSourceUserData, value: Self.keyMarker); deliver(e, window, delivery) }
        return true
    }
    /// `eventSourceUserData` of the key presses `keys` posts.
    public static let keyMarker: Int64 = 0x4B49_5445_4B45_5953

    /// The UTF-16 of each key event for `string`: at most `units` each, split only between Unicode
    /// scalars (review 3 #3: a character longer than one event, such as a long emoji sequence, is
    /// never cut inside a surrogate pair; it goes as consecutive events with no check in between).
    public static func eventPieces(_ string: String, units: Int = 16) -> [[UInt16]] {
        var out: [[UInt16]] = [], current: [UInt16] = []
        for scalar in string.unicodeScalars {
            let u = Array(String(scalar).utf16)
            if !current.isEmpty, current.count + u.count > units { out.append(current); current = [] }
            current += u
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private static func deliver(_ event: CGEvent, _ window: DesktopWindows.Info?, _ delivery: Delivery) {
        if delivery == .pid, let window { event.postToPid(window.pid) } else { event.post(tap: .cghidEventTap) }
    }
}
