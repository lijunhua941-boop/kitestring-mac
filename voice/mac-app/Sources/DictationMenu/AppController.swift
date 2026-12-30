import AVFoundation
import AppKit
import DictationMenuCore

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Phase { case idle, recording, transcribing, polishing }

    private let settings = Settings()
    private let client = DictateClient()
    private let hud = HUD()
    private let recorder = Recorder()
    private let hotkey = HotkeyMonitor()
    private let inserter = TextInserter()
    private var machine = HotkeyStateMachine()

    private var statusItem: NSStatusItem!
    private var phase: Phase = .idle
    private var session = 0
    /// Where the dictation started: only the app, read without Accessibility IPC at key-down.
    private struct Target { let app: String? }
    private var target: Target?
    /// Pending recordings currently being recognised (never offered for retry or discarded).
    private var inFlight = Set<URL>()
    /// Polish requests by session, so a newer dictation can cancel older ones.
    private var polishTasks: [Int: Task<DictateClient.Polished?, Error>] = [:]
    /// Text waiting for the clipboard until no paste is in flight.
    private var clipboard = DeferredClipboard()
    /// A superseded dictation was copied; tell the user once the current flow ends.
    private var supersededNotice = false
    /// Session of the dictation whose recording/recognition/insertion is still running.
    private var activeFlow: Int?
    private var lastUserInput: TimeInterval = 0
    private var tracked: TrackedInsertion?
    private var serviceOK = true
    private var micGranted = Permissions.microphoneGranted
    private var axGranted = AX.isTrusted
    private var levelTimer: Timer?
    // Live recognition while recording (see LiveTranscript).
    private static let liveInterval: TimeInterval = 6
    private var live = LiveTranscript()
    private var nextLiveAt: TimeInterval = 7
    private var liveTimer: Timer?
    private var liveTask: Task<Void, Never>?
    // Screen context captured at key-down (see ContextCapture).
    private var contextCapture: ContextHandle?
    private var context: DictationContext?
    /// How long recognition waits for the context capture after the key is released (decision 7,
    /// build 60): after that it goes ahead with whatever was read, instead of up to ~1.5 s of AX calls.
    private static let contextWait: TimeInterval = 0.4
    private static let recordingFailureMessage = "录音处理或保存失败，录音已停止，正在识别已录部分…"
    private static let recordingIO = DispatchQueue(label: "dictationmenu.recording-history", qos: .utility)
    private var recordingHistory: [URL] = []
    private var activeRecordingURL: URL?
    /// Focus check of the tracked insertion in flight (off the main thread, see checkFeedback).
    private var feedbackCheck: Task<Void, Never>?
    /// 「开机启动」as last read from launchd, refreshed off the main thread (launchctl takes 20–100 ms).
    private var launchAtLogin = false
    private weak var launchAtLoginItem: NSMenuItem?

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon()

        hotkey.onEvent = { [weak self] event in self?.handleHotkey(event) }
        hotkey.onUserInput = { [weak self] in self?.lastUserInput = ProcessInfo.processInfo.systemUptime }
        // The user pasting what was handed off claims it: it will not be kept in front of the next hand-off.
        // The pasteboard (possibly megabytes) is read inside the tap callback only while a hand-off is pending.
        hotkey.onUserPaste = { [weak self] in
            guard let self, self.clipboard.handedOff != nil else { return }
            self.clipboard.userPasted(clipboard: NSPasteboard.general.string(forType: .string))
        }
        hotkey.swallowEscape = { [weak self] in self?.machine.isRecording ?? false }
        hotkey.swallowKey = { [weak self] now in self?.machine.swallowsKey(at: now) ?? false }
        // A click on the floating card while listening ends the recording (build 59): the same as
        // releasing or tapping Right Option again, so the hotkey state goes back to idle first.
        hotkey.clickOnOwnUI = { [weak self] in self?.hud.containsMouse ?? false }
        hud.onTap = { [weak self] in
            guard let self, self.phase == .recording else { return }
            log("card clicked: finishing the recording")
            self.machine.reset()
            self.finishRecording()
        }
        recorder.onMaxDuration = { [weak self] in
            guard let self, self.phase == .recording else { return }
            self.machine.reset()
            self.finishRecording()
        }
        // Headphones plugged in or out while recording: the recorder carries on with the new input,
        // or, if it cannot, the audio captured so far is recognised (never silently cut off).
        recorder.onInputChange = { [weak self] change in
            guard let self, self.phase == .recording else { return }
            switch change {
            case let .switched(restarts):
                log("input device changed, recording continues (restart \(restarts))")
                self.hud.updateCaption("输入设备已切换，继续录音")
            case .lost:
                log("input device lost, finishing the recording (\(Int(self.recorder.duration)) s)")
                self.machine.reset()
                self.finishRecording(note: "输入设备已断开，录音已结束，正在识别已录部分…")
            case .failed:
                log("recording processing or write failed, finishing the saved prefix")
                self.machine.reset()
                self.finishRecording(note: Self.recordingFailureMessage)
            }
        }

        if Permissions.microphone == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        if !axGranted { AX.promptForTrust() }
        _ = hotkey.start()
        log("started (mic=\(Permissions.describe(Permissions.microphone)) ax=\(axGranted) tap=\(hotkey.isRunning))")
        if !axGranted || Permissions.microphone == .denied {
            hud.show("DictationMenu 需要授权：\(missingPermissions().joined(separator: "、"))（见菜单栏）", .warning, hideAfter: 6)
        }

        // Pick up permissions without a restart, and keep an eye on the dictation service.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPermissions() }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFeedback() }
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshService() }
        }
        inserter.onPasteFinished = { [weak self] in self?.flushClipboard() }
        // Local audio retention: evaluation clips and pending recordings, on launch and hourly.
        pruneStores()
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pruneStores() }
        }
        refreshService()
        refreshLaunchAtLogin()
    }

    private func missingPermissions() -> [String] {
        var missing: [String] = []
        if !micGranted { missing.append("麦克风") }
        if !axGranted { missing.append("辅助功能") }
        return missing
    }

    private func pollPermissions() {
        let mic = Permissions.microphoneGranted, ax = AX.isTrusted
        if ax && !hotkey.isRunning { _ = hotkey.start() }
        guard mic != micGranted || ax != axGranted else { return }
        micGranted = mic
        axGranted = ax
        log("permissions changed: mic=\(mic) ax=\(ax) tap=\(hotkey.isRunning)")
        updateIcon()
        if mic && ax && phase == .idle { hud.show("权限已就绪，按住右 Option 说话", .success, hideAfter: 2.5) }
    }

    private func refreshService() {
        Task {
            let ok = await client.health()
            if ok != serviceOK { log("service \(ok ? "up" : "down")") }
            serviceOK = ok
            updateIcon()
        }
    }

    // MARK: Hotkey → recording

    /// Runs inside the event-tap callback. The state machine must decide there (auto-repeat and
    /// swallowed keys depend on its state being current); what it decides runs on the next main-queue
    /// turn, so the callback returns within microseconds and the system never disables the tap.
    /// The main queue keeps the order (a stop never runs before its start); each body guards on `phase`.
    private func handleHotkey(_ event: HotkeyEvent) {
        let action = machine.handle(event)
        guard action != .none else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch action {
                case .none: break
                case .start: self.beginRecording()
                case .startTranslate: self.beginRecording(translate: true)
                case .stop: self.finishRecording()
                case let .cancel(silent): self.cancelRecording(silent: silent)
                }
            }
        }
    }

    /// Sessions started with Shift + Right Option: their text is inserted translated.
    /// Session → target language ("en"/"es"), fixed when the recording starts.
    private var translateSessions: [Int: String] = [:]
    private static let translateNames = ["en": "English", "es": "Español"]

    private func beginRecording(translate: Bool = false) {
        finalizeFeedback()
        liveTask?.cancel()
        session += 1 // supersedes an earlier dictation: it will never paste into this one
        translateSessions = translateSessions.filter { $0.key > session - 8 } // cancelled sessions never reach process()
        if translate { translateSessions[session] = settings.translateTarget }
        cancelSupersededPolish()
        guard Permissions.microphoneGranted else {
            machine.reset()
            if Permissions.microphone == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
            hud.show("没有麦克风权限：请在菜单栏 DictationMenu → 权限状态 中授权", .error, hideAfter: 3)
            flowEnded()
            return
        }
        // Only the frontmost app is noted here (no Accessibility IPC on the hotkey path);
        // everything that talks to the target app runs off the main thread after recording started.
        let frontApp = NSWorkspace.shared.frontmostApplication
        target = Target(app: frontApp?.bundleIdentifier)
        let url: URL
        do {
            url = try PendingRecordings.prepare(lang: settings.lang, translate: translateSessions[session])
        } catch {
            machine.reset()
            log("recorder start failed: \(error)")
            hud.show("麦克风启动失败", .error)
            flowEnded()
            return
        }
        activeRecordingURL = url
        inFlight.insert(url.standardizedFileURL)
        let s = session
        // The card shows listening at once; the input opens on the recorder's queue (a Bluetooth
        // headset can take a second) and a failure takes the card back again.
        recorder.start(to: url) { [weak self] error in
            guard let self, let error else { return }
            self.recordingStartFailed(session: s, url: url, error: error)
        }
        phase = .recording
        activeFlow = session
        hud.showRecording()
        if let to = translateSessions[session] {
            hud.updateCaption("翻译模式 → \(Self.translateNames[to] ?? "English")")
        }
        updateIcon()
        startContextCapture(app: frontApp)
        live = LiveTranscript()
        nextLiveAt = 7
        liveTask = nil
        let liveSession = session
        liveTimer?.invalidate()
        liveTimer = Self.commonModeTimer(interval: 1) { [weak self] in self?.tickLive(session: liveSession) }
        levelTimer?.invalidate()
        levelTimer = Self.commonModeTimer(interval: 0.05) { [weak self] in
            guard let self, self.phase == .recording else { return }
            self.hud.updateRecording(level: self.recorder.level, elapsed: self.recorder.duration)
        }
    }

    /// A repeating main-thread timer that keeps firing while a menu is open (`.common` modes).
    private static func commonModeTimer(interval: TimeInterval, _ body: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { body() } }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// The input could not be opened after the card already showed listening: take it back.
    /// Reached from the recorder's start completion, or from stop()'s outcome when the key was
    /// released before the failure was known.
    private func recordingStartFailed(session s: Int, url: URL, error: Error) {
        log("recorder start failed: \(error)")
        PendingRecordings.removeIfEmpty(url)
        inFlight.remove(url.standardizedFileURL)
        guard s == session else { return }
        if activeRecordingURL == url { activeRecordingURL = nil }
        machine.reset()
        if phase == .recording {
            endRecordingUI()
        } else {
            phase = .idle
            updateIcon()
        }
        if case RecorderError.noDevice = error {
            hud.show("没有找到麦克风：请连接麦克风后再试", .error, hideAfter: 3)
        } else {
            hud.show("麦克风启动失败", .error)
        }
        flowEnded()
    }

    /// Screen context (and, for Electron, enabling its accessibility tree) is read on a background
    /// thread with a 0.25 s Accessibility timeout per call. A capture still running from the previous
    /// press is cancelled: nobody waits for it, and quick presses must not pile them up.
    private func startContextCapture(app frontApp: NSRunningApplication?) {
        contextCapture?.task.cancel()
        let progress = ContextCapture.Progress(DictationContext(bundleID: frontApp?.bundleIdentifier, appName: frontApp?.localizedName))
        let t0 = ProcessInfo.processInfo.systemUptime
        let task = Task.detached(priority: .userInitiated) { ContextCapture.capture(app: frontApp, progress: progress) }
        contextCapture = ContextHandle(task: task, progress: progress)
        context = nil
        let ctxSession = session
        Task { [weak self] in
            let c = await task.value
            guard let self, self.session == ctxSession else { return }
            self.context = c
            log("context app=\(c.bundleID ?? "-") title=\(c.title?.count ?? 0) before=\(c.before?.count ?? 0) selected=\(c.selected?.count ?? 0) ms=\(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000))")
        }
    }

    /// Sends what was said since the committed point; the service commits
    /// finished segments and the HUD shows them while the user keeps talking.
    private func tickLive(session s: Int) {
        guard s == session, phase == .recording, liveTask == nil, recorder.duration >= nextLiveAt,
              let snap = recorder.snapshot(fromMs: live.snapshotStartMs) else { return }
        nextLiveAt = recorder.duration + Self.liveInterval
        let lang = settings.lang, from = live.committedMs, tail = live.committedTail, screen = context?.nameSource
        liveTask = Task { [weak self, client] in
            let result = try? await client.partial(audio: snap.wav, lang: lang, baseMs: snap.baseMs, fromMs: from, committedTail: tail, screen: screen)
            await MainActor.run {
                guard let self else { return }
                guard s == self.session else { return }
                self.liveTask = nil
                guard let result else { return }
                self.live.apply(commitText: result.commitText, commitEndMs: result.commitEndMs, live: result.live)
                if self.phase == .recording {
                    let mark = self.translateSessions[s].map { "译→\($0.uppercased())  " } ?? ""
                    self.hud.updateCaption(mark + self.live.caption())
                }
            }
        }
    }

    private func endRecordingUI() {
        liveTimer?.invalidate()
        liveTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        phase = .idle
        updateIcon()
    }

    private func cancelRecording(silent: Bool) {
        guard phase == .recording else { return }
        liveTask?.cancel()
        liveTask = nil
        session += 1
        recorder.cancel()
        if let url = activeRecordingURL { inFlight.remove(url.standardizedFileURL) }
        activeRecordingURL = nil
        endRecordingUI()
        if silent { hud.hide() } else { hud.show("已取消", .info, hideAfter: 1) }
        flowEnded()
    }

    /// `note`: why the recording ended early, shown instead of the plain 「识别中…」.
    private func finishRecording(note: String? = nil) {
        guard phase == .recording, recorder.isRecording, let url = activeRecordingURL else { return }
        // The user's stop can beat the queued failure callback to the main thread.
        let note = note ?? (recorder.hasFailed ? Self.recordingFailureMessage : nil)
        // An interrupted/failed recording goes through the recovery store even if its
        // saved prefix is short; do not turn a disk/conversion failure into “ignored”.
        // Without a failure the frames counted are the frames on disk, so no file read is needed here.
        let short = note == nil && recorder.duration < 0.4
        // A partial still in flight is not needed: the tail is decoded again from the committed point
        // (the request is cancelled so it does not hold up the final recognition, F-8).
        if liveTask != nil { log("partial in flight cancelled at stop") }
        liveTask?.cancel()
        liveTask = nil
        activeRecordingURL = nil // inFlight transfers to process() until it is archived/retained
        endRecordingUI()
        if short {
            recorder.cancel()
            inFlight.remove(url.standardizedFileURL)
            hud.show("太短了，已忽略", .info, hideAfter: 1.2)
            flowEnded()
            return
        }
        let current = session
        phase = .transcribing
        updateIcon()
        hud.showStage(0, text: note ?? "识别中…")
        let capture = contextCapture
        let destination = target ?? Target(app: frontmostBundleID()), language = settings.lang, front = frontmostBundleID()
        // The engine stops and the WAV is finalised on the recorder's queue; recognition starts after that.
        recorder.stop { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .saved:
                Task { await self.process(audioURL: url, session: current, app: front, context: capture, target: destination, lang: language, retry: false) }
            case let .failedToStart(error):
                self.recordingStartFailed(session: current, url: url, error: error)
            }
        }
    }

    // MARK: Dictate → insert → polish

    /// HUD updates from an older dictation must not cover a newer recording.
    private func show(_ text: String, _ style: HUD.Style, hideAfter: TimeInterval? = 1.6, session s: Int) {
        guard s == session, phase != .recording else { return }
        hud.show(text, style, hideAfter: hideAfter)
    }

    private func setPhase(_ p: Phase, session s: Int) {
        guard s == session, phase != .recording else { return }
        phase = p
        updateIcon()
    }

    /// Step `i` of the three the card shows after recording (识别 → 插入 → 润色, or 识别 → 润色/翻译 → 插入).
    private func stage(_ i: Int, _ text: String, session s: Int) {
        guard s == session, phase != .recording else { return }
        hud.showStage(i, text: text)
    }

    private func process(audioURL: URL, session s: Int, app frontApp: String?, context capture: ContextHandle?,
                         target: Target, lang: String, retry: Bool) async {
        let translate: String? = translateSessions[s]
        defer { translateSessions[s] = nil }
        // Pending retries and successful history are separate. Neither an empty HTTP 200
        // result nor an archive failure may delete the only recoverable recording.
        var retained: URL?
        var recognisedText: String?
        do { retained = try PendingRecordings.save(audioURL, lang: lang, translate: translate) }
        catch { log("pending recording save failed: \(error)") }
        let requestID = retained.flatMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
        let busyKey = retained?.standardizedFileURL
        if let busyKey { inFlight.insert(busyKey) }
        defer {
            let saved = retained, text = recognisedText, busy = inFlight
            // Archive/copy/prune is serial utility I/O, never a 20 MB copy on the UI thread.
            // Keep the pending lease until the archive has actually been verified on disk.
            Self.recordingIO.async { [weak self] in
                var archived = false
                if let text {
                    do {
                        _ = try RecordingHistory.save(saved ?? audioURL, text: text, lang: lang, translate: translate)
                        archived = true
                        if let saved {
                            do { try PendingRecordings.remove(saved) }
                            catch { log("recording archived; pending cleanup failed: \(error)") }
                        }
                        RecordingHistory.prune(excluding: busy)
                    } catch { log("recording archive failed; source retained: \(error)") }
                }
                if audioURL != saved && (archived || saved != nil) { try? FileManager.default.removeItem(at: audioURL) }
                let history = RecordingHistory.list()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let busyKey { self.inFlight.remove(busyKey) }
                    self.recordingHistory = history
                }
            }
            if s == session { flowEnded() }
        }
        // The context helps the prompt and the leading space, but a slow app must not hold up
        // recognition: after `contextWait` the dictation goes ahead with what was read by then.
        let captured = await capture?.value(within: Self.contextWait)
        let ctx = captured?.context
        if let captured, !captured.complete {
            log("context not ready after \(Int(Self.contextWait * 1000)) ms: dictating with what was read (title=\(ctx?.title?.count ?? 0) before=\(ctx?.before?.count ?? 0))")
        }
        let app = ctx?.bundleID ?? frontApp
        let screen = ctx?.nameSource
        let result: DictationResult
        do {
            // A previous process may have died before AVAudioFile finalised the data chunk.
            // Repair this app-owned WAV on a worker before reading it for explicit recovery.
            try await Task.detached(priority: .utility) { try PendingRecordings.repairInterruptedWav(audioURL) }.value
            let t0 = Date()
            var tailResult: DictationResult?
            // The live transcript and the recorder's buffer belong to this dictation only while it is
            // the current one; a superseded dictation recognises its own file instead.
            if !retry, s == session, !live.committed.isEmpty, let snap = recorder.snapshot(fromMs: live.snapshotStartMs) {
                let committed = live.committed, committedMs = live.committedMs, committedTail = live.committedTail
                // Only the last few seconds are left to recognise.
                do {
                    let r = try await client.dictateTail(audio: snap.wav, lang: lang, app: app, baseMs: snap.baseMs,
                                                         fromMs: committedMs, committedTail: committedTail, screen: screen, recordingID: requestID)
                    let joined = LiveTranscript.join(committed, r.text)
                    tailResult = DictationResult(text: joined, id: r.id)
                    log("dictate tail lang=\(lang) bytes=\(snap.wav.count) committed=\(committed.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000)) chars=\(joined.count)")
                } catch {
                    log("dictate tail failed, decoding whole: \(error)")
                }
            }
            if s == session { recorder.releaseSnapshot() } // up to 19 MB of samples, no longer needed
            if let tailResult {
                result = tailResult
            } else {
                let audio = try await Task.detached(priority: .utility) { try Data(contentsOf: audioURL) }.value
                result = try await client.dictate(audio: audio, lang: lang, app: app, screen: screen, recordingID: requestID)
                log("dictate lang=\(lang) bytes=\(audio.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000)) chars=\(result.text.count) app=\(app ?? "-")\(retry ? " retry" : "")")
            }
        } catch {
            let kept = retained != nil ? "录音已保留，可从菜单重试" : "录音未能保存，无法重试"
            log("dictate failed: \(error) (\(retained != nil ? "kept for retry" : "pending save failed, audio left at \(audioURL.path)"))\(s == session ? "" : " superseded")")
            setPhase(.idle, session: s)
            show(serviceOK ? "识别失败，\(kept)" : "听写服务不可用（127.0.0.1:3005），\(kept)", .error, hideAfter: 3, session: s)
            refreshService()
            return
        }
        guard let raw = RecordingHistory.usableText(result.text) else {
            setPhase(.idle, session: s)
            show("没有识别到语音，录音已保留", .info, session: s)
            return
        }
        recognisedText = raw
        if !retry {
            // Copy and prune off the main thread, on the same serial queue as the archive step in the
            // defer above (queued later), so the clip is copied before the recording is moved.
            let id = result.id
            Self.recordingIO.async {
                guard let dur = try? AVAudioFile(forReading: audioURL).duration else { return }
                EvalRecordings.keep(audioURL, text: raw, id: id, app: app, duration: dur)
            }
        }
        guard s == session else { handOffSuperseded(raw, session: s); return }

        if translate != nil || (settings.polish && PolishStrategy.waitForPolish(bundleID: app, userAlwaysWaits: settings.waitForPolish, learnedNoReplace: settings.noReplaceApps)) {
            setPhase(.polishing, session: s)
            stage(1, translate == nil ? "润色中…" : "翻译中…", session: s)
            let p = await polish(raw, lang: lang, id: result.id, app: app, context: ctx, translate: translate, session: s,
                                 timeout: DictateClient.polishTimeout(chars: raw.count, base: translate == nil ? 12 : 20))
            let usable = p.flatMap { $0.shrunk ? nil : $0.text }
            let final = usable ?? raw
            guard s == session else { handOffSuperseded(final, session: s); return }
            setPhase(.idle, session: s)
            stage(2, "插入中…", session: s)
            switch await insert(Continuity.leadingSpace(before: ctx?.before, text: final) + final, session: s, id: result.id, app: app, target: target) {
            case .pasted:
                if let p, p.shrunk { show(shrunkMessage(p), .warning, hideAfter: 3.5, session: s) }
                else if translate != nil { show(usable == nil ? "翻译未完成，已插入原文" : "已插入译文", usable == nil ? .warning : .success, hideAfter: usable == nil ? 2.5 : 1, session: s) }
                else if usable == nil { show("已插入原文（润色未完成）", .success, hideAfter: 1, session: s) }
                else { showDone("已插入", doubts: p?.doubts ?? "", session: s) }
            case .copied: break // insert() explained it
            case .superseded: handOffSuperseded(final, session: s)
            }
            return
        }

        let lead = Continuity.leadingSpace(before: ctx?.before, text: raw)
        // Start the polish now, in parallel with pasting and verifying the raw
        // text (verification alone can take up to ~0.6 s).
        let polishTask: Task<DictateClient.Polished?, Never>? = settings.polish
            ? Task { await self.polish(raw, lang: lang, id: result.id, app: app, context: ctx, session: s, timeout: DictateClient.polishTimeout(chars: raw.count)) }
            : nil
        let insertion: TrackedInsertion?
        stage(1, "插入中…", session: s)
        switch await insert(lead + raw, session: s, id: result.id, app: app, target: target) {
        case let .pasted(tracked):
            insertion = tracked
            // A newer dictation during the check says nothing about the app.
            if s == session {
                let l = PolishStrategy.learn(settings.noReplaceApps, strikes: settings.noReplaceStrikes, bundleID: app, replaceable: tracked != nil)
                settings.noReplaceApps = l.set; settings.noReplaceStrikes = l.strikes
            }
        case .copied: polishTask?.cancel(); polishTasks[s]?.cancel(); setPhase(.idle, session: s); return
        case .superseded: polishTask?.cancel(); polishTasks[s]?.cancel(); handOffSuperseded(raw, session: s); return
        }
        guard s == session else { return } // pasted; a newer dictation started meanwhile
        guard settings.polish else {
            setPhase(.idle, session: s)
            show("已插入", .success, hideAfter: 0.8, session: s)
            return
        }
        guard insertion != nil else {
            // This app cannot have the text replaced; it is now remembered, so
            // the next dictation here waits for the polish and pastes it once.
            polishTask?.cancel(); polishTasks[s]?.cancel()
            setPhase(.idle, session: s)
            let learned = app.map { settings.noReplaceApps.contains($0) } ?? false
            show(learned ? "已插入原文；此应用下次起会先润色再插入" : "已插入原文（无法确认插入位置，未润色）", .info, hideAfter: 2.5, session: s)
            return
        }
        setPhase(.polishing, session: s)
        stage(2, "润色中…", session: s)
        let p = await polishTask?.value ?? nil
        setPhase(.idle, session: s)
        guard s == session else { return } // a newer dictation took over (its start cancelled this polish)
        if let p, p.shrunk {
            // Never swap a long dictation for a condensed version behind the user's back.
            show(shrunkMessage(p), .warning, hideAfter: 3.5, session: s)
            return
        }
        let polished = p.map { lead + $0.text }
        guard let polished, polished != lead + raw else {
            if let p, !p.doubts.isEmpty { showDone("已插入", doubts: p.doubts, session: s) } else { show("已插入", .success, hideAfter: 0.8, session: s) }
            return
        }
        guard let current = tracked, current.session == s else {
            show("已保留原文", .info, session: s) // insertion was finalized (focus left the field)
            return
        }
        if lastUserInput > current.insertedAt {
            show("已保留原文（你已继续操作）", .info, session: s)
            return
        }
        // Replacing keeps the strict checks: same app, no input since insertion, within the window,
        // and (in TextInserter.replace) the same focused element with the raw text right before the caret.
        guard InsertionPolicy.mayReplace(sessionCurrent: s == session, sameApp: frontmostBundleID() == current.appBundleID,
                                         userInputSinceInsertion: lastUserInput > current.insertedAt,
                                         elapsed: ProcessInfo.processInfo.systemUptime - current.insertedAt, chars: raw.count) else {
            show("已保留原文", .info, session: s)
            return
        }
        switch await inserter.replace(current, with: polished, isCurrent: { [weak self] in self?.session == s && (self?.lastUserInput ?? .infinity) <= current.insertedAt }) {
        case let .replaced(updated):
            if tracked?.session == s { tracked = updated }
            log("polish replaced chars \(raw.count)→\(polished.count)")
            showDone("已润色", doubts: p?.doubts ?? "", session: s)
        case .notApplicable:
            show("已保留原文（无法安全替换润色结果）", .info, hideAfter: 2, session: s)
        }
    }

    /// Success line; with doubts (contradictions in a long dictation) it is orange and stays 12 s.
    private func showDone(_ base: String, doubts: String, session s: Int) {
        if doubts.isEmpty { show(base, .success, hideAfter: 1, session: s) }
        else { show(DictateClient.Polished.doneMessage(base, doubts: doubts), .warning, hideAfter: 12, session: s) }
    }

    private func shrunkMessage(_ p: DictateClient.Polished) -> String {
        if let lost = p.lost { return "润色可能漏掉了「\(lost)」，已保留原文" }
        return "润色后少了约 \(Int(((1 - p.ratio) * 100).rounded()))%，可能删减了内容，已保留原文"
    }

    /// The request runs in its own task so a newer dictation can cancel it (freeing the service queue).
    private func polish(_ text: String, lang: String, id: String?, app: String?, context: DictationContext? = nil,
                        translate: String? = nil, session s: Int, timeout: TimeInterval) async -> DictateClient.Polished? {
        let t0 = Date()
        let client = self.client, json = context?.json
        let task = Task { try await client.polish(text: text, lang: lang, id: id, app: app, context: json, translate: translate, timeout: timeout) }
        polishTasks[s] = task
        defer { polishTasks[s] = nil }
        if s != session { task.cancel() }
        do {
            // Cancelling the caller (e.g. the parallel polish task) must reach the request.
            let out = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            log("polish ms=\(Int(Date().timeIntervalSince(t0) * 1000)) changed=\(out.map { $0.text != text } ?? false) ratio=\(out.map { String(format: "%.2f", $0.ratio) } ?? "-")\(out?.shrunk == true ? " SHRUNK" : "")\(out?.doubts.isEmpty == false ? " doubts" : "")")
            return out
        } catch {
            log(task.isCancelled ? "polish cancelled (superseded)" : "polish failed: \(error)")
            return nil
        }
    }

    private func cancelSupersededPolish() {
        for (s, task) in polishTasks where s != session { task.cancel() }
    }

    private enum InsertOutcome { case pasted(TrackedInsertion?), copied, superseded }

    /// Pastes when the dictation is still current and the user is in the app where they started
    /// (production behaviour). Otherwise the text goes to the clipboard, never into another place.
    private func insert(_ text: String, session s: Int, id: String?, app: String?, target: Target) async -> InsertOutcome {
        guard s == session else { return .superseded }
        guard AX.isTrusted else {
            copyToClipboard(text)
            show("未授权辅助功能：文字已复制到剪贴板，请按 ⌘V 粘贴", .warning, hideAfter: 4, session: s)
            return .copied
        }
        let front = frontmostBundleID()
        guard InsertionPolicy.initial(sessionCurrent: s == session, sameApp: front == target.app) == .paste else {
            copyToClipboard(text)
            log("input app changed \(target.app ?? "-")→\(front ?? "-"): copied chars=\(text.count)")
            show("已复制到剪贴板（输入位置已切换），按 ⌘V 粘贴", .warning, hideAfter: 4, session: s)
            return .copied
        }
        let insertion = await inserter.insert(text, session: s, dictationID: id, app: app)
        log("inserted chars=\(text.count) ax=\(insertion != nil)")
        guard s == session, let insertion else { return .pasted(nil) }
        if tracked != nil { finalizeFeedback() }
        tracked = insertion
        return .pasted(insertion)
    }

    // MARK: Clipboard hand-off

    /// Puts text on the clipboard, but never while another dictation's ⌘V is in flight. Text
    /// still waiting there from an earlier hand-off (not pasted by the user yet, not replaced by
    /// their own copy, not older than ten minutes) is kept in front of it, never overwritten.
    private func copyToClipboard(_ text: String) {
        clipboard.noteClipboard(current: NSPasteboard.general.string(forType: .string), pasteInFlight: inserter.pasteInFlight)
        if let now = clipboard.offer(text, pasteInFlight: inserter.pasteInFlight) { inserter.copyOnly(now) }
    }

    private func flushClipboard() {
        clipboard.noteClipboard(current: NSPasteboard.general.string(forType: .string), pasteInFlight: inserter.pasteInFlight)
        if let text = clipboard.pasteFinished() { inserter.copyOnly(text) }
    }

    /// A dictation finished after a newer one started: its text must not be lost, nor pasted into
    /// the newer dictation's place. It goes to the clipboard; the hint waits until the newer flow ends.
    private func handOffSuperseded(_ text: String, session s: Int) {
        log("superseded dictation session=\(s) chars=\(text.count): copied to clipboard, not pasted")
        copyToClipboard(text)
        if phase == .idle && activeFlow == nil {
            hud.show("上一段已复制到剪贴板", .info, hideAfter: 2.5)
        } else {
            supersededNotice = true
        }
    }

    /// The current dictation's flow is over (inserted, failed, cancelled or ignored).
    private func flowEnded() {
        activeFlow = nil
        guard supersededNotice else { return }
        supersededNotice = false
        let s = session
        // After the current flow's own result message has had a moment on screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.session == s, self.phase == .idle, self.activeFlow == nil {
                    self.hud.show("上一段已复制到剪贴板", .info, hideAfter: 2.5)
                } else {
                    self.supersededNotice = true // a newer dictation is running: tell after it
                }
            }
        }
    }

    // MARK: Feedback

    /// Once a second while an insertion is tracked. The focus query goes to the target app, which
    /// may be busy (up to the 1 s Accessibility timeout), so it runs off the main thread; the result
    /// is applied only if the same insertion is still tracked.
    private func checkFeedback() {
        guard let t = tracked, feedbackCheck == nil else { return }
        let age = ProcessInfo.processInfo.systemUptime - t.insertedAt
        if age >= 60 { finalizeFeedback(); return }
        let element = t.element, insertedAt = t.insertedAt
        feedbackCheck = Task.detached { [weak self] in
            let focused = AX.isFocused(element)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.feedbackCheck = nil
                guard let now = self.tracked, now.insertedAt == insertedAt, !focused else { return }
                self.finalizeFeedback()
            }
        }
    }

    /// Reports what now occupies the insertion region (only that segment), then forgets the insertion.
    /// The read of the field's value (a cross-process copy, up to the 1 s timeout) is off the main thread.
    private func finalizeFeedback() {
        guard let t = tracked else { return }
        tracked = nil
        guard let id = t.dictationID else { return }
        let client = self.client
        Task.detached {
            guard let value = AX.value(t.element), let final = t.snapshot.finalSegment(in: value) else { return }
            let ok = await client.feedback(id: id, final: final, shown: t.text)
            log("feedback id=\(id) chars=\(final.count) ok=\(ok)")
        }
    }

    // MARK: Menu

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let recording = phase == .recording
        let problem = !micGranted || !axGranted || !serviceOK
        let name = recording ? "mic.fill" : (problem ? "mic.slash" : "mic")
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "DictationMenu")
        if recording, let red = image?.withSymbolConfiguration(.init(paletteColors: [.systemRed])) {
            red.isTemplate = false
            button.image = red
        } else {
            image?.isTemplate = true
            button.image = image
        }
    }

    private var statusText: String {
        switch phase {
        case .recording: return "录音中…（松开或再按右 Option 结束，Esc 取消）"
        case .transcribing: return "识别中…"
        case .polishing: return "润色中…"
        case .idle:
            if !micGranted || !axGranted { return "⚠️ 需要授权：\(missingPermissions().joined(separator: "、"))" }
            if !serviceOK { return "⚠️ 听写服务不可用（127.0.0.1:3005）" }
            return "就绪 · 按住右 Option 说话，轻点切换"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshService()
        micGranted = Permissions.microphoneGranted
        axGranted = AX.isTrusted
        menu.removeAllItems()

        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let langItem = NSMenuItem(title: "语言", action: nil, keyEquivalent: "")
        let langMenu = NSMenu()
        for (code, title) in [("zh", "中文"), ("auto", "自动"), ("en", "English"), ("es", "Español")] {
            let item = item(title, #selector(selectLanguage(_:)))
            item.representedObject = code
            item.state = settings.lang == code ? .on : .off
            langMenu.addItem(item)
        }
        langItem.submenu = langMenu
        menu.addItem(langItem)

        let polish = item("AI 润色", #selector(togglePolish))
        polish.state = settings.polish ? .on : .off
        menu.addItem(polish)
        let wait = item("等润色完成后再插入", #selector(toggleWaitForPolish))
        wait.state = settings.waitForPolish ? .on : .off
        wait.isEnabled = settings.polish
        menu.addItem(wait)
        let tr = NSMenuItem(title: "翻译（按住 Shift + 右 Option）", action: nil, keyEquivalent: "")
        let trMenu = NSMenu()
        for (code, name) in [("en", "译成 English"), ("es", "译成 Español")] {
            let it = item(name, #selector(selectTranslateTarget(_:)))
            it.representedObject = code
            it.state = settings.translateTarget == code ? .on : .off
            trMenu.addItem(it)
        }
        tr.submenu = trMenu
        menu.addItem(tr)
        let learnedApps = settings.noReplaceApps
        if !learnedApps.isEmpty {
            menu.addItem(item("重新检测「先润色再插入」的应用（已记住 \(learnedApps.count) 个）", #selector(resetLearnedApps)))
        }
        let pending = PendingRecordings.list().filter { !inFlight.contains($0) }
        if !pending.isEmpty {
            let mode = pending.last.flatMap { PendingRecordings.translateTarget($0) }.map { "，译成 \(Self.translateNames[$0] ?? $0)" } ?? ""
            let retry = item("重试最近一条未完成录音（共 \(pending.count) 条\(mode)，插入当前输入位置）", #selector(retryPending))
            retry.isEnabled = phase == .idle
            menu.addItem(retry)
            menu.addItem(item("查看待恢复录音", #selector(openPending)))
            menu.addItem(item("丢弃全部待恢复录音", #selector(discardPending)))
        }
        if !recordingHistory.isEmpty {
            menu.addItem(item("查看识别历史录音（7 天 / 20 条 / 200 MB）", #selector(openRecordingHistory)))
            let retryHistory = item("重新识别最近历史录音（仅复制，不插入）", #selector(retryRecordingHistory))
            retryHistory.isEnabled = phase == .idle
            menu.addItem(retryHistory)
        }
        menu.addItem(item("打开词典", #selector(openDictionary)))
        menu.addItem(.separator())

        let header = NSMenuItem(title: "权限状态", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(item(micGranted ? "麦克风：已授权 ✓" : "麦克风：未授权 — 点击打开设置", #selector(openMicSettings)))
        menu.addItem(item(axGranted ? "辅助功能：已授权 ✓" : "辅助功能：未授权 — 点击打开设置", #selector(openAXSettings)))
        if axGranted && !hotkey.isRunning {
            let warn = NSMenuItem(title: "⚠️ 快捷键监听未启动（请重新勾选辅助功能后重启 DictationMenu）", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
        }
        menu.addItem(.separator())

        let login = item("开机启动", #selector(toggleLaunchAtLogin))
        login.state = launchAtLogin ? .on : .off // last known; launchctl is asked again in the background
        launchAtLoginItem = login
        menu.addItem(login)
        menu.addItem(item("退出 DictationMenu", #selector(quit), key: "q"))
        refreshLaunchAtLogin()
    }

    /// Asks launchd off the main thread and updates the open menu's item when the answer differs.
    private func refreshLaunchAtLogin() {
        Task.detached(priority: .utility) { [weak self] in
            let on = LaunchAgent.isEnabled
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.launchAtLogin = on
                self.launchAtLoginItem?.state = on ? .on : .off
            }
        }
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// Recognises the newest pending recording like a normal dictation (context, HUD, leading space)
    /// and inserts it at the current input position.
    @objc private func retryPending() {
        guard phase == .idle, let url = PendingRecordings.newest(excluding: inFlight) else { return }
        finalizeFeedback()
        liveTask?.cancel(); liveTask = nil
        session += 1
        cancelSupersededPolish()
        let current = session
        // A recording made in translation mode is retried as a translation again.
        if let to = PendingRecordings.translateTarget(url) { translateSessions[current] = to }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let destination = Target(app: frontApp?.bundleIdentifier)
        live = LiveTranscript()
        startContextCapture(app: frontApp)
        let capture = contextCapture
        phase = .transcribing
        activeFlow = current
        updateIcon()
        hud.showStage(0, text: "识别中…")
        Task { await process(audioURL: url, session: current, app: destination.app, context: capture, target: destination,
                             lang: PendingRecordings.language(url), retry: true) }
    }
    @objc private func openPending() { NSWorkspace.shared.open(PendingRecordings.defaultDirectory) }
    @objc private func openRecordingHistory() { NSWorkspace.shared.open(RecordingHistory.defaultDirectory) }

    /// Explicit history replay only copies text. It never enters the pending automatic
    /// insertion path, so consulting a successful recording cannot duplicate a past paste.
    @objc private func retryRecordingHistory() {
        guard phase == .idle, let url = recordingHistory.last else { return }
        session += 1
        let current = session
        phase = .transcribing; activeFlow = current
        inFlight.insert(url.standardizedFileURL)
        updateIcon(); hud.showStage(0, text: "识别中…")
        Task {
            defer {
                inFlight.remove(url.standardizedFileURL)
                if current == session { flowEnded() }
            }
            do {
                let input = try await Task.detached(priority: .utility) {
                    (try Data(contentsOf: url), PendingRecordings.language(url))
                }.value
                let result = try await client.dictate(audio: input.0, lang: input.1, app: nil, screen: nil, recordingID: UUID())
                guard let text = RecordingHistory.usableText(result.text) else { throw RecordingHistory.Failure.emptyText }
                guard current == session else { return }
                copyToClipboard(text)
                setPhase(.idle, session: current)
                show("历史录音已重新识别并复制，未插入", .success, session: current)
            } catch {
                setPhase(.idle, session: current)
                show("重新识别失败，历史录音仍保留", .error, session: current)
            }
        }
    }
    @objc private func discardPending() {
        var n = 0
        var discardedIDs: [UUID] = []
        for url in PendingRecordings.list() where !inFlight.contains(url.standardizedFileURL) {
            do {
                try PendingRecordings.remove(url)
                n += 1
                if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { discardedIDs.append(id) }
            } catch { log("pending discard failed: \(error)") }
        }
        // Explicit discard cancels retained server work, independently of local cleanup.
        // Ordinary disconnects and recordings still in flight keep their recovery jobs.
        Task { [client, discardedIDs] in
            for id in discardedIDs { try? await client.cancel(recordingID: id) }
        }
        log("pending recordings discarded count=\(n)")
        if phase == .idle { hud.show("已丢弃 \(n) 条待恢复录音", .info, hideAfter: 1.5) }
    }

    private func pruneStores() {
        let busy = inFlight
        Self.recordingIO.async { [weak self] in
            EvalRecordings.prune()
            RecordingHistory.prune(excluding: busy)
            let history = RecordingHistory.list()
            Task { @MainActor [weak self] in self?.recordingHistory = history }
        }
        let n = PendingRecordings.prune(excluding: inFlight)
        if n > 0 { log("pending recordings expired count=\(n)") }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String { settings.lang = code }
    }
    @objc private func togglePolish() { settings.polish.toggle() }
    @objc private func toggleWaitForPolish() { settings.waitForPolish.toggle() }
    @objc private func resetLearnedApps() { settings.noReplaceApps = []; settings.noReplaceStrikes = [:] }
    @objc private func selectTranslateTarget(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String { settings.translateTarget = code }
    }
    @objc private func openDictionary() { NSWorkspace.shared.open(URL(string: "http://127.0.0.1:3005/dictate/dict")!) }
    @objc private func openMicSettings() {
        if Permissions.microphone == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else {
            Permissions.openSettings("Privacy_Microphone")
        }
    }
    @objc private func openAXSettings() {
        AX.promptForTrust()
        Permissions.openSettings("Privacy_Accessibility")
    }
    @objc private func toggleLaunchAtLogin() {
        let on = !launchAtLogin
        launchAtLogin = on
        Task.detached(priority: .utility) { [weak self] in
            LaunchAgent.setEnabled(on)
            let now = LaunchAgent.isEnabled
            await MainActor.run { [weak self] in self?.launchAtLogin = now }
        }
    }
    @objc private func quit() {
        finalizeFeedback()
        // A recording in progress is discarded on the recorder's queue; leave once the file is gone.
        if recorder.isRecording {
            recorder.cancel { _ in NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }
}
