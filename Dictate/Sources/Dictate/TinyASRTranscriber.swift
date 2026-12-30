import DictateSpeechCore
import Foundation

protocol DirectPCMTranscribing: Sendable {
    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome
}

/// Resident TinyASR transcriber supporting both Apple Silicon (`arm64`) and
/// Intel (`x86_64`) natively. Loaded model weights remain resident across
/// dictations while independent streaming sessions and file passes own their
/// own decoder state.
final class TinyASRTranscriber: SpeechTranscribing, DirectPCMTranscribing, StreamingDraftTranscribing, TranscriptionPreflighting, Sendable {
    private let resolver: any TinyASRModelResolving
    private let audioValidator: any AudioValidating
    private let recognizer: any TinyASRRecognizing
    private let work = TranscriptionWorkRegistry()

    init(
        resolver: any TinyASRModelResolving = DictateDependencyResolver(),
        audioValidator: any AudioValidating = RecordedAudioValidator(),
        recognizer: any TinyASRRecognizing = NativeTinyASRRecognizer()
    ) {
        self.resolver = resolver
        self.audioValidator = audioValidator
        self.recognizer = recognizer
    }

    func preflightDependencies() async -> DictateDependencyPreflightResult {
        do {
            let preflight = try await prepareBackend(settings: .default)
            try await recognizer.prewarm()
            return .ready(preflight)
        } catch let failure as DictateDependencyPreflightFailure {
            return .failure(failure)
        } catch {
            return .failure(.modelLoadFailed(TranscriptionDiagnostic(error: error)))
        }
    }

    func transcribe(audioURL: URL) async -> TranscriptionOutcome {
        await transcribeDetailed(audioURL: audioURL, options: .default).simpleOutcome
    }

    func transcribeDetailed(
        audioURL: URL,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        let task = Task(priority: .userInitiated) {
            await self.performTranscription(audioURL: audioURL, options: options)
        }
        let identifier = work.register { task.cancel() }
        defer { work.remove(identifier) }
        return await withTaskCancellationHandler {
            if Task.isCancelled { task.cancel() }
            return await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        let task = Task(priority: .userInitiated) {
            await self.performTranscription(
                samples: samples,
                sampleRate: sampleRate,
                options: options
            )
        }
        let identifier = work.register { task.cancel() }
        defer { work.remove(identifier) }
        return await withTaskCancellationHandler {
            if Task.isCancelled { task.cancel() }
            return await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func cancelActiveTranscriptions() {
        work.cancelAll()
    }

    func startStreamingDraftSession(
        options: TranscriptionRequestOptions
    ) async -> (any StreamingDraftSession)? {
        do {
            try Task.checkCancellation()
            if await !recognizer.isLoaded(for: options.settings) {
                _ = try await prepareBackend(settings: options.settings)
            }
            try Task.checkCancellation()
            return try await recognizer.makeStreamingDraftSession(options: options)
        } catch {
            return nil
        }
    }

    private func performTranscription(
        audioURL: URL,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        do {
            try Task.checkCancellation()
            let validation = audioValidator.validateAudio(at: audioURL)
            if case let .invalid(failure) = validation { return .invalidAudio(failure) }
            if await !recognizer.isLoaded(for: options.settings) {
                _ = try await prepareBackend(settings: options.settings)
            }
            try Task.checkCancellation()
            let result = try await recognizer.transcribeDetailed(audioURL: audioURL, options: options)
            try Task.checkCancellation()
            let output = TranscriptOutputClassifier.clean(result.text)
            guard !output.isEmpty else { return .noSpeech }
            return .success(TranscriptionPassResult(text: output, metadata: result.metadata))
        } catch is CancellationError {
            return .cancelled
        } catch let failure as DictateDependencyPreflightFailure {
            return Task.isCancelled ? .cancelled : .modelUnavailable(failure)
        } catch {
            return Task.isCancelled ? .cancelled : .inferenceFailed(TranscriptionDiagnostic(error: error))
        }
    }

    private func performTranscription(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async -> DetailedTranscriptionOutcome {
        do {
            try Task.checkCancellation()
            guard sampleRate > 0 else { return .invalidAudio(.unreadableFormat) }
            let duration = Double(samples.count) / sampleRate
            guard duration.isFinite, duration >= 0.1 else {
                return .invalidAudio(.tooShort(duration: max(0, duration)))
            }
            guard duration <= 301 else {
                return .invalidAudio(.tooLong(duration: duration))
            }
            if await !recognizer.isLoaded(for: options.settings) {
                _ = try await prepareBackend(settings: options.settings)
            }
            try Task.checkCancellation()
            let result = try await recognizer.transcribeDetailed(
                samples: samples,
                sampleRate: sampleRate,
                options: options
            )
            try Task.checkCancellation()
            let output = TranscriptOutputClassifier.clean(result.text)
            guard !output.isEmpty else { return .noSpeech }
            return .success(TranscriptionPassResult(text: output, metadata: result.metadata))
        } catch is CancellationError {
            return .cancelled
        } catch let failure as DictateDependencyPreflightFailure {
            return Task.isCancelled ? .cancelled : .modelUnavailable(failure)
        } catch {
            return Task.isCancelled ? .cancelled : .inferenceFailed(TranscriptionDiagnostic(error: error))
        }
    }

    private func prepareBackend(settings: DictateAccuracySettings) async throws -> DictateDependencyPreflight {
        let preflight: DictateDependencyPreflight
        switch resolver.preflight() {
        case let .failure(failure): throw failure
        case let .ready(value): preflight = value
        }
        do {
            try await recognizer.loadModels(at: preflight.model.url, settings: settings)
            return preflight
        } catch let failure as DictateDependencyPreflightFailure {
            throw failure
        } catch {
            throw DictateDependencyPreflightFailure.modelLoadFailed(TranscriptionDiagnostic(error: error))
        }
    }
}

protocol TinyASRRecognizing: Sendable {
    func isLoaded(for settings: DictateAccuracySettings) async -> Bool
    func loadModels(at directory: URL) async throws
    func loadModels(at directory: URL, settings: DictateAccuracySettings) async throws
    func prewarm() async throws
    func transcribe(audioURL: URL) async throws -> String
    func transcribeDetailed(audioURL: URL, options: TranscriptionRequestOptions) async throws -> TranscriptionPassResult
    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async throws -> TranscriptionPassResult
    func makeStreamingDraftSession(options: TranscriptionRequestOptions) async throws -> (any StreamingDraftSession)?
}

extension TinyASRRecognizing {
    func isLoaded(for settings: DictateAccuracySettings) async -> Bool { false }
    func prewarm() async throws {}

    func loadModels(at directory: URL, settings: DictateAccuracySettings) async throws {
        try await loadModels(at: directory)
    }

    func transcribeDetailed(audioURL: URL, options: TranscriptionRequestOptions) async throws -> TranscriptionPassResult {
        let output = try await transcribe(audioURL: audioURL)
        return TranscriptionPassResult(text: output, metadata: .empty)
    }

    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async throws -> TranscriptionPassResult {
        throw TinyASRError.notLoaded
    }

    func makeStreamingDraftSession(options: TranscriptionRequestOptions) async throws -> (any StreamingDraftSession)? {
        nil
    }
}

private actor NativeTinyASRRecognizer: TinyASRRecognizing {
    private struct ModelConfigKey: Equatable {
        let directory: URL
        let threads: UInt32
        let enableParagraphFormatting: Bool
    }

    private var models: TinyASRLoadedModels?
    private var activeKey: ModelConfigKey?
    private var loading: (key: ModelConfigKey, task: Task<TinyASRLoadedModels, Error>)?
    private var prewarmTask: Task<Void, Error>?

    func isLoaded(for settings: DictateAccuracySettings) -> Bool {
        guard let activeKey, models != nil else { return false }
        return activeKey.threads == settings.threadCount.resolvedThreads
            && activeKey.enableParagraphFormatting == settings.enableParagraphFormatting
    }

    func loadModels(at directory: URL) async throws {
        try await loadModels(at: directory, settings: .default)
    }

    func loadModels(at directory: URL, settings: DictateAccuracySettings) async throws {
        let key = ModelConfigKey(
            directory: directory.standardizedFileURL,
            threads: settings.threadCount.resolvedThreads,
            enableParagraphFormatting: settings.enableParagraphFormatting
        )
        if models != nil, activeKey == key { return }

        if let pending = loading {
            let loaded = try await pending.task.value
            models = loaded
            activeKey = pending.key
            loading = nil
            prewarmTask = nil
            if pending.key == key { return }
        }

        let asrPath = key.directory.appendingPathComponent(TinyASRModelContract.asrFileName)
        let vadPath = key.directory.appendingPathComponent(TinyASRModelContract.vadFileName)
        let lidPath = key.directory.appendingPathComponent(TinyASRModelContract.lidFileName)
        let paraPath = key.enableParagraphFormatting
            ? key.directory.appendingPathComponent(TinyASRModelContract.paraFileName)
            : nil
        let threads = key.threads

        let task = Task.detached(priority: .userInitiated) {
            try TinyASRLoadedModels(
                asrPath: asrPath,
                vadPath: vadPath,
                lidPath: lidPath,
                paraPath: paraPath,
                threads: threads
            )
        }
        loading = (key, task)
        do {
            let loaded = try await task.value
            models = loaded
            activeKey = key
            loading = nil
            prewarmTask = nil
        } catch {
            loading = nil
            throw error
        }
    }

    func prewarm() async throws {
        if let prewarmTask {
            try await prewarmTask.value
            return
        }
        guard let loaded = models else { throw TinyASRError.notLoaded }
        let defaultLang = loaded.supportedLanguages.first ?? "en"
        let task = Task.detached(priority: .userInitiated) {
            _ = try loaded.transcribeFile(
                samples: [Float](repeating: 0, count: 4_800),
                language: defaultLang,
                beam: 1
            )
        }
        prewarmTask = task
        do {
            try await task.value
        } catch {
            prewarmTask = nil
            throw error
        }
    }

    func transcribe(audioURL: URL) async throws -> String {
        try await transcribeDetailed(audioURL: audioURL, options: .default).text
    }

    func makeStreamingDraftSession(options: TranscriptionRequestOptions) async throws -> (any StreamingDraftSession)? {
        guard let loaded = models else { throw TinyASRError.notLoaded }
        let contextPhrases = options.settings.enableContextBiasing
            ? CustomWordContextBuilder.phrases(from: options.customWords)
            : []
        return try TinyASRStreamingDraftSession(
            models: loaded,
            languageHint: options.settings.languageHint,
            beam: options.settings.decodingBeam.beamWidth,
            contextPhrases: contextPhrases
        )
    }

    func transcribeDetailed(
        audioURL: URL,
        options: TranscriptionRequestOptions
    ) async throws -> TranscriptionPassResult {
        if let direct = DirectPCM16WAVReader.readAll(from: audioURL) {
            return try await transcribeDetailed(
                samples: direct.samples,
                sampleRate: direct.sampleRate,
                options: options
            )
        }
        let samples = try Mono16kAudioResampler.loadMono16k(from: audioURL)
        return try await transcribeDetailed(samples: samples, sampleRate: 16_000, options: options)
    }

    func transcribeDetailed(
        samples inputSamples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions
    ) async throws -> TranscriptionPassResult {
        guard let loaded = models else { throw TinyASRError.notLoaded }
        guard !inputSamples.isEmpty else {
            return TranscriptionPassResult(text: "", metadata: .empty)
        }

        let normalized: [Float] = if sampleRate == Mono16kAudioResampler.targetSampleRate {
            inputSamples
        } else {
            try Mono16kAudioResampler.resample(inputSamples, from: sampleRate)
        }
        guard !normalized.isEmpty else {
            return TranscriptionPassResult(text: "", metadata: .empty)
        }

        let contextPhrases = options.settings.enableContextBiasing
            ? CustomWordContextBuilder.phrases(from: options.customWords)
            : []
        let beam = options.settings.decodingBeam.beamWidth
        let languageHint = options.settings.languageHint

        let result = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let language: String = if let explicit = languageHint.tinyasrCode {
                explicit
            } else if let detected = loaded.detectLanguage(samples: normalized) {
                detected.language
            } else {
                loaded.supportedLanguages.first ?? "en"
            }
            try Task.checkCancellation()
            return try loaded.transcribeFile(
                samples: normalized,
                language: language,
                beam: beam,
                contextPhrases: contextPhrases
            )
        }.value

        let timings: [TranscriptTokenTiming] = result.words.enumerated().compactMap { index, word in
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let token = word.join ? trimmed : " " + trimmed
            return TranscriptTokenTiming(
                token: token,
                tokenId: index,
                startTime: word.start,
                endTime: word.end,
                confidence: 1.0
            )
        }

        let metadata = TranscriptionMetadata(
            confidence: nil,
            tokenTimings: timings,
            appliedVocabularyTerms: contextPhrases,
            processingTime: result.processingTime,
            usedSecondPass: false
        )
        return TranscriptionPassResult(text: result.text, metadata: metadata)
    }
}

private final class TranscriptionWorkRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellations: [UUID: @Sendable () -> Void] = [:]

    func register(_ cancel: @escaping @Sendable () -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock { cancellations[identifier] = cancel }
        return identifier
    }

    func remove(_ identifier: UUID) {
        lock.withLock { _ = cancellations.removeValue(forKey: identifier) }
    }

    func cancelAll() {
        let pending = lock.withLock { Array(cancellations.values) }
        pending.forEach { $0() }
    }
}
