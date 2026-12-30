import AVFoundation
import XCTest
@testable import DictationMenu

final class RecorderTests: XCTestCase {
    private func fixture() throws -> (URL, AVAudioFile, AVAudioPCMBuffer) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-check-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 3200)!
        buffer.frameLength = 3200
        for i in 0..<3200 { buffer.floatChannelData![0][i] = Float(i % 100) / 1000 }
        return (url, file, buffer)
    }

    func testWriteFailurePreservesPrefixAndStopsOnce() throws {
        let (url, file, buffer) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        var writes = 0
        let sink = Recorder.Sink(file: file, write: { file, buffer in
            writes += 1
            if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try file.write(from: buffer)
        })
        XCTAssertEqual(sink.append(buffer, level: 0.1), .accepted)
        let saved = try XCTUnwrap(sink.snapshot(fromMs: 0))
        XCTAssertEqual(sink.append(buffer, level: 0.8), .failed)
        XCTAssertEqual(sink.append(buffer, level: 0.8), .ignored)
        XCTAssertFalse(sink.fail())
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(sink.frameCount, 3200)
        XCTAssertEqual(sink.duration, 0.2)
        XCTAssertEqual(sink.currentLevel, 0.1)
        XCTAssertEqual(sink.snapshot(fromMs: 0)?.wav, saved.wav)
        sink.close()
        XCTAssertEqual(sink.append(buffer, level: 1), .ignored)
        XCTAssertEqual(sink.snapshot(fromMs: 0)?.wav, saved.wav)
    }

    func testConversionFailureAndStopRejectStaleBuffers() throws {
        let (url, file, buffer) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = Recorder.Sink(file: file)
        XCTAssertEqual(sink.append(buffer, level: 0), .accepted)
        XCTAssertTrue(sink.fail())
        XCTAssertFalse(sink.fail())
        XCTAssertEqual(sink.append(buffer, level: 0), .ignored)
        XCTAssertEqual(sink.frameCount, 3200)
        sink.close()
        XCTAssertFalse(sink.fail())
        XCTAssertEqual(sink.append(buffer, level: 0), .ignored)
    }

    func testNormalStopKeepsSnapshotAndRejectsLateFailure() throws {
        let (url, file, buffer) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = Recorder.Sink(file: file)
        XCTAssertEqual(sink.append(buffer, level: 0), .accepted)
        sink.close()
        XCTAssertFalse(sink.fail())
        XCTAssertEqual(sink.append(buffer, level: 0), .ignored)
        XCTAssertEqual(sink.snapshot(fromMs: 0)?.durationMs, 200)
    }

    func testPartialWriteThenErrorUsesClosedFileDuration() throws {
        var fixture: (URL, AVAudioFile, AVAudioPCMBuffer)? = try fixture()
        let url = fixture!.0, buffer = fixture!.2
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = Recorder.Sink(file: fixture!.1, write: { file, source in
            let part = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: 1600)!
            part.frameLength = 1600
            part.floatChannelData![0].update(from: source.floatChannelData![0], count: 1600)
            try file.write(from: part)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        fixture = nil // only the sink owns the writer, as in the running recorder
        XCTAssertEqual(sink.append(buffer, level: 0), .failed)
        XCTAssertEqual(sink.frameCount, 0)
        XCTAssertTrue(sink.hasFailed)
        sink.close()
        XCTAssertEqual(Recorder.savedDuration(url, fallback: 0), 0.1)
    }

    // MARK: No microphone (2026-11-18: every press aborted the app with "format mismatch")

    private func format(_ rate: Double, _ channels: AVAudioChannelCount) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
    }

    func testTapProblemRejectsFormatsThatWouldRaise() {
        XCTAssertNil(Recorder.tapProblem(tap: format(48000, 1), hardware: format(48000, 1)))
        XCTAssertNil(Recorder.tapProblem(tap: format(44100, 2), hardware: format(44100, 2)))
        XCTAssertEqual(Recorder.tapProblem(tap: format(44100, 2), hardware: format(48000, 1)), .formatMismatch)
        let none = AVAudioFormat(standardFormatWithSampleRate: 0, channels: 1)
        if let none { XCTAssertEqual(Recorder.tapProblem(tap: format(44100, 2), hardware: none), .noDevice) }
    }

    /// Runs only on a Mac with no input device (e.g. the Mac mini with its USB mic unplugged):
    /// start must report `.noDevice` and remove the empty file instead of crashing.
    func testStartWithoutMicrophoneFailsCleanly() throws {
        try XCTSkipIf(Recorder.defaultInputChannels() > 0, "this Mac has a microphone")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-nomic-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = Recorder()
        let done = expectation(description: "start completes")
        var result: Error?
        recorder.start(to: url) { error in result = error; done.fulfill() }
        wait(for: [done], timeout: 5)
        guard case RecorderError.noDevice? = result else { return XCTFail("expected noDevice, got \(String(describing: result))") }
        XCTAssertFalse(recorder.isRecording)
    }
}
