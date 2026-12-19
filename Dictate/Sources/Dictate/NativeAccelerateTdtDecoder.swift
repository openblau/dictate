import Accelerate
import CoreML
import CryptoKit
import FluidAudio
import Foundation

/// Native Accelerate/AMX implementation of Parakeet Ultra's TDT LSTM Decoder
/// and Joint network, reading the exact weights from the bundled `.mlmodelc`
/// weight blobs. Eliminates Core ML per-step dispatches, pre-projects all
/// encoder frames zero-copy in a single GEMM, fuses LSTM `[W_ih | W_hh]`,
/// runs L2-resident parallel AMX slices for the joint head, reuses scratch &
/// `MLMultiArray` buffers, skips softmax on blanks, and omits unused top-K sorting.
final class NativeAccelerateTdtDecoder: Sendable {
    struct DecodedWindow: Sendable {
        let tokenIds: [Int]
        let timestamps: [Int]
        let confidences: [Float]
        let durations: [Int]
    }

    static let vocabSize = 8_193 // 8,192 SentencePiece tokens + blankId (8,192)
    static let blankId = 8_192
    static let durationBinCount = 5
    static let jointOutputSize = 8_198 // vocabSize + durationBinCount
    static let encoderDim = 1_024
    static let decoderDim = 640
    static let lstmInputDim = 1_280 // 2 * 640 ([x | h])
    static let gateDim = 2_560 // 4 * 640 (i, f, o, g)
    static let maxEncoderFrames = 200
    static let jointSlices = 8
    static let durationBins = [0, 1, 2, 3, 4]
    static let maxSymbolsPerStep = 10
    static let maxTokensPerChunk = 150
    static let consecutiveBlankLimit = 5
    static let chunkSamples = 239_360 // 14.96 s (187 encoder frames)
    static let chunkStrideSamples = 207_360 // 12.96 s (2.0 s overlap)

    // Decoder weights (fp32 converted once from Core ML fp16 weight.bin)
    let embed: [Float] // [8193, 640]
    let wFused0: [Float] // [2560, 1280] = [wIH0 | wHH0] per row
    let bias0: [Float] // [2560]
    let wFused1: [Float] // [2560, 1280] = [wIH1 | wHH1] per row
    let bias1: [Float] // [2560]

    // Joint weights
    let wEnc: [Float] // [640, 1024]
    let bEnc: [Float] // [640]
    let wPred: [Float] // [640, 640]
    let bPred: [Float] // [640]
    let wJoint: [Float] // [8198, 640]
    let bJoint: [Float] // [8198]

    let vocabulary: [Int: String]
    let unknownTokenIds: Set<Int>
    let punctuationTokenIds: Set<Int>
    let scratchPool = NativeTdtScratchPool()

    init?(modelDirectory: URL, vocabulary: [Int: String]) {
        let decoderWeightURL = modelDirectory
            .appendingPathComponent("Decoder.mlmodelc")
            .appendingPathComponent("weights")
            .appendingPathComponent("weight.bin")
        let jointWeightURL = modelDirectory
            .appendingPathComponent("JointDecisionv3.mlmodelc")
            .appendingPathComponent("weights")
            .appendingPathComponent("weight.bin")

        guard let decoderData = try? Data(contentsOf: decoderWeightURL),
              let jointData = try? Data(contentsOf: jointWeightURL) else {
            return nil
        }

        let decoderExpectedCounts = [
            Self.vocabSize * Self.decoderDim,
            Self.gateDim * Self.decoderDim,
            Self.gateDim * Self.decoderDim,
            Self.gateDim,
            Self.gateDim * Self.decoderDim,
            Self.gateDim * Self.decoderDim,
            Self.gateDim,
        ]
        let jointExpectedCounts = [
            Self.decoderDim * Self.encoderDim,
            Self.decoderDim,
            Self.decoderDim * Self.decoderDim,
            Self.decoderDim,
            Self.jointOutputSize * Self.decoderDim,
            Self.jointOutputSize,
        ]

        guard let decBlobs = Self.loadFP16Blobs(from: decoderData, expectedCounts: decoderExpectedCounts),
              let jntBlobs = Self.loadFP16Blobs(from: jointData, expectedCounts: jointExpectedCounts) else {
            return nil
        }

        embed = decBlobs[0]
        wFused0 = Self.fuseHorizontal(left: decBlobs[1], right: decBlobs[2], rows: Self.gateDim, cols: Self.decoderDim)
        bias0 = decBlobs[3]
        wFused1 = Self.fuseHorizontal(left: decBlobs[4], right: decBlobs[5], rows: Self.gateDim, cols: Self.decoderDim)
        bias1 = decBlobs[6]

        wEnc = jntBlobs[0]
        bEnc = jntBlobs[1]
        wPred = jntBlobs[2]
        bPred = jntBlobs[3]
        wJoint = jntBlobs[4]
        bJoint = jntBlobs[5]

        self.vocabulary = vocabulary
        unknownTokenIds = Set(
            vocabulary.compactMap { $0.value == ASRConstants.sentencePieceUnknownToken ? $0.key : nil }
        )
        punctuationTokenIds = ASRConstants.punctuationTokenIds(in: vocabulary)
    }

    /// Runs `Preprocessor.mlmodelc` + `Encoder.mlmodelc` (ANE) + native
    /// Accelerate TDT decoding for a single `<= 15.0 s` audio window.
    func transcribeWindow(
        samples: ArraySlice<Float>,
        models: AsrModels,
        isLastChunk: Bool,
        globalFrameOffset: Int = 0
    ) async throws -> DecodedWindow {
        guard let encoderModel = models.encoder else {
            throw ASRError.notInitialized
        }
        guard !samples.isEmpty else {
            return DecodedWindow(tokenIds: [], timestamps: [], confidences: [], durations: [])
        }

        let scratch = try scratchPool.checkout()
        defer { scratchPool.checkin(scratch) }

        let originalLength = min(samples.count, ASRConstants.maxModelSamples)
        let alignedLength = min(
            ASRConstants.maxModelSamples,
            ((originalLength + ASRConstants.samplesPerEncoderFrame - 1)
                / ASRConstants.samplesPerEncoderFrame) * ASRConstants.samplesPerEncoderFrame
        )
        let audioPtr = scratch.audioArray.dataPointer.assumingMemoryBound(to: Float.self)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                audioPtr.update(from: base, count: originalLength)
            }
        }
        if originalLength < scratch.lastFilledLength {
            audioPtr.advanced(by: originalLength).initialize(
                repeating: 0,
                count: scratch.lastFilledLength - originalLength
            )
        }
        scratch.lastFilledLength = originalLength
        scratch.lengthArray[0] = NSNumber(value: alignedLength)

        try Task.checkCancellation()
        let prepOutput = try await models.preprocessor.prediction(from: scratch.prepInput)
        guard let melFeature = prepOutput.featureValue(for: "mel"),
              let melLenFeature = prepOutput.featureValue(for: "mel_length") else {
            throw ASRError.processingFailed("Invalid preprocessor output")
        }
        let encInput = try MLDictionaryFeatureProvider(dictionary: [
            "mel": melFeature,
            "mel_length": melLenFeature,
        ])

        try Task.checkCancellation()
        let encOutput = try await encoderModel.prediction(from: encInput)
        guard let encoderArray = encOutput.featureValue(for: "encoder")?.multiArrayValue,
              let encoderLenArray = encOutput.featureValue(for: "encoder_length")?.multiArrayValue else {
            throw ASRError.processingFailed("Invalid encoder output")
        }
        let encoderSequenceLength = encoderLenArray[0].intValue
        let actualAudioFrames = (alignedLength + ASRConstants.samplesPerEncoderFrame - 1)
            / ASRConstants.samplesPerEncoderFrame

        let request = NativeTdtDecodeRequest(
            encoderOutput: encoderArray,
            encoderSequenceLength: encoderSequenceLength,
            actualAudioFrames: actualAudioFrames,
            isLastChunk: isLastChunk,
            globalFrameOffset: globalFrameOffset
        )
        return try decodeEncoderOutput(request, scratch: scratch)
    }

    /// Transcribes `samples` of arbitrary length using native TDT decoding,
    /// reusing cached decodes of immutable completed `chunkSamples` windows
    /// within the same dictation session when `chunkCache` is provided.
    func transcribeSamples(
        _ samples: [Float],
        models: AsrModels,
        chunkCache: SessionChunkCache? = nil
    ) async throws -> (text: String, metadata: TranscriptionMetadata) {
        let start = CFAbsoluteTimeGetCurrent()
        let merged: DecodedWindow = if samples.count <= ASRConstants.maxModelSamples {
            try await transcribeWindow(
                samples: samples[...],
                models: models,
                isLastChunk: true,
                globalFrameOffset: 0
            )
        } else {
            try await transcribeMultiChunk(samples, models: models, chunkCache: chunkCache)
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        return buildResult(from: merged, processingTime: elapsed)
    }

    private func transcribeMultiChunk(
        _ samples: [Float],
        models: AsrModels,
        chunkCache: SessionChunkCache?
    ) async throws -> DecodedWindow {
        var allTokens: [Int] = []
        var allTimestamps: [Int] = []
        var allConfidences: [Float] = []
        var allDurations: [Int] = []

        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + Self.chunkSamples)
            let isLast = end >= samples.count
            let frameOffset = offset / ASRConstants.samplesPerEncoderFrame
            let slice = samples[offset..<end]

            let window: DecodedWindow
            if !isLast, slice.count == Self.chunkSamples, let chunkCache {
                let key = Self.chunkDigest(samples: slice, frameOffset: frameOffset)
                if let cached = chunkCache.get(key) {
                    window = cached
                } else {
                    let decoded = try await transcribeWindow(
                        samples: slice,
                        models: models,
                        isLastChunk: false,
                        globalFrameOffset: frameOffset
                    )
                    chunkCache.set(decoded, for: key)
                    window = decoded
                }
            } else {
                window = try await transcribeWindow(
                    samples: slice,
                    models: models,
                    isLastChunk: isLast,
                    globalFrameOffset: frameOffset
                )
            }

            if allTokens.isEmpty {
                allTokens = window.tokenIds
                allTimestamps = window.timestamps
                allConfidences = window.confidences
                allDurations = window.durations
            } else if !window.tokenIds.isEmpty {
                let drop = Self.overlapDropCount(
                    previousTokens: allTokens,
                    previousTimestamps: allTimestamps,
                    currentTokens: window.tokenIds,
                    currentTimestamps: window.timestamps,
                    punctuationTokenIds: punctuationTokenIds
                )
                if drop < window.tokenIds.count {
                    allTokens.append(contentsOf: window.tokenIds[drop...])
                    allTimestamps.append(contentsOf: window.timestamps[drop...])
                    allConfidences.append(contentsOf: window.confidences[drop...])
                    allDurations.append(contentsOf: window.durations[drop...])
                }
            }

            if isLast { break }
            offset += Self.chunkStrideSamples
        }
        return DecodedWindow(
            tokenIds: allTokens,
            timestamps: allTimestamps,
            confidences: allConfidences,
            durations: allDurations
        )
    }

    // MARK: - Post-Processing & Chunk Merge

    private func buildResult(
        from window: DecodedWindow,
        processingTime: TimeInterval
    ) -> (text: String, metadata: TranscriptionMetadata) {
        var tokenIds: [Int] = []
        var timestamps: [Int] = []
        var confidences: [Float] = []
        var durations: [Int] = []
        tokenIds.reserveCapacity(window.tokenIds.count)
        timestamps.reserveCapacity(window.tokenIds.count)
        confidences.reserveCapacity(window.tokenIds.count)
        durations.reserveCapacity(window.tokenIds.count)

        for idx in window.tokenIds.indices {
            let tid = window.tokenIds[idx]
            if unknownTokenIds.contains(tid) { continue }
            tokenIds.append(tid)
            timestamps.append(window.timestamps[idx])
            confidences.append(window.confidences[idx])
            durations.append(window.durations[idx])
        }

        guard !tokenIds.isEmpty else {
            return ("", TranscriptionMetadata(
                confidence: 0.1,
                tokenTimings: [],
                appliedVocabularyTerms: [],
                processingTime: processingTime,
                usedSecondPass: false
            ))
        }

        var pieces: [String] = []
        pieces.reserveCapacity(tokenIds.count)
        for tid in tokenIds {
            if let piece = vocabulary[tid], !piece.isEmpty {
                pieces.append(piece)
            }
        }
        let text = pieces.joined()
            .replacingOccurrences(of: ASRConstants.sentencePieceWordBoundary, with: " ")
            .trimmingCharacters(in: .whitespaces)

        let meanConf = confidences.reduce(0, +) / Float(confidences.count)
        let confidence = max(0.1, min(1.0, meanConf))

        let order = tokenIds.indices.sorted { timestamps[$0] < timestamps[$1] }
        let frameDuration = ASRConstants.secondsPerEncoderFrame
        var timings: [TranscriptTokenTiming] = []
        timings.reserveCapacity(order.count)
        for pos in order.indices {
            let index = order[pos]
            let frameIndex = max(0, timestamps[index] - 1)
            let startTime = TimeInterval(frameIndex) * frameDuration
            let endTime: TimeInterval
            if durations[index] > 0 {
                endTime = startTime + max(TimeInterval(durations[index]) * frameDuration, frameDuration)
            } else if pos + 1 < order.count {
                let nextFrame = max(0, timestamps[order[pos + 1]] - 1)
                endTime = max(TimeInterval(nextFrame) * frameDuration, startTime + frameDuration)
            } else {
                endTime = startTime + frameDuration
            }
            let rawToken = vocabulary[tokenIds[index]] ?? "token_\(tokenIds[index])"
            let normalized = rawToken.replacingOccurrences(of: ASRConstants.sentencePieceWordBoundary, with: " ")
            timings.append(TranscriptTokenTiming(
                token: normalized,
                tokenId: tokenIds[index],
                startTime: startTime,
                endTime: max(endTime, startTime + 0.001),
                confidence: confidences[index]
            ))
        }

        let metadata = TranscriptionMetadata(
            confidence: confidence,
            tokenTimings: timings,
            appliedVocabularyTerms: [],
            processingTime: processingTime,
            usedSecondPass: false
        )
        return (text, metadata)
    }

    private static func overlapDropCount(
        previousTokens: [Int],
        previousTimestamps: [Int],
        currentTokens: [Int],
        currentTimestamps: [Int],
        punctuationTokenIds: Set<Int>
    ) -> Int {
        var removed = 0
        if let prevLast = previousTokens.last, let currFirst = currentTokens.first,
           prevLast == currFirst, punctuationTokenIds.contains(currFirst) {
            removed = 1
        }
        let remCurrent = currentTokens.count - removed
        guard remCurrent > 0 else { return removed }

        let maxOverlap = min(12, min(previousTokens.count, remCurrent))
        let frameTolerance = 15
        for len in stride(from: maxOverlap, through: 1, by: -1) {
            var matched = true
            for step in 0..<len {
                let prevIndex = previousTokens.count - len + step
                let currIndex = removed + step
                if previousTokens[prevIndex] != currentTokens[currIndex]
                    || abs(previousTimestamps[prevIndex] - currentTimestamps[currIndex]) > frameTolerance {
                    matched = false
                    break
                }
            }
            if matched {
                return removed + len
            }
        }
        if let lastTs = previousTimestamps.last {
            var drop = removed
            while drop < currentTimestamps.count, currentTimestamps[drop] <= lastTs {
                drop += 1
            }
            return drop
        }
        return removed
    }

    private static func chunkDigest(samples: ArraySlice<Float>, frameOffset: Int) -> Data {
        var hasher = SHA256()
        var offsetLE = frameOffset.littleEndian
        withUnsafeBytes(of: &offsetLE) { hasher.update(bufferPointer: $0) }
        samples.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return Data(hasher.finalize())
    }

    private static func fuseHorizontal(left: [Float], right: [Float], rows: Int, cols: Int) -> [Float] {
        var fused = [Float](repeating: 0, count: rows * cols * 2)
        fused.withUnsafeMutableBufferPointer { dstBuf in
            left.withUnsafeBufferPointer { lBuf in
                right.withUnsafeBufferPointer { rBuf in
                    guard let dst = dstBuf.baseAddress,
                          let leftPtr = lBuf.baseAddress,
                          let rightPtr = rBuf.baseAddress else { return }
                    for row in 0..<rows {
                        let outRow = dst.advanced(by: row * cols * 2)
                        outRow.update(from: leftPtr.advanced(by: row * cols), count: cols)
                        outRow.advanced(by: cols).update(from: rightPtr.advanced(by: row * cols), count: cols)
                    }
                }
            }
        }
        return fused
    }

    private static func loadFP16Blobs(from data: Data, expectedCounts: [Int]) -> [[Float]]? {
        guard data.count >= 64 else { return nil }
        var blobs: [[Float]] = []
        blobs.reserveCapacity(expectedCounts.count)
        var metaOffset = 64

        for expectedCount in expectedCounts {
            guard metaOffset + 64 <= data.count else { return nil }
            let sentinel = readUInt32LE(data, at: metaOffset)
            let dtype = readUInt32LE(data, at: metaOffset + 4)
            let sizeBytes = Int(readUInt64LE(data, at: metaOffset + 8))
            let dataOffset = Int(readUInt64LE(data, at: metaOffset + 16))

            // Core ML MIL blob header sentinel (0xDEADBEEF) & fp16 dtype (1)
            guard sentinel == 0xDEAD_BEEF,
                  dtype == 1,
                  sizeBytes == expectedCount * 2,
                  dataOffset >= 0,
                  dataOffset + sizeBytes <= data.count else {
                return nil
            }

            var fp32 = [Float](repeating: 0, count: expectedCount)
            data.withUnsafeBytes { srcRaw in
                fp32.withUnsafeMutableBytes { dstRaw in
                    guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcBase.advanced(by: dataOffset)),
                        height: 1,
                        width: vImagePixelCount(expectedCount),
                        rowBytes: sizeBytes
                    )
                    var dst = vImage_Buffer(
                        data: dstBase,
                        height: 1,
                        width: vImagePixelCount(expectedCount),
                        rowBytes: expectedCount * 4
                    )
                    vImageConvert_Planar16FtoPlanarF(&src, &dst, 0)
                }
            }
            blobs.append(fp32)

            let rawEnd = dataOffset + sizeBytes
            metaOffset = ((rawEnd + 63) / 64) * 64
        }
        return blobs
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(data, at: offset))
            | (UInt64(readUInt32LE(data, at: offset + 4)) << 32)
    }
}

/// Session-scoped memoization cache for completed immutable 15 s audio windows
/// within a single live dictation session. Cleared on `LiveTranscriptionPreview.cleanup()`.
final class SessionChunkCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Data: NativeAccelerateTdtDecoder.DecodedWindow] = [:]
    private var insertionOrder: [Data] = []
    private let maxEntries: Int

    init(maxEntries: Int = 8) {
        self.maxEntries = maxEntries
    }

    func get(_ key: Data) -> NativeAccelerateTdtDecoder.DecodedWindow? {
        lock.withLock { entries[key] }
    }

    func set(_ value: NativeAccelerateTdtDecoder.DecodedWindow, for key: Data) {
        lock.withLock {
            if entries[key] == nil {
                insertionOrder.append(key)
                if insertionOrder.count > maxEntries {
                    let oldest = insertionOrder.removeFirst()
                    entries.removeValue(forKey: oldest)
                }
            }
            entries[key] = value
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll(keepingCapacity: false)
            insertionOrder.removeAll(keepingCapacity: false)
        }
    }
}
