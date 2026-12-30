import AppKit
import Testing
@testable import DictationMenuCore

@Suite struct HotkeyTests {
    @Test func holdIsPushToTalk() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 10, otherModifiers: false)) == .start)
        #expect(m.handle(.optionDown(at: 10.1, otherModifiers: false)) == .none) // repeat
        #expect(m.handle(.optionUp(at: 10.5)) == .stop)
        #expect(m.state == .idle)
    }

    @Test func quickTapTogglesAndSecondTapStops() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false)) == .start)
        #expect(m.handle(.optionUp(at: 0.1)) == .none)
        #expect(m.state == .toggled)
        #expect(m.handle(.otherInput(at: 1)) == .none) // typing elsewhere does not stop hands-free mode
        #expect(m.handle(.optionDown(at: 3, otherModifiers: false)) == .none)
        #expect(m.handle(.optionUp(at: 3.05)) == .stop)
        #expect(m.state == .idle)
    }

    @Test func comboWithOtherKeyCancelsSilently() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false)) == .start)
        #expect(m.handle(.otherInput(at: 0.2)) == .cancel(silent: true))
        #expect(m.handle(.optionUp(at: 1)) == .none)
        #expect(m.state == .idle)
    }

    /// Right Option as a modifier is pressed together with the other key, so only input within the
    /// first second still turns the press into a shortcut (and silently discards that second).
    @Test func shortcutWindowBoundary() {
        var m = HotkeyStateMachine(holdThreshold: 0.3, shortcutWindow: 1.0)
        _ = m.handle(.optionDown(at: 10, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 10.99)) == .cancel(silent: true))
        _ = m.handle(.optionDown(at: 20, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 21)) == .none)
        #expect(m.isRecording)
    }

    /// Build 36 scan 5, item 2: a click two minutes into a push-to-talk dictation used to delete it.
    @Test func clickDuringLongHoldKeepsRecording() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false)) == .start)
        #expect(m.handle(.otherInput(at: 120)) == .none)   // mouse click
        #expect(m.handle(.otherInput(at: 121)) == .none)   // a modifier change (⌘ down; keys are swallowed)
        #expect(m.isRecording)
        #expect(m.handle(.optionUp(at: 130)) == .stop)     // released: recognised as usual
        #expect(m.state == .idle)
    }

    /// Review of build 37 (second pass, should-fix 1): held past the shortcut window, Right Option is
    /// dictation. Every key there carries ⌥, so instead of reaching the front app as ⌥-something it is
    /// swallowed by the monitor, and the recording goes on until release.
    @Test func keysPastTheWindowAreSwallowedAndTheDictationGoesOn() {
        var m = HotkeyStateMachine(holdThreshold: 0.3, shortcutWindow: 1.0)
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false)) == .start)
        #expect(m.swallowsKey(at: 1.0))                       // the boundary is dictation
        #expect(m.swallowsKey(at: 1.5))                       // e.g. a slow ⌥e: kept from the app
        #expect(m.isRecording)
        #expect(m.handle(.optionUp(at: 4)) == .stop)          // released: recognised and inserted
        #expect(!m.swallowsKey(at: 5))                        // idle: keys pass untouched
    }

    /// Within the window a key is still a shortcut: it passes (not swallowed) and the clip is dropped.
    @Test func keysWithinTheWindowPassAndCancelSilently() {
        var m = HotkeyStateMachine(holdThreshold: 0.3, shortcutWindow: 1.0)
        _ = m.handle(.optionDown(at: 10, otherModifiers: false))
        #expect(!m.swallowsKey(at: 10.99))
        #expect(m.handle(.otherInput(at: 10.99)) == .cancel(silent: true))
        #expect(!m.swallowsKey(at: 11.5))                      // the hold is a modifier now: keys pass
        #expect(m.handle(.optionUp(at: 12)) == .none)
    }

    /// ⌥⌘ past the window: Command alone is a modifier change (passes, keeps recording); the key that
    /// follows is swallowed like any other.
    @Test func modifierChangePastTheWindowKeepsRecordingAndTheKeyIsSwallowed() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 2)) == .none)
        #expect(m.swallowsKey(at: 2.3))
        #expect(m.isRecording)
        #expect(m.handle(.optionUp(at: 3)) == .stop)
    }

    /// Fix D stays: a click long into a dictation passes through and keeps it; keys after it are
    /// still swallowed.
    @Test func clickPastTheWindowKeepsTheDictation() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 30)) == .none)       // stray click
        #expect(m.isRecording && m.swallowsKey(at: 31))
        #expect(m.handle(.optionUp(at: 40)) == .stop)
    }

    /// Hands-free mode never swallows: holding Right Option again there is a modifier, and its keys go
    /// to the app (the hold is marked interrupted, the hands-free recording goes on).
    @Test func handsFreeModeNeverSwallows() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        _ = m.handle(.optionUp(at: 0.1))
        #expect(!m.swallowsKey(at: 5))
        _ = m.handle(.optionDown(at: 10, otherModifiers: false))
        #expect(!m.swallowsKey(at: 12))
        #expect(m.handle(.otherInput(at: 12)) == .none)
        #expect(m.handle(.optionUp(at: 13)) == .none)
        #expect(m.state == .toggled)
    }

    /// After Esc, or a recording ended elsewhere, keys pass again.
    @Test func nothingIsSwallowedOnceTheRecordingEnds() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.escape) == .cancel(silent: false))
        #expect(!m.swallowsKey(at: 5))
        _ = m.handle(.optionDown(at: 10, otherModifiers: false))
        m.reset()
        #expect(!m.swallowsKey(at: 15))
    }

    @Test func escapeStillCancelsAfterLongHold() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 5)) == .none)
        #expect(m.handle(.escape) == .cancel(silent: false))
        #expect(m.handle(.optionUp(at: 6)) == .none)
    }

    @Test func optionWithOtherModifiersDoesNothing() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: true)) == .none)
        #expect(m.handle(.optionUp(at: 1)) == .none)
        #expect(!m.isRecording)
    }

    @Test func escapeCancelsInEveryRecordingState() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.escape) == .cancel(silent: false))
        _ = m.handle(.optionDown(at: 1, otherModifiers: false))
        _ = m.handle(.optionUp(at: 1.1))
        #expect(m.handle(.escape) == .cancel(silent: false))
        #expect(m.handle(.escape) == .none) // idle: Esc passes through untouched
    }

    @Test func shortcutDuringToggleModeKeepsRecording() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        _ = m.handle(.optionUp(at: 0.1))
        _ = m.handle(.optionDown(at: 2, otherModifiers: false))
        #expect(m.handle(.otherInput(at: 2.2)) == .none)
        #expect(m.handle(.optionUp(at: 2.5)) == .none)
        #expect(m.state == .toggled)
        _ = m.handle(.optionDown(at: 3, otherModifiers: true))
        #expect(m.handle(.optionUp(at: 3.1)) == .none)
        #expect(m.state == .toggled)
    }

    @Test func resetAfterExternalStop() {
        var m = HotkeyStateMachine()
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        m.reset()
        #expect(m.handle(.optionUp(at: 400)) == .none)
        #expect(m.handle(.optionDown(at: 401, otherModifiers: false)) == .start)
    }

    @Test func thresholdBoundary() {
        var m = HotkeyStateMachine(holdThreshold: 0.3)
        _ = m.handle(.optionDown(at: 0, otherModifiers: false))
        #expect(m.handle(.optionUp(at: 0.3)) == .stop)
    }
}

/// Build 36 scan 5, item 3: the input device changing mid-recording (headphones in or out)
/// stopped the engine and the rest of the dictation was silently lost.
@Suite struct InputRecoveryTests {
    @Test func deviceChangeRestartsIntoTheSameRecording() {
        var r = InputRecovery(startedAt: 0)
        #expect(r.configurationChanged(at: 30) == .restart)
        r.restarted(at: 30.1)
        #expect(r.restarts == 1)
        #expect(!r.finished)
        #expect(r.tick(frames: 500_000, at: 31) == .none)
    }

    @Test func failedRestartRetriesOnceThenFinishesKeepingTheAudio() {
        var r = InputRecovery(startedAt: 0)
        #expect(r.configurationChanged(at: 10) == .restart)
        #expect(r.restartFailed() == .retryLater)
        #expect(r.tick(frames: 0, at: 20) == .none)                // waiting for the retry
        #expect(r.configurationChanged(at: 10.2) == .none)         // the pending retry picks it up
        #expect(r.restartFailed() == .finish)
        #expect(r.finished)
        #expect(r.configurationChanged(at: 11) == .none)
        #expect(r.tick(frames: 0, at: 30) == .none)
    }

    @Test func aSuccessfulRetryResetsTheFailureCount() {
        var r = InputRecovery(startedAt: 0)
        #expect(r.configurationChanged(at: 1) == .restart)
        #expect(r.restartFailed() == .retryLater)
        r.restarted(at: 1.6)
        #expect(r.configurationChanged(at: 50) == .restart)
        #expect(r.restartFailed() == .retryLater)
    }

    @Test func aFlappingDeviceEndsTheRecordingInsteadOfLooping() {
        var r = InputRecovery(startedAt: 0)
        for i in 0..<InputRecovery.maxRestarts {
            #expect(r.configurationChanged(at: Double(i)) == .restart)
            r.restarted(at: Double(i) + 0.1)
        }
        #expect(r.configurationChanged(at: 100) == .finish)
        #expect(r.finished)
    }

    @Test func stalledInputIsTreatedAsADeviceChange() {
        var r = InputRecovery(startedAt: 0)
        #expect(r.tick(frames: 16_000, at: 1) == .none)
        #expect(r.tick(frames: 16_000, at: 1 + InputRecovery.stallTimeout - 0.1) == .none)
        #expect(r.tick(frames: 16_000, at: 1 + InputRecovery.stallTimeout) == .restart)
        r.restarted(at: 4.5)
        #expect(r.tick(frames: 16_000, at: 5) == .none)           // the stall clock starts over
        #expect(r.tick(frames: 20_000, at: 7) == .none)
    }

    @Test func noAudioFromTheStartIsAStallToo() {
        var r = InputRecovery(startedAt: 0)
        #expect(r.tick(frames: 0, at: 1) == .none)
        #expect(r.tick(frames: 0, at: InputRecovery.stallTimeout) == .restart)
    }

    @Test func steadyInputNeverIntervenes() {
        var r = InputRecovery(startedAt: 0)
        for s in 1...600 { #expect(r.tick(frames: Int64(s) * 16_000, at: Double(s)) == .none) }
        #expect(r.restarts == 0)
    }
}

@Suite struct FeedbackTests {
    let before = "会议纪要：", inserted = "今天下午3点开会", after = "\n下一项"

    func snapshot() -> (InsertionSnapshot, String) {
        let value = before + inserted + after
        return (InsertionSnapshot(value: value, start: UTF16Text.length(before), length: UTF16Text.length(inserted))!, value)
    }

    @Test func unchangedTextIsReturned() {
        let (s, value) = snapshot()
        #expect(s.finalSegment(in: value) == inserted)
    }

    @Test func editedRegionIsExtracted() {
        let (s, _) = snapshot()
        #expect(s.finalSegment(in: before + "今天下午三点在会议室开会" + after) == "今天下午三点在会议室开会")
        #expect(s.finalSegment(in: before + "下午开会" + after) == "下午开会")
        #expect(s.finalSegment(in: before + after) == "")
    }

    @Test func editsOutsideTheRegionAreRejected() {
        let (s, _) = snapshot()
        #expect(s.finalSegment(in: "纪要：" + inserted + after) == nil)           // prefix changed
        #expect(s.finalSegment(in: before + inserted + "\n另一项") == nil)        // suffix changed
        #expect(s.finalSegment(in: "") == nil)
    }

    @Test func implausibleGrowthIsRejected() {
        let value = "Hola " + "buenos días"
        let s = InsertionSnapshot(value: value, start: 5, length: 11)!
        #expect(s.finalSegment(in: value + String(repeating: "x", count: 200)) == nil)
        #expect(s.finalSegment(in: value + ", amigo") == "buenos días, amigo")
    }

    @Test func emojiAndUTF16Offsets() {
        let value = "👍 " + "señor" + " 🎉"
        let s = InsertionSnapshot(value: value, start: UTF16Text.length("👍 "), length: UTF16Text.length("señor"))!
        #expect(s.finalSegment(in: "👍 " + "Señores" + " 🎉") == "Señores")
    }

    @Test func invalidRangesAreRejected() {
        #expect(InsertionSnapshot(value: "abc", start: 2, length: 5) == nil)
        #expect(UTF16Text.slice("abc", -1, 1) == nil)
        #expect(UTF16Text.slice("abc", 1, 2) == "bc")
    }

    @Test func segmentIsCapped() {
        let long = String(repeating: "长", count: 5900)
        let s = InsertionSnapshot(value: long, start: 0, length: 5900)!
        #expect(s.finalSegment(in: long + String(repeating: "长", count: 200)) == nil)
    }
}

@Suite(.serialized) struct PasteboardTests {
    func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: .init("org.kitestring.dictationmenu.tests.\(UUID().uuidString)"))
    }

    func seed(_ pb: NSPasteboard) {
        pb.clearContents()
        let a = NSPasteboardItem()
        a.setString("用户原来的内容", forType: .string)
        a.setData(Data([1, 2, 3]), forType: .init("com.example.custom"))
        let b = NSPasteboardItem()
        b.setString("second", forType: .string)
        pb.writeObjects([a, b])
    }

    func assertSeeded(_ pb: NSPasteboard) {
        let items = pb.pasteboardItems ?? []
        #expect(items.count == 2)
        #expect(items.first?.string(forType: .string) == "用户原来的内容")
        #expect(items.first?.data(forType: .init("com.example.custom")) == Data([1, 2, 3]))
        #expect(items.last?.string(forType: .string) == "second")
    }

    @Test func snapshotRoundTrip() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        seed(pb)
        let snap = PasteboardSnapshot.capture(pb)
        pb.clearContents()
        pb.setString("other", forType: .string)
        snap.restore(to: pb)
        assertSeeded(pb)
    }

    @Test func swapperRestoresOriginalAfterRepeatedWrites() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        seed(pb)
        let swapper = PasteboardSwapper(pb)
        swapper.write("原文")
        #expect(pb.string(forType: .string) == "原文")
        swapper.write("润色后") // second paste before restore must not snapshot our own text
        #expect(pb.string(forType: .string) == "润色后")
        #expect(swapper.restore())
        assertSeeded(pb)
    }

    @Test func swapperDoesNotClobberNewUserCopy() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        seed(pb)
        let swapper = PasteboardSwapper(pb)
        swapper.write("原文")
        pb.clearContents()
        pb.setString("user copied meanwhile", forType: .string)
        #expect(!swapper.restore())
        #expect(pb.string(forType: .string) == "user copied meanwhile")
    }

    @Test func emptyPasteboardRestoresEmpty() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        let swapper = PasteboardSwapper(pb)
        swapper.write("x")
        #expect(swapper.restore())
        #expect(pb.string(forType: .string) == nil)
    }
}

@Suite struct LiveTranscriptTests {
    @Test func wavHeaderAndLength() {
        let samples: [Int16] = [0, 1, -1, 32767, -32768]
        let d = WAV.encode(samples[...])
        #expect(d.count == 44 + samples.count * 2)
        #expect(String(decoding: d[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: d[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: d[36..<40], as: UTF8.self) == "data")
        #expect(d[24] == 0x80 && d[25] == 0x3E) // 16000 Hz little-endian
        #expect(Array(d[40..<44]) == [10, 0, 0, 0]) // data chunk size
        // Samples byte for byte: each one little-endian, low byte first.
        #expect(Array(d[44...]) == [0x00, 0x00, 0x01, 0x00, 0xFF, 0xFF, 0xFF, 0x7F, 0x00, 0x80])
    }

    @Test func wavSamplesMatchPerSampleLittleEndianEncoding() {
        // A longer, patterned buffer (including a slice not starting at 0) against the reference encoding.
        let all: [Int16] = (0..<5000).map { Int16(truncatingIfNeeded: $0 &* 7919 &- 20000) }
        let slice = all[123...]
        let d = WAV.encode(slice)
        var reference = Data()
        for s in slice { withUnsafeBytes(of: s.littleEndian) { reference.append(contentsOf: $0) } }
        #expect(d.count == 44 + slice.count * 2)
        #expect(d[44...] == reference)
    }

    @Test func sampleIndexClampsNegative() {
        #expect(WAV.sampleIndex(ms: -5) == 0)
        #expect(WAV.sampleIndex(ms: 1500) == 24000)
    }

    @Test func joinSpacesOnlyBetweenLatin() {
        #expect(LiveTranscript.join("报表发给老谷，", "再检查库存") == "报表发给老谷，再检查库存")
        #expect(LiveTranscript.join("talk to Allison", "about RQ Solar") == "talk to Allison about RQ Solar")
        #expect(LiveTranscript.join("客户Zorvexa", "Quillmoor") == "客户Zorvexa Quillmoor")
        #expect(LiveTranscript.join("", "abc") == "abc")
    }

    @Test func applyCommitsOnlyForward() {
        var t = LiveTranscript()
        #expect(t.snapshotStartMs == 0)
        t.apply(commitText: "第一段。", commitEndMs: 9000, live: "第二段正在说")
        #expect(t.committed == "第一段。" && t.committedMs == 9000 && t.live == "第二段正在说")
        #expect(t.snapshotStartMs == 9000 - LiveTranscript.overlapMs)
        t.apply(commitText: "旧的", commitEndMs: 8000, live: "x") // stale: ignored
        #expect(t.committed == "第一段。" && t.committedMs == 9000)
        t.apply(commitText: "第二段。", commitEndMs: 16000, live: "")
        #expect(t.committed == "第一段。第二段。")
        #expect(t.caption(maxChars: 4) == "…第二段。")
    }
}

@Suite struct PolishTimeoutTests {
    @Test func scalesWithLengthFromBase() {
        #expect(DictateClient.polishTimeout(chars: 0) == 20)
        #expect(DictateClient.polishTimeout(chars: 3000) == 140)
    }
    @Test func waitForPolishModeRespectsBase() {
        // Wait-for-polish mode: 12 + 0.04 × chars, not a 50 s floor.
        #expect(DictateClient.polishTimeout(chars: 0, base: 12) == 12)
        #expect(abs(DictateClient.polishTimeout(chars: 100, base: 12) - 16) < 1e-9)
        #expect(abs(DictateClient.polishTimeout(chars: 1000, base: 12) - 52) < 1e-9)
    }
}

@Suite struct RecognitionTimeoutTests {
    @Test func clientOutlastsServerDeadline() {
        for seconds in [0.0, 1, 5, 30, 79, 300, 600, 900, 2000] {
            #expect(DictateClient.recognitionTimeout(audioSeconds: seconds) > DictateClient.serverRecognitionDeadline(audioSeconds: seconds))
        }
        #expect(DictateClient.recognitionTimeout(audioSeconds: 0) == 45)
        #expect(DictateClient.recognitionTimeout(audioSeconds: 600) == 225)
        #expect(DictateClient.serverRecognitionDeadline(audioSeconds: 600) == 185)
        #expect(DictateClient.serverRecognitionDeadline(audioSeconds: 5000) == 240)
    }
    @Test func wavSecondsFromBytes() {
        #expect(DictateClient.wavSeconds(bytes: 44) == 0)
        #expect(DictateClient.wavSeconds(bytes: 44 + 32000 * 10) == 10)
        #expect(DictateClient.wavSeconds(bytes: 0) == 0)
    }
}

@Suite struct HealthTests {
    private func usable(_ json: String) -> Bool { DictateClient.serviceUsable(health: Data(json.utf8)) }
    @Test func whisperDecidesAvailability() {
        #expect(usable(#"{"ok":true}"#)) // older server without dependencies
        #expect(usable(#"{"ok":true,"dependencies":{"whisper":{"status":"unknown"}}}"#)) // cold start
        #expect(usable(#"{"ok":true,"dependencies":{"whisper":{"status":"ready"},"asr2":{"status":"failed"},"claude":{"status":"failed"}}}"#))
        #expect(!usable(#"{"ok":true,"dependencies":{"whisper":{"status":"failed"},"asr2":{"status":"ready"}}}"#))
        #expect(!usable(#"{"ok":false}"#))
        #expect(!usable("not json"))
    }
}

@Suite struct InsertionPolicyTests {
    @Test func pastesOnlyWhenCurrentAndSameApp() {
        #expect(InsertionPolicy.initial(sessionCurrent: true, sameApp: true) == .paste)
        #expect(InsertionPolicy.initial(sessionCurrent: true, sameApp: false) == .copyToClipboard)
        #expect(InsertionPolicy.initial(sessionCurrent: false, sameApp: true) == .copyToClipboard)
        #expect(InsertionPolicy.initial(sessionCurrent: false, sameApp: false) == .copyToClipboard)
    }
    @Test func replacementKeepsStrictChecks() {
        #expect(InsertionPolicy.mayReplace(sessionCurrent: true, sameApp: true, userInputSinceInsertion: false, elapsed: 5, chars: 100))
        #expect(!InsertionPolicy.mayReplace(sessionCurrent: true, sameApp: true, userInputSinceInsertion: true, elapsed: 5, chars: 100))
        #expect(!InsertionPolicy.mayReplace(sessionCurrent: true, sameApp: false, userInputSinceInsertion: false, elapsed: 5, chars: 100))
        #expect(!InsertionPolicy.mayReplace(sessionCurrent: false, sameApp: true, userInputSinceInsertion: false, elapsed: 5, chars: 100))
        #expect(!InsertionPolicy.mayReplace(sessionCurrent: true, sameApp: true, userInputSinceInsertion: false, elapsed: 30, chars: 100))
        #expect(InsertionPolicy.mayReplace(sessionCurrent: true, sameApp: true, userInputSinceInsertion: false, elapsed: 30, chars: 1000))
    }
}

@Suite struct DeferredClipboardTests {
    @Test func waitsForPasteInFlight() {
        var c = DeferredClipboard()
        #expect(c.offer("上一段", pasteInFlight: false) == "上一段")
        #expect(c.queued.isEmpty)
        c.claimed()   // the user pasted it
        #expect(c.offer("A", pasteInFlight: true) == nil)
        #expect(c.offer("B", pasteInFlight: true) == nil)
        #expect(c.pasteFinished() == "A\nB") // nothing is overwritten
        #expect(c.pasteFinished() == nil)
    }
    @Test func keepsUnclaimedTextInFrontOfTheNext() {
        // A finished, then B, with nothing in flight and the user not having pasted A yet.
        var c = DeferredClipboard()
        #expect(c.offer("A", pasteInFlight: false, now: 0) == "A")
        #expect(c.offer("B", pasteInFlight: false, now: 1) == "A\nB")
        #expect(c.offer("C", pasteInFlight: true, now: 2) == nil)
        #expect(c.pasteFinished(now: 3) == "A\nB\nC")
        c.claimed()
        #expect(c.offer("D", pasteInFlight: false, now: 4) == "D")
    }
    @Test func theAppsOwnPasteWindowDoesNotCountAsAClaim() {
        // A waits on the clipboard; the app auto-pastes B (B is on the clipboard for 0.6 s, then A
        // is restored); C arrives inside that window: A must still come first.
        var c = DeferredClipboard()
        #expect(c.offer("A", pasteInFlight: false, now: 0) == "A")
        c.noteClipboard(current: "B", pasteInFlight: true)
        #expect(c.unclaimed == ["A"])
        #expect(c.offer("C", pasteInFlight: true, now: 1) == nil)
        c.noteClipboard(current: "A", pasteInFlight: false)
        #expect(c.pasteFinished(now: 2) == "A\nC")
    }
    @Test func aUserPasteOrAnotherCopyClaimsTheHandOff() {
        var c = DeferredClipboard()
        #expect(c.offer("A", pasteInFlight: false, now: 0) == "A")
        c.userPasted(clipboard: "A")                       // the user typed ⌘V with A on the clipboard
        #expect(c.unclaimed.isEmpty)
        #expect(c.offer("B", pasteInFlight: false, now: 1) == "B")
        c.noteClipboard(current: "something else", pasteInFlight: false)   // the user copied their own text
        #expect(c.offer("C", pasteInFlight: false, now: 2) == "C")
        c.userPasted(clipboard: "not the hand-off")        // a ⌘V of something else is not a claim
        #expect(c.unclaimed == ["C"])
    }
    @Test func staleUnclaimedTextIsNotRepeated() {
        var c = DeferredClipboard()
        #expect(c.offer("A", pasteInFlight: false, now: 0) == "A")
        #expect(c.offer("B", pasteInFlight: false, now: DeferredClipboard.keepUnclaimed + 1) == "B")
    }
}

@Suite struct TailBudgetTests {
    @Test func tailTimeoutCountsOnlyDecodedAudio() {
        // The server decodes only the 10-second tail; the client retains its network headroom.
        let whole = DictateClient.recognitionTimeout(audioSeconds: 590 + 10)
        let tailOnly = DictateClient.recognitionTimeout(audioSeconds: 10)
        #expect(whole > tailOnly)
        #expect(tailOnly > DictateClient.serverRecognitionDeadline(audioSeconds: 10))
        #expect(tailOnly == 48)
    }
}

@Suite(.serialized) struct PendingRecordingsTests {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fv-pending-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func wav(_ dir: URL, _ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 1, count: 100).write(to: url)
        return url
    }

    @Test func saveListNewestRemove() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("Pending")
        let a = try PendingRecordings.save(try wav(root, "a.wav"), lang: "es", in: store)
        Thread.sleep(forTimeInterval: 1.1) // creation dates have 1 s resolution on some volumes
        let b = try PendingRecordings.save(try wav(root, "b.wav"), lang: "zh", in: store)
        #expect(PendingRecordings.list(in: store) == [a.standardizedFileURL, b.standardizedFileURL])
        #expect(PendingRecordings.newest(in: store) == b.standardizedFileURL)
        #expect(PendingRecordings.newest(excluding: [b.standardizedFileURL], in: store) == a.standardizedFileURL)
        #expect(PendingRecordings.language(a) == "es")
        #expect(try PendingRecordings.save(b, lang: "zh", in: store) == b) // already in the store
        #expect(PendingRecordings.removeAll(excluding: [a.standardizedFileURL], in: store) == 1)
        #expect(PendingRecordings.list(in: store) == [a.standardizedFileURL])
        try PendingRecordings.remove(a)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).isEmpty) // sidecar removed too
    }

    @Test func failedSaveLeavesNothing() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("Pending")
        #expect(throws: (any Error).self) { try PendingRecordings.save(root.appendingPathComponent("missing.wav"), lang: "zh", in: store) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).isEmpty)
    }

    @Test func retentionKeepsNewestTwentyWithinSevenDays() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let items = (0..<25).map { (url: URL(fileURLWithPath: "/p/\($0).wav"), created: now.addingTimeInterval(-Double($0) * 60)) }
        let dropped = Set(PendingRecordings.expired(items, now: now).map(\.lastPathComponent))
        #expect(dropped == Set((20..<25).map { "\($0).wav" }))
        let old = [(url: URL(fileURLWithPath: "/p/old.wav"), created: now.addingTimeInterval(-8 * 24 * 3600)),
                   (url: URL(fileURLWithPath: "/p/new.wav"), created: now.addingTimeInterval(-6 * 24 * 3600))]
        #expect(PendingRecordings.expired(old, now: now).map(\.lastPathComponent) == ["old.wav"])
    }

    @Test func pruneKeepsFailedAudioAndRemovesOnlyLeftovers() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("Pending")
        let kept = try PendingRecordings.save(try wav(root, "a.wav"), lang: "zh", in: store)
        try Data().write(to: store.appendingPathComponent("x.wav.tmp"))
        try Data("zh".utf8).write(to: store.appendingPathComponent("orphan.wav.lang"))
        // Orphan sidecars younger than a minute may belong to a save in progress.
        #expect(PendingRecordings.prune(now: Date(), in: store) == 0)
        #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("orphan.wav.lang").path))
        #expect(!FileManager.default.fileExists(atPath: store.appendingPathComponent("x.wav.tmp").path))
        // Failed audio never expires automatically, even when it is not in flight.
        let later = Date().addingTimeInterval(8 * 24 * 3600)
        #expect(PendingRecordings.prune(now: later, excluding: [kept.standardizedFileURL], in: store) == 0)
        #expect(PendingRecordings.list(in: store) == [kept.standardizedFileURL])
        #expect(!FileManager.default.fileExists(atPath: store.appendingPathComponent("orphan.wav.lang").path))
        #expect(PendingRecordings.prune(now: later, in: store) == 0)
        #expect(PendingRecordings.list(in: store) == [kept.standardizedFileURL])
    }
}

@Suite struct ReviewRegressionTests {
    @Test func longFeedbackRetainsLocalEdits() {
        let before = String(repeating: "甲", count: 2500) + "装箱计划" + String(repeating: "乙", count: 2500)
        let after = before.replacingOccurrences(of: "装箱", with: "装柜")
        let snapshot = InsertionSnapshot(value: before, start: 0, length: UTF16Text.length(before))!
        #expect(snapshot.finalSegment(in: after) == after)
    }
}

private final class FeedbackProtocol: URLProtocol {
    static var captured: [String: Any] = [:]
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "review.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
        }
        Self.captured = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["content-type":"application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite(.serialized) struct FeedbackContractTests {
    @Test func actualShownTextTravelsWithFeedback() async {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FeedbackProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let client = DictateClient(base: URL(string:"http://review.invalid")!, session: session)
        let ok = await client.feedback(id:"fixture", final:"最终保留文字", shown:"实际显示原文")
        #expect(ok); #expect(FeedbackProtocol.captured["shown"] as? String == "实际显示原文")
        #expect(FeedbackProtocol.captured["final"] as? String == "最终保留文字")
    }
}

@Suite struct PolishStrategyTests {
    @Test func terminalsWaitForPolish() {
        #expect(PolishStrategy.waitForPolish(bundleID: "com.apple.Terminal", userAlwaysWaits: false, learnedNoReplace: []))
        #expect(PolishStrategy.waitForPolish(bundleID: "com.microsoft.VSCode", userAlwaysWaits: false, learnedNoReplace: []))
        #expect(!PolishStrategy.waitForPolish(bundleID: "com.apple.TextEdit", userAlwaysWaits: false, learnedNoReplace: []))
        #expect(PolishStrategy.waitForPolish(bundleID: "com.apple.TextEdit", userAlwaysWaits: true, learnedNoReplace: []))
        #expect(!PolishStrategy.waitForPolish(bundleID: nil, userAlwaysWaits: false, learnedNoReplace: []))
    }

    @Test func learnsFromVerification() {
        let w = "com.tencent.xinWeChat"
        // One failed check is often a one-off: not learned yet.
        var l = PolishStrategy.learn([], bundleID: w, replaceable: false)
        #expect(!l.set.contains(w) && l.strikes[w] == 1)
        // A success in between resets the count.
        l = PolishStrategy.learn(l.set, strikes: l.strikes, bundleID: w, replaceable: true)
        #expect(l.strikes[w] == nil)
        l = PolishStrategy.learn(l.set, strikes: l.strikes, bundleID: w, replaceable: false)
        l = PolishStrategy.learn(l.set, strikes: l.strikes, bundleID: w, replaceable: false)
        #expect(l.set.contains(w))
        #expect(PolishStrategy.waitForPolish(bundleID: w, userAlwaysWaits: false, learnedNoReplace: l.set))
        l = PolishStrategy.learn(l.set, strikes: l.strikes, bundleID: w, replaceable: true)
        #expect(!l.set.contains(w))
        // Known apps are never stored (they are always waited for anyway).
        #expect(PolishStrategy.learn([], bundleID: "com.apple.Terminal", replaceable: false).set.isEmpty)
    }
}

@Suite struct TranslateHotkeyTests {
    @Test func shiftRightOptionStartsTranslation() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false, shift: true)) == .startTranslate)
        #expect(m.handle(.optionUp(at: 1)) == .stop)
        #expect(m.state == .idle)
    }

    @Test func plainRightOptionStillDictates() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false)) == .start)
    }

    @Test func cmdOrCtrlWithRightOptionIsStillAShortcut() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: true, shift: true)) == .none)
        #expect(m.state == .idle)
    }

    @Test func quickTapWithShiftTogglesHandsFreeTranslation() {
        var m = HotkeyStateMachine()
        #expect(m.handle(.optionDown(at: 0, otherModifiers: false, shift: true)) == .startTranslate)
        #expect(m.handle(.optionUp(at: 0.1)) == .none)
        #expect(m.state == .toggled)
        #expect(m.handle(.optionDown(at: 3, otherModifiers: false)) == .none)
        #expect(m.handle(.optionUp(at: 3.05)) == .stop)
    }
}

@Suite struct PendingTranslateTests {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("fv-pending-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func translationTargetSurvivesForRetry() throws {
        let dir = tempDir(), src = dir.appendingPathComponent("src.wav")
        try Data(repeating: 0, count: 64).write(to: src)
        let store = dir.appendingPathComponent("store")
        let saved = try PendingRecordings.save(src, lang: "zh", translate: "es", in: store)
        #expect(PendingRecordings.language(saved) == "zh")
        #expect(PendingRecordings.translateTarget(saved) == "es")
        let plain = try PendingRecordings.save(src, lang: "en", in: store)
        #expect(PendingRecordings.language(plain) == "en")
        #expect(PendingRecordings.translateTarget(plain) == nil)
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func olderSidecarsStillReadAsLanguageOnly() throws {
        let dir = tempDir(), wav = dir.appendingPathComponent("old.wav")
        try Data(repeating: 0, count: 64).write(to: wav)
        try Data("es".utf8).write(to: wav.appendingPathExtension("lang"))
        #expect(PendingRecordings.language(wav) == "es")
        #expect(PendingRecordings.translateTarget(wav) == nil)
        try? FileManager.default.removeItem(at: dir)
    }
}

@Test func polishDoneMessageShowsDoubts() {
    #expect(DictateClient.Polished.doneMessage("已润色", doubts: "") == "已润色")
    #expect(DictateClient.Polished.doneMessage("已润色", doubts: " 前面2个柜，后面3个柜 ") == "已润色，请核对：前面2个柜，后面3个柜")
    let long = DictateClient.Polished.doneMessage("已插入", doubts: String(repeating: "柜", count: 200), limit: 10)
    #expect(long == "已插入，请核对：" + String(repeating: "柜", count: 10) + "…")
}
