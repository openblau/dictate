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

    func testIdentifierSafeITNProtectsCodeAndNormalizesSpokenNumbers() {
        let guarded = IdentifierSafeITN.normalize(
            "Call getUserByID with --max-count and snake_case_var at /usr/local/bin v1.2.3 for two hundred dollars"
        ) { text in
            text.replacingOccurrences(of: "two hundred dollars", with: "$200")
        }
        XCTAssertEqual(
            guarded,
            "Call getUserByID with --max-count and snake_case_var at /usr/local/bin v1.2.3 for $200"
        )

        // Verify the linked native NeMo WFST engine when present.
        if IdentifierSafeITN.isNativeEngineAvailable {
            let native = IdentifierSafeITN.normalize("Update getUserByID to two hundred dollars")
            XCTAssertTrue(native.contains("getUserByID"))
            XCTAssertTrue(native.contains("$200"))
        }
    }

    func testObservationAddingAndSNREstimation() {
        let sampleRate = 16_000
        var cleanSpeech = [Float](repeating: 0.0001, count: sampleRate)
        // Active speech burst in the second half.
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

        // Regression: softer trailing words (-26 dB below a loud opening peak) must
        // never be sliced off by adaptive VAD bounds.
        var trailingSoftSpeech = [Float](repeating: 0.0001, count: sampleRate * 3)
        for sampleIndex in (sampleRate / 2)..<sampleRate {
            trailingSoftSpeech[sampleIndex] = 0.25 * sin(Float(sampleIndex) * 0.1) // loud peak (~-12 dBFS)
        }
        for sampleIndex in (sampleRate * 2)..<(sampleRate * 3 - 800) {
            trailingSoftSpeech[sampleIndex] = 0.012 * sin(Float(sampleIndex) * 0.15) // soft trailing words (~-38 dBFS)
        }
        let trailingBounds = AudioFrontEndMath.adaptiveSpeechBounds(
            samples: trailingSoftSpeech,
            sampleRate: sampleRate,
            paddingSeconds: 0.25
        )
        XCTAssertNotNil(trailingBounds)
        if let trailingBounds {
            XCTAssertGreaterThanOrEqual(
                trailingBounds.upperBound,
                sampleRate * 3 - 1_600,
                "Softer trailing words must remain inside VAD bounds"
            )
        }

        // Digital silence is rejected.
        let silence = [Float](repeating: 0, count: sampleRate)
        XCTAssertFalse(AudioFrontEndMath.adaptiveContainsSpeech(samples: silence, sampleRate: sampleRate))

        // Observation Adding blends 75% enhanced + 25% original.
        let blended = AudioFrontEndMath.applyObservationAdding(
            original: [1.0, 0.0],
            enhanced: [0.0, 1.0],
            dryMix: 0.25
        )
        XCTAssertEqual(blended[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(blended[1], 0.75, accuracy: 0.0001)
    }

    func testCustomWordsSupportTargetOnlyAcousticTermsAndExactOverrides() {
        let words = [
            CustomWord(heard: "", written: "Bloxwap"),
            CustomWord(heard: "block swap", written: "Bloxwap"),
            CustomWord(heard: "c plus plus", written: "C++"),
            CustomWord(heard: "   ", written: "  "),
        ]

        // Target-only entry does not become a regex rule, while full pairs do.
        let replacer = CustomWordReplacer(words: words)
        XCTAssertEqual(replacer.apply(to: "block swap uses c plus plus"), "Bloxwap uses C++")

        // Both target-only and paired entries feed acoustic CTC context-biasing.
        let context = CustomWordVocabularyBuilder.buildContext(from: words)
        XCTAssertEqual(context?.terms.map(\.text), ["Bloxwap", "C++"])
        XCTAssertEqual(context?.terms.first?.aliases, ["block swap"])
        XCTAssertEqual(context?.terms.last?.aliases, ["c plus plus"])
    }

    func testTimestampAwareLocalAgreementResolvesAudioEndTimeAndTracksFlicker() {
        var confirmation = TranscriptConfirmation()
        let pass1Timings = [
            TranscriptTokenTiming(token: "\u{2581}hello", tokenId: 1, startTime: 0.0, endTime: 0.4, confidence: 0.95),
            TranscriptTokenTiming(token: "\u{2581}world", tokenId: 2, startTime: 0.45, endTime: 0.9, confidence: 0.92),
        ]
        let first = confirmation.update(with: "hello world", tokenTimings: pass1Timings)
        XCTAssertEqual(first.confirmedCharacters, 0)
        XCTAssertNil(first.confirmedAudioEndTime)
        XCTAssertFalse(first.didRetract)

        let pass2Timings = pass1Timings + [
            TranscriptTokenTiming(token: "\u{2581}to", tokenId: 3, startTime: 0.95, endTime: 1.1, confidence: 0.9),
            TranscriptTokenTiming(token: "day", tokenId: 4, startTime: 1.1, endTime: 1.35, confidence: 0.9),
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
    func testAccuracySettingsDefaultsAndPersistence() throws {
        let suiteName = "AccuracyPipelineTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AccuracySettingsStore(defaults: defaults)
        XCTAssertEqual(store.settings.liveDraftMode, .fullWindow)
        XCTAssertEqual(store.settings.finalPassMode, .fullRecording)
        XCTAssertEqual(store.settings.encoderComputeUnit, .neuralEngine)
        XCTAssertFalse(store.settings.enableVADTrimming)
        XCTAssertFalse(store.settings.enableITN)
        XCTAssertEqual(store.settings.speechEnhancement, .off)
        XCTAssertEqual(store.settings.secondPassModel, .none)

        store.settings.liveDraftMode = .slidingWindow4s
        store.settings.enableITN = true
        store.settings.dualDecodeArbitration = true
        store.settings.languageHint = .english
        XCTAssertEqual(DictateAccuracyPreference.load(from: defaults), store.settings)

        // Legacy persisted payloads without `liveDraftMode` decode safely to defaults.
        let legacyJSON = Data(#"{"finalPassMode":"fullRecording","enableITN":true}"#.utf8)
        defaults.set(legacyJSON, forKey: DictateAccuracyPreference.defaultsKey)
        let decodedLegacy = DictateAccuracyPreference.load(from: defaults)
        XCTAssertEqual(decodedLegacy.liveDraftMode, .fullWindow)
        XCTAssertTrue(decodedLegacy.enableITN)

        store.resetToOptimalDefaults()
        XCTAssertEqual(store.settings, .default)
    }

    @MainActor
    func testFullRecordingFinalPassEliminatesDoubleChunkingAfterLiveLock() async throws {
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
        var slidingSettings = DictateAccuracySettings.default
        slidingSettings.liveDraftMode = .slidingWindow4s
        let slidingOptions = TranscriptionRequestOptions(settings: slidingSettings, customWords: [], isFinalPass: false)

        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: slidingOptions) { drafts.append($0) }
        for _ in 0..<500 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await preview.stop()?.value

        // Live preview locked at the pause (windowed), but fullRecording final
        // pass re-transcribes the complete 40 s recording with zero lock seam.
        let final = await preview.finalTranscription(recordingURL: recordingURL, options: .default)
        XCTAssertEqual(final.simpleOutcome, .success("40.0"))
        XCTAssertEqual(transcriber.urls.last, recordingURL)
        preview.cleanup()
    }

    @MainActor
    func testDirectPCM16WAVReaderMatchesAVAudioFileAndInMemoryPauseSearch() throws {
        let store = try TemporaryRecordingFileStore()
        defer { try? store.cleanupInstance() }
        let recordingURL = try store.allocateRecordingURL()
        try writeTone(to: recordingURL, seconds: 5, silences: [3.0..<3.2])

        let direct = try XCTUnwrap(DirectPCM16WAVReader.readAll(from: recordingURL))
        XCTAssertEqual(direct.sampleRate, 16_000)
        XCTAssertEqual(direct.samples.count, 80_000)

        let audioFile = try AVAudioFile(forReading: recordingURL)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: audioFile.processingFormat,
            frameCapacity: AVAudioFrameCount(audioFile.length)
        ))
        try audioFile.read(into: buffer)
        let reference = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in stride(from: 0, to: direct.samples.count, by: 997) {
            XCTAssertEqual(direct.samples[index], reference[index], accuracy: 1e-6)
        }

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
    func testSlidingWindowLiveDraftModeStreamsDeltaSamplesAndCancelsOnStop() async throws {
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

        var slidingSettings = DictateAccuracySettings.default
        slidingSettings.liveDraftMode = .slidingWindow4s
        let slidingOptions = TranscriptionRequestOptions(settings: slidingSettings, customWords: [], isFinalPass: false)

        var drafts: [String] = []
        preview.start(recordingURL: recordingURL, minimumInterval: 0.05, options: slidingOptions) { drafts.append($0) }
        for _ in 0..<500 where drafts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await preview.stop()?.value

        XCTAssertEqual(drafts, ["streamed-80000"])
        XCTAssertEqual(streamingFake.urlCallCount, 0, "Streaming drafts should bypass URL snapshots")
        // Give async session cancellation a brief turn to complete.
        for _ in 0..<100 where streamingFake.sessionCancelCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(streamingFake.sessionCancelCount, 1)
    }

    func testHybridSlidingWindowEmitsImmediateVolatileDraftsBeforeFirstChunkBoundary() async throws {
        let vocab: [Int: String] = [
            1: "\u{2581}Hello",
            2: "\u{2581}world",
            3: "\u{2581}today",
        ]
        // Emit tokens whose timestamps fall inside the decoded window.
        let timeline: [(tokenId: Int, frame: Int)] = [
            (1, 2), // 0.16 s
            (2, 6), // 0.48 s
            (3, 11), // 0.88 s
        ]
        let fakeDecoder = TimelineWindowDecoderFake(vocabulary: vocab, timeline: timeline)
        let session = HybridSlidingWindowDraftSession(decoder: fakeDecoder)

        let chunk100ms = [Float](repeating: 0.1, count: 1_600)
        // 0.1 s and 0.2 s: below 0.3 s minimum initial audio.
        let first = await session.append(samples: chunk100ms, sampleRate: 16_000)
        XCTAssertNil(first)
        let second = await session.append(samples: chunk100ms, sampleRate: 16_000)
        XCTAssertNil(second)

        // 0.3 s: immediate volatile draft arrives well before the 4.5 s chunk lock.
        let third = await session.append(samples: chunk100ms, sampleRate: 16_000)
        XCTAssertEqual(third, "Hello")

        // 0.4 s -> 0.5 s: updates on every 100 ms tick (>= 0.08 s step) with "Hello world".
        _ = await session.append(samples: chunk100ms, sampleRate: 16_000)
        let at500ms = await session.append(samples: chunk100ms, sampleRate: 16_000)
        XCTAssertEqual(at500ms, "Hello world")

        var latest = at500ms
        for _ in 0..<7 {
            if let draft = await session.append(samples: chunk100ms, sampleRate: 16_000) {
                latest = draft
            }
        }
        XCTAssertEqual(latest, "Hello world today")
        XCTAssertGreaterThanOrEqual(fakeDecoder.recordedWindowSizes.count, 4)
    }

    func testHybridSlidingWindowCommitsAtWordBoundariesAndBoundsBufferAcrossLongSpeech() async throws {
        let vocab: [Int: String] = [
            1: "\u{2581}Ask",
            2: "\u{2581}not",
            3: "\u{2581}what",
            4: "\u{2581}your",
            5: "\u{2581}American",
            6: "s",
            7: "\u{2581}can",
            8: "\u{2581}do",
            9: ",",
            10: "\u{2581}ask",
            11: "\u{2581}today",
        ]
        // Include:
        // - A split subword ("▁American" @ frame 49 + "s" @ frame 51) straddling the 4.0 s (frame 50) lock.
        // - Punctuation ("," @ frame 101) straddling the 8.0 s (frame 100) lock.
        // - A repeated word ("▁ask" / "▁not") far apart (> 8 s) that must NOT be falsely deduplicated.
        let timeline: [(tokenId: Int, frame: Int)] = [
            (1, 5), // 0.40 s: Ask
            (2, 12), // 0.96 s: not
            (3, 22), // 1.76 s: what
            (4, 34), // 2.72 s: your
            (5, 49), // 3.92 s: American
            (6, 51), // 4.08 s: s (crosses 4.0 s = frame 50)
            (7, 62), // 4.96 s: can
            (8, 99), // 7.92 s: do
            (9, 101), // 8.08 s: , (crosses 8.0 s = frame 100)
            (10, 112), // 8.96 s: ask
            (2, 118), // 9.44 s: not (repeated > 8 s later!)
            (11, 130), // 10.40 s: today
        ]
        let fakeDecoder = TimelineWindowDecoderFake(
            vocabulary: vocab,
            timeline: timeline,
            punctuationTokenIds: [9],
            injectLeadingEdgeNoise: true
        )
        let session = HybridSlidingWindowDraftSession(decoder: fakeDecoder)

        let step250ms = [Float](repeating: 0.1, count: 4_000)
        var drafts: [String] = []
        // Stream 12.0 s (48 ticks of 0.25 s).
        for _ in 0..<48 {
            if let draft = await session.append(samples: step250ms, sampleRate: 16_000) {
                drafts.append(draft)
            }
        }

        XCTAssertFalse(drafts.isEmpty)
        XCTAssertEqual(drafts.last, "Ask not what your Americans can do, ask not today")
        XCTAssertFalse(
            drafts.contains { $0.contains("American s") },
            "Word straddling 4 s boundary must never render split: \(drafts)"
        )
        XCTAssertTrue(
            fakeDecoder.recordedWindowSizes.allSatisfy { $0 <= 104_000 },
            "Every hybrid decode window must stay <= 6.5 s (104,000 samples)"
        )
        let buffered = await session.bufferedSampleCount
        XCTAssertLessThanOrEqual(buffered, 104_000, "Old audio past left context must be evicted")
    }

    func testHybridOverlapAlignmentHandlesSilenceGapAndBoundaryRetokenization() {
        let vocab: [Int: String] = [
            1: "\u{2581}hello",
            2: "\u{2581}world",
            3: "\u{2581}count",
            4: "ry",
            5: "\u{2581}country",
            6: "\u{2581}can",
            7: ",",
        ]
        let punct: Set<Int> = [7]

        // Stage 2: last committed word ("▁country"@47) re-tokenized as ("▁count"@46, "ry"@48) in next window.
        let retokDrop = HybridSlidingWindowDraftSession.overlapDropCount(
            committed: SlidingWindowDecodeOutput(tokenIds: [1, 2, 5], timestamps: [35, 41, 47]),
            window: SlidingWindowDecodeOutput(tokenIds: [1, 2, 3, 4, 6], timestamps: [35, 41, 46, 48, 54]),
            vocabulary: vocab,
            punctuationTokenIds: punct
        )
        XCTAssertEqual(retokDrop, 4, "Should skip re-tokenized seam word and start cleanly at 'can'")

        // Stage 3: > 2 s silence gap across boundary (committed ends at frame 15, window begins at frame 62).
        let silenceDrop = HybridSlidingWindowDraftSession.overlapDropCount(
            committed: SlidingWindowDecodeOutput(tokenIds: [1, 2], timestamps: [8, 15]),
            window: SlidingWindowDecodeOutput(tokenIds: [6], timestamps: [62]),
            vocabulary: vocab,
            punctuationTokenIds: punct
        )
        XCTAssertEqual(silenceDrop, 0, "Speech after a long silence gap must not be dropped")

        // Regression: a lone trailing punctuation token (e.g. `.`) in committed text
        // must NEVER match a later `.` at the end of the volatile window and wipe out
        // newly spoken words.
        let punctNoWipeDrop = HybridSlidingWindowDraftSession.overlapDropCount(
            committed: SlidingWindowDecodeOutput(tokenIds: [1, 2, 7], timestamps: [80, 88, 92]),
            window: SlidingWindowDecodeOutput(tokenIds: [6, 7], timestamps: [95, 97]),
            vocabulary: vocab,
            punctuationTokenIds: punct
        )
        XCTAssertEqual(punctNoWipeDrop, 0, "A trailing punctuation match must never wipe out new volatile words")

        // Word-boundary split walks back over subword continuation crossing centerEndFrame = 50.
        let commitCount = HybridSlidingWindowDraftSession.wordBoundaryCommitCount(
            tokens: [1, 2, 3, 4, 6],
            timestamps: [10, 20, 48, 51, 55],
            centerEndFrame: 50,
            vocabulary: vocab,
            punctuationTokenIds: punct
        )
        XCTAssertEqual(commitCount, 2, "Should commit up through 'world' and leave split 'country' volatile")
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

private final class TimelineWindowDecoderFake: SlidingWindowChunkDecoding, @unchecked Sendable {
    let vocabulary: [Int: String]
    let unknownTokenIds: Set<Int> = []
    let punctuationTokenIds: Set<Int>

    private let timeline: [(tokenId: Int, frame: Int)]
    private let injectLeadingEdgeNoise: Bool
    private let lock = NSLock()
    private var windowSizes: [Int] = []

    var recordedWindowSizes: [Int] { lock.withLock { windowSizes } }

    init(
        vocabulary: [Int: String],
        timeline: [(tokenId: Int, frame: Int)],
        punctuationTokenIds: Set<Int> = [],
        injectLeadingEdgeNoise: Bool = false
    ) {
        self.vocabulary = vocabulary
        self.timeline = timeline
        self.punctuationTokenIds = punctuationTokenIds
        self.injectLeadingEdgeNoise = injectLeadingEdgeNoise
    }

    func decodeWindow(
        samples: [Float],
        isLastChunk: Bool,
        globalFrameOffset: Int
    ) async throws -> SlidingWindowDecodeOutput {
        _ = isLastChunk
        lock.withLock { windowSizes.append(samples.count) }
        let endFrame = globalFrameOffset + (samples.count / 1_280)
        var tokenIds: [Int] = []
        var timestamps: [Int] = []
        if injectLeadingEdgeNoise, globalFrameOffset > 0 {
            // Simulate edge jitter at the very start of the 2 s left context window.
            tokenIds.append(999)
            timestamps.append(globalFrameOffset)
        }
        for entry in timeline where entry.frame >= globalFrameOffset && entry.frame <= endFrame {
            tokenIds.append(entry.tokenId)
            timestamps.append(entry.frame)
        }
        return SlidingWindowDecodeOutput(tokenIds: tokenIds, timestamps: timestamps)
    }
}
