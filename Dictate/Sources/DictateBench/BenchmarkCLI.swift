import CoreML
import DictateSpeechCore
import FluidAudio
import Foundation

enum BenchmarkModelID: String, CaseIterable, Sendable {
    case ultra
    case parakeetV3 = "v3"
    case parakeetV2 = "v2"
    case redux
    case phonon2
    case phonon25
    case bark3
    case bark3Clean = "bark3-clean"
    case tdtCtc110m = "tdt-ctc-110m"
    case nemotron
    case canary
    case cohere
    case lfm3Audio = "lfm3-audio"

    var architectureFamily: String {
        switch self {
        case .ultra, .parakeetV3, .parakeetV2, .redux, .phonon2, .phonon25, .bark3, .bark3Clean, .tdtCtc110m:
            "TDT"
        case .nemotron:
            "Cache-Aware RNN-T"
        case .canary, .cohere:
            "AED"
        case .lfm3Audio:
            "Audio LLM"
        }
    }

    var notes: String {
        switch self {
        case .ultra: "Pinned default (2.13% clean / 3.81% other / 13.5% Earnings22, ~125x, 632 MB)"
        case .parakeetV3: "Parakeet TDT v3 6-bit LUT (2.27% clean / 4.12% other, 480 MB)"
        case .parakeetV2: "Parakeet TDT v2 English (3.8% clean)"
        case .redux: "Ternary v3 (2.71% clean / 5.12% other, 220 MB)"
        case .phonon2: "5-value sparse English w/ ladder (2.47% clean, 193x, ~3m cold compile)"
        case .phonon25: "Multilingual LUT3 GPU encoder (2.08% clean / 3.93% other, 480 MB RAM)"
        case .bark3: "Verbatim English post-train (4.96% other, 400 MB)"
        case .bark3Clean: "Non-verbatim English — drops fillers & repeats (2.37% clean, 410 MB)"
        case .tdtCtc110m: "110M hybrid TDT+CTC (3.6% clean, built-in CTC head)"
        case .nemotron: "Cache-aware streaming 0.6B RNN-T (2.28-2.46% clean, 42-94x)"
        case .canary: "Canary-1B-v2 multilingual AED (explicit language prompt, int4)"
        case .cohere: "Cohere Transcribe AED (1.77% clean, 2x RTFx, 3-6m cold ANE compile)"
        case .lfm3Audio: "Liquid AI LFM3-Audio-2B (1.32% clean-100, 18-24x, 2.5 GB, macOS 15+)"
        }
    }

    var asrModelVersion: AsrModelVersion? {
        switch self {
        case .ultra: .ultra
        case .parakeetV3: .v3
        case .parakeetV2: .v2
        case .redux: .redux
        case .phonon2: .phonon2
        case .phonon25: .phonon25
        case .bark3: .bark3
        case .bark3Clean: .bark3Clean
        case .tdtCtc110m: .tdtCtc110m
        case .nemotron, .canary, .cohere, .lfm3Audio: nil
        }
    }
}

struct BenchmarkSample: Codable, Sendable {
    let audio: String
    let reference: String
    let keywords: [String]?
    let bucket: String?
}

struct BenchmarkRunConfig: Sendable {
    let label: String
    let model: BenchmarkModelID
    let secondPass: BenchmarkModelID?
    let encoderComputeUnits: MLComputeUnits
    let dualDecodeArbitration: Bool
    let melChunkContext: Bool?
    let seamGapRepair: Bool
    let language: Language?
    let enableITN: Bool
    let enableVAD: Bool
    let vqeDryMix: Float?
    let vqeAdaptive: Bool
    let enableContextBiasing: Bool
    let arpaLMPath: String?
}

struct BenchmarkRunSummary: Codable, Sendable {
    let label: String
    let model: String
    let architecture: String
    let corpusWER: Double
    let meanWER: Double
    let corpusCER: Double
    let substitutions: Int
    let deletions: Int
    let insertions: Int
    let referenceWords: Int
    let keywordPrecision: Double
    let keywordRecall: Double
    let keywordF1: Double
    let rtfx: Double
    let totalAudioSeconds: Double
    let totalProcessingSeconds: Double
    let notes: String?
}

struct ParsedCLIOptions {
    var listModels = false
    var allowDownload = false
    var installTarget: String?
    var useFixture = false
    var audioPath: String?
    var referenceText: String?
    var manifestPath: String?
    var models: [BenchmarkModelID] = [.ultra]
    var secondPassModel: BenchmarkModelID?
    var ablate = false
    var encoderUnits: String = "ane"
    var dualDecode = false
    var melContext: Bool?
    var languageCode: String?
    var enableITN = false
    var enableVAD = false
    var vqeMode: String = "off"
    var vqeDryMix: Float = 0.25
    var keywords: [String] = []
    var arpaLMPath: String?
    var outputJSONPath: String?
    var ultraModelDir: String?
    var showHelp = false
}

@main
enum DictateBenchCLI {
    static func main() async {
        let options = parseArguments(Array(CommandLine.arguments.dropFirst()))
        if options.showHelp {
            printUsage()
            return
        }

        ModelHub.offlineMode = !options.allowDownload
        AppLogger.minimumLevel = .error
        AppLogger.mirrorsToConsole = false

        if options.listModels {
            printModelCatalog(ultraDir: resolveUltraDirectory(explicit: options.ultraModelDir))
            return
        }

        if let installTarget = options.installTarget {
            guard options.allowDownload else {
                fputs("error: --install requires --download\n", stderr)
                exit(1)
            }
            do {
                try await installModel(named: installTarget)
            } catch {
                fputs("error: failed to install '\(installTarget)': \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }

        do {
            let samples = try loadSamples(options: options)
            guard !samples.isEmpty else {
                fputs("error: no audio samples provided. Pass --fixture, --audio + --reference, or --manifest.\n", stderr)
                printUsage()
                exit(1)
            }

            let configs = buildRunConfigs(options: options)
            let runner = BenchmarkRunner(
                ultraDirectory: resolveUltraDirectory(explicit: options.ultraModelDir),
                allowDownload: options.allowDownload
            )

            var summaries: [BenchmarkRunSummary] = []
            for config in configs {
                if let summary = await runner.evaluate(config: config, samples: samples, globalKeywords: options.keywords) {
                    summaries.append(summary)
                }
            }

            printSummaryTable(summaries)
            if let outputPath = options.outputJSONPath {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(summaries)
                try data.write(to: URL(fileURLWithPath: outputPath))
                print("\nWrote JSON report to \(outputPath)")
            }
        } catch {
            fputs("error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func buildRunConfigs(options: ParsedCLIOptions) -> [BenchmarkRunConfig] {
        let units: MLComputeUnits = options.encoderUnits.lowercased() == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine
        let language = options.languageCode.flatMap { Language(rawValue: $0.lowercased()) }
        let vqeDry: Float? = options.vqeMode == "off" ? nil : options.vqeDryMix
        let vqeAdaptive = options.vqeMode == "adaptive"

        if !options.ablate {
            return options.models.map { model in
                let name = options.secondPassModel.map { "\(model.rawValue) -> \($0.rawValue)" } ?? model.rawValue
                return BenchmarkRunConfig(
                    label: name,
                    model: model,
                    secondPass: options.secondPassModel,
                    encoderComputeUnits: units,
                    dualDecodeArbitration: options.dualDecode,
                    melChunkContext: options.melContext,
                    seamGapRepair: true,
                    language: language,
                    enableITN: options.enableITN,
                    enableVAD: options.enableVAD,
                    vqeDryMix: vqeDry,
                    vqeAdaptive: vqeAdaptive,
                    enableContextBiasing: !options.keywords.isEmpty,
                    arpaLMPath: options.arpaLMPath
                )
            }
        }

        // Structured ablation matrix proving which knobs improve WER / RTFx.
        return options.models.flatMap { ablationConfigs(for: $0, options: options) }
    }

    private static func ablationConfigs(
        for model: BenchmarkModelID,
        options: ParsedCLIOptions
    ) -> [BenchmarkRunConfig] {
        var configs: [BenchmarkRunConfig] = [
            makeAblationConfig("\(model.rawValue) [baseline ANE]", model: model),
            makeAblationConfig("\(model.rawValue) [GPU encoder]", model: model, encoderComputeUnits: .cpuAndGPU),
            makeAblationConfig(
                "\(model.rawValue) [dual-decode + mel-ctx]",
                model: model,
                dualDecodeArbitration: true,
                melChunkContext: true,
                language: .english
            ),
            makeAblationConfig("\(model.rawValue) [VAD trim]", model: model, language: .english, enableVAD: true),
            makeAblationConfig("\(model.rawValue) [WFST ITN]", model: model, language: .english, enableITN: true),
        ]
        if LocalModelCatalog.isInstalled(.ctc110m), !options.keywords.isEmpty {
            configs.append(makeAblationConfig(
                "\(model.rawValue) [CTC context-bias]",
                model: model,
                language: .english,
                enableContextBiasing: true
            ))
        }
        if LocalModelCatalog.isInstalled(.localVQE) {
            configs.append(makeAblationConfig(
                "\(model.rawValue) [LocalVQE OA 25%]",
                model: model,
                language: .english,
                vqeDryMix: 0.25,
                vqeAdaptive: true
            ))
        }
        if let arpa = options.arpaLMPath, LocalModelCatalog.isInstalled(.ctc110m) {
            configs.append(makeAblationConfig(
                "ctc110m [ARPA shallow fusion]",
                model: model,
                language: .english,
                arpaLMPath: arpa
            ))
        }
        return configs
    }

    private static func makeAblationConfig(
        _ label: String,
        model: BenchmarkModelID,
        encoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        dualDecodeArbitration: Bool = false,
        melChunkContext: Bool? = nil,
        language: Language? = nil,
        enableITN: Bool = false,
        enableVAD: Bool = false,
        vqeDryMix: Float? = nil,
        vqeAdaptive: Bool = false,
        enableContextBiasing: Bool = false,
        arpaLMPath: String? = nil
    ) -> BenchmarkRunConfig {
        BenchmarkRunConfig(
            label: label,
            model: model,
            secondPass: nil,
            encoderComputeUnits: encoderComputeUnits,
            dualDecodeArbitration: dualDecodeArbitration,
            melChunkContext: melChunkContext,
            seamGapRepair: true,
            language: language,
            enableITN: enableITN,
            enableVAD: enableVAD,
            vqeDryMix: vqeDryMix,
            vqeAdaptive: vqeAdaptive,
            enableContextBiasing: enableContextBiasing,
            arpaLMPath: arpaLMPath
        )
    }

    private static func loadSamples(options: ParsedCLIOptions) throws -> [BenchmarkSample] {
        if options.useFixture {
            let fixturePath = resolveFixtureAudioPath()
            let reference = "And so, my fellow Americans: ask not what your country can do for you — ask what you can do for your country."
            return [BenchmarkSample(audio: fixturePath, reference: reference, keywords: ["Americans", "country"], bucket: "clean")]
        }

        if let manifestPath = options.manifestPath {
            let url = URL(fileURLWithPath: manifestPath)
            let data = try Data(contentsOf: url)
            if let array = try? JSONDecoder().decode([BenchmarkSample].self, from: data) {
                return array
            }
            guard let manifestText = String(bytes: data, encoding: .utf8) else {
                return []
            }
            return try manifestText
                .split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { try JSONDecoder().decode(BenchmarkSample.self, from: Data($0.utf8)) }
        }

        if let audioPath = options.audioPath {
            return [BenchmarkSample(audio: audioPath, reference: options.referenceText ?? "", keywords: nil, bucket: nil)]
        }
        return []
    }

    private static func resolveFixtureAudioPath() -> String {
        let fileManager = FileManager.default
        let candidates = [
            "tests/fixtures/jfk.wav",
            "../tests/fixtures/jfk.wav",
        ]
        for candidate in candidates where fileManager.fileExists(atPath: candidate) {
            return URL(fileURLWithPath: candidate).standardizedFileURL.path
        }
        return "tests/fixtures/jfk.wav"
    }

    private static func resolveUltraDirectory(explicit: String?) -> URL? {
        let candidates = [
            explicit.map { URL(fileURLWithPath: $0, isDirectory: true) },
            ProcessInfo.processInfo.environment["DICTATE_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
            URL(fileURLWithPath: "models/parakeet-ultra-coreml", isDirectory: true),
            URL(fileURLWithPath: "../models/parakeet-ultra-coreml", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Dictate/models/parakeet-ultra-coreml", isDirectory: true),
            AsrModels.defaultCacheDirectory(for: .ultra),
        ].compactMap { $0 }
        return candidates.first { hasCompleteV3Bundle(at: $0) }
    }

    private static func hasCompleteV3Bundle(at directory: URL) -> Bool {
        let fileManager = FileManager.default
        let required = [
            "Preprocessor.mlmodelc/coremldata.bin",
            "Encoder.mlmodelc/coremldata.bin",
            "Decoder.mlmodelc/coremldata.bin",
            "JointDecisionv3.mlmodelc/coremldata.bin",
            "parakeet_vocab.json",
        ]
        return required.allSatisfy { fileManager.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    private static func printModelCatalog(ultraDir: URL?) {
        print("Dictate Speech-to-Text Model Catalog (FluidAudio 0.18.3)\n")
        print("Primary ASR Models:")
        for model in BenchmarkModelID.allCases {
            let installed = isModelLocallyInstalled(model, ultraDir: ultraDir)
            let status = installed ? "[installed]" : "[not installed]"
            print(
                "  - \(model.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)) \(model.architectureFamily.padding(toLength: 18, withPad: " ", startingAt: 0)) \(status.padding(toLength: 16, withPad: " ", startingAt: 0)) \(model.notes)"
            )
        }
        print("\nOptional Auxiliary Models (loaded offline if present):")
        for aux in [LocalAuxiliaryModel.sileroVAD, .ctc110m, .localVQE] {
            let status = LocalModelCatalog.isInstalled(aux) ? "[installed]" : "[not installed]"
            print(
                "  - \(aux.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)) \(status.padding(toLength: 16, withPad: " ", startingAt: 0)) \(aux.displayName)"
            )
        }
        print("\nOptimal default: Parakeet Ultra 0.6B (best WER-per-byte in TDT family; zero extra downloads).")
    }

    private static func isModelLocallyInstalled(_ model: BenchmarkModelID, ultraDir: URL?) -> Bool {
        switch model {
        case .ultra:
            ultraDir != nil
        case .bark3Clean:
            LocalModelCatalog.isInstalled(.bark3Clean)
        case .lfm3Audio:
            LocalModelCatalog.isInstalled(.lfm3Audio)
        case .canary:
            LocalModelCatalog.isInstalled(.canary)
        case .cohere:
            LocalModelCatalog.isInstalled(.cohere)
        case .nemotron:
            FileManager.default.fileExists(
                atPath: FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".cache/fluidaudio/models/nemotron-streaming/2240ms").path
            )
        default:
            model.asrModelVersion.map { AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: $0), version: $0) } ?? false
        }
    }

    private static func installModel(named name: String) async throws {
        print("Downloading '\(name)' into local FluidAudio cache...")
        switch name.lowercased() {
        case "vad", "silero-vad":
            _ = try await VadManager()
        case "ctc110m", "ctc":
            _ = try await CtcModels.download(variant: .ctc110m)
        case "localvqe", "vqe":
            _ = try await LocalVqeManager()
        case "bark3-clean":
            _ = try await AsrModels.download(version: .bark3Clean)
        case "canary":
            _ = try await CanaryModels.download(precision: .int4)
        case "lfm3-audio":
            #if arch(arm64)
                if #available(macOS 15.0, *) {
                    _ = try await LFM3AudioModels.downloadAndLoad(backend: .coreML, includeSpeech: false)
                } else {
                    throw NSError(domain: "DictateBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "LFM3-Audio requires macOS 15+"])
                }
            #else
                throw NSError(domain: "DictateBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "LFM3-Audio requires Apple Silicon"])
            #endif
        case "cohere":
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            try await ModelHub.download(.cohereTranscribeCoreml, to: base)
        default:
            if let model = BenchmarkModelID(rawValue: name.lowercased()), let version = model.asrModelVersion {
                _ = try await AsrModels.download(version: version)
            } else {
                throw NSError(domain: "DictateBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown model '\(name)'"])
            }
        }
        print("Installed '\(name)'.")
    }

    private static func printSummaryTable(_ summaries: [BenchmarkRunSummary]) {
        guard !summaries.isEmpty else {
            print("No benchmark runs produced results.")
            return
        }
        print("\n| Configuration | Family | WER | S / D / I | CER | KW F1 | RTFx | Latency |")
        print("|---|---|---:|---:|---:|---:|---:|---:|")
        for summary in summaries {
            let werStr = String(format: "%.2f%%", summary.corpusWER * 100)
            let cerStr = String(format: "%.2f%%", summary.corpusCER * 100)
            let kwStr = String(format: "%.1f%%", summary.keywordF1 * 100)
            let rtfxStr = String(format: "%.1fx", summary.rtfx)
            let latStr = String(format: "%.3fs", summary.totalProcessingSeconds)
            print(
                "| \(summary.label) | \(summary.architecture) | \(werStr) | \(summary.substitutions)/\(summary.deletions)/\(summary.insertions) | \(cerStr) | \(kwStr) | \(rtfxStr) | \(latStr) |"
            )
        }

        if let best = summaries.min(by: { lhs, rhs in
            if abs(lhs.corpusWER - rhs.corpusWER) > 1e-6 {
                return lhs.corpusWER < rhs.corpusWER
            }
            return lhs.totalProcessingSeconds < rhs.totalProcessingSeconds
        }) {
            print(
                "\nPareto winner (lowest WER, fastest tie-break): \(best.label) (WER \(String(format: "%.2f%%", best.corpusWER * 100)), \(String(format: "%.1fx", best.rtfx)) RTFx)"
            )
        }
    }

    private static func parseArguments(_ args: [String]) -> ParsedCLIOptions {
        var options = ParsedCLIOptions()
        var index = 0
        while index < args.count {
            let arg = args[index]
            func nextValue() -> String? {
                guard index + 1 < args.count else { return nil }
                index += 1
                return args[index]
            }
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--list-models":
                options.listModels = true
            case "--download":
                options.allowDownload = true
            case "--install":
                options.installTarget = nextValue()
            case "--fixture":
                options.useFixture = true
            case "--audio":
                options.audioPath = nextValue()
            case "--reference":
                options.referenceText = nextValue()
            case "--manifest":
                options.manifestPath = nextValue()
            case "--models":
                if let raw = nextValue() {
                    let parsed = raw.split(separator: ",").compactMap { BenchmarkModelID(rawValue: String($0).lowercased()) }
                    if !parsed.isEmpty { options.models = parsed }
                }
            case "--second-pass":
                options.secondPassModel = nextValue().flatMap { BenchmarkModelID(rawValue: $0.lowercased()) }
            case "--ablate":
                options.ablate = true
            case "--encoder-units":
                options.encoderUnits = nextValue() ?? "ane"
            case "--dual-decode":
                options.dualDecode = true
            case "--mel-context":
                options.melContext = true
            case "--no-mel-context":
                options.melContext = false
            case "--language":
                options.languageCode = nextValue()
            case "--itn":
                options.enableITN = true
            case "--vad":
                options.enableVAD = true
            case "--vqe":
                options.vqeMode = nextValue() ?? "adaptive"
            case "--vqe-dry-mix":
                if let raw = nextValue(), let val = Float(raw) { options.vqeDryMix = val }
            case "--keywords":
                if let raw = nextValue() {
                    options.keywords = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                }
            case "--arpa-lm":
                options.arpaLMPath = nextValue()
            case "--json":
                options.outputJSONPath = nextValue()
            case "--ultra-dir":
                options.ultraModelDir = nextValue()
            default:
                break
            }
            index += 1
        }
        return options
    }

    private static func printUsage() {
        print("""
        Usage: dictate-bench [options]

        Evaluate speech-to-text models and Dictate pipeline optimizations with
        normalized WER (S/D/I), CER, Keyword F1, latency, and RTFx.

        Discovery & Setup:
          --list-models                List all FluidAudio model families & local install status
          --download --install <name>  Explicitly download one model (vad, ctc110m, localvqe,
                                       bark3-clean, lfm3-audio, canary, cohere, ultra, v3, phonon2...)

        Dataset:
          --fixture                    Run against bundled tests/fixtures/jfk.wav
          --audio <wav> --reference <text>
          --manifest <file.json|jsonl> Array/lines of {"audio","reference","keywords"?,"bucket"?}

        Models & Ablations:
          --models <a,b,...>           Comma-separated model IDs (default: ultra)
          --second-pass <model>        Benchmark Two-Pass ASR (live first pass + key-up second pass)
          --ablate                     Run full pipeline ablation matrix (ANE vs GPU, dual-decode,
                                       mel-context, VAD, WFST ITN, CTC biasing, LocalVQE, ARPA LM)
          --encoder-units <ane|gpu>    Encoder compute placement
          --dual-decode                Enable v3 dual-decode chunk arbitration
          --mel-context / --no-mel-context
          --language <code>            Language/script hint (en, es, fr, de, pl, ru, ...)
          --vad                        Enable VAD silence trimming
          --itn                        Enable identifier-safe WFST ITN
          --vqe <off|adaptive|always>  Enable LocalVQE speech enhancement
          --vqe-dry-mix <0..1>         Observation Adding dry mix (default: 0.25)
          --keywords <a,b,...>         Target vocabulary for CTC biasing & Keyword F1 scoring
          --arpa-lm <file.arpa>        ARPA bigram LM for CTC beam search shallow fusion
          --ultra-dir <path>           Override local parakeet-ultra-coreml directory
          --json <output.json>         Export structured metrics JSON
        """)
    }
}
