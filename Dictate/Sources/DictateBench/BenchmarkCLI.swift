import DictateSpeechCore
import Foundation

struct BenchmarkSample: Codable, Sendable {
    let audio: String
    let reference: String
    let keywords: [String]?
    let bucket: String?
}

struct BenchmarkRunConfig: Sendable {
    let label: String
    let beam: UInt32
    let threads: UInt32
    let language: String?
    let enableContextBiasing: Bool
    let enableParagraphs: Bool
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
    var useFixture = false
    var audioPath: String?
    var referenceText: String?
    var manifestPath: String?
    var modelDir: String?
    var beam: UInt32 = 4
    var threads: UInt32 = 4
    var languageCode: String?
    var enableParagraphs = false
    var ablate = false
    var keywords: [String] = []
    var outputJSONPath: String?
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

        guard let modelDir = resolveModelDirectory(explicit: options.modelDir) else {
            fputs("error: TinyASR model directory not found. Run ./setup.sh or pass --model-dir <path>.\n", stderr)
            exit(1)
        }

        do {
            let samples = try loadSamples(options: options)
            guard !samples.isEmpty else {
                fputs("error: no audio samples provided. Pass --fixture, --audio + --reference, or --manifest.\n", stderr)
                printUsage()
                exit(1)
            }

            let configs = buildRunConfigs(options: options)
            let runner = BenchmarkRunner(modelDirectory: modelDir)

            var summaries: [BenchmarkRunSummary] = []
            for config in configs {
                if let summary = await runner.evaluate(
                    config: config,
                    samples: samples,
                    globalKeywords: options.keywords
                ) {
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
        guard options.ablate else {
            return [
                BenchmarkRunConfig(
                    label: "tinyasr [beam=\(options.beam), \(options.threads)T]",
                    beam: options.beam,
                    threads: options.threads,
                    language: options.languageCode,
                    enableContextBiasing: !options.keywords.isEmpty,
                    enableParagraphs: options.enableParagraphs
                ),
            ]
        }

        var configs: [BenchmarkRunConfig] = [
            BenchmarkRunConfig(
                label: "tinyasr [beam=4, 4T, auto-LID]",
                beam: 4,
                threads: 4,
                language: nil,
                enableContextBiasing: false,
                enableParagraphs: false
            ),
            BenchmarkRunConfig(
                label: "tinyasr [beam=4, 4T, explicit en]",
                beam: 4,
                threads: 4,
                language: "en",
                enableContextBiasing: false,
                enableParagraphs: false
            ),
            BenchmarkRunConfig(
                label: "tinyasr [beam=1 greedy, 4T]",
                beam: 1,
                threads: 4,
                language: "en",
                enableContextBiasing: false,
                enableParagraphs: false
            ),
            BenchmarkRunConfig(
                label: "tinyasr [beam=4, 1T]",
                beam: 4,
                threads: 1,
                language: "en",
                enableContextBiasing: false,
                enableParagraphs: false
            ),
        ]
        if !options.keywords.isEmpty {
            configs.append(BenchmarkRunConfig(
                label: "tinyasr [beam=4, 4T, BPE bias]",
                beam: 4,
                threads: 4,
                language: options.languageCode ?? "en",
                enableContextBiasing: true,
                enableParagraphs: false
            ))
        }
        return configs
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

    private static func resolveModelDirectory(explicit: String?) -> URL? {
        let fileManager = FileManager.default
        let candidates = [
            explicit.map { URL(fileURLWithPath: $0, isDirectory: true) },
            ProcessInfo.processInfo.environment["DICTATE_MODEL_PATH"].map { URL(fileURLWithPath: $0, isDirectory: true) },
            URL(fileURLWithPath: "models/tinyasr-en-ru-uk", isDirectory: true),
            URL(fileURLWithPath: "../models/tinyasr-en-ru-uk", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Dictate/models/tinyasr-en-ru-uk", isDirectory: true),
        ].compactMap { $0 }
        return candidates.first { directory in
            fileManager.fileExists(atPath: directory.appendingPathComponent("en-ru-uk.tzf").path)
                && fileManager.fileExists(atPath: directory.appendingPathComponent("silero_vad.onnx").path)
        }
    }

    private static func printSummaryTable(_ summaries: [BenchmarkRunSummary]) {
        guard !summaries.isEmpty else {
            print("No benchmark runs produced results.")
            return
        }
        print("\n| Configuration | Architecture | WER | S / D / I | CER | KW F1 | RTFx | Latency |")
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
            case "--fixture":
                options.useFixture = true
            case "--audio":
                options.audioPath = nextValue()
            case "--reference":
                options.referenceText = nextValue()
            case "--manifest":
                options.manifestPath = nextValue()
            case "--model-dir":
                options.modelDir = nextValue()
            case "--beam":
                if let raw = nextValue(), let value = UInt32(raw), value > 0 {
                    options.beam = value
                }
            case "--threads":
                if let raw = nextValue(), let value = UInt32(raw), value > 0 {
                    options.threads = value
                }
            case "--language":
                let value = nextValue()
                options.languageCode = (value == "auto") ? nil : value
            case "--paragraphs":
                options.enableParagraphs = true
            case "--ablate":
                options.ablate = true
            case "--keywords":
                if let raw = nextValue() {
                    options.keywords = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                }
            case "--json":
                options.outputJSONPath = nextValue()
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

        Evaluate TinyASR speech-to-text accuracy and latency with normalized
        WER (S/D/I), CER, Keyword F1, latency, and RTFx.

        Dataset:
          --fixture                    Run against bundled tests/fixtures/jfk.wav
          --audio <wav> --reference <text>
          --manifest <file.json|jsonl> Array/lines of {"audio","reference","keywords"?,"bucket"?}

        Options:
          --model-dir <path>           Override local tinyasr-en-ru-uk directory
          --beam <1|4>                 Beam search width (default: 4)
          --threads <n>                Worker threads (default: 4)
          --language <auto|en|ru|uk>   Explicit language or auto-detect via tinylid (default: auto)
          --paragraphs                 Enable tinypar automatic paragraph formatting
          --keywords <a,b,...>         Target vocabulary for BPE context biasing & Keyword F1
          --ablate                     Compare beam 4 vs greedy, 1T vs 4T, auto-LID vs explicit
          --json <output.json>         Export structured metrics JSON
        """)
    }
}
