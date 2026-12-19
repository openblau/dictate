import Foundation

struct ConfirmationSnapshot: Equatable, Sendable {
    let confirmedCharacters: Int
    let confirmedWordCount: Int
    let confirmedAudioEndTime: TimeInterval?
    let didRetract: Bool
}

/// LocalAgreement-2 hypothesis stabilizer: confirms a live transcript prefix
/// once two consecutive passes agree on a word and every word before it.
/// When token timings are supplied, also resolves the confirmed audio end time
/// so long-form live buffers can lock at a confirmed word boundary.
struct TranscriptConfirmation: Equatable, Sendable {
    private var previousWords: [String] = []
    private var previousConfirmedWordCount = 0
    private(set) var retractionCount = 0

    /// Characters of `text`, from the start, that two passes agree on. The
    /// boundary sits at the end of the last agreed word.
    mutating func update(with text: String) -> Int {
        update(with: text, tokenTimings: []).confirmedCharacters
    }

    /// Timestamp-aware LocalAgreement-2 update. Returns confirmed character
    /// count, agreed word count, audio timestamp at the end of the last agreed
    /// word (when token timings align), and whether the boundary retracted.
    mutating func update(
        with text: String,
        tokenTimings: [TranscriptTokenTiming]
    ) -> ConfirmationSnapshot {
        let words = Self.words(in: text)
        defer { previousWords = words.map(\.normalized) }

        var agreed = 0
        while agreed < words.count, agreed < previousWords.count,
              words[agreed].normalized == previousWords[agreed] {
            agreed += 1
        }

        let didRetract = agreed < previousConfirmedWordCount
        if didRetract {
            retractionCount += 1
        }
        previousConfirmedWordCount = agreed

        guard agreed > 0 else {
            return ConfirmationSnapshot(
                confirmedCharacters: 0,
                confirmedWordCount: 0,
                confirmedAudioEndTime: nil,
                didRetract: didRetract
            )
        }

        let confirmedCharacters = text.distance(from: text.startIndex, to: words[agreed - 1].range.upperBound)
        let audioEndTime = Self.confirmedAudioEndTime(agreedWordCount: agreed, tokenTimings: tokenTimings)
        return ConfirmationSnapshot(
            confirmedCharacters: confirmedCharacters,
            confirmedWordCount: agreed,
            confirmedAudioEndTime: audioEndTime,
            didRetract: didRetract
        )
    }

    /// Aggregates subword token timings into word end times (matching
    /// SentencePiece `▁` / leading-space word starts) and returns the end
    /// timestamp of the `agreedWordCount`-th word.
    static func confirmedAudioEndTime(
        agreedWordCount: Int,
        tokenTimings: [TranscriptTokenTiming]
    ) -> TimeInterval? {
        guard agreedWordCount > 0, !tokenTimings.isEmpty else { return nil }
        var wordEndTimes: [TimeInterval] = []
        var hasCurrentWord = false
        var currentEnd: TimeInterval = 0

        for timing in tokenTimings {
            let piece = timing.token
            if piece.isEmpty || piece == "<blank>" || piece == "<pad>" {
                continue
            }
            let startsNewWord = piece.hasPrefix("\u{2581}") || piece.hasPrefix(" ") || !hasCurrentWord
            if startsNewWord, hasCurrentWord {
                wordEndTimes.append(currentEnd)
            }
            hasCurrentWord = true
            currentEnd = timing.endTime
        }
        if hasCurrentWord {
            wordEndTimes.append(currentEnd)
        }

        guard agreedWordCount <= wordEndTimes.count else { return nil }
        return wordEndTimes[agreedWordCount - 1]
    }

    /// Case and surrounding punctuation often settle a pass later than the
    /// word itself ("Friday" then "Friday."), so they do not block agreement.
    private static func words(in text: String) -> [(normalized: String, range: Range<String.Index>)] {
        var words: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace {
                if let wordStart = start { words.append(word(text, wordStart..<index)) }
                start = nil
            } else if start == nil {
                start = index
            }
            index = text.index(after: index)
        }
        if let wordStart = start { words.append(word(text, wordStart..<text.endIndex)) }
        return words
    }

    private static func word(_ text: String, _ range: Range<String.Index>) -> (String, Range<String.Index>) {
        let normalized = text[range]
            .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            .lowercased()
        return (normalized, range)
    }
}
