@preconcurrency import AVFoundation
import DictateSpeechCore
import Foundation
import XCTest
@testable import Dictate

/// Opt in with DICTATE_TINYASR_SMOKE_TEST=1 after installing verified weights.
/// Runs natively on both Apple Silicon (`arm64`) and Intel (`x86_64`) using
/// public fixture speech; never records the microphone or inserts text.
final class TinyASRIntegrationTests: XCTestCase {
    func testPinnedModelsTranscribeKnownSpeechAndProduceLiveDrafts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["DICTATE_TINYASR_SMOKE_TEST"] == "1" else {
            throw XCTSkip("Real TinyASR inference is enabled in the backend CI matrix")
        }
        XCTAssertGreaterThanOrEqual(TinyASRLoadedModels.libraryVersion, 10)

        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = environment["DICTATE_TEST_AUDIO"].map { URL(fileURLWithPath: $0) }
            ?? package.deletingLastPathComponent().appendingPathComponent("tests/fixtures/jfk.wav")
        let transcriber = TinyASRTranscriber()
        let ready = await transcriber.preflightDependencies()
        guard case .ready = ready else {
            return XCTFail("Pinned TinyASR models failed to load: \(ready)")
        }

        let final = await transcriber.transcribe(audioURL: fixture)
        guard case let .success(text) = final else {
            return XCTFail("Expected a successful native TinyASR transcription: \(final)")
        }
        print("TinyASR JFK transcription: \(text)")
        XCTAssertTrue(text.lowercased().contains("country"))
        XCTAssertTrue(text.lowercased().contains("ask not"))

        try await assertSpeechSurvivesLongRecordings(fixture: fixture, transcriber: transcriber)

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
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 48_000))
        try source.read(into: buffer)
        capture.append(buffer)
        let created = await ActiveWAVRecordingSnapshotter().createSnapshot(from: captureURL, at: snapshotURL)
        XCTAssertTrue(created, "Active input must be readable before the recorder stops")
        let start = ContinuousClock.now
        let draft = await transcriber.transcribe(audioURL: snapshotURL)
        let draftLatency = ContinuousClock.now - start
        print("TinyASR short draft latency: \(draftLatency)")
        if environment["DICTATE_TINYASR_LATENCY_TEST"] == "1" {
            XCTAssertLessThan(draftLatency, .seconds(2), "A short draft must be fast enough to feel live")
        }
        XCTAssertTrue(capture.close())
        guard case let .success(draftText) = draft else {
            return XCTFail("Expected a draft from the first three seconds")
        }
        XCTAssertTrue(draftText.lowercased().contains("fellow"))
    }

    /// Repeating the public fixture crosses > 30 seconds of audio.
    /// Every repetition must survive bounded-window file decoding and streaming drafts.
    private func assertSpeechSurvivesLongRecordings(
        fixture: URL,
        transcriber: TinyASRTranscriber
    ) async throws {
        let source = try AVAudioFile(forReading: fixture)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: source.processingFormat,
            frameCapacity: AVAudioFrameCount(source.length)
        ))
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
            for _ in 0..<repetitions {
                try extended.write(from: buffer)
            }
        }
        let written = try AVAudioFile(forReading: extendedURL)
        XCTAssertGreaterThan(Double(written.length) / written.processingFormat.sampleRate, 30)

        let batchStart = ContinuousClock.now
        let outcome = await transcriber.transcribe(audioURL: extendedURL)
        print("TinyASR long batch transcription: \(ContinuousClock.now - batchStart)")
        guard case let .success(text) = outcome else {
            return XCTFail("Expected speech across long bounded-window transcription: \(outcome)")
        }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init).joined(separator: " ")
        let phraseCount = words.components(separatedBy: "ask not").count - 1
        XCTAssertEqual(phraseCount, repetitions, "Every repeated passage must survive long-form transcription: \(text)")

        // Default native TinyASR streaming mode emits progressive live updates.
        try await Self.assertLiveDraftsArriveDuringCapture(
            fixture: fixture,
            transcriber: transcriber,
            mode: .streaming
        )
        // Snapshot full-window mode also streams live drafts reliably.
        try await Self.assertLiveDraftsArriveDuringCapture(
            fixture: fixture,
            transcriber: transcriber,
            mode: .fullWindow
        )

        let (streamedDraft, streamedFinal) = try await Self.streamedTranscription(
            of: extendedURL,
            transcriber: transcriber
        )
        XCTAssertTrue(streamedDraft.lowercased().contains("ask not"))
        guard case let .success(streamedFinalText) = streamedFinal else {
            return XCTFail("Expected a full-recording final after streaming drafts: \(streamedFinal)")
        }
        let finalWords = streamedFinalText.lowercased().split { !$0.isLetter }.map(String.init).joined(separator: " ")
        XCTAssertEqual(finalWords.components(separatedBy: "ask not").count - 1, repetitions)
    }

    @MainActor
    private static func assertLiveDraftsArriveDuringCapture(
        fixture: URL,
        transcriber: TinyASRTranscriber,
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
        for _ in 0..<200 {
            if progress.drafts.last?.text.lowercased().contains("country") == true {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        await preview.stop()?.value

        let drafts = progress.drafts
        print("TinyASR \(mode.rawValue) live drafts (\(drafts.count) updates): \(drafts.map { String(format: "%.1fs", $0.secondsWritten) })")
        print("TinyASR \(mode.rawValue) final live draft: \(drafts.last?.text ?? "")")
        let firstDraft = try XCTUnwrap(drafts.first, "Expected live drafts to appear while audio is still recording")
        XCTAssertLessThan(
            firstDraft.secondsWritten, 3.0,
            "\(mode.rawValue) live overlay must appear during short speech (< 3 s), first arrived at \(firstDraft.secondsWritten)s"
        )
        XCTAssertGreaterThanOrEqual(
            drafts.count, 4,
            "Expected multiple progressive updates across 11 s speech, got \(drafts.count)"
        )
        let lastDraft = try XCTUnwrap(drafts.last?.text.lowercased())
        XCTAssertTrue(lastDraft.contains("fellow"), "Missing opening speech in \(mode.rawValue) draft: \(lastDraft)")
        XCTAssertTrue(lastDraft.contains("ask not"), "Missing mid speech in \(mode.rawValue) draft: \(lastDraft)")
        XCTAssertTrue(lastDraft.contains("country"), "Missing trailing speech in \(mode.rawValue) draft: \(lastDraft)")
    }

    @MainActor
    private static func streamedTranscription(
        of recordingURL: URL,
        transcriber: TinyASRTranscriber
    ) async throws -> (draft: String, final: TranscriptionOutcome) {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let preview = LiveTranscriptionPreview(
            recordingFileStore: store,
            recordingSnapshotter: ActiveWAVRecordingSnapshotter(),
            transcriber: transcriber
        )
        defer { preview.cleanup() }
        var streamingSettings = DictateAccuracySettings.default
        streamingSettings.liveDraftMode = .streaming
        let streamingOptions = TranscriptionRequestOptions(settings: streamingSettings, customWords: [], isFinalPass: false)
        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: streamingOptions) { drafts.append($0) }
        for _ in 0..<800 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        await preview.stop()?.value
        let draft = try XCTUnwrap(drafts.last, "Expected a streaming live draft")
        let final = await preview.finalTranscription(recordingURL: recordingURL, options: .default).simpleOutcome
        return (draft, final)
    }
}
