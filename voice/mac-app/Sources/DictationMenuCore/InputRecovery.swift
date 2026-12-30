import Foundation

/// What the recorder does when its audio input goes away mid-recording: the default input device
/// changed (headphones plugged in or out, AirPods connecting), so AVAudioEngine stopped itself and
/// posted `AVAudioEngineConfigurationChange`, or buffers simply stopped arriving.
///
/// Audio already captured is never dropped. The recorder first rebuilds its engine on the current
/// default input and keeps appending to the same recording (`restart`); if the new device is not
/// ready it tries once more after `retryDelay`; if that fails too, or the device keeps flapping,
/// the recording ends and what was captured is recognised like a normal stop (`finish`).
public struct InputRecovery: Sendable {
    public enum Decision: Equatable, Sendable {
        case none
        /// Rebuild the engine on the current default input; keep appending to the same recording.
        case restart
        /// The restart failed; try once more after `retryDelay` (the new device may be settling).
        case retryLater
        /// Live input cannot be recovered: stop and recognise what was captured.
        case finish
    }

    /// Restarts allowed per recording before a flapping device ends it.
    public static let maxRestarts = 5
    /// No new audio for this long counts as a lost input (the tap delivers silence, too).
    public static let stallTimeout: TimeInterval = 3
    public static let retryDelay: TimeInterval = 0.5

    public private(set) var restarts = 0
    public private(set) var finished = false
    /// A failed restart is waiting for its retry.
    private var awaitingRetry = false
    private var lastFrames: Int64 = 0
    private var lastProgressAt: TimeInterval

    public init(startedAt: TimeInterval) { lastProgressAt = startedAt }

    /// The engine reported a configuration change (it has stopped itself).
    public mutating func configurationChanged(at now: TimeInterval) -> Decision {
        guard !finished, !awaitingRetry else { return .none } // a pending retry uses the newest device anyway
        guard restarts < Self.maxRestarts else { finished = true; return .finish }
        restarts += 1
        lastProgressAt = now
        return .restart
    }

    /// Starting the rebuilt engine threw.
    public mutating func restartFailed() -> Decision {
        guard !finished else { return .none }
        if !awaitingRetry { awaitingRetry = true; return .retryLater }
        awaitingRetry = false
        finished = true
        return .finish
    }

    /// The rebuilt engine is running.
    public mutating func restarted(at now: TimeInterval) {
        awaitingRetry = false
        lastProgressAt = now
    }

    /// Periodic check (about once a second) with the number of frames written so far.
    public mutating func tick(frames: Int64, at now: TimeInterval) -> Decision {
        guard !finished, !awaitingRetry else { return .none }
        if frames != lastFrames {
            lastFrames = frames
            lastProgressAt = now
            return .none
        }
        guard now - lastProgressAt >= Self.stallTimeout else { return .none }
        return configurationChanged(at: now)
    }
}
