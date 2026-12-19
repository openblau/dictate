@preconcurrency import AVFoundation
import CoreML
import DictateSpeechCore
import FluidAudio
import Foundation

actor BenchmarkRunner {
    private let ultraDirectory: URL?
    private let allowDownload: Bool
    private let converter = AudioConverter()

    init(ultraDirectory: URL?, allowDownload: Bool) {
        self.ultraDirectory = ultraDirectory
        self.allowDownload = allowDownload
    }

    func evaluate(
        config: BenchmarkRunConfig,
        samples: [BenchmarkSample],
        globalKeywords: [String]
    ) async -> BenchmarkRunSummary? {
        #if arch(x86_64)
            fputs("Skipping \(config.label): Core ML ASR inference requires Apple Silicon (arm64).\n", stderr)
            return nil
        #else
            do {
                let primaryExecutor = try await loadExecutor(for: config.model, config: config)
                let secondExecutor: (@Sendable ([Float], Double) async throws -> (text: String, timings: [TokenTiming]))? = if let second = config.secondPass {
                    try await loadExecutor(for: second, config: config)
                } else {
                    nil
                }

                let vadManager = config.enableVAD ? await loadLocalVAD() : nil
                let vqeManager = config.vqeDryMix != nil ? loadLocalVQE() : nil
                let ctcModels = (config.enableContextBiasing || config.arpaLMPath != nil) ? await loadLocalCTC() : nil
                let arpaLM: ARPALanguageModel? = try config.arpaLMPath.map { try ARPALanguageModel.load(from: URL(fileURLWithPath: $0)) }

                var results: [(metrics: UtteranceMetrics, audioSeconds: Double, processingSeconds: Double)] = []
                for sample in samples {
                    let url = URL(fileURLWithPath: sample.audio)
                    let rawSamples = try converter.resampleAudioFile(url)
                    let audioDuration = Double(rawSamples.count) / 16_000.0
                    var working = rawSamples

                    let startTime = CFAbsoluteTimeGetCurrent()

                    if config.enableVAD {
                        working = await trimAudio(working, vad: vadManager)
                    }

                    if let dryMix = config.vqeDryMix, let vqe = vqeManager {
                        let snr = AudioFrontEndMath.estimateSNR(samples: working)
                        if !config.vqeAdaptive || snr < 20.0 {
                            let enhanced = try await vqe.process(mic: working)
                            working = AudioFrontEndMath.applyObservationAdding(original: working, enhanced: enhanced, dryMix: dryMix)
                        }
                    }

                    var hypothesis: String
                    var tokenTimings: [TokenTiming] = []

                    if let arpaLM, let ctcModels {
                        // Shallow fusion CTC beam search with ARPA language model.
                        let spotter = CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count)
                        let spot = try await spotter.spotKeywordsWithLogProbs(
                            audioSamples: working,
                            customVocabulary: CustomVocabularyContext(terms: []),
                            minScore: nil
                        )
                        hypothesis = ctcBeamSearch(
                            logProbs: spot.logProbs,
                            vocabulary: ctcModels.vocabulary,
                            lm: arpaLM,
                            blankId: ctcModels.vocabulary.count
                        )
                    } else if let secondExecutor {
                        // Two-pass: measure full second-pass decode after warm first pass.
                        _ = try await primaryExecutor(working, audioDuration)
                        let secondResult = try await secondExecutor(working, audioDuration)
                        hypothesis = secondResult.text
                        tokenTimings = secondResult.timings
                    } else {
                        let primaryResult = try await primaryExecutor(working, audioDuration)
                        hypothesis = primaryResult.text
                        tokenTimings = primaryResult.timings
                    }

                    let keywords = Array(Set((sample.keywords ?? []) + globalKeywords))
                    if config.enableContextBiasing,
                       let ctcModels,
                       !keywords.isEmpty,
                       !tokenTimings.isEmpty {
                        let terms = keywords.map { CustomVocabularyTerm(text: $0) }
                        let session = try await VocabularyBoostingSession(
                            vocabulary: CustomVocabularyContext(terms: terms),
                            ctcModels: ctcModels,
                            config: config.enableITN ? VocabularyBoostingSession.itnDefaultConfig : .default,
                            thresholds: VocabularyBoostingSession.Thresholds(cbw: 0.0, minSimilarity: 0.70)
                        )
                        if session.hasCTCRescoringCandidates(text: hypothesis, tokenTimings: tokenTimings),
                           let rescored = await session.rescore(text: hypothesis, tokenTimings: tokenTimings, audioSamples: working),
                           rescored.wasModified {
                            hypothesis = rescored.text
                        }
                    }

                    if config.enableITN {
                        hypothesis = IdentifierSafeITN.normalize(hypothesis)
                    }

                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    let utteranceMetrics = WERMetrics.evaluate(
                        reference: sample.reference,
                        hypothesis: hypothesis,
                        keywords: keywords
                    )
                    results.append((utteranceMetrics, audioDuration, elapsed))
                }

                let corpus = WERMetrics.aggregate(utterances: results)
                let architecture = config.secondPass.map { "\(config.model.architectureFamily)+\($0.architectureFamily)" }
                    ?? config.model.architectureFamily
                return BenchmarkRunSummary(
                    label: config.label,
                    model: config.model.rawValue,
                    architecture: architecture,
                    corpusWER: corpus.corpusWER,
                    meanWER: corpus.meanWER,
                    corpusCER: corpus.corpusCER,
                    substitutions: corpus.wordAlignment.substitutions,
                    deletions: corpus.wordAlignment.deletions,
                    insertions: corpus.wordAlignment.insertions,
                    referenceWords: corpus.wordAlignment.referenceCount,
                    keywordPrecision: corpus.keywordScore.precision,
                    keywordRecall: corpus.keywordScore.recall,
                    keywordF1: corpus.keywordScore.f1Score,
                    rtfx: corpus.rtfx,
                    totalAudioSeconds: corpus.totalAudioSeconds,
                    totalProcessingSeconds: corpus.totalProcessingSeconds,
                    notes: nil
                )
            } catch {
                fputs("Skipping \(config.label): \(error.localizedDescription)\n", stderr)
                return nil
            }
        #endif
    }

    #if arch(arm64)
        private func loadExecutor(
            for model: BenchmarkModelID,
            config: BenchmarkRunConfig
        ) async throws -> @Sendable ([Float], Double) async throws -> (text: String, timings: [TokenTiming]) {
            if let version = model.asrModelVersion {
                let models = try await loadTDTModels(version: version, encoderComputeUnits: config.encoderComputeUnits)
                let asrConfig = ASRConfig(
                    melChunkContext: config.melChunkContext,
                    dualDecodeArbitration: config.dualDecodeArbitration,
                    seamGapRepair: config.seamGapRepair
                )
                let manager = AsrManager(config: asrConfig, models: models)
                // Warm up once before timing so ANE/GPU dispatch isn't skewed by first call.
                var warmDecoder = TdtDecoderState.make(decoderLayers: models.version.decoderLayers)
                _ = try await manager.transcribe([Float](repeating: 0, count: 4_800), decoderState: &warmDecoder)
                let layers = models.version.decoderLayers
                let language = config.language
                return { samples, _ in
                    var decoder = TdtDecoderState.make(decoderLayers: layers)
                    let result = try await manager.transcribe(samples, decoderState: &decoder, language: language)
                    return (result.text, result.tokenTimings ?? [])
                }
            }

            switch model {
            case .canary:
                let directory: URL
                if let local = LocalModelCatalog.locate(.canary) {
                    directory = local
                } else if allowDownload {
                    directory = try await CanaryModels.download(precision: .int4)
                } else {
                    throw NSError(domain: "DictateBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Canary not installed locally (pass --download)"])
                }
                let models = try CanaryModels.load(from: directory, precision: .int4)
                let manager = try CanaryManager(models: models, source: .english, target: .english, pnc: true)
                return { samples, _ in
                    let text = try await manager.transcribe(audio: samples)
                    return (text, [])
                }

            case .cohere:
                let directory: URL
                if let local = LocalModelCatalog.locate(.cohere) {
                    directory = local
                } else if allowDownload {
                    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                        .appendingPathComponent("FluidAudio/Models", isDirectory: true)
                    try await ModelHub.download(.cohereTranscribeCoreml, to: base)
                    guard let downloaded = LocalModelCatalog.locate(.cohere) else {
                        throw NSError(domain: "DictateBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cohere download incomplete"])
                    }
                    directory = downloaded
                } else {
                    throw NSError(domain: "DictateBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cohere not installed locally (pass --download)"])
                }
                let models = try await CoherePipeline.loadModels(
                    encoderDir: directory,
                    decoderDir: directory,
                    vocabDir: directory,
                    decoderVariant: .v3
                )
                return { samples, _ in
                    let pipeline = CoherePipeline()
                    let result = try await pipeline.transcribeLong(audio: samples, models: models, language: .english)
                    return (result.text, [])
                }

            case .lfm3Audio:
                guard #available(macOS 15.0, *) else {
                    throw NSError(domain: "DictateBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "LFM3-Audio requires macOS 15+"])
                }
                let models: LFM3AudioModels
                if let local = LocalModelCatalog.locate(.lfm3Audio) {
                    models = try LFM3AudioModels.load(from: local, backend: .coreML, includeSpeech: false)
                } else if allowDownload {
                    models = try await LFM3AudioModels.downloadAndLoad(backend: .coreML, includeSpeech: false)
                } else {
                    throw NSError(domain: "DictateBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "LFM3-Audio not installed locally (pass --download)"])
                }
                let manager = try await LFM3AudioManager(models: models)
                return { samples, _ in
                    let result = try await manager.transcribe(samples, language: "English")
                    return (result.text, [])
                }

            case .nemotron:
                let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/fluidaudio/models", isDirectory: true)
                let modelDir = base.appendingPathComponent(NemotronChunkSize.ms2240.repo.folderName, isDirectory: true)
                if !FileManager.default.fileExists(atPath: modelDir.path) {
                    if allowDownload {
                        try await ModelHub.download(NemotronChunkSize.ms2240.repo, to: base)
                    } else {
                        throw NSError(
                            domain: "DictateBench",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "Nemotron not installed locally (pass --download)"]
                        )
                    }
                }
                let manager = StreamingNemotronAsrManager()
                try await manager.loadModels(from: modelDir)
                return { samples, _ in
                    await manager.reset()
                    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
                    let chunk = 35_840
                    var offset = 0
                    while offset < samples.count {
                        let end = min(offset + chunk, samples.count)
                        let sliceCount = end - offset
                        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sliceCount))!
                        buffer.frameLength = AVAudioFrameCount(sliceCount)
                        if let channel = buffer.floatChannelData?[0] {
                            for idx in 0..<sliceCount {
                                channel[idx] = samples[offset + idx]
                            }
                        }
                        _ = try await manager.process(audioBuffer: buffer)
                        offset = end
                    }
                    return try await manager.finishWithTokenTimings()
                }

            default:
                throw NSError(domain: "DictateBench", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported model \(model.rawValue)"])
            }
        }

        private func loadTDTModels(
            version: AsrModelVersion,
            encoderComputeUnits: MLComputeUnits
        ) async throws -> AsrModels {
            let config = AsrModels.defaultConfiguration()
            if version == .ultra, let ultraDirectory {
                return try AsrModels.loadLocal(
                    from: ultraDirectory,
                    version: .ultra,
                    configuration: config,
                    encoderComputeUnits: encoderComputeUnits
                )
            }
            if version == .bark3Clean, let barkDir = LocalModelCatalog.locate(.bark3Clean) {
                return try AsrModels.loadLocal(
                    from: barkDir,
                    version: .bark3Clean,
                    configuration: config,
                    encoderComputeUnits: encoderComputeUnits
                )
            }
            let cacheDir = AsrModels.defaultCacheDirectory(for: version)
            if AsrModels.modelsExist(at: cacheDir, version: version) {
                return try AsrModels.loadLocal(
                    from: cacheDir,
                    version: version,
                    configuration: config,
                    encoderComputeUnits: encoderComputeUnits
                )
            }
            guard allowDownload else {
                throw NSError(
                    domain: "DictateBench",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "\(version) not installed locally (pass --download)"]
                )
            }
            return try await AsrModels.downloadAndLoad(
                version: version,
                encoderComputeUnits: encoderComputeUnits
            )
        }
    #endif

    private func trimAudio(_ samples: [Float], vad: VadManager?) async -> [Float] {
        if let vad, let segments = try? await vad.segmentSpeech(samples),
           let first = segments.first, let last = segments.last {
            let start = max(0, min(first.startSample(sampleRate: 16_000), samples.count))
            let end = max(start, min(last.endSample(sampleRate: 16_000), samples.count))
            if end - start >= 3_200 {
                return Array(samples[start..<end])
            }
        }
        if let bounds = AudioFrontEndMath.adaptiveSpeechBounds(samples: samples, sampleRate: 16_000, paddingSeconds: 0.25),
           bounds.count >= 3_200 {
            return Array(samples[bounds])
        }
        return samples
    }

    private func loadLocalVAD() async -> VadManager? {
        guard let dir = LocalModelCatalog.locate(.sileroVAD) else { return nil }
        return try? await VadManager(modelDirectory: dir)
    }

    private func loadLocalVQE() -> LocalVqeManager? {
        guard let dir = LocalModelCatalog.locate(.localVQE) else { return nil }
        return try? LocalVqeManager(modelDirectory: dir)
    }

    private func loadLocalCTC() async -> CtcModels? {
        guard let dir = LocalModelCatalog.locate(.ctc110m) else { return nil }
        return try? await CtcModels.loadDirect(from: dir, variant: .ctc110m)
    }
}
