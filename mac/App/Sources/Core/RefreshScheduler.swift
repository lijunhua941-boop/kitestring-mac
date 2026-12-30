import Foundation

/// How often the menu bar App asks the helper for its state (D1 应修 15, D4 应修 1–2): every few
/// seconds while the menu is open, otherwise rarely; never two refreshes at once — a request
/// that arrives during one is merged into a single follow-up.
struct RefreshScheduler {
    static let openInterval: TimeInterval = 5
    static let closedInterval: TimeInterval = 45
    static func interval(menuOpen: Bool) -> TimeInterval { menuOpen ? openInterval : closedInterval }
    /// Timer tolerance: lets the system batch the wake-ups.
    static func tolerance(menuOpen: Bool) -> TimeInterval { menuOpen ? 1 : 15 }

    private(set) var running = false
    private(set) var pending = false

    /// true: start a refresh now. false: one is running; it will be followed by one more.
    mutating func request() -> Bool {
        if running { pending = true; return false }
        running = true
        return true
    }
    /// true: run the merged follow-up now (still "running").
    mutating func finished() -> Bool {
        if pending { pending = false; return true }
        running = false
        return false
    }
}
