@preconcurrency import AVFoundation
import FluidAudio
import Foundation

protocol StreamingDraftSession: Sendable {
    func append(samples: [Float], sampleRate: Double) async -> String?
    func cancel() async
}

protocol StreamingDraftTranscribing: Sendable {
    func startStreamingDraftSession(options: TranscriptionRequestOptions) async -> (any StreamingDraftSession)?
}

/// Drives FluidAudio's incremental `SlidingWindowAsrManager` with `4 s` chunks
/// (`2 s` left / `0.5 s` right context), sharing already-loaded `AsrModels` so
/// live drafts encode each chunk once instead of re-decoding the growing buffer.
actor FluidAudioSlidingWindowDraftSession: StreamingDraftSession {
    static let defaultChunkSeconds: TimeInterval = 4.0
    static let defaultLeftContextSeconds: TimeInterval = 2.0
    static let defaultRightContextSeconds: TimeInterval = 0.5

    private let manager: SlidingWindowAsrManager
    private let chunkSamples: Int
    private let rightSamples: Int
    private var consumerTask: Task<Void, Never>?
    private var bufferedUpdates: [SlidingWindowTranscriptionUpdate] = []
    private var waitingContinuations: [(id: UUID, continuation: CheckedContinuation<SlidingWindowTranscriptionUpdate?, Never>)] = []
    private var streamEnded = false
    private var totalStreamedSamples = 0
    private var nextWindowCenter = 0
    private var latestDraft = ""

    init(manager: SlidingWindowAsrManager, config: SlidingWindowAsrConfig) {
        self.manager = manager
        chunkSamples = Int(config.chunkSeconds * Double(ASRConstants.sampleRate))
        rightSamples = Int(config.rightContextSeconds * Double(ASRConstants.sampleRate))
    }

    static func makeConfig(language: Language?) -> SlidingWindowAsrConfig {
        SlidingWindowAsrConfig(
            chunkSeconds: defaultChunkSeconds,
            hypothesisChunkSeconds: 1.0,
            leftContextSeconds: defaultLeftContextSeconds,
            rightContextSeconds: defaultRightContextSeconds,
            minContextForConfirmation: defaultChunkSeconds,
            confirmationThreshold: 0.85,
            language: language
        )
    }

    func start() async throws {
        let stream = await manager.transcriptionUpdates
        consumerTask = Task { [weak self] in
            for await update in stream {
                await self?.receiveUpdate(update)
            }
            await self?.finishUpdates()
        }
        try await manager.startStreaming(source: .microphone)
    }

    func append(samples: [Float], sampleRate: Double) async -> String? {
        guard !Task.isCancelled, !samples.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let channelPointer = buffer.floatChannelData?[0] else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { sourceBuffer in
            if let baseAddress = sourceBuffer.baseAddress {
                channelPointer.update(from: baseAddress, count: samples.count)
            }
        }

        let targetRate = Double(ASRConstants.sampleRate)
        let resampledCount = sampleRate == targetRate
            ? samples.count
            : Int((Double(samples.count) * (targetRate / sampleRate)).rounded())
        var expectedWindows = 0
        totalStreamedSamples += resampledCount
        while totalStreamedSamples >= nextWindowCenter + chunkSamples + rightSamples {
            expectedWindows += 1
            nextWindowCenter += chunkSamples
        }

        await manager.streamAudio(buffer)

        if expectedWindows > 0 {
            for _ in 0..<expectedWindows {
                guard !Task.isCancelled, let update = await nextUpdate() else { break }
                let combined = [update.confirmedTranscript, update.volatileTranscript]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let sanitized = TranscriptOutputClassifier.clean(combined)
                if !sanitized.isEmpty {
                    latestDraft = sanitized
                }
            }
        }
        return latestDraft.isEmpty ? nil : latestDraft
    }

    func cancel() async {
        await manager.cancel()
        consumerTask?.cancel()
        consumerTask = nil
        finishUpdates()
    }

    private func receiveUpdate(_ update: SlidingWindowTranscriptionUpdate) {
        if !waitingContinuations.isEmpty {
            let waiter = waitingContinuations.removeFirst()
            waiter.continuation.resume(returning: update)
        } else {
            bufferedUpdates.append(update)
        }
    }

    private func finishUpdates() {
        streamEnded = true
        let pending = waitingContinuations
        waitingContinuations.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: nil)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waitingContinuations.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waitingContinuations.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }

    private func nextUpdate() async -> SlidingWindowTranscriptionUpdate? {
        if !bufferedUpdates.isEmpty {
            return bufferedUpdates.removeFirst()
        }
        if streamEnded || Task.isCancelled {
            return nil
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !bufferedUpdates.isEmpty {
                    continuation.resume(returning: bufferedUpdates.removeFirst())
                } else if streamEnded || Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waitingContinuations.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }
}
