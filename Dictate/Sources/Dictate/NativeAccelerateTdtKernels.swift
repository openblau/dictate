import Accelerate
import CoreML
import FluidAudio
import Foundation

// swiftlint:disable function_parameter_count
@_silgen_name("cblas_sgemm$NEWLAPACK")
private func dictateCblasSgemm(
    _ order: Int32, _ transA: Int32, _ transB: Int32,
    _ rowsM: Int32, _ colsN: Int32, _ innerK: Int32,
    _ alpha: Float,
    _ matrixA: UnsafePointer<Float>, _ lda: Int32,
    _ matrixB: UnsafePointer<Float>, _ ldb: Int32,
    _ beta: Float,
    _ matrixC: UnsafeMutablePointer<Float>, _ ldc: Int32
)

@_silgen_name("cblas_sgemv$NEWLAPACK")
private func dictateCblasSgemv(
    _ order: Int32, _ trans: Int32,
    _ rowsM: Int32, _ colsN: Int32,
    _ alpha: Float,
    _ matrixA: UnsafePointer<Float>, _ lda: Int32,
    _ vectorX: UnsafePointer<Float>, _ incX: Int32,
    _ beta: Float,
    _ vectorY: UnsafeMutablePointer<Float>, _ incY: Int32
)
// swiftlint:enable function_parameter_count

private let cblasRowMajor: Int32 = 101
private let cblasNoTrans: Int32 = 111
private let cblasTrans: Int32 = 112

struct NativeTdtDecodeRequest {
    let encoderOutput: MLMultiArray
    let encoderSequenceLength: Int
    let actualAudioFrames: Int
    let isLastChunk: Bool
    let globalFrameOffset: Int
}

final class NativeTdtWindowScratch: @unchecked Sendable {
    let audioArray: MLMultiArray
    let lengthArray: MLMultiArray
    let prepInput: MLDictionaryFeatureProvider
    var lastFilledLength: Int = ASRConstants.maxModelSamples

    var encProj: [Float]
    var hidden0: [Float]
    var cell0: [Float]
    var hidden1: [Float]
    var cell1: [Float]
    var lstmInput: [Float]
    var gates: [Float]
    var predProj: [Float]
    var jointHidden: [Float]
    var logits: [Float]
    var sliceBestVal: [Float]
    var sliceBestIdx: [Int]

    init() throws {
        audioArray = try MLMultiArray(
            shape: [1, NSNumber(value: ASRConstants.maxModelSamples)],
            dataType: .float32
        )
        let audioPtr = audioArray.dataPointer.assumingMemoryBound(to: Float.self)
        audioPtr.initialize(repeating: 0, count: ASRConstants.maxModelSamples)

        lengthArray = try MLMultiArray(shape: [1], dataType: .int32)
        lengthArray[0] = NSNumber(value: ASRConstants.maxModelSamples)
        prepInput = try MLDictionaryFeatureProvider(dictionary: [
            "audio_signal": MLFeatureValue(multiArray: audioArray),
            "audio_length": MLFeatureValue(multiArray: lengthArray),
        ])

        encProj = [Float](
            repeating: 0,
            count: NativeAccelerateTdtDecoder.maxEncoderFrames * NativeAccelerateTdtDecoder.decoderDim
        )
        hidden0 = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        cell0 = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        hidden1 = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        cell1 = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        lstmInput = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.lstmInputDim)
        gates = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.gateDim)
        predProj = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        jointHidden = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.decoderDim)
        logits = [Float](repeating: 0, count: NativeAccelerateTdtDecoder.jointOutputSize)
        sliceBestVal = [Float](repeating: -.greatestFiniteMagnitude, count: NativeAccelerateTdtDecoder.jointSlices)
        sliceBestIdx = [Int](repeating: NativeAccelerateTdtDecoder.blankId, count: NativeAccelerateTdtDecoder.jointSlices)
    }

    func resetLSTMState() {
        hidden0.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        cell0.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        hidden1.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        cell1.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
    }
}

final class NativeTdtScratchPool: @unchecked Sendable {
    private let lock = NSLock()
    private var available: [NativeTdtWindowScratch] = []

    func checkout() throws -> NativeTdtWindowScratch {
        if let existing = lock.withLock({ available.popLast() }) {
            return existing
        }
        return try NativeTdtWindowScratch()
    }

    func checkin(_ scratch: NativeTdtWindowScratch) {
        lock.withLock {
            if available.count < 4 {
                available.append(scratch)
            }
        }
    }
}

extension NativeAccelerateTdtDecoder {
    func decodeEncoderOutput(
        _ request: NativeTdtDecodeRequest,
        scratch: NativeTdtWindowScratch
    ) throws -> DecodedWindow {
        guard request.encoderSequenceLength > 1 else {
            return DecodedWindow(tokenIds: [], timestamps: [], confidences: [], durations: [])
        }
        let effectiveSequenceLength = try projectEncoderFrames(request: request, scratch: scratch)
        guard effectiveSequenceLength > 0 else {
            return DecodedWindow(tokenIds: [], timestamps: [], confidences: [], durations: [])
        }

        scratch.resetLSTMState()
        runDecoderAndPredProj(token: Self.blankId, scratch: scratch)

        var output = WindowAccumulator()
        output.reserveCapacity(64)

        let lastTimestep = effectiveSequenceLength - 1
        var timeIndex = 0
        var lastEmissionTimestamp = -1
        var emissionsAtThisTimestamp = 0
        var tokensProcessed = 0

        while timeIndex < effectiveSequenceLength {
            var safeTime = min(timeIndex, lastTimestep)
            var step = runJointStep(frameIndex: safeTime, scratch: scratch)
            var label = step.tokenId
            var score = step.probability
            var duration = Self.durationBins[step.durationBin]
            var isBlank = (label == Self.blankId)

            if !isBlank, duration == 0,
               timeIndex == lastEmissionTimestamp,
               emissionsAtThisTimestamp >= 1 {
                duration = 1
            }
            if isBlank, duration == 0 {
                duration = 1
            }

            var emissionFrame = timeIndex
            timeIndex += duration
            safeTime = min(timeIndex, lastTimestep)
            var active = timeIndex < effectiveSequenceLength
            var advanceBlank = active && isBlank

            while advanceBlank {
                emissionFrame = timeIndex
                step = runJointStep(frameIndex: safeTime, scratch: scratch)
                label = step.tokenId
                score = step.probability
                duration = Self.durationBins[step.durationBin]
                isBlank = (label == Self.blankId)
                if isBlank, duration == 0 {
                    duration = 1
                }
                timeIndex += duration
                safeTime = min(timeIndex, lastTimestep)
                active = timeIndex < effectiveSequenceLength
                advanceBlank = active && isBlank
            }

            if active, label != Self.blankId {
                tokensProcessed += 1
                if tokensProcessed > Self.maxTokensPerChunk { break }

                output.append(
                    tokenId: label,
                    timestamp: emissionFrame + request.globalFrameOffset,
                    confidence: score,
                    duration: duration
                )

                runDecoderAndPredProj(token: label, scratch: scratch)

                if emissionFrame == lastEmissionTimestamp {
                    emissionsAtThisTimestamp += 1
                } else {
                    lastEmissionTimestamp = emissionFrame
                    emissionsAtThisTimestamp = 1
                }
                if emissionsAtThisTimestamp >= Self.maxSymbolsPerStep {
                    timeIndex = min(timeIndex + 1, lastTimestep)
                    emissionsAtThisTimestamp = 0
                    lastEmissionTimestamp = -1
                }
            }
        }

        if request.isLastChunk {
            finalizeLastChunk(
                startTimeIndex: timeIndex,
                effectiveSequenceLength: effectiveSequenceLength,
                globalFrameOffset: request.globalFrameOffset,
                scratch: scratch,
                output: &output
            )
        }

        return DecodedWindow(
            tokenIds: output.tokenIds,
            timestamps: output.timestamps,
            confidences: output.confidences,
            durations: output.durations
        )
    }

    private func projectEncoderFrames(
        request: NativeTdtDecodeRequest,
        scratch: NativeTdtWindowScratch
    ) throws -> Int {
        let encoderOutput = request.encoderOutput
        let shape = encoderOutput.shape.map(\.intValue)
        guard shape.count == 3, shape[0] == 1 else {
            throw ASRError.processingFailed("Invalid encoder output shape: \(shape)")
        }
        let axis1IsHidden = shape[1] == Self.encoderDim
        let axis2IsHidden = shape[2] == Self.encoderDim
        guard axis1IsHidden || axis2IsHidden, encoderOutput.dataType == .float32 else {
            throw ASRError.processingFailed("Unsupported encoder output layout: \(shape)")
        }

        let hiddenAxis = axis1IsHidden ? 1 : 2
        let timeAxis = axis1IsHidden ? 2 : 1
        let availableFrames = min(request.encoderSequenceLength, shape[timeAxis])
        let effectiveSequenceLength = min(availableFrames, request.actualAudioFrames)
        guard effectiveSequenceLength > 0 else { return 0 }

        let strides = encoderOutput.strides.map(\.intValue)
        let hiddenStride = strides[hiddenAxis]
        let timeStride = strides[timeAxis]
        let rawPtr = encoderOutput.dataPointer.bindMemory(to: Float.self, capacity: encoderOutput.count)

        let neededEncProj = effectiveSequenceLength * Self.decoderDim
        if scratch.encProj.count < neededEncProj {
            scratch.encProj = [Float](repeating: 0, count: neededEncProj)
        }

        wEnc.withUnsafeBufferPointer { weightBuf in
            bEnc.withUnsafeBufferPointer { biasBuf in
                scratch.encProj.withUnsafeMutableBufferPointer { outBuf in
                    guard let weightPtr = weightBuf.baseAddress,
                          let biasPtr = biasBuf.baseAddress,
                          let outPtr = outBuf.baseAddress else { return }
                    if timeStride == 1, hiddenStride >= effectiveSequenceLength {
                        dictateCblasSgemm(
                            cblasRowMajor, cblasTrans, cblasTrans,
                            Int32(effectiveSequenceLength), Int32(Self.decoderDim), Int32(Self.encoderDim),
                            1.0, rawPtr, Int32(hiddenStride), weightPtr, Int32(Self.encoderDim),
                            0.0, outPtr, Int32(Self.decoderDim)
                        )
                    } else if hiddenStride == 1, timeStride >= Self.encoderDim {
                        dictateCblasSgemm(
                            cblasRowMajor, cblasNoTrans, cblasTrans,
                            Int32(effectiveSequenceLength), Int32(Self.decoderDim), Int32(Self.encoderDim),
                            1.0, rawPtr, Int32(timeStride), weightPtr, Int32(Self.encoderDim),
                            0.0, outPtr, Int32(Self.decoderDim)
                        )
                    } else {
                        var packed = [Float](repeating: 0, count: effectiveSequenceLength * Self.encoderDim)
                        packed.withUnsafeMutableBufferPointer { packBuf in
                            guard let packBase = packBuf.baseAddress else { return }
                            for frame in 0..<effectiveSequenceLength {
                                let dstRow = packBase.advanced(by: frame * Self.encoderDim)
                                let srcFrame = rawPtr.advanced(by: frame * timeStride)
                                for dimIdx in 0..<Self.encoderDim {
                                    dstRow[dimIdx] = srcFrame[dimIdx * hiddenStride]
                                }
                            }
                            dictateCblasSgemm(
                                cblasRowMajor, cblasNoTrans, cblasTrans,
                                Int32(effectiveSequenceLength), Int32(Self.decoderDim), Int32(Self.encoderDim),
                                1.0, packBase, Int32(Self.encoderDim), weightPtr, Int32(Self.encoderDim),
                                0.0, outPtr, Int32(Self.decoderDim)
                            )
                        }
                    }
                    for frame in 0..<effectiveSequenceLength {
                        let row = outPtr.advanced(by: frame * Self.decoderDim)
                        vDSP_vadd(row, 1, biasPtr, 1, row, 1, vDSP_Length(Self.decoderDim))
                    }
                }
            }
        }
        return effectiveSequenceLength
    }

    private struct WindowAccumulator {
        var tokenIds: [Int] = []
        var timestamps: [Int] = []
        var confidences: [Float] = []
        var durations: [Int] = []

        mutating func reserveCapacity(_ capacity: Int) {
            tokenIds.reserveCapacity(capacity)
            timestamps.reserveCapacity(capacity)
            confidences.reserveCapacity(capacity)
            durations.reserveCapacity(capacity)
        }

        mutating func append(tokenId: Int, timestamp: Int, confidence: Float, duration: Int) {
            tokenIds.append(tokenId)
            timestamps.append(timestamp)
            confidences.append(confidence)
            durations.append(duration)
        }
    }

    private func finalizeLastChunk(
        startTimeIndex: Int,
        effectiveSequenceLength: Int,
        globalFrameOffset: Int,
        scratch: NativeTdtWindowScratch,
        output: inout WindowAccumulator
    ) {
        let lastTimestep = effectiveSequenceLength - 1
        var additionalSteps = 0
        var consecutiveBlanks = 0
        var finalTimeIndex = startTimeIndex

        while additionalSteps < Self.maxSymbolsPerStep, consecutiveBlanks < Self.consecutiveBlankLimit {
            let frameVariations = [
                min(finalTimeIndex, lastTimestep),
                lastTimestep,
                max(0, effectiveSequenceLength - 2),
            ]
            let frameIdx = frameVariations[additionalSteps % 3]
            let step = runJointStep(frameIndex: frameIdx, scratch: scratch)
            let duration = Self.durationBins[step.durationBin]
            if step.tokenId == Self.blankId {
                consecutiveBlanks += 1
            } else {
                consecutiveBlanks = 0
                let timestamp = min(finalTimeIndex, lastTimestep) + globalFrameOffset
                output.append(
                    tokenId: step.tokenId,
                    timestamp: timestamp,
                    confidence: step.probability,
                    duration: duration
                )
                runDecoderAndPredProj(token: step.tokenId, scratch: scratch)
            }
            finalTimeIndex = min(finalTimeIndex + max(1, duration), effectiveSequenceLength)
            additionalSteps += 1
        }
    }

    private func runDecoderAndPredProj(token: Int, scratch: NativeTdtWindowScratch) {
        let clampedToken = max(0, min(Self.vocabSize - 1, token))
        let embedOffset = clampedToken * Self.decoderDim

        embed.withUnsafeBufferPointer { embBuf in
            guard let inputPtr = embBuf.baseAddress?.advanced(by: embedOffset) else { return }
            lstmStepFused(
                input: inputPtr,
                weights: wFused0,
                bias: bias0,
                layerIndex: 0,
                scratch: scratch
            )
        }
        scratch.hidden0.withUnsafeBufferPointer { hidden0Buf in
            guard let inputPtr = hidden0Buf.baseAddress else { return }
            lstmStepFused(
                input: inputPtr,
                weights: wFused1,
                bias: bias1,
                layerIndex: 1,
                scratch: scratch
            )
        }
        bPred.withUnsafeBufferPointer { biasBuf in
            wPred.withUnsafeBufferPointer { weightBuf in
                scratch.hidden1.withUnsafeBufferPointer { hiddenBuf in
                    scratch.predProj.withUnsafeMutableBufferPointer { outBuf in
                        guard let biasPtr = biasBuf.baseAddress,
                              let weightPtr = weightBuf.baseAddress,
                              let hiddenPtr = hiddenBuf.baseAddress,
                              let outPtr = outBuf.baseAddress else { return }
                        outPtr.update(from: biasPtr, count: Self.decoderDim)
                        dictateCblasSgemv(
                            cblasRowMajor, cblasNoTrans,
                            Int32(Self.decoderDim), Int32(Self.decoderDim),
                            1.0, weightPtr, Int32(Self.decoderDim),
                            hiddenPtr, 1, 1.0, outPtr, 1
                        )
                    }
                }
            }
        }
    }

    private func lstmStepFused(
        input: UnsafePointer<Float>,
        weights: [Float],
        bias: [Float],
        layerIndex: Int,
        scratch: NativeTdtWindowScratch
    ) {
        let dim = Self.decoderDim
        let inDim = Self.lstmInputDim
        let gateDim = Self.gateDim

        func execute(hidden: inout [Float], cell: inout [Float]) {
            bias.withUnsafeBufferPointer { biasBuf in
                weights.withUnsafeBufferPointer { weightBuf in
                    hidden.withUnsafeMutableBufferPointer { hiddenBuf in
                        cell.withUnsafeMutableBufferPointer { cellBuf in
                            scratch.lstmInput.withUnsafeMutableBufferPointer { xhBuf in
                                scratch.gates.withUnsafeMutableBufferPointer { gateBuf in
                                    guard let biasPtr = biasBuf.baseAddress,
                                          let weightPtr = weightBuf.baseAddress,
                                          let hiddenPtr = hiddenBuf.baseAddress,
                                          let cellPtr = cellBuf.baseAddress,
                                          let xhPtr = xhBuf.baseAddress,
                                          let gatePtr = gateBuf.baseAddress else { return }
                                    xhPtr.update(from: input, count: dim)
                                    xhPtr.advanced(by: dim).update(from: hiddenPtr, count: dim)
                                    gatePtr.update(from: biasPtr, count: gateDim)
                                    dictateCblasSgemv(
                                        cblasRowMajor, cblasNoTrans,
                                        Int32(gateDim), Int32(inDim),
                                        1.0, weightPtr, Int32(inDim),
                                        xhPtr, 1, 1.0, gatePtr, 1
                                    )

                                    var sigmoidCount = Int32(3 * dim)
                                    var negOne: Float = -1.0
                                    vDSP_vsmul(gatePtr, 1, &negOne, gatePtr, 1, vDSP_Length(3 * dim))
                                    vvexpf(gatePtr, gatePtr, &sigmoidCount)
                                    var one: Float = 1.0
                                    vDSP_vsadd(gatePtr, 1, &one, gatePtr, 1, vDSP_Length(3 * dim))
                                    vvrecf(gatePtr, gatePtr, &sigmoidCount)

                                    var dimCount = Int32(dim)
                                    let cellGatePtr = gatePtr.advanced(by: 3 * dim)
                                    vvtanhf(cellGatePtr, cellGatePtr, &dimCount)

                                    let inputGatePtr = gatePtr
                                    let forgetGatePtr = gatePtr.advanced(by: dim)
                                    let outputGatePtr = gatePtr.advanced(by: 2 * dim)
                                    vDSP_vmul(forgetGatePtr, 1, cellPtr, 1, cellPtr, 1, vDSP_Length(dim))
                                    vDSP_vma(inputGatePtr, 1, cellGatePtr, 1, cellPtr, 1, cellPtr, 1, vDSP_Length(dim))
                                    vvtanhf(hiddenPtr, cellPtr, &dimCount)
                                    vDSP_vmul(outputGatePtr, 1, hiddenPtr, 1, hiddenPtr, 1, vDSP_Length(dim))
                                }
                            }
                        }
                    }
                }
            }
        }

        if layerIndex == 0 {
            execute(hidden: &scratch.hidden0, cell: &scratch.cell0)
        } else {
            execute(hidden: &scratch.hidden1, cell: &scratch.cell1)
        }
    }

    private func runJointStep(
        frameIndex: Int,
        scratch: NativeTdtWindowScratch
    ) -> (tokenId: Int, probability: Float, durationBin: Int) {
        let dim = Self.decoderDim
        let encOffset = frameIndex * dim

        scratch.encProj.withUnsafeBufferPointer { encBuf in
            scratch.predProj.withUnsafeBufferPointer { predBuf in
                scratch.jointHidden.withUnsafeMutableBufferPointer { hiddenBuf in
                    guard let encPtr = encBuf.baseAddress?.advanced(by: encOffset),
                          let predPtr = predBuf.baseAddress,
                          let hiddenPtr = hiddenBuf.baseAddress else { return }
                    vDSP_vadd(encPtr, 1, predPtr, 1, hiddenPtr, 1, vDSP_Length(dim))
                    var zero: Float = 0
                    vDSP_vthres(hiddenPtr, 1, &zero, hiddenPtr, 1, vDSP_Length(dim))
                }
            }
        }

        let slices = Self.jointSlices
        let rowsPerSlice = (Self.jointOutputSize + slices - 1) / slices

        wJoint.withUnsafeBufferPointer { weightBuf in
            bJoint.withUnsafeBufferPointer { biasBuf in
                scratch.jointHidden.withUnsafeBufferPointer { hiddenBuf in
                    scratch.logits.withUnsafeMutableBufferPointer { logitBuf in
                        scratch.sliceBestVal.withUnsafeMutableBufferPointer { bestValBuf in
                            scratch.sliceBestIdx.withUnsafeMutableBufferPointer { bestIdxBuf in
                                guard let weightBase = weightBuf.baseAddress,
                                      let biasBase = biasBuf.baseAddress,
                                      let hiddenBase = hiddenBuf.baseAddress,
                                      let logitBase = logitBuf.baseAddress,
                                      let bestValBase = bestValBuf.baseAddress,
                                      let bestIdxBase = bestIdxBuf.baseAddress else { return }

                                struct SlicePointers: @unchecked Sendable {
                                    let weightBase: UnsafePointer<Float>
                                    let biasBase: UnsafePointer<Float>
                                    let hiddenBase: UnsafePointer<Float>
                                    let logitBase: UnsafeMutablePointer<Float>
                                    let bestValBase: UnsafeMutablePointer<Float>
                                    let bestIdxBase: UnsafeMutablePointer<Int>
                                }
                                let ptrs = SlicePointers(
                                    weightBase: weightBase, biasBase: biasBase, hiddenBase: hiddenBase,
                                    logitBase: logitBase, bestValBase: bestValBase, bestIdxBase: bestIdxBase
                                )

                                DispatchQueue.concurrentPerform(iterations: slices) { sliceIndex in
                                    let rowStart = sliceIndex * rowsPerSlice
                                    let rowEnd = min(Self.jointOutputSize, rowStart + rowsPerSlice)
                                    let rows = rowEnd - rowStart
                                    guard rows > 0 else {
                                        ptrs.bestValBase[sliceIndex] = -.greatestFiniteMagnitude
                                        ptrs.bestIdxBase[sliceIndex] = Self.blankId
                                        return
                                    }
                                    let outSlice = ptrs.logitBase.advanced(by: rowStart)
                                    dictateCblasSgemm(
                                        cblasRowMajor, cblasNoTrans, cblasTrans,
                                        1, Int32(rows), Int32(dim),
                                        1.0, ptrs.hiddenBase, Int32(dim),
                                        ptrs.weightBase.advanced(by: rowStart * dim), Int32(dim),
                                        0.0, outSlice, Int32(rows)
                                    )
                                    vDSP_vadd(outSlice, 1, ptrs.biasBase.advanced(by: rowStart), 1, outSlice, 1, vDSP_Length(rows))

                                    let vocabEnd = min(rowEnd, Self.vocabSize)
                                    if rowStart < vocabEnd {
                                        var maxVal: Float = -.greatestFiniteMagnitude
                                        var maxIdx: vDSP_Length = 0
                                        vDSP_maxvi(outSlice, 1, &maxVal, &maxIdx, vDSP_Length(vocabEnd - rowStart))
                                        ptrs.bestValBase[sliceIndex] = maxVal
                                        ptrs.bestIdxBase[sliceIndex] = rowStart + Int(maxIdx)
                                    } else {
                                        ptrs.bestValBase[sliceIndex] = -.greatestFiniteMagnitude
                                        ptrs.bestIdxBase[sliceIndex] = Self.blankId
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        var bestVal: Float = -.greatestFiniteMagnitude
        var tokenId = Self.blankId
        for sliceIndex in 0..<slices where scratch.sliceBestVal[sliceIndex] > bestVal {
            bestVal = scratch.sliceBestVal[sliceIndex]
            tokenId = scratch.sliceBestIdx[sliceIndex]
        }

        var bestDurVal = scratch.logits[Self.vocabSize]
        var durationBin = 0
        for bin in 1..<Self.durationBinCount {
            let value = scratch.logits[Self.vocabSize + bin]
            if value > bestDurVal {
                bestDurVal = value
                durationBin = bin
            }
        }

        let probability: Float
        if tokenId == Self.blankId {
            probability = 1.0
        } else {
            var negMax = -bestVal
            var sumExp: Float = 0
            scratch.logits.withUnsafeMutableBufferPointer { logitBuf in
                guard let base = logitBuf.baseAddress else { return }
                var vocabCount = Int32(Self.vocabSize)
                vDSP_vsadd(base, 1, &negMax, base, 1, vDSP_Length(Self.vocabSize))
                vvexpf(base, base, &vocabCount)
                vDSP_sve(base, 1, &sumExp, vDSP_Length(Self.vocabSize))
            }
            let prob = sumExp > 0 ? (1.0 / sumExp) : 0.0
            probability = prob.isFinite ? max(0, min(1, prob)) : 0
        }

        return (tokenId, probability, durationBin)
    }
}
