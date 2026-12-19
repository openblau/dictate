import Accelerate
import CoreML
import DictateSpeechCore
import FluidAudio
import Foundation

protocol DirectPCMTranscribing: Sendable {
    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache?
    ) async -> DetailedTranscriptionOutcome
}

/// Weights and the batch manager remain resident. Independent batch passes and
/// streaming sessions own their decoder state.
final class ParakeetTranscriber: SpeechTranscribing, DirectPCMTranscribing, StreamingDraftTranscribing, TranscriptionPreflighting, Sendable {
    private let resolver: any ParakeetModelResolving
    private let audioValidator: any AudioValidating
    private let recognizer: any ParakeetRecognizing
    private let work = TranscriptionWorkRegistry()

    init(
        resolver: any ParakeetModelResolving = DictateDependencyResolver(),
        audioValidator: any AudioValidating = RecordedAudioValidator(),
        recognizer: any ParakeetRecognizing = FluidAudioParakeetRecognizer()
    ) {
        self.resolver = resolver
        self.audioValidator = audioValidator
        self.recognizer = recognizer
    }

    /// Call once at app startup, before any SDK logger or loader is constructed.
    static func configureRuntime() {
        ModelHub.offlineMode = true
        AppLogger.minimumLevel = .fault
        AppLogger.mirrorsToConsole = false
    }

    func preflightDependencies() async -> DictateDependencyPreflightResult {
        do {
            let preflight = try await prepareBackend(encoderComputeUnit: .neuralEngine)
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
        let task = Task(priority: .userInitiated) { await self.performTranscription(audioURL: audioURL, options: options) }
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
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache? = nil
    ) async -> DetailedTranscriptionOutcome {
        let task = Task(priority: .userInitiated) {
            await self.performTranscription(
                samples: samples,
                sampleRate: sampleRate,
                options: options,
                chunkCache: chunkCache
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
            let computeUnit = options.settings.encoderComputeUnit
            if await !recognizer.isLoaded(for: computeUnit) {
                _ = try await prepareBackend(encoderComputeUnit: computeUnit)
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
            let computeUnit = options.settings.encoderComputeUnit
            if await !(recognizer.isLoaded(for: computeUnit)) {
                _ = try await prepareBackend(encoderComputeUnit: computeUnit)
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
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache?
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
            let computeUnit = options.settings.encoderComputeUnit
            if await !(recognizer.isLoaded(for: computeUnit)) {
                _ = try await prepareBackend(encoderComputeUnit: computeUnit)
            }
            try Task.checkCancellation()
            let result = try await recognizer.transcribeDetailed(
                samples: samples,
                sampleRate: sampleRate,
                options: options,
                chunkCache: chunkCache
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

    private func prepareBackend(encoderComputeUnit: DictateEncoderComputeUnit) async throws -> DictateDependencyPreflight {
        try await recognizer.validateHardware()
        let preflight: DictateDependencyPreflight
        switch resolver.preflight() {
        case let .failure(failure): throw failure
        case let .ready(value): preflight = value
        }
        do {
            try await recognizer.loadModels(at: preflight.model.url, encoderComputeUnit: encoderComputeUnit)
            return preflight
        } catch let failure as DictateDependencyPreflightFailure {
            throw failure
        } catch {
            throw DictateDependencyPreflightFailure.modelLoadFailed(TranscriptionDiagnostic(error: error))
        }
    }
}

protocol ParakeetRecognizing: Sendable {
    func validateHardware() async throws
    func isLoaded(for encoderComputeUnit: DictateEncoderComputeUnit) async -> Bool
    func loadModels(at directory: URL) async throws
    func loadModels(at directory: URL, encoderComputeUnit: DictateEncoderComputeUnit) async throws
    func prewarm() async throws
    func transcribe(audioURL: URL) async throws -> String
    func transcribeDetailed(audioURL: URL, options: TranscriptionRequestOptions) async throws -> TranscriptionPassResult
    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache?
    ) async throws -> TranscriptionPassResult
    func makeStreamingDraftSession(options: TranscriptionRequestOptions) async throws -> (any StreamingDraftSession)?
}

extension ParakeetRecognizing {
    func validateHardware() async throws {}
    func isLoaded(for encoderComputeUnit: DictateEncoderComputeUnit) async -> Bool { false }
    func prewarm() async throws {}

    func loadModels(at directory: URL, encoderComputeUnit: DictateEncoderComputeUnit) async throws {
        try await loadModels(at: directory)
    }

    func transcribeDetailed(audioURL: URL, options: TranscriptionRequestOptions) async throws -> TranscriptionPassResult {
        let output = try await transcribe(audioURL: audioURL)
        return TranscriptionPassResult(text: output, metadata: .empty)
    }

    func transcribeDetailed(
        samples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache?
    ) async throws -> TranscriptionPassResult {
        throw ASRError.notInitialized
    }

    func makeStreamingDraftSession(options: TranscriptionRequestOptions) async throws -> (any StreamingDraftSession)? {
        nil
    }
}

private actor FluidAudioParakeetRecognizer: ParakeetRecognizing {
    private struct ActiveASRConfigKey: Equatable {
        let melChunkContext: Bool?
        let dualDecodeArbitration: Bool
        let seamGapRepair: Bool
    }

    private var models: AsrModels?
    private var nativeTdt: NativeAccelerateTdtDecoder?
    private var modelURL: URL?
    private var loadedComputeUnit: DictateEncoderComputeUnit = .neuralEngine
    private var manager: AsrManager?
    private var activeConfigKey: ActiveASRConfigKey?
    private var loading: (url: URL, computeUnit: DictateEncoderComputeUnit, task: Task<(AsrModels, NativeAccelerateTdtDecoder?), Error>)?
    private var prewarmTask: Task<Void, Error>?

    private let audioConverter = AudioConverter()
    private let frontEnd = SpeechAudioFrontEnd()
    private let contextBiasing = ContextBiasingService()
    private let secondPass = SecondPassRecognizer()

    func validateHardware() async throws {
        // Core ML prediction crashes under Rosetta for these assets. Keep the
        // universal executable launchable, but require native Apple Silicon ASR.
        #if arch(x86_64)
            throw DictateDependencyPreflightFailure.unsupportedHardware
        #endif
    }

    func isLoaded(for encoderComputeUnit: DictateEncoderComputeUnit) -> Bool {
        models != nil && loadedComputeUnit == encoderComputeUnit
    }

    func loadModels(at directory: URL) async throws {
        try await loadModels(at: directory, encoderComputeUnit: .neuralEngine)
    }

    func loadModels(at directory: URL, encoderComputeUnit: DictateEncoderComputeUnit) async throws {
        try await validateHardware()
        #if arch(arm64)
            if models != nil, modelURL == directory, loadedComputeUnit == encoderComputeUnit { return }
            if let pending = loading {
                let (loaded, native) = try await pending.task.value
                install(loaded, nativeTdt: native, at: pending.url, computeUnit: pending.computeUnit)
                loading = nil
                if pending.url == directory, pending.computeUnit == encoderComputeUnit { return }
            }
            let mlComputeUnits: MLComputeUnits = encoderComputeUnit == .gpu ? .cpuAndGPU : .cpuAndNeuralEngine
            let task = Task.detached(priority: .userInitiated) {
                let configuration = AsrModels.defaultConfiguration()
                let loaded = try AsrModels.loadLocal(
                    from: directory,
                    version: .ultra,
                    configuration: configuration,
                    encoderComputeUnits: mlComputeUnits
                )
                let native = NativeAccelerateTdtDecoder(modelDirectory: directory, vocabulary: loaded.vocabulary)
                return (loaded, native)
            }
            loading = (directory, encoderComputeUnit, task)
            do {
                let (loaded, native) = try await task.value
                install(loaded, nativeTdt: native, at: directory, computeUnit: encoderComputeUnit)
                loading = nil
            } catch {
                loading = nil
                throw error
            }
        #endif
    }

    func prewarm() async throws {
        if let prewarmTask {
            try await prewarmTask.value
            return
        }
        guard let manager, let models else { throw ASRError.notInitialized }
        let task = Task {
            var decoder = TdtDecoderState.make(decoderLayers: models.version.decoderLayers)
            _ = try await manager.transcribe(
                [Float](repeating: 0, count: 4_800),
                decoderState: &decoder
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
        guard let models else { throw ASRError.notInitialized }
        let language = options.settings.languageHint.fluidLanguage
        let decoder: any SlidingWindowChunkDecoding
        if let nativeTdt, language == nil {
            decoder = NativeSlidingWindowChunkDecoder(decoder: nativeTdt, models: models)
        } else {
            let asrConfig = makeASRConfig(for: options.settings)
            let activeManager = ensureManager(for: options.settings, asrConfig: asrConfig, models: models)
            decoder = AsrManagerSlidingWindowChunkDecoder(
                manager: activeManager,
                models: models,
                language: language
            )
        }
        return HybridSlidingWindowDraftSession(decoder: decoder)
    }

    func transcribeDetailed(
        audioURL: URL,
        options: TranscriptionRequestOptions
    ) async throws -> TranscriptionPassResult {
        if let direct = DirectPCM16WAVReader.readAll(from: audioURL) {
            return try await transcribeDetailed(
                samples: direct.samples,
                sampleRate: direct.sampleRate,
                options: options,
                chunkCache: nil
            )
        }
        let rawSamples = try audioConverter.resampleAudioFile(audioURL)
        return try await transcribeDetailed(samples: rawSamples, sampleRate: 16_000, options: options, chunkCache: nil)
    }

    func transcribeDetailed(
        samples inputSamples: [Float],
        sampleRate: Double,
        options: TranscriptionRequestOptions,
        chunkCache: SessionChunkCache?
    ) async throws -> TranscriptionPassResult {
        guard let models else { throw ASRError.notInitialized }
        let settings = options.settings
        let asrConfig = makeASRConfig(for: settings)

        let rawSamples: [Float] = if sampleRate == Double(asrConfig.sampleRate) {
            inputSamples
        } else {
            try audioConverter.resample(inputSamples, from: sampleRate)
        }
        let samples: [Float]
        let offset: TimeInterval
        if options.isFinalPass {
            let prepared = await frontEnd.prepareAudio(
                samples: rawSamples,
                sampleRate: asrConfig.sampleRate,
                settings: settings,
                isFinalPass: true
            )
            samples = prepared.samples
            offset = prepared.leadingTrimSeconds
        } else {
            samples = rawSamples
            offset = 0
        }
        guard !samples.isEmpty else {
            return TranscriptionPassResult(text: "", metadata: .empty)
        }

        // Fast native Accelerate TDT decode path:
        // - Always used for single-window (<= 15 s) audio when no language filter is active.
        // - Used for live draft passes (> 15 s) with session-scoped memoization of
        //   immutable completed 15 s windows.
        // - Multi-chunk final passes (> 15 s, isFinalPass == true) continue using FluidAudio's
        //   ChunkProcessor for bit-exact seamGapRepair / dualDecodeArbitration parity.
        let canUseNativeTdt = nativeTdt != nil
            && settings.languageHint.fluidLanguage == nil
            && (!options.isFinalPass || samples.count <= ASRConstants.maxModelSamples)

        var outputText: String
        var usedSecondPass = false
        var appliedVocabTerms: [String] = []
        var baseConfidence: Float?
        var baseProcessingTime: TimeInterval?
        var rawTimings: [TokenTiming] = []
        var mappedTimings: [TranscriptTokenTiming]

        if canUseNativeTdt, let nativeTdt {
            let nativeResult = try await nativeTdt.transcribeSamples(
                samples,
                models: models,
                chunkCache: options.isFinalPass ? nil : chunkCache
            )
            // FluidAudio #909 parity: if Parakeet Ultra returns a whole-window blank
            // on >= 2 s of non-silent audio (RMS >= 0.003), fall back to AsrManager's
            // empty-decode recovery ladder (.encoderFull / .trimmedTail).
            if nativeResult.text.isEmpty, Self.shouldAttemptEmptyDecodeRecovery(samples: samples) {
                let recovered = try await decodeWithAsrManager(
                    samples: samples,
                    offset: offset,
                    settings: settings,
                    asrConfig: asrConfig,
                    models: models
                )
                outputText = recovered.text
                baseConfidence = recovered.confidence
                baseProcessingTime = recovered.processingTime
                rawTimings = recovered.rawTimings
                mappedTimings = recovered.mappedTimings
            } else {
                outputText = nativeResult.text
                baseConfidence = nativeResult.metadata.confidence
                baseProcessingTime = nativeResult.metadata.processingTime
                mappedTimings = nativeResult.metadata.tokenTimings.map { timing in
                    TranscriptTokenTiming(
                        token: timing.token,
                        tokenId: timing.tokenId,
                        startTime: timing.startTime + offset,
                        endTime: timing.endTime + offset,
                        confidence: timing.confidence
                    )
                }
                if options.isFinalPass, settings.enableContextBiasing, !options.customWords.isEmpty {
                    rawTimings = nativeResult.metadata.tokenTimings.map { timing in
                        TokenTiming(
                            token: timing.token,
                            tokenId: timing.tokenId,
                            startTime: timing.startTime,
                            endTime: timing.endTime,
                            confidence: timing.confidence
                        )
                    }
                }
            }
        } else {
            let fallback = try await decodeWithAsrManager(
                samples: samples,
                offset: offset,
                settings: settings,
                asrConfig: asrConfig,
                models: models
            )
            outputText = fallback.text
            baseConfidence = fallback.confidence
            baseProcessingTime = fallback.processingTime
            rawTimings = fallback.rawTimings
            mappedTimings = fallback.mappedTimings
        }

        // Optional Two-Pass ASR on key-up when the user opted into a local second-pass model.
        if options.isFinalPass, settings.secondPassModel != .none {
            if let secondPassText = await secondPass.transcribe(
                samples: samples,
                model: settings.secondPassModel,
                language: settings.languageHint,
                asrConfig: asrConfig
            ) {
                outputText = secondPassText
                usedSecondPass = true
            }
        }

        // Acoustic CTC context-biasing (runs before exact regex overrides and ITN).
        if options.isFinalPass,
           settings.enableContextBiasing,
           !usedSecondPass,
           !options.customWords.isEmpty {
            let biased = await contextBiasing.rescore(
                recognizedText: outputText,
                tokenTimings: rawTimings,
                audioSamples: samples,
                customWords: options.customWords,
                itnEnabled: settings.enableITN
            )
            outputText = biased.text
            appliedVocabTerms = biased.appliedTerms
        }

        // Optional identifier-safe WFST Inverse Text Normalization (off by default).
        // Apply exact custom-word overrides first so user spellings (e.g. C++,
        // Bloxwap) are protected from ITN rewriting.
        if options.isFinalPass, settings.enableITN {
            if !options.customWords.isEmpty {
                outputText = CustomWordReplacer(words: options.customWords).apply(to: outputText)
            }
            outputText = IdentifierSafeITN.normalize(outputText)
        }

        let metadata = TranscriptionMetadata(
            confidence: baseConfidence,
            tokenTimings: mappedTimings,
            appliedVocabularyTerms: appliedVocabTerms,
            processingTime: baseProcessingTime,
            usedSecondPass: usedSecondPass
        )
        return TranscriptionPassResult(text: outputText, metadata: metadata)
    }

    private func makeASRConfig(for settings: DictateAccuracySettings) -> ASRConfig {
        ASRConfig(
            melChunkContext: settings.melChunkContext.asrConfigOverride,
            dualDecodeArbitration: settings.dualDecodeArbitration,
            seamGapRepair: settings.seamGapRepair
        )
    }

    private func ensureManager(
        for settings: DictateAccuracySettings,
        asrConfig: ASRConfig,
        models: AsrModels
    ) -> AsrManager {
        let key = ActiveASRConfigKey(
            melChunkContext: settings.melChunkContext.asrConfigOverride,
            dualDecodeArbitration: settings.dualDecodeArbitration,
            seamGapRepair: settings.seamGapRepair
        )
        if let manager, activeConfigKey == key {
            return manager
        }
        let rebuilt = AsrManager(config: asrConfig, models: models)
        manager = rebuilt
        activeConfigKey = key
        return rebuilt
    }

    private func install(
        _ loaded: AsrModels,
        nativeTdt: NativeAccelerateTdtDecoder?,
        at directory: URL,
        computeUnit: DictateEncoderComputeUnit
    ) {
        models = loaded
        self.nativeTdt = nativeTdt
        modelURL = directory
        loadedComputeUnit = computeUnit
        let defaultSettings = DictateAccuracySettings.default
        let config = makeASRConfig(for: defaultSettings)
        manager = AsrManager(config: config, models: loaded)
        activeConfigKey = ActiveASRConfigKey(
            melChunkContext: defaultSettings.melChunkContext.asrConfigOverride,
            dualDecodeArbitration: defaultSettings.dualDecodeArbitration,
            seamGapRepair: defaultSettings.seamGapRepair
        )
        prewarmTask = nil
    }

    private struct BaseDecodeResult {
        let text: String
        let confidence: Float?
        let processingTime: TimeInterval?
        let rawTimings: [TokenTiming]
        let mappedTimings: [TranscriptTokenTiming]
    }

    private func decodeWithAsrManager(
        samples: [Float],
        offset: TimeInterval,
        settings: DictateAccuracySettings,
        asrConfig: ASRConfig,
        models: AsrModels
    ) async throws -> BaseDecodeResult {
        let activeManager = ensureManager(for: settings, asrConfig: asrConfig, models: models)
        var decoder = TdtDecoderState.make(decoderLayers: models.version.decoderLayers)
        let asrResult = try await activeManager.transcribe(
            samples,
            decoderState: &decoder,
            language: settings.languageHint.fluidLanguage
        )
        let rawTimings = asrResult.tokenTimings ?? []
        let mappedTimings = rawTimings.map { timing in
            TranscriptTokenTiming(
                token: timing.token,
                tokenId: timing.tokenId,
                startTime: timing.startTime + offset,
                endTime: timing.endTime + offset,
                confidence: timing.confidence
            )
        }
        return BaseDecodeResult(
            text: asrResult.text,
            confidence: asrResult.confidence,
            processingTime: asrResult.processingTime,
            rawTimings: rawTimings,
            mappedTimings: mappedTimings
        )
    }

    /// Mirrors FluidAudio's `#909` empty-decode energy gate (`>= 2 s`, RMS `>= 0.003`).
    private static func shouldAttemptEmptyDecodeRecovery(samples: [Float]) -> Bool {
        guard samples.count >= 2 * ASRConstants.sampleRate else { return false }
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(samples.count))
        }
        return rms >= 0.003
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
