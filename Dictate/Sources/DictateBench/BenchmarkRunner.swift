import DictateSpeechCore
import Foundation

actor BenchmarkRunner {
    private let modelDirectory: URL

    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    func evaluate(
        config: BenchmarkRunConfig,
        samples: [BenchmarkSample],
        globalKeywords: [String]
    ) async -> BenchmarkRunSummary? {
        do {
            let asrPath = modelDirectory.appendingPathComponent("en-ru-uk.tzf")
            let vadPath = modelDirectory.appendingPathComponent("silero_vad.onnx")
            let lidPath = modelDirectory.appendingPathComponent("tinylid.bin")
            let paraPath = config.enableParagraphs
                ? modelDirectory.appendingPathComponent("tinypar.tpar")
                : nil

            let models = try TinyASRLoadedModels(
                asrPath: asrPath,
                vadPath: vadPath,
                lidPath: FileManager.default.fileExists(atPath: lidPath.path) ? lidPath : nil,
                paraPath: paraPath,
                threads: config.threads
            )

            // Warm up thread pool before timing.
            let defaultLang = models.supportedLanguages.first ?? "en"
            _ = try models.transcribeFile(
                samples: [Float](repeating: 0, count: 4_800),
                language: defaultLang,
                beam: 1
            )

            var results: [(metrics: UtteranceMetrics, audioSeconds: Double, processingSeconds: Double)] = []
            for sample in samples {
                let url = URL(fileURLWithPath: sample.audio)
                let pcm = try Mono16kAudioResampler.loadMono16k(from: url)
                let audioDuration = Double(pcm.count) / Mono16kAudioResampler.targetSampleRate
                let keywords = Array(Set((sample.keywords ?? []) + globalKeywords))

                let startTime = CFAbsoluteTimeGetCurrent()
                let language: String = if let explicit = config.language {
                    explicit
                } else if let detected = models.detectLanguage(samples: pcm) {
                    detected.language
                } else {
                    defaultLang
                }
                let output = try models.transcribeFile(
                    samples: pcm,
                    language: language,
                    beam: config.beam,
                    contextPhrases: config.enableContextBiasing ? keywords : []
                )
                let elapsed = CFAbsoluteTimeGetCurrent() - startTime

                let metrics = WERMetrics.evaluate(
                    reference: sample.reference,
                    hypothesis: output.text,
                    keywords: keywords
                )
                results.append((metrics, audioDuration, elapsed))
            }

            let corpus = WERMetrics.aggregate(utterances: results)
            return BenchmarkRunSummary(
                label: config.label,
                model: "tinyasr-en-ru-uk",
                architecture: "INT4 Zipformer (beam=\(config.beam), threads=\(config.threads))",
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
    }
}
