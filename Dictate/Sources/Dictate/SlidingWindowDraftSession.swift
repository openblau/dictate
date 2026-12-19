import FluidAudio
import Foundation

protocol StreamingDraftSession: Sendable {
    func append(samples: [Float], sampleRate: Double) async -> String?
    func cancel() async
}

protocol StreamingDraftTranscribing: Sendable {
    func startStreamingDraftSession(options: TranscriptionRequestOptions) async -> (any StreamingDraftSession)?
}

struct SlidingWindowDecodeOutput: Equatable, Sendable {
    let tokenIds: [Int]
    let timestamps: [Int]
}

protocol SlidingWindowChunkDecoding: Sendable {
    var vocabulary: [Int: String] { get }
    var unknownTokenIds: Set<Int> { get }
    var punctuationTokenIds: Set<Int> { get }

    func decodeWindow(
        samples: [Float],
        isLastChunk: Bool,
        globalFrameOffset: Int
    ) async throws -> SlidingWindowDecodeOutput
}

/// Fast native Accelerate TDT chunk decoder sharing resident `AsrModels` and
/// `NativeAccelerateTdtDecoder` weights for bounded `<= 6.5 s` live windows.
struct NativeSlidingWindowChunkDecoder: SlidingWindowChunkDecoding {
    let decoder: NativeAccelerateTdtDecoder
    let models: AsrModels

    var vocabulary: [Int: String] { decoder.vocabulary }
    var unknownTokenIds: Set<Int> { decoder.unknownTokenIds }
    var punctuationTokenIds: Set<Int> { decoder.punctuationTokenIds }

    func decodeWindow(
        samples: [Float],
        isLastChunk: Bool,
        globalFrameOffset: Int
    ) async throws -> SlidingWindowDecodeOutput {
        let decoded = try await decoder.transcribeWindow(
            samples: samples[...],
            models: models,
            isLastChunk: isLastChunk,
            globalFrameOffset: globalFrameOffset
        )
        return SlidingWindowDecodeOutput(
            tokenIds: decoded.tokenIds,
            timestamps: decoded.timestamps
        )
    }
}

/// Fallback `AsrManager` chunk decoder used when an explicit language filter is
/// configured or the native Accelerate TDT weights are unavailable.
struct AsrManagerSlidingWindowChunkDecoder: SlidingWindowChunkDecoding {
    let manager: AsrManager
    let models: AsrModels
    let language: Language?
    let vocabulary: [Int: String]
    let unknownTokenIds: Set<Int>
    let punctuationTokenIds: Set<Int>

    init(manager: AsrManager, models: AsrModels, language: Language?) {
        self.manager = manager
        self.models = models
        self.language = language
        vocabulary = models.vocabulary
        unknownTokenIds = Set(
            models.vocabulary.compactMap { $0.value == ASRConstants.sentencePieceUnknownToken ? $0.key : nil }
        )
        punctuationTokenIds = ASRConstants.punctuationTokenIds(in: models.vocabulary)
    }

    func decodeWindow(
        samples: [Float],
        isLastChunk: Bool,
        globalFrameOffset: Int
    ) async throws -> SlidingWindowDecodeOutput {
        _ = isLastChunk
        var state = TdtDecoderState.make(decoderLayers: models.version.decoderLayers)
        let result = try await manager.transcribe(samples, decoderState: &state, language: language)
        let timings = result.tokenTimings ?? []
        var tokenIds: [Int] = []
        var timestamps: [Int] = []
        tokenIds.reserveCapacity(timings.count)
        timestamps.reserveCapacity(timings.count)
        let frameDuration = ASRConstants.secondsPerEncoderFrame
        for timing in timings {
            tokenIds.append(timing.tokenId)
            let localFrame = Int((timing.startTime / frameDuration).rounded()) + 1
            timestamps.append(globalFrameOffset + max(0, localFrame))
        }
        return SlidingWindowDecodeOutput(tokenIds: tokenIds, timestamps: timestamps)
    }
}

/// Hybrid live-draft engine combining:
/// 1. `4.0 s` sliding-window chunk locking (`2.0 s` left / `0.5 s` right context)
///    so long dictations lock completed words permanently, evict old audio from
///    memory, and keep every decode bounded to `<= 6.5 s`.
/// 2. Immediate volatile-tail decoding (~50 ms via `NativeAccelerateTdtDecoder`)
///    starting at `0.3 s` and refreshing every `0.2 s` of new audio so words
///    appear in the live preview overlay right away rather than waiting `4.5 s`.
actor HybridSlidingWindowDraftSession: StreamingDraftSession {
    struct Configuration: Equatable, Sendable {
        var chunkSeconds: TimeInterval = 4.0
        var leftContextSeconds: TimeInterval = 2.0
        var rightContextSeconds: TimeInterval = 0.5
        var minInitialAudioSeconds: TimeInterval = ASRConstants.minimumAudioDurationSeconds
        var volatileStepSeconds: TimeInterval = 0.08

        static let `default` = Configuration()
    }

    private let decoder: any SlidingWindowChunkDecoding
    private let audioConverter = AudioConverter()
    private let chunkSamples: Int
    private let leftContextSamples: Int
    private let rightContextSamples: Int
    private let minInitialAudioSamples: Int
    private let volatileStepSamples: Int

    private var sampleBuffer: [Float] = []
    private var bufferStartIndex = 0
    private var nextChunkCenter = 0
    private var lastDecodedAbsEnd = 0
    private var committedTokens: [Int] = []
    private var committedTimestamps: [Int] = []
    private var volatileTokens: [Int] = []
    private var isCancelled = false

    init(decoder: any SlidingWindowChunkDecoding, configuration: Configuration = .default) {
        self.decoder = decoder
        let rate = Double(ASRConstants.sampleRate)
        let frameSamples = ASRConstants.samplesPerEncoderFrame
        chunkSamples = max(frameSamples, (Int((configuration.chunkSeconds * rate).rounded()) / frameSamples) * frameSamples)
        leftContextSamples = max(0, (Int((configuration.leftContextSeconds * rate).rounded()) / frameSamples) * frameSamples)
        rightContextSamples = max(0, Int((configuration.rightContextSeconds * rate).rounded()))
        minInitialAudioSamples = max(
            ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate),
            Int((configuration.minInitialAudioSeconds * rate).rounded())
        )
        volatileStepSamples = max(frameSamples, Int((configuration.volatileStepSeconds * rate).rounded()))
    }

    func append(samples: [Float], sampleRate: Double) async -> String? {
        guard !isCancelled, !Task.isCancelled, !samples.isEmpty, sampleRate > 0 else { return nil }

        let targetRate = Double(ASRConstants.sampleRate)
        let normalized: [Float]
        if sampleRate == targetRate {
            normalized = samples
        } else {
            guard let resampled = try? audioConverter.resample(samples, from: sampleRate),
                  !resampled.isEmpty else {
                return nil
            }
            normalized = resampled
        }

        sampleBuffer.append(contentsOf: normalized)
        let currentAbsEnd = bufferStartIndex + sampleBuffer.count
        var didDecode = false

        // Phase A: Commit completed 4.0 s chunks (each with 2.0 s left and 0.5 s right context).
        while currentAbsEnd >= nextChunkCenter + chunkSamples + rightContextSamples {
            guard !isCancelled, !Task.isCancelled else { return nil }

            let windowStartAbs = max(0, nextChunkCenter - leftContextSamples)
            let windowEndAbs = nextChunkCenter + chunkSamples + rightContextSamples
            let startIdx = windowStartAbs - bufferStartIndex
            let endIdx = windowEndAbs - bufferStartIndex
            guard startIdx >= 0, endIdx <= sampleBuffer.count, startIdx < endIdx else { break }

            let slice = Array(sampleBuffer[startIdx..<endIdx])
            let frameOffset = windowStartAbs / ASRConstants.samplesPerEncoderFrame
            guard let rawOutput = try? await decoder.decodeWindow(
                samples: slice,
                isLastChunk: false,
                globalFrameOffset: frameOffset
            ) else {
                break
            }
            guard !isCancelled, !Task.isCancelled else { return nil }

            let filtered = Self.filteringUnknownTokens(from: rawOutput, unknownTokenIds: decoder.unknownTokenIds)
            let committed = SlidingWindowDecodeOutput(tokenIds: committedTokens, timestamps: committedTimestamps)
            let drop = Self.overlapDropCount(
                committed: committed,
                window: filtered,
                vocabulary: decoder.vocabulary,
                punctuationTokenIds: decoder.punctuationTokenIds
            )
            let newTokens = Array(filtered.tokenIds.dropFirst(drop))
            let newTimestamps = Array(filtered.timestamps.dropFirst(drop))

            let centerEndFrame = (nextChunkCenter + chunkSamples) / ASRConstants.samplesPerEncoderFrame
            let commitCount = Self.wordBoundaryCommitCount(
                tokens: newTokens,
                timestamps: newTimestamps,
                centerEndFrame: centerEndFrame,
                vocabulary: decoder.vocabulary,
                punctuationTokenIds: decoder.punctuationTokenIds
            )
            if commitCount > 0 {
                committedTokens.append(contentsOf: newTokens.prefix(commitCount))
                committedTimestamps.append(contentsOf: newTimestamps.prefix(commitCount))
            }
            volatileTokens = Array(newTokens.dropFirst(commitCount))
            lastDecodedAbsEnd = windowEndAbs
            didDecode = true

            nextChunkCenter += chunkSamples
            trimSampleBuffer()
        }

        // Phase B: Decode the bounded growing volatile tail ([left 2.0 s ..< now], <= 6.5 s)
        // so words stream immediately from ~0.3 s and between 4.0 s chunk locks.
        if currentAbsEnd >= minInitialAudioSamples,
           currentAbsEnd - lastDecodedAbsEnd >= volatileStepSamples {
            guard !isCancelled, !Task.isCancelled else { return nil }

            let windowStartAbs = max(0, nextChunkCenter - leftContextSamples)
            let startIdx = windowStartAbs - bufferStartIndex
            let endIdx = currentAbsEnd - bufferStartIndex
            if startIdx >= 0, endIdx <= sampleBuffer.count, endIdx - startIdx >= minInitialAudioSamples {
                let slice = Array(sampleBuffer[startIdx..<endIdx])
                let frameOffset = windowStartAbs / ASRConstants.samplesPerEncoderFrame
                if let rawOutput = try? await decoder.decodeWindow(
                    samples: slice,
                    isLastChunk: true,
                    globalFrameOffset: frameOffset
                ), !isCancelled, !Task.isCancelled {
                    let filtered = Self.filteringUnknownTokens(from: rawOutput, unknownTokenIds: decoder.unknownTokenIds)
                    let committed = SlidingWindowDecodeOutput(tokenIds: committedTokens, timestamps: committedTimestamps)
                    let drop = Self.overlapDropCount(
                        committed: committed,
                        window: filtered,
                        vocabulary: decoder.vocabulary,
                        punctuationTokenIds: decoder.punctuationTokenIds
                    )
                    volatileTokens = Array(filtered.tokenIds.dropFirst(drop))
                    lastDecodedAbsEnd = currentAbsEnd
                    didDecode = true
                }
            }
        }

        guard didDecode else { return nil }
        let rendered = Self.renderText(
            committedTokens: committedTokens,
            volatileTokens: volatileTokens,
            vocabulary: decoder.vocabulary
        )
        let sanitized = TranscriptOutputClassifier.clean(rendered)
        return sanitized.isEmpty ? nil : sanitized
    }

    func cancel() async {
        isCancelled = true
        sampleBuffer.removeAll(keepingCapacity: false)
        committedTokens.removeAll(keepingCapacity: false)
        committedTimestamps.removeAll(keepingCapacity: false)
        volatileTokens.removeAll(keepingCapacity: false)
    }

    /// Exposed for white-box tests verifying bounded sample buffer memory across long dictations.
    var bufferedSampleCount: Int { sampleBuffer.count }

    private func trimSampleBuffer() {
        let keepFromAbs = max(0, nextChunkCenter - leftContextSamples)
        let dropCount = max(0, keepFromAbs - bufferStartIndex)
        if dropCount > 0, dropCount <= sampleBuffer.count {
            sampleBuffer.removeFirst(dropCount)
            bufferStartIndex += dropCount
        }
    }

    // MARK: - Pure Token Alignment & Word-Boundary Helpers

    static func filteringUnknownTokens(
        from output: SlidingWindowDecodeOutput,
        unknownTokenIds: Set<Int>
    ) -> SlidingWindowDecodeOutput {
        let count = min(output.tokenIds.count, output.timestamps.count)
        guard !output.tokenIds.isEmpty, !output.timestamps.isEmpty else {
            return SlidingWindowDecodeOutput(tokenIds: [], timestamps: [])
        }
        if unknownTokenIds.isEmpty, output.tokenIds.count == output.timestamps.count {
            return output
        }
        var tokenIds: [Int] = []
        var timestamps: [Int] = []
        tokenIds.reserveCapacity(count)
        timestamps.reserveCapacity(count)
        for index in 0..<count where !unknownTokenIds.contains(output.tokenIds[index]) {
            tokenIds.append(output.tokenIds[index])
            timestamps.append(output.timestamps[index])
        }
        return SlidingWindowDecodeOutput(tokenIds: tokenIds, timestamps: timestamps)
    }

    /// Finds how many leading tokens of `window` are already covered by
    /// `committed`, using temporal-bounded token sequence matching before
    /// falling back to global encoder-frame timestamps.
    static func overlapDropCount(
        committed: SlidingWindowDecodeOutput,
        window: SlidingWindowDecodeOutput,
        vocabulary: [Int: String],
        punctuationTokenIds: Set<Int>
    ) -> Int {
        guard !committed.tokenIds.isEmpty, !window.tokenIds.isEmpty,
              committed.tokenIds.count == committed.timestamps.count,
              window.tokenIds.count == window.timestamps.count else {
            return 0
        }

        let lastCommittedFrame = committed.timestamps[committed.timestamps.count - 1]
        let lastCommittedToken = committed.tokenIds[committed.tokenIds.count - 1]

        // Stage 1: Exact multi-token suffix of `committed` (length >= 2) aligned
        // anywhere in `window` within a tight global-frame tolerance.
        let maxDirectLen = min(12, min(committed.tokenIds.count, window.tokenIds.count))
        if maxDirectLen >= 2 {
            for len in stride(from: maxDirectLen, through: 2, by: -1) {
                if let bestStart = bestAlignedWindowStart(
                    committed: committed,
                    committedEnd: committed.tokenIds.count,
                    length: len,
                    window: window,
                    tolerance: 12
                ) {
                    var drop = bestStart + len
                    if drop < window.tokenIds.count,
                       window.tokenIds[drop] == lastCommittedToken,
                       punctuationTokenIds.contains(window.tokenIds[drop]) {
                        drop += 1
                    }
                    return drop
                }
            }
        }

        // Stage 2: Match a multi-token suffix ending 1-2 tokens earlier in `committed`
        // BEFORE falling back to single-token matching, so trailing punctuation changes
        // or seam-word re-tokenization never misfire against a later punctuation mark.
        for skip in 1...2 where committed.tokenIds.count - skip >= 2 {
            let prefixEnd = committed.tokenIds.count - skip
            let maxLen = min(10, min(prefixEnd, window.tokenIds.count))
            for len in stride(from: maxLen, through: 2, by: -1) {
                if let bestStart = bestAlignedWindowStart(
                    committed: committed,
                    committedEnd: prefixEnd,
                    length: len,
                    window: window,
                    tolerance: 10
                ) {
                    var drop = bestStart + len
                    while drop < window.tokenIds.count, window.timestamps[drop] <= lastCommittedFrame + 2 {
                        drop += 1
                    }
                    drop = skippingStrayLeadingContinuations(
                        from: drop,
                        window: window,
                        lastCommittedFrame: lastCommittedFrame,
                        vocabulary: vocabulary,
                        punctuationTokenIds: punctuationTokenIds
                    )
                    return drop
                }
            }
        }

        // Stage 2b: Tight single-token match for non-punctuation words only (never
        // allow a lone `.` or `,` to wipe out the volatile tail).
        if !punctuationTokenIds.contains(lastCommittedToken),
           let bestStart = bestAlignedWindowStart(
               committed: committed,
               committedEnd: committed.tokenIds.count,
               length: 1,
               window: window,
               tolerance: 3
           ) {
            return bestStart + 1
        }

        // Stage 3: Timestamp fallback (e.g., > 2 s silence separating the committed
        // tail from the current window).
        var drop = 0
        while drop < window.timestamps.count, window.timestamps[drop] <= lastCommittedFrame {
            drop += 1
        }
        if drop > 0 {
            drop = skippingStrayLeadingContinuations(
                from: drop,
                window: window,
                lastCommittedFrame: lastCommittedFrame,
                vocabulary: vocabulary,
                punctuationTokenIds: punctuationTokenIds
            )
            if drop < window.tokenIds.count,
               window.tokenIds[drop] == lastCommittedToken,
               punctuationTokenIds.contains(window.tokenIds[drop]) {
                drop += 1
            }
        }
        return drop
    }

    /// Returns the number of leading tokens from a completed chunk's new tokens
    /// that fall cleanly before `centerEndFrame` and end on a whole word boundary
    /// so partially spoken words at the `4.0 s` boundary remain in the volatile tail.
    static func wordBoundaryCommitCount(
        tokens: [Int],
        timestamps: [Int],
        centerEndFrame: Int,
        vocabulary: [Int: String],
        punctuationTokenIds: Set<Int>
    ) -> Int {
        guard !tokens.isEmpty, tokens.count == timestamps.count else { return 0 }
        guard let initialCut = timestamps.firstIndex(where: { $0 > centerEndFrame }) else {
            return tokens.count
        }
        guard initialCut > 0 else { return 0 }

        // If the first right-context token already opens a new word, `initialCut`
        // is already a clean word boundary.
        if isWordStart(tokens[initialCut], vocabulary: vocabulary),
           !punctuationTokenIds.contains(tokens[initialCut]) {
            return initialCut
        }

        // Otherwise walk back to the start of the word crossing `centerEndFrame`
        // (bounding the walk for unspaced vocabularies without `▁` markers).
        var cut = initialCut - 1
        let minCut = max(0, initialCut - 8)
        while cut > minCut {
            if isWordStart(tokens[cut], vocabulary: vocabulary) {
                return cut
            }
            cut -= 1
        }
        if isWordStart(tokens[cut], vocabulary: vocabulary) {
            return cut
        }
        return initialCut
    }

    static func renderText(
        committedTokens: [Int],
        volatileTokens: [Int],
        vocabulary: [Int: String]
    ) -> String {
        var pieces: [String] = []
        pieces.reserveCapacity(committedTokens.count + volatileTokens.count)
        for tokenId in committedTokens {
            if let piece = vocabulary[tokenId], !piece.isEmpty {
                pieces.append(piece)
            }
        }
        for tokenId in volatileTokens {
            if let piece = vocabulary[tokenId], !piece.isEmpty {
                pieces.append(piece)
            }
        }
        return pieces.joined()
            .replacingOccurrences(of: ASRConstants.sentencePieceWordBoundary, with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func bestAlignedWindowStart(
        committed: SlidingWindowDecodeOutput,
        committedEnd: Int,
        length: Int,
        window: SlidingWindowDecodeOutput,
        tolerance: Int
    ) -> Int? {
        let committedStart = committedEnd - length
        let lastCommittedTimestamp = committed.timestamps[committedEnd - 1]
        let maxStart = window.tokenIds.count - length
        var bestStart: Int?
        var bestDelta = Int.max

        for wStart in 0...maxStart {
            var matched = true
            for step in 0..<length {
                if committed.tokenIds[committedStart + step] != window.tokenIds[wStart + step]
                    || abs(committed.timestamps[committedStart + step] - window.timestamps[wStart + step]) > tolerance {
                    matched = false
                    break
                }
            }
            if matched {
                let edgeDelta = abs(lastCommittedTimestamp - window.timestamps[wStart + length - 1])
                if edgeDelta < bestDelta {
                    bestDelta = edgeDelta
                    bestStart = wStart
                }
            }
        }
        return bestStart
    }

    private static func skippingStrayLeadingContinuations(
        from initialDrop: Int,
        window: SlidingWindowDecodeOutput,
        lastCommittedFrame: Int,
        vocabulary: [Int: String],
        punctuationTokenIds: Set<Int>
    ) -> Int {
        var drop = initialDrop
        while drop < window.tokenIds.count,
              window.timestamps[drop] <= lastCommittedFrame + 4,
              !isWordStart(window.tokenIds[drop], vocabulary: vocabulary),
              !punctuationTokenIds.contains(window.tokenIds[drop]) {
            drop += 1
        }
        return drop
    }

    private static func isWordStart(_ tokenId: Int, vocabulary: [Int: String]) -> Bool {
        guard let piece = vocabulary[tokenId] else { return false }
        return piece.hasPrefix(ASRConstants.sentencePieceWordBoundary) || piece.hasPrefix(" ")
    }
}
