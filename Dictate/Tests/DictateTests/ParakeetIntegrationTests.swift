import AVFoundation
import Foundation
import XCTest
@testable import Dictate

/// Opt in with DICTATE_PARAKEET_SMOKE_TEST=1 after installing verified weights.
/// Uses public fixture speech; never records the microphone or inserts text.
final class ParakeetIntegrationTests: XCTestCase {
    func testIntelPreflightRejectsUnsupportedHardwareBeforeLoadingModels() async throws {
        #if arch(x86_64)
            let result = await ParakeetTranscriber().preflightDependencies()
            XCTAssertEqual(result, .failure(.unsupportedHardware))
        #else
            throw XCTSkip("Intel guard is exercised in the Intel CI job")
        #endif
    }

    func testPinnedModelsTranscribeKnownSpeechAndProduceLiveDrafts() async throws {
        #if arch(x86_64)
            throw XCTSkip("Parakeet inference requires native Apple Silicon")
        #else
            let environment = ProcessInfo.processInfo.environment
            guard environment["DICTATE_PARAKEET_SMOKE_TEST"] == "1" else {
                throw XCTSkip("Real Parakeet inference is enabled in the native backend CI matrix")
            }
            ParakeetTranscriber.configureRuntime()
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let fixture = environment["DICTATE_TEST_AUDIO"].map { URL(fileURLWithPath: $0) }
                ?? package.deletingLastPathComponent().appendingPathComponent("tests/fixtures/jfk.wav")
            let transcriber = ParakeetTranscriber()
            let ready = await transcriber.preflightDependencies()
            guard case .ready = ready else { return XCTFail("Pinned Parakeet models failed to load: \(ready)") }
            let final = await transcriber.transcribe(audioURL: fixture)
            guard case let .success(text) = final else { return XCTFail("Expected a successful native transcription") }
            XCTAssertTrue(text.lowercased().contains("country"))
            XCTAssertTrue(text.lowercased().contains("ask not"))
            try await assertSpeechSurvivesUltraWindows(fixture: fixture, transcriber: transcriber)
            // Exercise the same open-file snapshot path as microphone capture:
            // a draft must arrive from the first seconds, before the recorder stops.
            let captureURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            let snapshotURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer {
                try? FileManager.default.removeItem(at: captureURL)
                try? FileManager.default.removeItem(at: snapshotURL)
            }
            let source = try AVAudioFile(forReading: fixture)
            let capture = try CapturedAudioSink(file: AVAudioFile(forWriting: captureURL, settings: source.fileFormat.settings))
            XCTAssertTrue(capture.beginCapturing())
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 48000))
            try source.read(into: buffer)
            capture.append(buffer)
            let created = await ActiveWAVRecordingSnapshotter().createSnapshot(from: captureURL, at: snapshotURL)
            XCTAssertTrue(created, "Active input must be readable before the recorder stops")
            let start = ContinuousClock.now
            let draft = await transcriber.transcribe(audioURL: snapshotURL)
            let draftLatency = ContinuousClock.now - start
            print("Parakeet short draft latency: \(draftLatency)")
            // Hosted runner speed and Core ML warm-up vary. Keep correctness
            // required in CI and enforce latency on an idle benchmark machine.
            if environment["DICTATE_PARAKEET_LATENCY_TEST"] == "1" {
                XCTAssertLessThan(draftLatency, .seconds(2), "A short draft must be fast enough to feel live")
            }
            XCTAssertTrue(capture.close())
            guard case let .success(draftText) = draft else { return XCTFail("Expected a draft from the first three seconds") }
            XCTAssertTrue(draftText.lowercased().contains("fellow"))
        #endif
    }

    /// Repeating the public fixture crosses multiple 15-second Ultra windows.
    /// Every repetition must survive decoding and overlap merging.
    private func assertSpeechSurvivesUltraWindows(fixture: URL, transcriber: ParakeetTranscriber) async throws {
        let source = try AVAudioFile(forReading: fixture)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)))
        try source.read(into: buffer)
        let fixtureDuration = Double(buffer.frameLength) / source.processingFormat.sampleRate
        XCTAssertGreaterThan(fixtureDuration, 0)
        guard fixtureDuration > 0 else { return }
        let repetitions = max(3, Int(ceil(31 / fixtureDuration)))
        let extendedURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: extendedURL) }
        do {
            let extended = try AVAudioFile(
                forWriting: extendedURL,
                settings: source.fileFormat.settings,
                commonFormat: source.processingFormat.commonFormat,
                interleaved: source.processingFormat.isInterleaved
            )
            for _ in 0 ..< repetitions {
                try extended.write(from: buffer)
            }
        }
        let written = try AVAudioFile(forReading: extendedURL)
        XCTAssertGreaterThan(Double(written.length) / written.processingFormat.sampleRate, 30)
        let batchStart = ContinuousClock.now
        let outcome = await transcriber.transcribe(audioURL: extendedURL)
        print("Parakeet long batch transcription: \(ContinuousClock.now - batchStart)")
        guard case let .success(text) = outcome else { return XCTFail("Expected speech across Ultra's 15-second windows") }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init).joined(separator: " ")
        let phraseCount = words.components(separatedBy: "ask not").count - 1
        XCTAssertEqual(phraseCount, repetitions, "Every repeated passage must survive multi-window transcription: \(text)")

        // Past 30 s the full-window live preview locks earlier speech at a pause;
        // the final transcript must still keep every passage.
        let (draft, windowed) = try await Self.windowedTranscription(of: extendedURL, transcriber: transcriber)
        guard case let .success(windowedText) = windowed else { return XCTFail("Expected a windowed final: \(windowed)") }
        print("Parakeet windowed text: \(windowedText)")
        XCTAssertEqual(draft, windowedText, "An unchanged recording must finalize to the text already shown")
        let windowedWords = windowedText.lowercased().split { !$0.isLetter }.map(String.init).joined(separator: " ")
        XCTAssertEqual(
            windowedWords.components(separatedBy: "ask not").count - 1,
            repetitions,
            "Locking at a pause must not drop or split a passage: \(windowedText)"
        )

        // Default full-context live preview mode streams immediate word-by-word
        // updates during short and long capture without wiping volatile words.
        try await Self.assertLiveDraftsArriveDuringShortAndLongCapture(
            fixture: fixture, transcriber: transcriber, mode: .fullWindow
        )
        // Opt-in 4 s sliding-window mode also streams live drafts and finalizes accurately.
        try await Self.assertLiveDraftsArriveDuringShortAndLongCapture(
            fixture: fixture, transcriber: transcriber, mode: .slidingWindow4s
        )
        let (streamedDraft, streamedFinal) = try await Self.slidingWindowTranscription(
            of: extendedURL, transcriber: transcriber
        )
        XCTAssertTrue(streamedDraft.lowercased().contains("ask not"))
        guard case let .success(streamedFinalText) = streamedFinal else {
            return XCTFail("Expected a full-recording final after sliding-window drafts: \(streamedFinal)")
        }
        let finalWords = streamedFinalText.lowercased().split { !$0.isLetter }.map(String.init).joined(separator: " ")
        XCTAssertEqual(finalWords.components(separatedBy: "ask not").count - 1, repetitions)
    }

    @MainActor
    private static func assertLiveDraftsArriveDuringShortAndLongCapture(
        fixture: URL,
        transcriber: ParakeetTranscriber,
        mode: DictateLiveDraftMode
    ) async throws {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let recordingURL = try store.allocateRecordingURL()
        let source = try AVAudioFile(forReading: fixture)
        let sink = try CapturedAudioSink(file: AVAudioFile(forWriting: recordingURL, settings: source.fileFormat.settings))
        XCTAssertTrue(sink.beginCapturing())
        defer { _ = sink.close() }

        let preview = LiveTranscriptionPreview(
            recordingFileStore: store,
            recordingSnapshotter: ActiveWAVRecordingSnapshotter(),
            transcriber: transcriber
        )
        defer { preview.cleanup() }

        var modeSettings = DictateAccuracySettings.default
        modeSettings.liveDraftMode = mode
        let modeOptions = TranscriptionRequestOptions(settings: modeSettings, customWords: [], isFinalPass: false)

        @MainActor
        final class ProgressState {
            var secondsWritten = 0.0
            var drafts: [(secondsWritten: Double, text: String)] = []
        }
        let progress = ProgressState()
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: modeOptions) { text in
            progress.drafts.append((progress.secondsWritten, text))
        }

        let stepFrames: AVAudioFrameCount = 3_200 // 0.2 s per step
        let sampleRate = source.processingFormat.sampleRate
        while source.framePosition < source.length {
            let remaining = AVAudioFrameCount(min(Int64(stepFrames), source.length - source.framePosition))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: remaining))
            try source.read(into: buffer, frameCount: remaining)
            sink.append(buffer)
            progress.secondsWritten += Double(buffer.frameLength) / sampleRate
            try await Task.sleep(for: .milliseconds(80))
        }
        try await Task.sleep(for: .milliseconds(250))
        await preview.stop()?.value

        let drafts = progress.drafts
        print("Parakeet \(mode.rawValue) live drafts (\(drafts.count) updates): \(drafts.map { String(format: "%.1fs", $0.secondsWritten) })")
        print("Parakeet \(mode.rawValue) final live draft: \(drafts.last?.text ?? "")")
        let firstDraft = try XCTUnwrap(drafts.first, "Expected live drafts to appear while audio is still recording")
        XCTAssertLessThan(
            firstDraft.secondsWritten, 3.0,
            "\(mode.rawValue) live overlay must appear during short speech (< 3 s), first arrived at \(firstDraft.secondsWritten)s"
        )
        XCTAssertGreaterThanOrEqual(
            drafts.count, 4,
            "Expected multiple progressive word-by-word updates across 11 s speech, got \(drafts.count)"
        )
        let lastDraft = try XCTUnwrap(drafts.last?.text.lowercased())
        XCTAssertTrue(lastDraft.contains("fellow"), "Missing opening speech in \(mode.rawValue) draft: \(lastDraft)")
        XCTAssertTrue(lastDraft.contains("ask not"), "Missing mid speech in \(mode.rawValue) draft: \(lastDraft)")
        XCTAssertTrue(lastDraft.contains("country"), "Missing trailing speech in \(mode.rawValue) draft: \(lastDraft)")
    }

    @MainActor
    private static func windowedTranscription(
        of recordingURL: URL,
        transcriber: ParakeetTranscriber
    ) async throws -> (draft: String, final: TranscriptionOutcome) {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let preview = LiveTranscriptionPreview(
            recordingFileStore: store, recordingSnapshotter: ActiveWAVRecordingSnapshotter(), transcriber: transcriber
        )
        defer { preview.cleanup() }
        var fullWindowSettings = DictateAccuracySettings.default
        fullWindowSettings.liveDraftMode = .fullWindow
        let draftOptions = TranscriptionRequestOptions(
            settings: fullWindowSettings, customWords: [], isFinalPass: false
        )
        let draftStart = ContinuousClock.now
        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: draftOptions) { drafts.append($0) }
        for _ in 0..<1_000 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        print("Parakeet windowed draft: \(ContinuousClock.now - draftStart)")
        await preview.stop()?.value
        let draft = try XCTUnwrap(drafts.first, "Expected a live draft")
        let finalStart = ContinuousClock.now
        let final = await preview.finalTranscription(recordingURL: recordingURL)
        print("Parakeet windowed final: \(ContinuousClock.now - finalStart)")
        return (draft, final)
    }

    @MainActor
    private static func slidingWindowTranscription(
        of recordingURL: URL,
        transcriber: ParakeetTranscriber
    ) async throws -> (draft: String, final: TranscriptionOutcome) {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let preview = LiveTranscriptionPreview(
            recordingFileStore: store, recordingSnapshotter: ActiveWAVRecordingSnapshotter(), transcriber: transcriber
        )
        defer { preview.cleanup() }
        var slidingSettings = DictateAccuracySettings.default
        slidingSettings.liveDraftMode = .slidingWindow4s
        let slidingOptions = TranscriptionRequestOptions(settings: slidingSettings, customWords: [], isFinalPass: false)
        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: slidingOptions) { drafts.append($0) }
        for _ in 0..<1_000 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await preview.stop()?.value
        let draft = try XCTUnwrap(drafts.last, "Expected a 4 s sliding-window live draft")
        let final = await preview.finalTranscription(recordingURL: recordingURL, options: .default).simpleOutcome
        return (draft, final)
    }
}
