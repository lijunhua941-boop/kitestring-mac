import CoreGraphics
import Foundation

/// Which windows the phone is offered (docs/DESKTOP.md §4.4 `windows`, build 98): only the ones a
/// user would recognise as windows. Build 97 offered every layer-0 window ≥ 80 × 60 of a regular
/// app, and real apps keep invisible ones: ChatGPT had an untitled 500 × 500 window ordered out at
/// (0, 580), 1920 × 30 strips and a second process's titled panels with no Accessibility
/// counterpart; the phone picked one (transparent: a black picture; cannot be raised:
/// `input_target_lost`). A pure function over the CGWindowList and AX metadata, so the rules are
/// tested without a Mac.
public enum DesktopInventory {
    /// One CGWindowList entry.
    public struct CGEntry: Equatable {
        public let id: CGWindowID
        public let pid: pid_t
        public let layer: Int
        public let frame: CGRect
        /// `kCGWindowAlpha` (1 when absent).
        public let alpha: Double
        /// Needs Screen Recording; nil or empty without it.
        public let title: String?
        public let onScreen: Bool
        public init(id: CGWindowID, pid: pid_t, layer: Int = 0, frame: CGRect, alpha: Double = 1, title: String?, onScreen: Bool) {
            self.id = id; self.pid = pid; self.layer = layer; self.frame = frame; self.alpha = alpha; self.title = title; self.onScreen = onScreen
        }
    }

    /// The process that owns windows.
    public struct App: Equatable {
        public let name: String
        public let bundleID: String?
        /// `activationPolicy == .regular`.
        public let regular: Bool
        public init(name: String, bundleID: String?, regular: Bool) { self.name = name; self.bundleID = bundleID; self.regular = regular }
    }

    /// One window as Accessibility knows it (AX lists only the current Space's windows).
    public struct AXEntry: Equatable {
        public let id: CGWindowID
        public let subrole: String?
        public let minimized: Bool
        public init(id: CGWindowID, subrole: String?, minimized: Bool) { self.id = id; self.subrole = subrole; self.minimized = minimized }
    }

    /// Smaller than this is a strip, a badge or a tracking area, never a window to watch (build
    /// 97's minimum, kept: review r2, a narrow real window must stay listed).
    public static let minWidth: CGFloat = 80, minHeight: CGFloat = 60
    /// An off-screen window AX does not know is kept (another Space) only from this size up.
    public static let plausibleWidth: CGFloat = 160, plausibleHeight: CGFloat = 100
    /// AX subroles of windows a user works in.
    public static let windowSubroles: Set<String> = ["AXStandardWindow", "AXDialog", "AXFloatingWindow", "AXSystemDialog"]

    /// The candidates of the list: layer 0, a regular app, not a strip.
    static func candidate(_ w: CGEntry, _ apps: [pid_t: App]) -> Bool {
        w.layer == 0 && (apps[w.pid]?.regular ?? false) && w.frame.width >= minWidth && w.frame.height >= minHeight
    }

    static func titled(_ w: CGEntry) -> Bool { !(w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The processes whose AX windows `offered` needs: those with an off-screen candidate.
    public static func needsAX(_ windows: [CGEntry], apps: [pid_t: App]) -> Set<pid_t> {
        Set(windows.filter { candidate($0, apps) && !$0.onScreen }.map(\.pid))
    }

    /// A process that only keeps windows for another one (e.g. a second process of the same app
    /// with titled panels ordered out): no window on screen, AX answered and knows none, while
    /// another process of the same app (bundle id or name) has some. A process whose AX query
    /// failed or timed out (absent from `ax`) is never one (review r1: unknown is not "none").
    /// (Not "nested in another app's bundle": real apps such as Simulator live inside Xcode.app.)
    static func helper(_ pid: pid_t, _ windows: [CGEntry], _ apps: [pid_t: App], _ ax: [pid_t: [AXEntry]]) -> Bool {
        guard let app = apps[pid] else { return false }
        func visible(_ p: pid_t) -> Bool {
            windows.contains { $0.pid == p && $0.layer == 0 && $0.onScreen && $0.alpha > 0.01 } || !(ax[p] ?? []).isEmpty
        }
        guard let mine = ax[pid], mine.isEmpty, !visible(pid) else { return false }
        return apps.contains { other, o in
            other != pid && o.regular && (o.bundleID != nil && o.bundleID == app.bundleID || !o.name.isEmpty && o.name == app.name) && visible(other)
        }
    }

    /// Whether the user would recognise this window as one (`w` a candidate).
    /// - On screen: kept unless fully transparent.
    /// - Off screen, with Accessibility (`ax` non-nil): kept when AX knows it for its process
    ///   (minimized, or a standard / dialog / floating window); otherwise, to keep windows on
    ///   another Space (which AX does not list), only with a title, a plausible size, and its
    ///   process not a helper.
    /// - Off screen, without Accessibility: kept with a title.
    static func offered(_ w: CGEntry, windows: [CGEntry], apps: [pid_t: App], ax: [pid_t: [AXEntry]]?) -> Bool {
        // Fully transparent: never, on screen or off (review r1: an AX entry or a title must not
        // admit an invisible window).
        guard w.alpha > 0.01 else { return false }
        if w.onScreen { return true }
        // No Accessibility, or this process's AX query failed or timed out (review r2): as
        // without Accessibility, by the title.
        guard let ax, let known = ax[w.pid] else { return titled(w) }
        if let known = known.first(where: { $0.id == w.id }), known.minimized || known.subrole.map(windowSubroles.contains) == true {
            return true
        }
        return titled(w) && w.frame.width >= plausibleWidth && w.frame.height >= plausibleHeight
            && !helper(w.pid, windows, apps, ax)
    }

    /// The phone's window list, front to back. `ax`: nil without Accessibility; otherwise the AX
    /// windows of the processes in `needsAX` that answered (a process left out: its AX query failed
    /// or timed out, "unknown"). `minimized` is filled for off-screen windows AX knows.
    public static func select(_ windows: [CGEntry], apps: [pid_t: App], ax: [pid_t: [AXEntry]]?) -> [DesktopWindows.Info] {
        windows.compactMap { w in
            guard candidate(w, apps), offered(w, windows: windows, apps: apps, ax: ax), let app = apps[w.pid] else { return nil }
            let minimized = w.onScreen ? nil : ax?[w.pid]?.first { $0.id == w.id }?.minimized
            return DesktopWindows.Info(id: w.id, pid: w.pid, app: app.name, bundleID: app.bundleID, title: w.title, frame: w.frame,
                                       onScreen: w.onScreen, minimized: minimized)
        }
    }

    /// Whether a watch of window `id` may go ahead (build 98: a stale phone, or an old list, may
    /// still name a hidden helper window). Windows that are not list candidates (system prompts,
    /// other layers, background processes: `system_dialog`) are not this rule's to refuse.
    public static func watchable(_ id: CGWindowID, windows: [CGEntry], apps: [pid_t: App], ax: [pid_t: [AXEntry]]?) -> Bool {
        guard let w = windows.first(where: { $0.id == id }) else { return true }   // gone: window_not_found decides
        guard w.layer == 0, apps[w.pid]?.regular ?? false else { return true }
        // On screen: only a transparent window or a strip (below build 97's minimum) is refused
        // (review r1: a 110 × 80 sheet offered as `system_dialog` stays watchable).
        return candidate(w, apps) && offered(w, windows: windows, apps: apps, ax: ax)
    }
}
