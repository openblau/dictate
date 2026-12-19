import Foundation

/// Word- and character-level ASR accuracy scoring with edit-distance
/// decomposition (substitutions, deletions, insertions) and keyword recall/F1.
public enum ASRTextNormalizer {
    /// Deterministic Whisper-style text normalization for fair WER scoring:
    /// lowercases, strips punctuation (preserving intra-word apostrophes),
    /// and collapses whitespace.
    public static func normalize(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        let scalars = Array(input.lowercased().unicodeScalars)
        var lastWasSpace = true
        for index in scalars.indices {
            let scalar = scalars[index]
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if scalar == "'" {
                let hasPrev = index > 0 && CharacterSet.letters.contains(scalars[index - 1])
                let hasNext = index + 1 < scalars.count && CharacterSet.letters.contains(scalars[index + 1])
                if hasPrev, hasNext {
                    result.unicodeScalars.append(scalar)
                }
            } else if !lastWasSpace {
                result.append(" ")
                lastWasSpace = true
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    public static func words(in input: String, normalize shouldNormalize: Bool = true) -> [String] {
        let prepared = shouldNormalize ? normalize(input) : input
        return prepared.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

public struct EditAlignment: Equatable, Sendable, Codable {
    public let substitutions: Int
    public let deletions: Int
    public let insertions: Int
    public let hits: Int
    public let referenceCount: Int

    public init(substitutions: Int, deletions: Int, insertions: Int, hits: Int, referenceCount: Int) {
        self.substitutions = substitutions
        self.deletions = deletions
        self.insertions = insertions
        self.hits = hits
        self.referenceCount = referenceCount
    }

    public var totalErrors: Int { substitutions + deletions + insertions }

    public var errorRate: Double {
        if referenceCount == 0 {
            return totalErrors == 0 ? 0 : 1
        }
        return Double(totalErrors) / Double(referenceCount)
    }
}

public struct KeywordScore: Equatable, Sendable, Codable {
    public let truePositives: Int
    public let falsePositives: Int
    public let falseNegatives: Int

    public init(truePositives: Int, falsePositives: Int, falseNegatives: Int) {
        self.truePositives = truePositives
        self.falsePositives = falsePositives
        self.falseNegatives = falseNegatives
    }

    public var precision: Double {
        let denom = truePositives + falsePositives
        return denom == 0 ? 1 : Double(truePositives) / Double(denom)
    }

    public var recall: Double {
        let denom = truePositives + falseNegatives
        return denom == 0 ? 1 : Double(truePositives) / Double(denom)
    }

    public var f1Score: Double {
        let prec = precision
        let rec = recall
        return (prec + rec) == 0 ? 0 : (2 * prec * rec) / (prec + rec)
    }
}

public struct UtteranceMetrics: Equatable, Sendable, Codable {
    public let wordAlignment: EditAlignment
    public let characterAlignment: EditAlignment
    public let keywordScore: KeywordScore

    public var wer: Double { wordAlignment.errorRate }
    public var cer: Double { characterAlignment.errorRate }
}

public struct CorpusMetrics: Equatable, Sendable, Codable {
    public let sampleCount: Int
    public let wordAlignment: EditAlignment
    public let characterAlignment: EditAlignment
    public let meanWER: Double
    public let keywordScore: KeywordScore
    public let totalAudioSeconds: Double
    public let totalProcessingSeconds: Double

    public var corpusWER: Double { wordAlignment.errorRate }
    public var corpusCER: Double { characterAlignment.errorRate }
    public var rtfx: Double {
        totalProcessingSeconds > 0 ? totalAudioSeconds / totalProcessingSeconds : 0
    }
}

public enum WERMetrics {
    /// Optimal Levenshtein alignment decomposed into substitutions, deletions,
    /// insertions, and exact hits.
    public static func align<T: Equatable>(reference: [T], hypothesis: [T]) -> EditAlignment {
        let refLength = reference.count
        let hypLength = hypothesis.count
        if refLength == 0 {
            return EditAlignment(substitutions: 0, deletions: 0, insertions: hypLength, hits: 0, referenceCount: 0)
        }
        if hypLength == 0 {
            return EditAlignment(substitutions: 0, deletions: refLength, insertions: 0, hits: 0, referenceCount: refLength)
        }

        // Flat DP matrices: cost + backpointer (0 = hit, 1 = sub, 2 = del, 3 = ins).
        let cols = hypLength + 1
        var costs = [Int](repeating: 0, count: (refLength + 1) * cols)
        var ops = [UInt8](repeating: 0, count: (refLength + 1) * cols)

        for rowIndex in 1...refLength {
            costs[rowIndex * cols] = rowIndex
            ops[rowIndex * cols] = 2
        }
        for colIndex in 1...hypLength {
            costs[colIndex] = colIndex
            ops[colIndex] = 3
        }

        for rowIndex in 1...refLength {
            let refItem = reference[rowIndex - 1]
            let row = rowIndex * cols
            let prevRow = (rowIndex - 1) * cols
            for colIndex in 1...hypLength {
                if refItem == hypothesis[colIndex - 1] {
                    costs[row + colIndex] = costs[prevRow + colIndex - 1]
                    ops[row + colIndex] = 0
                } else {
                    let sub = costs[prevRow + colIndex - 1] + 1
                    let del = costs[prevRow + colIndex] + 1
                    let ins = costs[row + colIndex - 1] + 1
                    if sub <= del, sub <= ins {
                        costs[row + colIndex] = sub
                        ops[row + colIndex] = 1
                    } else if del <= ins {
                        costs[row + colIndex] = del
                        ops[row + colIndex] = 2
                    } else {
                        costs[row + colIndex] = ins
                        ops[row + colIndex] = 3
                    }
                }
            }
        }

        var rowIndex = refLength
        var colIndex = hypLength
        var subs = 0
        var dels = 0
        var ins = 0
        var hits = 0
        while rowIndex > 0 || colIndex > 0 {
            switch ops[rowIndex * cols + colIndex] {
            case 0:
                hits += 1
                rowIndex -= 1
                colIndex -= 1
            case 1:
                subs += 1
                rowIndex -= 1
                colIndex -= 1
            case 2:
                dels += 1
                rowIndex -= 1
            default:
                ins += 1
                colIndex -= 1
            }
        }

        return EditAlignment(
            substitutions: subs,
            deletions: dels,
            insertions: ins,
            hits: hits,
            referenceCount: refLength
        )
    }

    public static func evaluate(
        reference: String,
        hypothesis: String,
        keywords: [String] = [],
        normalize: Bool = true
    ) -> UtteranceMetrics {
        let refWords = ASRTextNormalizer.words(in: reference, normalize: normalize)
        let hypWords = ASRTextNormalizer.words(in: hypothesis, normalize: normalize)
        let wordAlignment = align(reference: refWords, hypothesis: hypWords)

        let refChars = Array(normalize ? ASRTextNormalizer.normalize(reference) : reference)
        let hypChars = Array(normalize ? ASRTextNormalizer.normalize(hypothesis) : hypothesis)
        let charAlignment = align(reference: refChars, hypothesis: hypChars)

        let keywordScore = scoreKeywords(
            keywords,
            reference: reference,
            hypothesis: hypothesis,
            normalize: normalize
        )
        return UtteranceMetrics(
            wordAlignment: wordAlignment,
            characterAlignment: charAlignment,
            keywordScore: keywordScore
        )
    }

    /// Evaluates keyword precision, recall, and F1 by counting whole-phrase
    /// occurrences in reference vs. hypothesis for every configured keyword.
    public static func scoreKeywords(
        _ keywords: [String],
        reference: String,
        hypothesis: String,
        normalize: Bool = true
    ) -> KeywordScore {
        guard !keywords.isEmpty else {
            return KeywordScore(truePositives: 0, falsePositives: 0, falseNegatives: 0)
        }
        let refTokens = ASRTextNormalizer.words(in: reference, normalize: normalize)
        let hypTokens = ASRTextNormalizer.words(in: hypothesis, normalize: normalize)
        var truePositives = 0
        var falsePositives = 0
        var falseNegatives = 0

        for keyword in keywords {
            let needle = ASRTextNormalizer.words(in: keyword, normalize: normalize)
            guard !needle.isEmpty else { continue }
            let refCount = occurrences(of: needle, in: refTokens)
            let hypCount = occurrences(of: needle, in: hypTokens)
            let matched = min(refCount, hypCount)
            truePositives += matched
            falseNegatives += max(0, refCount - hypCount)
            falsePositives += max(0, hypCount - refCount)
        }
        return KeywordScore(
            truePositives: truePositives,
            falsePositives: falsePositives,
            falseNegatives: falseNegatives
        )
    }

    public static func aggregate(
        utterances: [(metrics: UtteranceMetrics, audioSeconds: Double, processingSeconds: Double)]
    ) -> CorpusMetrics {
        guard !utterances.isEmpty else {
            let empty = EditAlignment(substitutions: 0, deletions: 0, insertions: 0, hits: 0, referenceCount: 0)
            return CorpusMetrics(
                sampleCount: 0,
                wordAlignment: empty,
                characterAlignment: empty,
                meanWER: 0,
                keywordScore: KeywordScore(truePositives: 0, falsePositives: 0, falseNegatives: 0),
                totalAudioSeconds: 0,
                totalProcessingSeconds: 0
            )
        }

        var wSubs = 0
        var wDels = 0
        var wIns = 0
        var wHits = 0
        var wRef = 0
        var cSubs = 0
        var cDels = 0
        var cIns = 0
        var cHits = 0
        var cRef = 0
        var truePositives = 0
        var falsePositives = 0
        var falseNegatives = 0
        var werSum = 0.0
        var audioSum = 0.0
        var procSum = 0.0

        for item in utterances {
            let wordAlign = item.metrics.wordAlignment
            wSubs += wordAlign.substitutions
            wDels += wordAlign.deletions
            wIns += wordAlign.insertions
            wHits += wordAlign.hits
            wRef += wordAlign.referenceCount

            let charAlign = item.metrics.characterAlignment
            cSubs += charAlign.substitutions
            cDels += charAlign.deletions
            cIns += charAlign.insertions
            cHits += charAlign.hits
            cRef += charAlign.referenceCount

            truePositives += item.metrics.keywordScore.truePositives
            falsePositives += item.metrics.keywordScore.falsePositives
            falseNegatives += item.metrics.keywordScore.falseNegatives

            werSum += item.metrics.wer
            audioSum += item.audioSeconds
            procSum += item.processingSeconds
        }

        return CorpusMetrics(
            sampleCount: utterances.count,
            wordAlignment: EditAlignment(
                substitutions: wSubs,
                deletions: wDels,
                insertions: wIns,
                hits: wHits,
                referenceCount: wRef
            ),
            characterAlignment: EditAlignment(
                substitutions: cSubs,
                deletions: cDels,
                insertions: cIns,
                hits: cHits,
                referenceCount: cRef
            ),
            meanWER: werSum / Double(utterances.count),
            keywordScore: KeywordScore(
                truePositives: truePositives,
                falsePositives: falsePositives,
                falseNegatives: falseNegatives
            ),
            totalAudioSeconds: audioSum,
            totalProcessingSeconds: procSum
        )
    }

    private static func occurrences(of needle: [String], in haystack: [String]) -> Int {
        guard !needle.isEmpty, needle.count <= haystack.count else { return 0 }
        var count = 0
        var index = 0
        while index <= haystack.count - needle.count {
            if Array(haystack[index..<(index + needle.count)]) == needle {
                count += 1
                index += needle.count
            } else {
                index += 1
            }
        }
        return count
    }
}
