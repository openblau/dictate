import DictateSpeechCore
import Foundation

protocol StreamingDraftSession: Sendable {
    func append(samples: [Float], sampleRate: Double) async -> String?
    func cancel() async
}

protocol StreamingDraftTranscribing: Sendable {
    func startStreamingDraftSession(options: TranscriptionRequestOptions) async -> (any StreamingDraftSession)?
}

/// Live streaming draft session backed directly by TinyASR's `tinyasr_session`.
/// Feeds 16 kHz mono float deltas, handles incremental `commit` / `replace` /
/// `partial` events, and optionally auto-detects the spoken language via
/// `tinylid` over the opening ~1.2–3.0 s of speech when `.automatic` is chosen.
actor TinyASRStreamingDraftSession: StreamingDraftSession {
    private static let sampleRate: Double = 16_000
    private static let autoDetectMinimumSamples = 19_200 // 1.2 s
    private static let autoDetectMaximumSamples = 48_000 // 3.0 s
    private static let autoDetectConfidenceThreshold: Float = 0.65

    private let models: TinyASRLoadedModels
    private let languageHint: DictateLanguageHint
    private let beam: UInt32
    private let contextPhrases: [String]

    private var session: TinyASRStreamHandle?
    private var activeLanguage: String
    private var autoLanguageLocked: Bool
    private var openingBuffer: [Float] = []

    private var committedWords: [TinyASRWord] = []
    private var openWords: [TinyASRWord] = []
    private var tailWords: [TinyASRWord] = []
    private var isCancelled = false

    init(
        models: TinyASRLoadedModels,
        languageHint: DictateLanguageHint,
        beam: UInt32,
        contextPhrases: [String]
    ) throws {
        self.models = models
        self.languageHint = languageHint
        self.beam = beam
        self.contextPhrases = contextPhrases

        let initialLanguage = languageHint.tinyasrCode ?? models.supportedLanguages.first ?? "en"
        activeLanguage = initialLanguage
        autoLanguageLocked = languageHint.tinyasrCode != nil || !models.hasLanguageIdentifier
        session = try models.makeStreamingSession(
            language: initialLanguage,
            beam: beam,
            lowCPU: false,
            contextPhrases: contextPhrases
        )
    }

    func append(samples: [Float], sampleRate: Double) async -> String? {
        guard !isCancelled, !Task.isCancelled, !samples.isEmpty, sampleRate > 0 else { return nil }

        let normalized: [Float]
        if sampleRate == Self.sampleRate {
            normalized = samples
        } else {
            guard let resampled = try? Mono16kAudioResampler.resample(samples, from: sampleRate),
                  !resampled.isEmpty else {
                return nil
            }
            normalized = resampled
        }

        var samplesToPush = normalized
        if !autoLanguageLocked {
            let remainingCapacity = max(0, Self.autoDetectMaximumSamples - openingBuffer.count)
            let addedCount = min(normalized.count, remainingCapacity)
            if addedCount > 0 {
                openingBuffer.append(contentsOf: normalized.prefix(addedCount))
            }
            if openingBuffer.count >= Self.autoDetectMinimumSamples,
               maybeSwitchAutoLanguage() {
                samplesToPush = addedCount < normalized.count ? Array(normalized.dropFirst(addedCount)) : []
            }
        }

        guard !isCancelled, !Task.isCancelled, let activeSession = session else { return nil }
        if !samplesToPush.isEmpty {
            let events = activeSession.push(samples: samplesToPush)
            guard !isCancelled, !Task.isCancelled else { return nil }
            if !events.isEmpty {
                apply(events)
            }
        }

        let rendered = TinyASRWord.renderText(committedWords + openWords + tailWords)
        let cleaned = TranscriptOutputClassifier.clean(rendered)
        return cleaned.isEmpty ? nil : cleaned
    }

    func cancel() async {
        isCancelled = true
        session?.close()
        session = nil
        openingBuffer.removeAll(keepingCapacity: false)
        committedWords.removeAll(keepingCapacity: false)
        openWords.removeAll(keepingCapacity: false)
        tailWords.removeAll(keepingCapacity: false)
    }

    private func maybeSwitchAutoLanguage() -> Bool {
        if let detection = models.detectLanguage(samples: openingBuffer) {
            if detection.probability >= Self.autoDetectConfidenceThreshold {
                autoLanguageLocked = true
                if detection.language != activeLanguage,
                   let switched = try? models.makeStreamingSession(
                       language: detection.language,
                       beam: beam,
                       lowCPU: false,
                       contextPhrases: contextPhrases
                   ) {
                    session?.close()
                    session = switched
                    activeLanguage = detection.language
                    committedWords.removeAll(keepingCapacity: false)
                    openWords.removeAll(keepingCapacity: false)
                    tailWords.removeAll(keepingCapacity: false)
                    let replayEvents = switched.push(samples: openingBuffer)
                    apply(replayEvents)
                    openingBuffer.removeAll(keepingCapacity: false)
                    return true
                }
                openingBuffer.removeAll(keepingCapacity: false)
                return false
            }
        }

        if openingBuffer.count >= Self.autoDetectMaximumSamples {
            autoLanguageLocked = true
            openingBuffer.removeAll(keepingCapacity: false)
        }
        return false
    }

    private func apply(_ events: [TinyASRStreamEvent]) {
        for event in events {
            switch event {
            case let .commit(words):
                committedWords.append(contentsOf: words)
                openWords.removeAll(keepingCapacity: true)
                tailWords.removeAll(keepingCapacity: true)
            case let .replace(words):
                committedWords = words
                openWords.removeAll(keepingCapacity: true)
                tailWords.removeAll(keepingCapacity: true)
            case let .partial(open, tail):
                openWords = open
                tailWords = tail
            case .endOfUtterance:
                break
            }
        }
    }
}
