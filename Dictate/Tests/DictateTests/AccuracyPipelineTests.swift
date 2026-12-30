@preconcurrency import AVFoundation
@testable import Dictate
import DictateSpeechCore
import Foundation
import XCTest

final class AccuracyPipelineTests: XCTestCase {
    func testWERDecomposesSubstitutionsDeletionsAndInsertions() {
        let metrics = WERMetrics.evaluate(
            reference: "Ask not what your country can do for you.",
            hypothesis: "ask not what you country can really do for",
            keywords: ["country", "Americans"]
        )
        // Unique optimal alignment: your -> you (1 sub), "really" (1 ins), trailing "you" (1 del).
        XCTAssertEqual(metrics.wordAlignment.substitutions, 1)
        XCTAssertEqual(metrics.wordAlignment.deletions, 1)
        XCTAssertEqual(metrics.wordAlignment.insertions, 1)
        XCTAssertEqual(metrics.wordAlignment.referenceCount, 9)
        XCTAssertEqual(metrics.wer, 3.0 / 9.0, accuracy: 0.0001)
        XCTAssertEqual(metrics.keywordScore.truePositives, 1)
        XCTAssertEqual(metrics.keywordScore.falsePositives, 0)
        XCTAssertEqual(metrics.keywordScore.falseNegatives, 0)
        XCTAssertEqual(metrics.keywordScore.f1Score, 1.0, accuracy: 0.0001)
    }

    func testCorpusAggregationComputesWeightedWERAndRTFx() {
        let firstUtterance = WERMetrics.evaluate(reference: "hello world", hypothesis: "hello world", keywords: ["hello"])
        let secondUtterance = WERMetrics.evaluate(reference: "one two three four", hypothesis: "one two five four", keywords: ["three"])
        let corpus = WERMetrics.aggregate(utterances: [
            (firstUtterance, 10.0, 0.1),
            (secondUtterance, 20.0, 0.2),
        ])
        XCTAssertEqual(corpus.sampleCount, 2)
        XCTAssertEqual(corpus.wordAlignment.totalErrors, 1)
        XCTAssertEqual(corpus.wordAlignment.referenceCount, 6)
        XCTAssertEqual(corpus.corpusWER, 1.0 / 6.0, accuracy: 0.0001)
        XCTAssertEqual(corpus.rtfx, 100.0, accuracy: 0.01)
        XCTAssertEqual(corpus.keywordScore.truePositives, 1)
        XCTAssertEqual(corpus.keywordScore.falseNegatives, 1)
        XCTAssertEqual(corpus.keywordScore.recall, 0.5, accuracy: 0.0001)
    }

    func testTinyASRWordRenderingRespectsJoinFlagsAndParagraphBreaks() {
        let words = [
            TinyASRWord(text: "First", start: 0.0, end: 0.3),
            TinyASRWord(text: "sentence.", start: 0.35, end: 0.8),
            TinyASRWord(text: "\n\n", start: 0.8, end: 0.8, join: true),
            TinyASRWord(text: "Second", start: 1.0, end: 1.3),
            TinyASRWord(text: "paragraph.", start: 1.35, end: 1.8),
        ]
        XCTAssertEqual(TinyASRWord.renderText(words), "First sentence.\n\nSecond paragraph.")

        let joinedScript = [
            TinyASRWord(text: "你", start: 0.0, end: 0.2, join: true),
            TinyASRWord(text: "好", start: 0.2, end: 0.4, join: true),
        ]
        XCTAssertEqual(TinyASRWord.renderText(joinedScript), "你好")
    }

    func testTinyASRContextFormattingDeduplicatesAndIsolatesEntries() {
        let title = TinyASRContextFormatting.titleString(from: [
            " Bloxwap ",
            "Joe Blau",
            "bloxwap",
            "   ",
            "PostgreSQL",
        ])
        XCTAssertEqual(title, "Bloxwap | Joe Blau | PostgreSQL")
        XCTAssertNil(TinyASRContextFormatting.titleString(from: ["", "   "]))
    }

    func testObservationAddingAndSNREstimation() {
        let sampleRate = 16_000
        var cleanSpeech = [Float](repeating: 0.0001, count: sampleRate)
        for sampleIndex in (sampleRate / 2)..<sampleRate {
            cleanSpeech[sampleIndex] = 0.2 * sin(Float(sampleIndex) * 0.1)
        }
        XCTAssertGreaterThan(AudioFrontEndMath.estimateSNR(samples: cleanSpeech, sampleRate: sampleRate), 20)
        XCTAssertTrue(AudioFrontEndMath.adaptiveContainsSpeech(samples: cleanSpeech, sampleRate: sampleRate))

        let bounds = AudioFrontEndMath.adaptiveSpeechBounds(samples: cleanSpeech, sampleRate: sampleRate, paddingSeconds: 0.1)
        XCTAssertNotNil(bounds)
        if let bounds {
            XCTAssertGreaterThan(bounds.lowerBound, 4_000)
        }

        let silence = [Float](repeating: 0, count: sampleRate)
        XCTAssertFalse(AudioFrontEndMath.adaptiveContainsSpeech(samples: silence, sampleRate: sampleRate))

        let blended = AudioFrontEndMath.applyObservationAdding(
            original: [1.0, 0.0],
            enhanced: [0.0, 1.0],
            dryMix: 0.25
        )
        XCTAssertEqual(blended[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(blended[1], 0.75, accuracy: 0.0001)
    }

    func testCustomWordsSupportTargetOnlyContextTermsAndExactOverrides() {
        let words = [
            CustomWord(heard: "", written: "Bloxwap"),
            CustomWord(heard: "block swap", written: "Bloxwap"),
            CustomWord(heard: "c plus plus", written: "C++"),
            CustomWord(heard: "   ", written: "  "),
        ]

        // Target-only entry does not become a regex rule, while full pairs do.
        let replacer = CustomWordReplacer(words: words)
        XCTAssertEqual(replacer.apply(to: "block swap uses c plus plus"), "Bloxwap uses C++")

        // Both target-only and paired entries feed TinyASR BPE context biasing.
        let phrases = CustomWordContextBuilder.phrases(from: words)
        XCTAssertEqual(phrases, ["Bloxwap", "C++"])
    }

    func testTimestampAwareLocalAgreementResolvesAudioEndTimeAndTracksFlicker() {
        var confirmation = TranscriptConfirmation()
        let pass1Timings = [
            TranscriptTokenTiming(token: " hello", tokenId: 1, startTime: 0.0, endTime: 0.4, confidence: 1.0),
            TranscriptTokenTiming(token: " world", tokenId: 2, startTime: 0.45, endTime: 0.9, confidence: 1.0),
        ]
        let first = confirmation.update(with: "hello world", tokenTimings: pass1Timings)
        XCTAssertEqual(first.confirmedCharacters, 0)
        XCTAssertNil(first.confirmedAudioEndTime)
        XCTAssertFalse(first.didRetract)

        let pass2Timings = pass1Timings + [
            TranscriptTokenTiming(token: " today", tokenId: 3, startTime: 0.95, endTime: 1.35, confidence: 1.0),
        ]
        let second = confirmation.update(with: "hello world today", tokenTimings: pass2Timings)
        XCTAssertEqual(second.confirmedWordCount, 2)
        XCTAssertEqual(second.confirmedAudioEndTime ?? -1, 0.9, accuracy: 0.001)
        XCTAssertFalse(second.didRetract)

        // Retracting a previously confirmed word increments retractionCount.
        let third = confirmation.update(with: "hello there today", tokenTimings: pass2Timings)
        XCTAssertEqual(third.confirmedWordCount, 1)
        XCTAssertEqual(third.confirmedAudioEndTime ?? -1, 0.4, accuracy: 0.001)
        XCTAssertTrue(third.didRetract)
        XCTAssertEqual(confirmation.retractionCount, 1)
    }

    @MainActor
    func testAccuracySettingsDefaultsAndLegacyPersistenceMigration() throws {
        let suiteName = "AccuracyPipelineTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AccuracySettingsStore(defaults: defaults)
        XCTAssertEqual(store.settings.languageHint, .automatic)
        XCTAssertEqual(store.settings.decodingBeam, .beam4)
        XCTAssertEqual(store.settings.threadCount, .automatic)
        XCTAssertEqual(store.settings.liveDraftMode, .streaming)
        XCTAssertEqual(store.settings.finalPassMode, .fullRecording)
        XCTAssertTrue(store.settings.enableContextBiasing)
        XCTAssertFalse(store.settings.enableParagraphFormatting)

        store.settings.liveDraftMode = .fullWindow
        store.settings.decodingBeam = .greedy
        store.settings.enableParagraphFormatting = true
        store.settings.languageHint = .english
        XCTAssertEqual(DictateAccuracyPreference.load(from: defaults), store.settings)

        // Legacy Parakeet persisted payloads with obsolete enum raw values decode safely to defaults.
        let legacyJSON = Data(#"{"liveDraftMode":"slidingWindow4s","languageHint":"spanish","finalPassMode":"fullRecording","enableContextBiasing":false}"#
            .utf8)
        defaults.set(legacyJSON, forKey: DictateAccuracyPreference.defaultsKey)
        let decodedLegacy = DictateAccuracyPreference.load(from: defaults)
        XCTAssertEqual(decodedLegacy.liveDraftMode, .streaming)
        XCTAssertEqual(decodedLegacy.languageHint, .automatic)
        XCTAssertEqual(decodedLegacy.finalPassMode, .fullRecording)
        XCTAssertFalse(decodedLegacy.enableContextBiasing)

        store.resetToOptimalDefaults()
        XCTAssertEqual(store.settings, .default)
    }

    @MainActor
    func testFullRecordingFinalPassTranscribesCompleteRecording() async throws {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let recordingURL = try store.allocateRecordingURL()
        try writeTone(to: recordingURL, seconds: 40, silences: [20.0..<20.4])

        let transcriber = RecordingDurationTranscriberFake()
        let preview = LiveTranscriptionPreview(
            recordingFileStore: store,
            recordingSnapshotter: FileCopyingSnapshotter(),
            transcriber: transcriber
        )
        var snapshotSettings = DictateAccuracySettings.default
        snapshotSettings.liveDraftMode = .fullWindow
        let snapshotOptions = TranscriptionRequestOptions(settings: snapshotSettings, customWords: [], isFinalPass: false)

        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: snapshotOptions) { drafts.append($0) }
        for _ in 0..<500 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await preview.stop()?.value

        let final = await preview.finalTranscription(recordingURL: recordingURL, options: .default)
        XCTAssertEqual(final.simpleOutcome, .success("40.0"))
        XCTAssertEqual(transcriber.urls.last, recordingURL)
        preview.cleanup()
    }

    @MainActor
    func testDirectPCM16WAVReaderMatchesAVAudioFileAndMono16kResampler() throws {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let recordingURL = try store.allocateRecordingURL()
        try writeTone(to: recordingURL, seconds: 5, silences: [3.0..<3.2])

        let direct = try XCTUnwrap(DirectPCM16WAVReader.readAll(from: recordingURL))
        XCTAssertEqual(direct.sampleRate, 16_000)
        XCTAssertEqual(direct.samples.count, 80_000)

        let resampled = try Mono16kAudioResampler.loadMono16k(from: recordingURL)
        XCTAssertEqual(resampled.count, 80_000)
        for index in stride(from: 0, to: direct.samples.count, by: 997) {
            XCTAssertEqual(direct.samples[index], resampled[index], accuracy: 1e-6)
        }

        // Resampling 48 kHz -> 16 kHz preserves duration without clipping.
        let tone48k = (0..<48_000).map { Float(0.25 * sin(2 * .pi * 440 * Double($0) / 48_000)) }
        let downsampled = try Mono16kAudioResampler.resample(tone48k, from: 48_000)
        XCTAssertGreaterThanOrEqual(downsampled.count, 15_900)
        XCTAssertLessThanOrEqual(downsampled.count, 16_100)

        // Incremental delta reads return the full audio once, then empty deltas.
        var header: DirectPCM16WAVReader.Header?
        var consumed = 0
        let firstDelta = try XCTUnwrap(DirectPCM16WAVReader.readDeltaSamples(
            from: recordingURL, header: &header, consumedFrames: &consumed
        ))
        XCTAssertEqual(firstDelta.samples.count, 80_000)
        XCTAssertEqual(consumed, 80_000)
        let secondDelta = try XCTUnwrap(DirectPCM16WAVReader.readDeltaSamples(
            from: recordingURL, header: &header, consumedFrames: &consumed
        ))
        XCTAssertTrue(secondDelta.samples.isEmpty)

        // In-memory quietestFrame matches file-based quietestFrame.
        let fileCut = RecordingAudioWindow.quietestFrame(in: recordingURL, searching: 16_000..<64_000)
        let memCut = RecordingAudioWindow.quietestFrame(
            in: direct.samples, sampleRate: direct.sampleRate, searching: 16_000..<64_000
        )
        XCTAssertEqual(memCut, fileCut)
    }

    @MainActor
    func testStreamingLiveDraftModeStreamsDeltaSamplesAndCancelsOnStop() async throws {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let recordingURL = try store.allocateRecordingURL()
        try writeTone(to: recordingURL, seconds: 5, silences: [])

        let streamingFake = StreamingDraftTranscriberFake()
        let preview = LiveTranscriptionPreview(
            recordingFileStore: store,
            recordingSnapshotter: ActiveWAVRecordingSnapshotter(),
            transcriber: streamingFake
        )
        defer { preview.cleanup() }

        var streamingSettings = DictateAccuracySettings.default
        streamingSettings.liveDraftMode = .streaming
        let streamingOptions = TranscriptionRequestOptions(settings: streamingSettings, customWords: [], isFinalPass: false)

        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: streamingOptions) { drafts.append($0) }
        for _ in 0..<500 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await preview.stop()?.value

        XCTAssertEqual(drafts, ["streamed-80000"])
        XCTAssertEqual(streamingFake.urlCallCount, 0, "Streaming drafts should bypass URL snapshots")
        for _ in 0..<100 where streamingFake.sessionCancelCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(streamingFake.sessionCancelCount, 1)
    }

    private func writeTone(to url: URL, seconds: Double, silences: [Range<Double>]) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = Int(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<frames {
            let time = Double(index) / 16_000
            let silent = silences.contains { $0.contains(time) }
            samples[index] = silent ? 0 : Float(0.3 * sin(2 * .pi * 220 * time))
        }
        try file.write(from: buffer)
    }
}

private struct FileCopyingSnapshotter: ActiveRecordingSnapshotting {
    func createSnapshot(from sourceURL: URL, at destinationURL: URL) async -> Bool {
        (try? FileManager.default.copyItem(at: sourceURL, to: destinationURL)) != nil
    }
}

private final class RecordingDurationTranscriberFake: SpeechTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(url: URL, duration: Double)] = []
    var urls: [URL] { lock.withLock { calls.map(\.url) } }

    func transcribe(audioURL: URL) async -> TranscriptionOutcome {
        guard let layout = RecordingAudioWindow.layout(of: audioURL) else { return .noSpeech }
        let duration = (Double(layout.frameCount) / layout.sampleRate * 10).rounded() / 10
        lock.withLock { calls.append((audioURL, duration)) }
        return .success(String(format: "%.1f", duration))
    }
}

private final class StreamingDraftTranscriberFake: SpeechTranscribing, StreamingDraftTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var urlCalls = 0
    private var cancelCalls = 0
    var urlCallCount: Int { lock.withLock { urlCalls } }
    var sessionCancelCount: Int { lock.withLock { cancelCalls } }

    func transcribe(audioURL: URL) async -> TranscriptionOutcome {
        lock.withLock { urlCalls += 1 }
        return .success("batch")
    }

    func startStreamingDraftSession(options: TranscriptionRequestOptions) async -> (any StreamingDraftSession)? {
        FakeStreamingSession { [weak self] in
            self?.lock.withLock { self?.cancelCalls += 1 }
        }
    }
}

private actor FakeStreamingSession: StreamingDraftSession {
    private var totalSamples = 0
    private let onCancel: @Sendable () -> Void

    init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    func append(samples: [Float], sampleRate: Double) async -> String? {
        totalSamples += samples.count
        return "streamed-\(totalSamples)"
    }

    func cancel() async {
        onCancel()
    }
}
