import Foundation
import os

let liveTextLogger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "live-text")

/// How much recent audio each draft re-transcribes. Earlier speech is locked in
/// at a pause (or confirmed LocalAgreement-2 word boundary) so every draft pass
/// stays fast no matter how long the dictation runs.
struct LiveDraftWindow: Equatable, Sendable {
    /// Audio after the locked-in text is re-transcribed in full until it grows
    /// past this length.
    var maximumDuration: TimeInterval = 30
    /// Where to look for a pause, measured from the start of unlocked audio.
    var lockSearchStart: TimeInterval = 15
    var lockSearchEnd: TimeInterval = 25
}

/// Owns the best-effort draft loop. Each draft is a full-context Parakeet pass
/// over the unlocked audio with fresh decoder state, so drafts carry near-final
/// accuracy; a later pass may revise words an earlier draft showed. Passes run
/// back to back. Preview failures never stop recording or deliver partial text.
@MainActor
final class LiveTranscriptionPreview {
    private let recordingFileStore: any RecordingFileStoring
    private let recordingSnapshotter: any ActiveRecordingSnapshotting
    private let transcriber: any SpeechTranscribing
    private let window: LiveDraftWindow

    private var temporaryURLs: Set<URL> = []
    private var task: Task<Void, Never>?
    /// Text for audio before `lockedFrame`, which drafts no longer re-transcribe.
    private var lockedText = ""
    private var lockedFrame = 0
    private var lastSnapshotFrameCount: Int?
    /// Tracks LocalAgreement-2 word end timestamps within the current unlocked
    /// audio span so long-form buffer locking prefers confirmed word boundaries.
    private var unlockedConfirmation = TranscriptConfirmation()
    private var lastConfirmedUnlockedEndTime: TimeInterval?
    /// Incremental in-memory PCM cache for direct WAV reads, avoiding atomic
    /// snapshot disk copies and `AVAudioFile` re-opens on every draft pass.
    private var directSampleURL: URL?
    private var directWAVHeader: DirectPCM16WAVReader.Header?
    private var directSamples: [Float] = []
    private let draftChunkCache = SessionChunkCache()
    /// Incremental `4 s` `SlidingWindowAsrManager` session for low-overhead live drafts.
    private var streamingURL: URL?
    private var streamingHeader: DirectPCM16WAVReader.Header?
    private var streamingConsumedFrames = 0
    private var streamingSession: (any StreamingDraftSession)?
    private var streamingUnavailable = false

    init(
        recordingFileStore: any RecordingFileStoring,
        recordingSnapshotter: any ActiveRecordingSnapshotting,
        transcriber: any SpeechTranscribing,
        window: LiveDraftWindow = LiveDraftWindow()
    ) {
        self.recordingFileStore = recordingFileStore
        self.recordingSnapshotter = recordingSnapshotter
        self.transcriber = transcriber
        self.window = window
    }

    /// `minimumInterval` only spaces out passes that finish quickly; a slower
    /// pass is followed immediately by the next one.
    func start(
        recordingURL: URL,
        minimumInterval: TimeInterval,
        options: TranscriptionRequestOptions = TranscriptionRequestOptions(settings: .default, customWords: [], isFinalPass: false),
        receiveTranscript: @escaping @MainActor (String) async -> Void
    ) {
        cleanup()
        let spacing = Duration.seconds(max(0.05, minimumInterval))
        var draftOptions = options
        draftOptions.isFinalPass = false
        task = Task { @MainActor [weak self, draftOptions] in
            let clock = ContinuousClock()
            var lastTranscript: String?
            // The first pass waits one interval so it has audio to decode.
            var nextPass = clock.now.advanced(by: spacing)
            while !Task.isCancelled {
                do { try await Task.sleep(until: nextPass, clock: clock) } catch { break }
                let passStart = clock.now
                guard let self else { break }
                if let draft = await self.refresh(recordingURL: recordingURL, options: draftOptions),
                   !Task.isCancelled, draft != lastTranscript {
                    liveTextLogger.debug("Live draft ready; characters: \(draft.count, privacy: .public)")
                    lastTranscript = draft
                    await receiveTranscript(draft)
                }
                nextPass = passStart.advanced(by: spacing)
            }
        }
    }

    /// Cancels the draft pass so the final flow can wait for it to wind down.
    /// Locked-in text is kept for `finalTranscription(recordingURL:)`.
    func stop() -> Task<Void, Never>? {
        let currentTask = task
        task = nil
        currentTask?.cancel()
        if let activeSession = streamingSession {
            streamingSession = nil
            Task { await activeSession.cancel() }
        }
        return currentTask
    }

    func cleanup() {
        task?.cancel()
        task = nil
        lockedText = ""
        lockedFrame = 0
        lastSnapshotFrameCount = nil
        unlockedConfirmation = TranscriptConfirmation()
        lastConfirmedUnlockedEndTime = nil
        directSampleURL = nil
        directWAVHeader = nil
        directSamples.removeAll(keepingCapacity: false)
        draftChunkCache.clear()
        if let activeSession = streamingSession {
            streamingSession = nil
            Task { await activeSession.cancel() }
        }
        streamingURL = nil
        streamingHeader = nil
        streamingConsumedFrames = 0
        streamingUnavailable = false
        for url in temporaryURLs {
            try? recordingFileStore.removeRecording(at: url)
        }
        temporaryURLs.removeAll()
    }

    /// Backward-compatible finalization preserving windowed tail-only behavior
    /// for existing tests that expect locked-tail stitching.
    func finalTranscription(recordingURL: URL) async -> TranscriptionOutcome {
        var windowedSettings = DictateAccuracySettings.default
        windowedSettings.finalPassMode = .windowedTailOnly
        let options = TranscriptionRequestOptions(
            settings: windowedSettings,
            customWords: [],
            isFinalPass: true
        )
        return await finalTranscription(recordingURL: recordingURL, options: options).simpleOutcome
    }

    /// Authoritative final pass over the finished recording.
    /// - `.fullRecording` (default): decodes the complete WAV through FluidAudio's
    ///   overlap-merged `ChunkProcessor`, `seamGapRepair`, optional CTC context-biasing,
    ///   and optional Two-Pass recognizer—avoiding any zero-overlap draft lock seam.
    /// - `.windowedTailOnly`: reuses locked live-draft text and decodes only the tail
    ///   for minimum stop latency on long dictations.
    func finalTranscription(
        recordingURL: URL,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        var finalOptions = options
        finalOptions.isFinalPass = true

        guard finalOptions.settings.finalPassMode == .windowedTailOnly, lockedFrame > 0 else {
            return await transcriber.transcribeDetailed(audioURL: recordingURL, options: finalOptions)
        }

        let locked = lockedText
        let tail = await transcribe(from: recordingURL, startingAt: lockedFrame, options: finalOptions)
        switch tail {
        case let .success(result):
            return .success(TranscriptionPassResult(
                text: Self.join(locked, result.text),
                metadata: result.metadata
            ))
        case .noSpeech:
            return locked.isEmpty
                ? .noSpeech
                : .success(TranscriptionPassResult(text: locked, metadata: .empty))
        case .cancelled:
            return .cancelled
        default:
            // The windowed path failed; the whole recording is still authoritative.
            return await transcriber.transcribeDetailed(audioURL: recordingURL, options: finalOptions)
        }
    }

    private func refresh(recordingURL: URL, options: TranscriptionRequestOptions) async -> String? {
        guard !Task.isCancelled else { return nil }

        if options.settings.liveDraftMode == .slidingWindow4s,
           !streamingUnavailable,
           recordingSnapshotter is ActiveWAVRecordingSnapshotter,
           let streamingTranscriber = transcriber as? any StreamingDraftTranscribing {
            if let streamedDraft = await refreshStreaming(
                recordingURL: recordingURL,
                transcriber: streamingTranscriber,
                options: options
            ) {
                return streamedDraft
            }
            if streamingHeader != nil, !streamingUnavailable {
                // Valid 16 kHz PCM stream active; waiting for next 4 s chunk boundary.
                return nil
            }
        }

        if recordingSnapshotter is ActiveWAVRecordingSnapshotter,
           let directTranscriber = transcriber as? any DirectPCMTranscribing {
            if directSampleURL != recordingURL {
                directSampleURL = recordingURL
                directWAVHeader = nil
                directSamples.removeAll(keepingCapacity: true)
                draftChunkCache.clear()
            }
            if let layout = DirectPCM16WAVReader.appendNewSamples(
                from: recordingURL,
                header: &directWAVHeader,
                into: &directSamples
            ) {
                guard layout.frameCount != lastSnapshotFrameCount else { return nil }
                lastSnapshotFrameCount = layout.frameCount
                await lockEarlierSpeechIfNeeded(
                    samples: directSamples,
                    layout: layout,
                    transcriber: directTranscriber,
                    options: options
                )
                guard !Task.isCancelled else { return nil }
                let slice: [Float]
                if lockedFrame > 0 {
                    guard lockedFrame < directSamples.count else {
                        return lockedText.isEmpty ? nil : lockedText
                    }
                    slice = Array(directSamples[lockedFrame..<directSamples.count])
                } else {
                    slice = directSamples
                }
                let outcome = await directTranscriber.transcribeDetailed(
                    samples: slice,
                    sampleRate: layout.sampleRate,
                    options: options,
                    chunkCache: draftChunkCache
                )
                guard !Task.isCancelled else { return nil }
                switch outcome {
                case let .success(result):
                    let snapshot = unlockedConfirmation.update(with: result.text, tokenTimings: result.metadata.tokenTimings)
                    if let confirmedTime = snapshot.confirmedAudioEndTime {
                        lastConfirmedUnlockedEndTime = confirmedTime
                    }
                    return Self.join(lockedText, result.text)
                case .noSpeech where !lockedText.isEmpty:
                    return lockedText
                default:
                    return nil
                }
            }
        }

        guard let snapshotURL = allocateTemporaryURL() else { return nil }
        defer { removeTemporary(snapshotURL) }

        let snapshotCreated = await recordingSnapshotter.createSnapshot(from: recordingURL, at: snapshotURL)
        guard !Task.isCancelled, snapshotCreated else {
            if !Task.isCancelled { liveTextLogger.debug("Live snapshot unavailable") }
            return nil
        }

        guard let layout = await Self.layout(of: snapshotURL) else {
            // Not a readable PCM file: transcribe the snapshot whole.
            let outcome = await transcriber.transcribeDetailed(audioURL: snapshotURL, options: options)
            guard !Task.isCancelled, case let .success(result) = outcome else { return nil }
            return result.text
        }
        // Nothing new was recorded since the last pass.
        guard layout.frameCount != lastSnapshotFrameCount else { return nil }
        lastSnapshotFrameCount = layout.frameCount

        await lockEarlierSpeechIfNeeded(snapshotURL: snapshotURL, layout: layout, options: options)
        guard !Task.isCancelled else { return nil }

        let outcome = lockedFrame > 0
            ? await transcribe(from: snapshotURL, startingAt: lockedFrame, options: options)
            : await transcriber.transcribeDetailed(audioURL: snapshotURL, options: options)
        guard !Task.isCancelled else { return nil }
        switch outcome {
        case let .success(result):
            let snapshot = unlockedConfirmation.update(with: result.text, tokenTimings: result.metadata.tokenTimings)
            if let confirmedTime = snapshot.confirmedAudioEndTime {
                lastConfirmedUnlockedEndTime = confirmedTime
            }
            return Self.join(lockedText, result.text)
        case .noSpeech where !lockedText.isEmpty:
            return lockedText
        default:
            return nil
        }
    }

    private func refreshStreaming(
        recordingURL: URL,
        transcriber streamingTranscriber: any StreamingDraftTranscribing,
        options: TranscriptionRequestOptions
    ) async -> String? {
        if streamingURL != recordingURL {
            if let activeSession = streamingSession {
                await activeSession.cancel()
            }
            streamingSession = nil
            streamingURL = recordingURL
            streamingHeader = nil
            streamingConsumedFrames = 0
            streamingUnavailable = false
        }
        guard let delta = DirectPCM16WAVReader.readDeltaSamples(
            from: recordingURL,
            header: &streamingHeader,
            consumedFrames: &streamingConsumedFrames
        ) else {
            return nil
        }
        guard !Task.isCancelled, !delta.samples.isEmpty else { return nil }
        if streamingSession == nil {
            guard let started = await streamingTranscriber.startStreamingDraftSession(options: options) else {
                streamingUnavailable = true
                return nil
            }
            streamingSession = started
        }
        guard !Task.isCancelled, let session = streamingSession else { return nil }
        return await session.append(samples: delta.samples, sampleRate: delta.sampleRate)
    }

    private func lockEarlierSpeechIfNeeded(
        samples: [Float],
        layout: RecordingAudioWindow.Layout,
        transcriber directTranscriber: any DirectPCMTranscribing,
        options: TranscriptionRequestOptions
    ) async {
        let rate = layout.sampleRate
        let unlockedFrames = layout.frameCount - lockedFrame
        guard Double(unlockedFrames) > window.maximumDuration * rate else { return }

        let defaultStart = lockedFrame + Int(window.lockSearchStart * rate)
        let defaultEnd = min(layout.frameCount, lockedFrame + Int(window.lockSearchEnd * rate))
        let searchRange: Range<Int>
        if let confirmed = lastConfirmedUnlockedEndTime,
           confirmed >= window.lockSearchStart,
           confirmed <= window.lockSearchEnd {
            let anchorStart = max(defaultStart, lockedFrame + Int(max(0, confirmed - 1.0) * rate))
            let anchorEnd = min(defaultEnd, lockedFrame + Int((confirmed + 1.0) * rate))
            searchRange = anchorStart < anchorEnd ? anchorStart..<anchorEnd : defaultStart..<defaultEnd
        } else {
            searchRange = defaultStart..<defaultEnd
        }

        guard searchRange.lowerBound < searchRange.upperBound,
              let cut = RecordingAudioWindow.quietestFrame(in: samples, sampleRate: rate, searching: searchRange),
              cut > lockedFrame, cut <= samples.count else { return }

        let segment = Array(samples[lockedFrame..<cut])
        let outcome = await directTranscriber.transcribeDetailed(
            samples: segment,
            sampleRate: rate,
            options: options,
            chunkCache: draftChunkCache
        )
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(result):
            lockedText = Self.join(lockedText, result.text)
            lockedFrame = cut
            unlockedConfirmation = TranscriptConfirmation()
            lastConfirmedUnlockedEndTime = nil
            liveTextLogger.debug("Locked live draft through frame \(cut, privacy: .public)")
        case .noSpeech:
            lockedFrame = cut
            unlockedConfirmation = TranscriptConfirmation()
            lastConfirmedUnlockedEndTime = nil
        default:
            break
        }
    }

    /// Once unlocked audio outgrows the window, transcribes it up to a confirmed
    /// LocalAgreement-2 word pause (or the quietest moment in the search range)
    /// and locks that text in.
    private func lockEarlierSpeechIfNeeded(
        snapshotURL: URL,
        layout: RecordingAudioWindow.Layout,
        options: TranscriptionRequestOptions
    ) async {
        let rate = layout.sampleRate
        let unlockedFrames = layout.frameCount - lockedFrame
        guard Double(unlockedFrames) > window.maximumDuration * rate else { return }

        let defaultStart = lockedFrame + Int(window.lockSearchStart * rate)
        let defaultEnd = min(layout.frameCount, lockedFrame + Int(window.lockSearchEnd * rate))
        let searchRange: Range<Int>
        if let confirmed = lastConfirmedUnlockedEndTime,
           confirmed >= window.lockSearchStart,
           confirmed <= window.lockSearchEnd {
            // Narrow the pause search around the confirmed LocalAgreement-2 word boundary.
            let anchorStart = max(defaultStart, lockedFrame + Int(max(0, confirmed - 1.0) * rate))
            let anchorEnd = min(defaultEnd, lockedFrame + Int((confirmed + 1.0) * rate))
            searchRange = anchorStart < anchorEnd ? anchorStart..<anchorEnd : defaultStart..<defaultEnd
        } else {
            searchRange = defaultStart..<defaultEnd
        }

        guard searchRange.lowerBound < searchRange.upperBound,
              let cut = await Self.quietestFrame(in: snapshotURL, searching: searchRange),
              let segmentURL = allocateTemporaryURL() else { return }
        defer { removeTemporary(segmentURL) }

        guard await Self.write(from: snapshotURL, frames: lockedFrame..<cut, to: segmentURL), !Task.isCancelled else {
            return
        }
        let outcome = await transcriber.transcribeDetailed(audioURL: segmentURL, options: options)
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(result):
            lockedText = Self.join(lockedText, result.text)
            lockedFrame = cut
            unlockedConfirmation = TranscriptConfirmation()
            lastConfirmedUnlockedEndTime = nil
            liveTextLogger.debug("Locked live draft through frame \(cut, privacy: .public)")
        case .noSpeech:
            lockedFrame = cut
            unlockedConfirmation = TranscriptConfirmation()
            lastConfirmedUnlockedEndTime = nil
        default:
            break
        }
    }

    private func transcribe(
        from sourceURL: URL,
        startingAt frame: Int,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        guard let layout = await Self.layout(of: sourceURL) else { return .inferenceFailed(Self.windowFailure) }
        guard frame < layout.frameCount else { return .noSpeech }
        guard let segmentURL = allocateTemporaryURL() else { return .inferenceFailed(Self.windowFailure) }
        defer { removeTemporary(segmentURL) }
        guard await Self.write(from: sourceURL, frames: frame..<layout.frameCount, to: segmentURL) else {
            return .inferenceFailed(Self.windowFailure)
        }
        return await transcriber.transcribeDetailed(audioURL: segmentURL, options: options)
    }

    private func allocateTemporaryURL() -> URL? {
        guard let url = try? recordingFileStore.allocateRecordingURL() else { return nil }
        temporaryURLs.insert(url)
        return url
    }

    private func removeTemporary(_ url: URL) {
        temporaryURLs.remove(url)
        try? recordingFileStore.removeRecording(at: url)
    }

    private static func join(_ earlier: String, _ later: String) -> String {
        [earlier, later].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static let windowFailure = TranscriptionDiagnostic(domain: "Dictate.LiveDraftWindow", code: 1)

    // File work stays off the main actor.
    private nonisolated static func layout(of url: URL) async -> RecordingAudioWindow.Layout? {
        await Task.detached(priority: .userInitiated) { RecordingAudioWindow.layout(of: url) }.value
    }

    private nonisolated static func write(from source: URL, frames: Range<Int>, to destination: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            RecordingAudioWindow.write(from: source, frames: frames, to: destination)
        }.value
    }

    private nonisolated static func quietestFrame(in source: URL, searching frames: Range<Int>) async -> Int? {
        await Task.detached(priority: .userInitiated) {
            RecordingAudioWindow.quietestFrame(in: source, searching: frames)
        }.value
    }
}
