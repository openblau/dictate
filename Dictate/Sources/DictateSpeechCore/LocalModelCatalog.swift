import FluidAudio
import Foundation

/// Offline discovery of optional auxiliary Core ML models (Silero VAD,
/// CTC-110M context-biasing, LocalVQE enhancement, and second-pass models)
/// without ever initiating a network download at app runtime.
public enum LocalAuxiliaryModel: String, CaseIterable, Sendable {
    case sileroVAD
    case ctc110m
    case localVQE
    case bark3Clean
    case lfm3Audio
    case canary
    case cohere

    public var displayName: String {
        switch self {
        case .sileroVAD: "Silero VAD"
        case .ctc110m: "Parakeet CTC 110M (Context Biasing)"
        case .localVQE: "LocalVQE Speech Enhancement"
        case .bark3Clean: "Underdog Bark 3.0 Clean"
        case .lfm3Audio: "LFM3-Audio-2B"
        case .canary: "NVIDIA Canary-1B-v2"
        case .cohere: "Cohere Transcribe"
        }
    }

    public var installHintCommand: String {
        switch self {
        case .sileroVAD: "swift run --package-path Dictate dictate-bench --download --install vad"
        case .ctc110m: "swift run --package-path Dictate dictate-bench --download --install ctc110m"
        case .localVQE: "swift run --package-path Dictate dictate-bench --download --install localvqe"
        case .bark3Clean: "swift run --package-path Dictate dictate-bench --download --install bark3-clean"
        case .lfm3Audio: "swift run --package-path Dictate dictate-bench --download --install lfm3-audio"
        case .canary: "swift run --package-path Dictate dictate-bench --download --install canary"
        case .cohere: "swift run --package-path Dictate dictate-bench --download --install cohere"
        }
    }
}

public enum LocalModelCatalog {
    /// Checks Dictate's own model directories and FluidAudio's standard cache
    /// directory for a locally installed auxiliary model. Returns `nil` if the
    /// model is not present locally.
    public static func locate(_ model: LocalAuxiliaryModel, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dictateModels = appSupport.appendingPathComponent("Dictate/models", isDirectory: true)
        let fluidModels = appSupport.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cwdModels = URL(fileURLWithPath: fileManager.currentDirectoryPath).appendingPathComponent("models", isDirectory: true)

        switch model {
        case .sileroVAD:
            let candidates = [
                environment["DICTATE_VAD_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent("silero-vad-coreml", isDirectory: true),
                cwdModels.appendingPathComponent("silero-vad-coreml", isDirectory: true),
                fluidModels.appendingPathComponent("silero-vad-coreml", isDirectory: true),
            ].compactMap { $0 }
            return candidates.first { directory in
                fileManager.fileExists(atPath: directory.appendingPathComponent("silero-vad-unified-256ms-v6.0.0.mlmodelc").path)
                    || containsMLModelC(in: directory)
            }

        case .ctc110m:
            let candidates = [
                environment["DICTATE_CTC_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true),
                cwdModels.appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true),
                CtcModels.defaultCacheDirectory(for: .ctc110m),
            ].compactMap { $0 }
            return candidates.first { directory in
                fileManager.fileExists(atPath: directory.appendingPathComponent("MelSpectrogram.mlmodelc").path)
                    && fileManager.fileExists(atPath: directory.appendingPathComponent("AudioEncoder.mlmodelc").path)
            }

        case .localVQE:
            let defaultConfig = LocalVqeConfig.default
            let fileName = ModelNames.LocalVQE.modelFile(variant: defaultConfig.variant, chunk: defaultConfig.chunk)
            let candidates = [
                environment["DICTATE_VQE_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true),
                cwdModels.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true),
                fluidModels.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true),
            ].compactMap { $0 }
            return candidates.first { directory in
                fileManager.fileExists(atPath: directory.appendingPathComponent(fileName).path)
            }

        case .bark3Clean:
            let candidates = [
                environment["DICTATE_BARK3_CLEAN_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent("bark-3.0-clean", isDirectory: true),
                cwdModels.appendingPathComponent("bark-3.0-clean", isDirectory: true),
                AsrModels.defaultCacheDirectory(for: .bark3Clean),
            ].compactMap { $0 }
            return candidates.first { directory in
                let required = [
                    "Preprocessor.mlmodelc/coremldata.bin",
                    "Encoder.mlmodelc/coremldata.bin",
                    "Decoder.mlmodelc/coremldata.bin",
                    "JointDecisionv3.mlmodelc/coremldata.bin",
                    "parakeet_vocab.json",
                ]
                return required.allSatisfy { fileManager.fileExists(atPath: directory.appendingPathComponent($0).path) }
                    || AsrModels.modelsExist(at: directory, version: .bark3Clean)
            }

        case .lfm3Audio:
            let candidates = [
                environment["DICTATE_LFM3_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent(Repo.lfm3Audio.folderName, isDirectory: true),
                cwdModels.appendingPathComponent(Repo.lfm3Audio.folderName, isDirectory: true),
                fluidModels.appendingPathComponent(Repo.lfm3Audio.folderName, isDirectory: true),
            ].compactMap { $0 }
            return candidates.first { directory in
                fileManager.fileExists(atPath: directory.appendingPathComponent(ModelNames.LFM3Audio.packConfigFile).path)
                    && fileManager.fileExists(atPath: directory.appendingPathComponent(ModelNames.LFM3Audio.tokenizerFile).path)
            }

        case .canary:
            let candidates = [
                environment["DICTATE_CANARY_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent(Repo.canary1bV2.folderName, isDirectory: true),
                cwdModels.appendingPathComponent(Repo.canary1bV2.folderName, isDirectory: true),
                fluidModels.appendingPathComponent(Repo.canary1bV2.folderName, isDirectory: true),
            ].compactMap { $0 }
            return candidates.first { CanaryModels.modelsExist(at: $0, precision: .int4) }

        case .cohere:
            let candidates = [
                environment["DICTATE_COHERE_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
                dictateModels.appendingPathComponent(Repo.cohereTranscribeCoreml.folderName, isDirectory: true),
                dictateModels.appendingPathComponent("cohere-transcribe-q8-cache-external-coreml", isDirectory: true),
                dictateModels.appendingPathComponent("cohere-transcribe-cache-external-coreml", isDirectory: true),
                cwdModels.appendingPathComponent(Repo.cohereTranscribeCoreml.folderName, isDirectory: true),
                fluidModels.appendingPathComponent(Repo.cohereTranscribeCoreml.folderName, isDirectory: true),
                fluidModels.appendingPathComponent("cohere-transcribe-q8-cache-external-coreml", isDirectory: true),
                fluidModels.appendingPathComponent("cohere-transcribe-cache-external-coreml", isDirectory: true),
            ].compactMap { $0 }
            return candidates.first { directory in
                fileManager.fileExists(atPath: directory.appendingPathComponent(ModelNames.CohereTranscribe.encoderCompiledFile).path)
                    && fileManager.fileExists(atPath: directory.appendingPathComponent(CoherePipeline.DecoderVariant.v3.compiledFileName).path)
            }
        }
    }

    public static func isInstalled(_ model: LocalAuxiliaryModel) -> Bool {
        locate(model) != nil
    }

    private static func containsMLModelC(in directory: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return false
        }
        return entries.contains { $0.hasSuffix(".mlmodelc") }
    }
}
