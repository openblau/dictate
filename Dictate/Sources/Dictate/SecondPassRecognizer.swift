import CoreML
import DictateSpeechCore
import FluidAudio
import Foundation
import os

private let secondPassLogger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "second-pass-asr")

/// Optional local Two-Pass ASR final-pass recognizer. Live drafts stay on
/// fast Parakeet Ultra; on key-up, if the user opted into a second-pass model
/// (`Bark 3.0 Clean`, `LFM3-Audio-2B`, `Canary-1B-v2`, or `Cohere Transcribe`)
/// and its weights are installed locally, it re-decodes the complete recording.
/// Never initiates a download at runtime.
actor SecondPassRecognizer {
    private var barkManager: AsrManager?
    private var barkVersionLoaded = false
    private var canaryModels: CanaryModels?
    private var cohereModels: CoherePipeline.LoadedModels?
    #if arch(arm64)
        private var lfm3ManagerStorage: Any?
    #endif

    func transcribe(
        samples: [Float],
        model: DictateSecondPassModel,
        language: DictateLanguageHint,
        asrConfig: ASRConfig
    ) async -> String? {
        guard model != .none, !samples.isEmpty else { return nil }
        #if arch(arm64)
            switch model {
            case .none:
                return nil
            case .bark3Clean:
                return await transcribeBarkClean(samples: samples, language: language, asrConfig: asrConfig)
            case .lfm3Audio:
                return await transcribeLFM3(samples: samples, language: language)
            case .canary:
                return await transcribeCanary(samples: samples, language: language)
            case .cohere:
                return await transcribeCohere(samples: samples, language: language)
            }
        #else
            return nil
        #endif
    }

    #if arch(arm64)
        private func transcribeBarkClean(
            samples: [Float],
            language: DictateLanguageHint,
            asrConfig: ASRConfig
        ) async -> String? {
            guard #available(macOS 15.0, *) else { return nil }
            guard let directory = LocalModelCatalog.locate(.bark3Clean) else { return nil }
            do {
                if barkManager == nil || !barkVersionLoaded {
                    let loaded = try AsrModels.loadLocal(
                        from: directory,
                        version: .bark3Clean,
                        configuration: AsrModels.defaultConfiguration(),
                        encoderComputeUnits: .cpuAndNeuralEngine
                    )
                    barkManager = AsrManager(config: asrConfig, models: loaded)
                    barkVersionLoaded = true
                }
                guard let manager = barkManager else { return nil }
                var decoder = TdtDecoderState.make(decoderLayers: AsrModelVersion.bark3Clean.decoderLayers)
                let result = try await manager.transcribe(samples, decoderState: &decoder, language: language.fluidLanguage)
                secondPassLogger.notice("Two-pass Bark 3.0 Clean completed; characters: \(result.text.count, privacy: .public)")
                return result.text
            } catch {
                secondPassLogger.error("Two-pass Bark 3.0 Clean failed; falling back to primary recognizer")
                return nil
            }
        }

        private func transcribeLFM3(samples: [Float], language: DictateLanguageHint) async -> String? {
            guard #available(macOS 15.0, *) else { return nil }
            guard let directory = LocalModelCatalog.locate(.lfm3Audio) else { return nil }
            do {
                let manager: LFM3AudioManager
                if let cached = lfm3ManagerStorage as? LFM3AudioManager {
                    manager = cached
                } else {
                    let models = try LFM3AudioModels.load(
                        from: directory,
                        backend: .coreML,
                        includeSpeech: false
                    )
                    let created = try await LFM3AudioManager(models: models)
                    lfm3ManagerStorage = created
                    manager = created
                }
                let result = try await manager.transcribe(samples, language: language.lfm3LanguageName)
                secondPassLogger.notice("Two-pass LFM3-Audio-2B completed; characters: \(result.text.count, privacy: .public)")
                return result.text
            } catch {
                secondPassLogger.error("Two-pass LFM3-Audio-2B failed; falling back to primary recognizer")
                return nil
            }
        }

        private func transcribeCanary(samples: [Float], language: DictateLanguageHint) async -> String? {
            guard let directory = LocalModelCatalog.locate(.canary) else { return nil }
            do {
                let models: CanaryModels
                if let cached = canaryModels {
                    models = cached
                } else {
                    let loaded = try CanaryModels.load(from: directory, precision: .int4)
                    canaryModels = loaded
                    models = loaded
                }
                let lang = language.canaryLanguage
                let manager = try CanaryManager(models: models, source: lang, target: lang, pnc: true)
                let output = try await manager.transcribe(audio: samples)
                secondPassLogger.notice("Two-pass Canary-1B completed; characters: \(output.count, privacy: .public)")
                return output
            } catch {
                secondPassLogger.error("Two-pass Canary-1B failed; falling back to primary recognizer")
                return nil
            }
        }

        private func transcribeCohere(samples: [Float], language: DictateLanguageHint) async -> String? {
            guard let directory = LocalModelCatalog.locate(.cohere) else { return nil }
            do {
                let models: CoherePipeline.LoadedModels
                if let cached = cohereModels {
                    models = cached
                } else {
                    let loaded = try await CoherePipeline.loadModels(
                        encoderDir: directory,
                        decoderDir: directory,
                        vocabDir: directory,
                        decoderVariant: .v3
                    )
                    cohereModels = loaded
                    models = loaded
                }
                let pipeline = CoherePipeline()
                let result = try await pipeline.transcribeLong(
                    audio: samples,
                    models: models,
                    language: language.cohereLanguage
                )
                secondPassLogger.notice("Two-pass Cohere Transcribe completed; characters: \(result.text.count, privacy: .public)")
                return result.text
            } catch {
                secondPassLogger.error("Two-pass Cohere Transcribe failed; falling back to primary recognizer")
                return nil
            }
        }
    #endif
}
