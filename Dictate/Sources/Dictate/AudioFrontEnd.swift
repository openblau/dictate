import DictateSpeechCore
import FluidAudio
import Foundation
import os

private let frontEndLogger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "audio-frontend")

struct PreparedSpeechAudio: Sendable {
    let samples: [Float]
    let leadingTrimSeconds: TimeInterval
    let usedNeuralVAD: Bool
    let usedEnhancement: Bool
    let estimatedSNRDB: Double?
}

/// Offline acoustic front end: optional neural Silero VAD silence trimming
/// (falling back to adaptive noise-floor bounds) and optional SNR-gated
/// LocalVQE speech enhancement with Iwamoto et al. Observation Adding.
actor SpeechAudioFrontEnd {
    private var vadManager: VadManager?
    private var vadChecked = false
    private var vqeManager: LocalVqeManager?
    private var vqeChecked = false

    func prepareAudio(
        samples: [Float],
        sampleRate: Int = 16_000,
        settings: DictateAccuracySettings,
        isFinalPass: Bool
    ) async -> PreparedSpeechAudio {
        guard !samples.isEmpty else {
            return PreparedSpeechAudio(
                samples: samples,
                leadingTrimSeconds: 0,
                usedNeuralVAD: false,
                usedEnhancement: false,
                estimatedSNRDB: nil
            )
        }

        var workingSamples = samples
        var leadingTrimSeconds: TimeInterval = 0
        var usedNeuralVAD = false

        // Trim leading and trailing dead air on final passes (and long drafts)
        // to avoid degenerate end-of-window blank decoding.
        if settings.enableVADTrimming, isFinalPass, samples.count > sampleRate / 2 {
            if let trimmed = await trimWithVAD(samples: workingSamples, sampleRate: sampleRate) {
                workingSamples = trimmed.samples
                leadingTrimSeconds = trimmed.leadingTrimSeconds
                usedNeuralVAD = trimmed.usedNeuralVAD
            }
        }

        var usedEnhancement = false
        var estimatedSNR: Double?
        if isFinalPass, settings.speechEnhancement != .off {
            let snr = AudioFrontEndMath.estimateSNR(samples: workingSamples, sampleRate: sampleRate)
            estimatedSNR = snr
            let shouldEnhance = settings.speechEnhancement == .always || snr < 20.0
            if shouldEnhance, let enhanced = await enhance(samples: workingSamples, dryMix: settings.observationAddingDryMix) {
                workingSamples = enhanced
                usedEnhancement = true
                frontEndLogger.debug("Applied LocalVQE enhancement; snrDB: \(snr, privacy: .public)")
            }
        }

        return PreparedSpeechAudio(
            samples: workingSamples,
            leadingTrimSeconds: leadingTrimSeconds,
            usedNeuralVAD: usedNeuralVAD,
            usedEnhancement: usedEnhancement,
            estimatedSNRDB: estimatedSNR
        )
    }

    private func trimWithVAD(
        samples: [Float],
        sampleRate: Int
    ) async -> (samples: [Float], leadingTrimSeconds: TimeInterval, usedNeuralVAD: Bool)? {
        if let vad = await loadVADIfPresent() {
            do {
                let segments = try await vad.segmentSpeech(samples)
                if let first = segments.first, let last = segments.last {
                    let start = max(0, min(first.startSample(sampleRate: sampleRate), samples.count))
                    let end = max(start, min(last.endSample(sampleRate: sampleRate), samples.count))
                    if end - start >= sampleRate / 5 {
                        return (Array(samples[start..<end]), Double(start) / Double(sampleRate), true)
                    }
                }
            } catch {
                frontEndLogger.debug("Silero VAD segmentation failed; falling back to adaptive bounds")
            }
        }

        // Only trim with the adaptive fallback if there is substantial dead
        // silence (>0.4 s) at either end so short clean clips pass untouched.
        guard let bounds = AudioFrontEndMath.adaptiveSpeechBounds(
            samples: samples,
            sampleRate: sampleRate,
            paddingSeconds: 0.25
        ) else {
            return nil
        }
        let minSavings = Int(0.4 * Double(sampleRate))
        let trimmedTotal = bounds.lowerBound + (samples.count - bounds.upperBound)
        guard trimmedTotal >= minSavings, bounds.count >= sampleRate / 5 else {
            return nil
        }
        return (Array(samples[bounds]), Double(bounds.lowerBound) / Double(sampleRate), false)
    }

    private func enhance(samples: [Float], dryMix: Float) async -> [Float]? {
        guard let vqe = loadVQEIfPresent() else { return nil }
        do {
            let enhanced = try await vqe.process(mic: samples)
            return AudioFrontEndMath.applyObservationAdding(
                original: samples,
                enhanced: enhanced,
                dryMix: dryMix
            )
        } catch {
            frontEndLogger.debug("LocalVQE processing failed; keeping raw audio")
            return nil
        }
    }

    private func loadVADIfPresent() async -> VadManager? {
        if let vadManager { return vadManager }
        guard !vadChecked else { return nil }
        vadChecked = true
        guard let directory = LocalModelCatalog.locate(.sileroVAD) else { return nil }
        do {
            let manager = try await VadManager(modelDirectory: directory)
            vadManager = manager
            frontEndLogger.notice("Loaded local Silero VAD model")
            return manager
        } catch {
            frontEndLogger.debug("Local Silero VAD unavailable at discovered path")
            return nil
        }
    }

    private func loadVQEIfPresent() -> LocalVqeManager? {
        if let vqeManager { return vqeManager }
        guard !vqeChecked else { return nil }
        vqeChecked = true
        guard let directory = LocalModelCatalog.locate(.localVQE) else { return nil }
        do {
            let manager = try LocalVqeManager(modelDirectory: directory)
            vqeManager = manager
            frontEndLogger.notice("Loaded local LocalVQE enhancement model")
            return manager
        } catch {
            frontEndLogger.debug("Local LocalVQE unavailable at discovered path")
            return nil
        }
    }
}
