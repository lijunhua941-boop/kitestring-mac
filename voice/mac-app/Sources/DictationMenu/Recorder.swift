import AVFoundation
import CoreAudio
import Foundation
import DictationMenuCore

/// Records the default microphone into a durable 16 kHz mono 16-bit WAV file.
/// If the input device changes mid-recording (headphones in or out), the engine is rebuilt on the
/// new default input and keeps appending to the same file (see InputRecovery); nothing is dropped.
///
/// The audio engine is opened, restarted and stopped on the recorder's own serial queue: `start`
/// and `stop` return at once, so the hotkey's event-tap callback (which the system disables when it
/// takes too long) never waits for AUHAL or a Bluetooth input (build 60, F-1).
final class Recorder {
    static let maxDuration: TimeInterval = 600

    enum InputChange {
        /// The input device changed; recording continues on the new one (restart number).
        case switched(restarts: Int)
        /// The input could not be recovered. The recording is still open with everything captured
        /// so far: the owner should stop() and recognise it.
        case lost
        /// Processing or saving failed; finish with the successfully saved prefix.
        case failed
    }

    /// How a recording ended: its WAV is complete, or the input never opened (the empty file is gone).
    enum Outcome {
        case saved(duration: TimeInterval)
        case failedToStart(Error)
    }

    /// Called on the main queue when the maximum duration is reached.
    var onMaxDuration: (() -> Void)?
    /// Called on the main queue when the audio input changed under a running recording.
    var onInputChange: ((InputChange) -> Void)?

    /// Engine and file work. Serial, so a stop queued behind a slow start waits for it.
    private let queue = DispatchQueue(label: "dictationmenu.recorder", qos: .userInteractive)

    /// One recording. `url` and `sink` are shared; the rest is touched only on `queue`.
    private final class Recording {
        let url: URL
        let sink: Sink
        var engine: AVAudioEngine?
        var configObserver: NSObjectProtocol?
        var startError: Error?
        var stopped = false
        init(url: URL, sink: Sink) { self.url = url; self.sink = sink }
    }

    // Main-thread state.
    private var current: Recording?
    private var recovery: InputRecovery?
    private var watchdog: Timer?
    /// Bumped on every start/stop so a late completion never touches a later recording.
    private var generation = 0
    /// Kept after stop() so the final tail can still be cut from memory.
    private var lastSink: Sink?

    /// Shared between the audio thread and the main thread.
    final class Sink: @unchecked Sendable {
        enum AppendResult: Equatable { case accepted, limit, failed, ignored }
        private let lock = NSLock()
        private var file: AVAudioFile?
        private var closed = false
        private var frames: AVAudioFramePosition = 0
        private var level: Float = 0
        private var maxReported = false
        private var failed = false
        private let write: (AVAudioFile, AVAudioPCMBuffer) throws -> Void
        /// Every sample so far as 16-bit PCM, for live-recognition snapshots
        /// (10 min = 19.2 MB).
        private var pcm: [Int16] = []

        /// `file` may come later (`open`): the recorder opens it on its queue, after handing the sink out.
        init(file: AVAudioFile? = nil, write: @escaping (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) }) {
            self.file = file; self.write = write; pcm.reserveCapacity(16000 * 60)
        }

        func open(_ file: AVAudioFile) { lock.lock(); if !closed { self.file = file }; lock.unlock() }

        func append(_ buffer: AVAudioPCMBuffer, level newLevel: Float) -> AppendResult {
            lock.lock(); defer { lock.unlock() }
            guard !failed, let file else { return .ignored }
            guard let data = buffer.floatChannelData?[0] else { failed = true; return .failed }
            do { try write(file, buffer) } catch { failed = true; return .failed }
            // Only durable frames count as captured. A failed write must not let the live
            // transcript advance beyond the recoverable WAV, nor silently keep recording.
            frames += AVAudioFramePosition(buffer.frameLength)
            for i in 0..<Int(buffer.frameLength) { pcm.append(Int16(max(-1, min(1, data[i])) * 32767)) }
            level = newLevel
            if !maxReported && Double(frames) / 16000 >= Recorder.maxDuration {
                maxReported = true
                return .limit
            }
            return .accepted
        }

        /// Returns true only on the first failure while open; stale callbacks after stop
        /// cannot fail the next recording or generate repeated stop notifications.
        func fail() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard file != nil, !failed else { return false }
            failed = true
            return true
        }

        var currentLevel: Float { lock.lock(); defer { lock.unlock() }; return level }
        var hasFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }
        var frameCount: Int64 { lock.lock(); defer { lock.unlock() }; return frames }
        var duration: TimeInterval { lock.lock(); defer { lock.unlock() }; return Double(frames) / 16000 }

        /// WAV of the audio from `fromMs` to now, with where it really starts.
        func snapshot(fromMs: Int) -> (wav: Data, baseMs: Int, durationMs: Int)? {
            // Only the copy of the samples happens under the lock (the audio callback needs it);
            // encoding up to ten minutes of audio does not.
            lock.lock()
            let start = min(WAV.sampleIndex(ms: fromMs), pcm.count)
            guard pcm.count - start > 1600 else { lock.unlock(); return nil }
            let samples = Array(pcm[start...])
            lock.unlock()
            return (WAV.encode(samples[...]), start * 1000 / 16000, samples.count * 1000 / 16000)
        }

        /// Closes the file (finalising the WAV header) and stops accepting audio.
        func close() { lock.lock(); file = nil; closed = true; lock.unlock() }
    }

    var level: Float { current?.sink.currentLevel ?? 0 }

    /// Live-recognition snapshot of the current (or just finished) recording.
    func snapshot(fromMs: Int) -> (wav: Data, baseMs: Int, durationMs: Int)? { (current?.sink ?? lastSink)?.snapshot(fromMs: fromMs) }
    /// Seconds written so far; each buffer is on disk before it is counted.
    var duration: TimeInterval { current?.sink.duration ?? 0 }
    var hasFailed: Bool { current?.sink.hasFailed ?? false }
    var isRecording: Bool { current != nil }

    /// Frees the finished recording's samples once its tail has been recognised (F-13).
    func releaseSnapshot() { lastSink = nil }

    /// Starts recording into `url` and returns at once; the input opens on the recorder queue.
    /// `completion` runs on the main queue: nil once audio flows, or the error (the empty file is
    /// removed) when the input could not be opened. A recording stopped before that settles reports
    /// the failure through stop()'s outcome instead.
    func start(to url: URL, completion: @escaping (Error?) -> Void) {
        cancel()
        lastSink = nil
        generation += 1
        let rec = Recording(url: url, sink: Sink())
        current = rec
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ], commonFormat: .pcmFormatFloat32, interleaved: false)
                rec.sink.open(file)
                rec.engine = try self.makeEngine(feeding: rec.sink)
                self.observeConfiguration(rec)
            } catch {
                rec.startError = error
                rec.stopped = true
                rec.sink.close()
                PendingRecordings.removeIfEmpty(url)
                DispatchQueue.main.async {
                    guard self.current === rec else { return } // stopped meanwhile: stop() reports it
                    self.current = nil
                    completion(error)
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current === rec else { return }
                self.recovery = InputRecovery(startedAt: Self.now)
                let watchdog = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkInput() }
                RunLoop.main.add(watchdog, forMode: .common) // keeps checking while the menu is open
                self.watchdog = watchdog
                completion(nil)
            }
        }
    }

    /// An engine on the current default input, converting to 16 kHz mono into `sink`, already running.
    private func makeEngine(feeding sink: Sink) throws -> AVAudioEngine {
        // With no microphone at all (a Mac mini whose USB mic is unplugged) the input node still
        // reports a made-up 2 ch 44.1 kHz format, and installTap then raises an Objective-C
        // exception that Swift cannot catch: the app aborted on every press (2026-11-18). So the
        // device and the formats are checked first and any doubt becomes an ordinary error.
        guard Self.defaultInputChannels() > 0 else { throw RecorderError.noDevice }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        let hwFormat = input.inputFormat(forBus: 0)
        if let problem = Self.tapProblem(tap: inFormat, hardware: hwFormat) { throw problem }
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { throw RecorderError.noInput }
        let ratio = 16000 / inFormat.sampleRate

        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else {
                if sink.fail() { self?.reportFailure(of: sink) }
                return
            }
            var fed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, status != .error, status != .endOfStream else {
                if sink.fail() { self?.reportFailure(of: sink) }
                return
            }
            guard out.frameLength > 0 else { return } // legal converter buffering
            switch sink.append(out, level: Self.level(of: out)) {
            case .limit:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.current?.sink === sink else { return }
                    self.onMaxDuration?()
                }
            case .failed: self?.reportFailure(of: sink)
            case .accepted, .ignored: break
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        return engine
    }

    private func reportFailure(of sink: Sink) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.current?.sink === sink else { return }
            self.onInputChange?(.failed)
        }
    }

    // MARK: Input changes

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// On `queue`, once `rec.engine` runs.
    private func observeConfiguration(_ rec: Recording) {
        guard let engine = rec.engine else { return }
        // Posted when the engine's I/O changed (default input device, sample rate); the engine has
        // stopped itself by then and its tap delivers nothing more.
        rec.configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                    object: engine, queue: .main) { [weak self, weak rec] _ in
            guard let self, let rec, self.current === rec else { return }
            self.apply(self.recovery?.configurationChanged(at: Self.now) ?? .none, to: rec)
        }
    }

    /// Watchdog: an input that stops delivering without a notification is handled the same way.
    private func checkInput() {
        guard let rec = current else { return }
        apply(recovery?.tick(frames: rec.sink.frameCount, at: Self.now) ?? .none, to: rec)
    }

    private func apply(_ decision: InputRecovery.Decision, to rec: Recording) {
        switch decision {
        case .none: break
        case .restart: queue.async { [weak self] in self?.restartEngine(rec) }
        case .retryLater:
            DispatchQueue.main.asyncAfter(deadline: .now() + InputRecovery.retryDelay) { [weak self] in
                guard let self, self.current === rec else { return }
                self.queue.async { [weak self] in self?.restartEngine(rec) }
            }
        case .finish: onInputChange?(.lost)
        }
    }

    /// On `queue`: rebuilds the engine on the current default input, appending to the same sink and file.
    private func restartEngine(_ rec: Recording) {
        guard !rec.stopped else { return }
        if let old = rec.engine {
            old.inputNode.removeTap(onBus: 0)
            old.stop()
            rec.engine = nil
        }
        if let observer = rec.configObserver {
            NotificationCenter.default.removeObserver(observer)
            rec.configObserver = nil
        }
        do {
            rec.engine = try makeEngine(feeding: rec.sink)
            observeConfiguration(rec)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current === rec else { return }
                self.recovery?.restarted(at: Self.now)
                self.onInputChange?(.switched(restarts: self.recovery?.restarts ?? 0))
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current === rec else { return }
                self.apply(self.recovery?.restartFailed() ?? .finish, to: rec)
            }
        }
    }

    /// Detaches the recording at once (a new one may start) and finishes it on the recorder queue:
    /// the input stops and the WAV is finalised (removed when `discard`). `done` then runs on the
    /// main queue. Returns the file, or nil when nothing was recording.
    @discardableResult
    func stop(discard: Bool = false, done: @escaping (Outcome) -> Void = { _ in }) -> URL? {
        guard let rec = current else { return nil }
        current = nil
        generation += 1
        let gen = generation
        watchdog?.invalidate()
        watchdog = nil
        recovery = nil
        queue.async { [weak self] in
            rec.stopped = true
            if let engine = rec.engine {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                rec.engine = nil
            }
            if let observer = rec.configObserver {
                NotificationCenter.default.removeObserver(observer)
                rec.configObserver = nil
            }
            rec.sink.close()
            let outcome: Outcome
            if let error = rec.startError {
                outcome = .failedToStart(error)
            } else if discard {
                try? PendingRecordings.remove(rec.url)
                outcome = .saved(duration: rec.sink.duration)
            } else {
                outcome = .saved(duration: Self.savedDuration(rec.url, fallback: rec.sink.duration))
            }
            // A partial write can leave more audio in the WAV than in the memory snapshot.
            // After failure always recognise that full file, rather than an incomplete tail.
            let keep = discard || rec.sink.hasFailed ? nil : rec.sink
            DispatchQueue.main.async {
                if let self, self.generation == gen { self.lastSink = keep }
                done(outcome)
            }
        }
        return rec.url
    }

    static func savedDuration(_ url: URL, fallback: TimeInterval) -> TimeInterval {
        try? PendingRecordings.repairInterruptedWav(url)
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return fallback }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Stops and removes the recording; `done` runs on the main queue once the file is gone.
    func cancel(done: @escaping (Outcome) -> Void = { _ in }) {
        stop(discard: true, done: done)
    }

    /// RMS mapped to 0...1 over a -50...0 dBFS range.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 50) / 50))
    }
}

extension Recorder {
    /// Why a tap with format `tap` on an input whose hardware runs `hardware` would raise
    /// (AVAudioEngine throws an uncatchable exception on a sample-rate mismatch), or nil when it is safe.
    static func tapProblem(tap: AVAudioFormat, hardware: AVAudioFormat) -> RecorderError? {
        guard tap.sampleRate > 0, tap.channelCount > 0 else { return .noInput }
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return .noDevice }
        guard tap.sampleRate == hardware.sampleRate else { return .formatMismatch }
        return nil
    }

    /// Input channels of the system default input device; 0 when there is none.
    static func defaultInputChannels() -> Int {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return 0 }
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                             mScope: kAudioObjectPropertyScopeInput,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

enum RecorderError: Error {
    case noInput
    /// No microphone is connected (no default input device, or it has no input channels).
    case noDevice
    /// The input node's format does not match the hardware (the device changed under us).
    case formatMismatch
}
