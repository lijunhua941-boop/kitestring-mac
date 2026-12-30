import Foundation

/// When to insert the polished text in one go instead of inserting the raw
/// text first and swapping the polish in later.
///
/// Swapping needs Accessibility to read back and replace what was pasted.
/// Terminals and most Electron/Chromium editors do not allow that, and in
/// those apps the old flow silently left the raw transcript unpolished. There
/// we wait for the polish (about 2 s more) and paste the finished text once.
public enum PolishStrategy {
    /// Apps known not to support reading back / replacing pasted text.
    public static let knownNoReplace: [String] = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
        "com.exafunction.windsurf", "com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "notion.id", "md.obsidian", "com.linear",
    ]

    public static func waitForPolish(bundleID: String?, userAlwaysWaits: Bool, learnedNoReplace: Set<String>) -> Bool {
        if userAlwaysWaits { return true }
        guard let id = bundleID, !id.isEmpty else { return false }
        return knownNoReplace.contains(id) || learnedNoReplace.contains(id)
    }

    /// Failed verifications in a row before an app is treated as not replaceable.
    /// One failure is often a one-off (typing during the check, autocorrect, a slow app).
    public static let strikesToLearn = 2

    /// Learning from what actually happened: an app joins the set after
    /// `strikesToLearn` failed verifications in a row; a success clears its strikes
    /// and removes it. Returns the new set and strike counts.
    public static func learn(_ set: Set<String>, strikes: [String: Int] = [:], bundleID: String?, replaceable: Bool)
        -> (set: Set<String>, strikes: [String: Int]) {
        guard let id = bundleID, !id.isEmpty, !knownNoReplace.contains(id) else { return (set, strikes) }
        var s = set, k = strikes
        if replaceable {
            s.remove(id); k[id] = nil
        } else {
            k[id] = (k[id] ?? 0) + 1
            if k[id]! >= strikesToLearn { s.insert(id); k[id] = nil }
        }
        return (s, k)
    }
}
