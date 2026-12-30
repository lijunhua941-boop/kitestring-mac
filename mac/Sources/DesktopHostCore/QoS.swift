import Foundation

/// Round 3 (R3-B, docs/DESKTOP.md §6): remote is always below the Mac's terminal sessions. The
/// helper's terminal work (tmux, the `vibe-host` relays under sshd) runs at the default QoS; the
/// desktop's input and control work runs at that QoS at most, never above it, and its video work
/// (capture, encoding, the terminal-activity sampler) below it (utility, build 104).
public enum DesktopQoS {
    /// Input, control messages, the stream's reading and writing, clipboard and activation work.
    public static let control: DispatchQoS = .default
    /// The same for a `Thread`.
    public static let thread: QualityOfService = .default
}
