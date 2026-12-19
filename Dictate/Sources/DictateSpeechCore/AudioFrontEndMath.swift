import Foundation

/// Pure acoustic front-end helpers shared by Dictate and `dictate-bench`:
/// SNR estimation, Iwamoto et al. Observation Adding (OA) dry/wet blending
/// to prevent speech-enhancement artifacts, and adaptive noise-floor pause/VAD
/// fallbacks when neural VAD weights are absent.
public enum AudioFrontEndMath {
    /// Estimates utterance signal-to-noise ratio (dB) from 20 ms frame energies
    /// by comparing the 90th-percentile (speech) frame RMS against the
    /// 10th-percentile (background noise floor) frame RMS.
    public static func estimateSNR(samples: [Float], sampleRate: Int = 16_000) -> Double {
        let frameEnergies = frameMeanSquares(samples: samples, sampleRate: sampleRate, frameMs: 20)
        guard frameEnergies.count >= 5 else { return 30 }
        let sorted = frameEnergies.sorted()
        let noiseIndex = max(0, Int(Double(sorted.count - 1) * 0.10))
        let speechIndex = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.90))
        let noiseFloor = max(Double(sorted[noiseIndex]), 1e-10)
        let speechPower = max(Double(sorted[speechIndex]), 1e-10)
        return 10.0 * log10(speechPower / noiseFloor)
    }

    /// Blends enhanced audio with the original capture (Observation Adding,
    /// Iwamoto et al., 2022) to suppress nonlinear enhancement artifacts that
    /// degrade ASR WER. `dryMix == 0` is 100% enhanced; `dryMix == 1` is raw.
    public static func applyObservationAdding(
        original: [Float],
        enhanced: [Float],
        dryMix: Float
    ) -> [Float] {
        let sampleCount = min(original.count, enhanced.count)
        guard sampleCount > 0 else { return [] }
        let alpha = min(1, max(0, dryMix))
        let beta = 1 - alpha
        var output = [Float](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            output[index] = beta * enhanced[index] + alpha * original[index]
        }
        return output
    }

    /// Adaptive energy speech detector used when neural VAD weights are not
    /// installed locally. Rejects flat stationary noise (e.g. a loud fan) by
    /// requiring both an absolute floor and an SNR rise above the noise floor.
    public static func adaptiveContainsSpeech(
        samples: [Float],
        sampleRate: Int = 16_000,
        minimumPeakDBFS: Float = -55,
        minimumSNRDB: Double = 6.0
    ) -> Bool {
        guard !samples.isEmpty else { return false }
        var peak: Float = 0
        for sample in samples {
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
        }
        let peakDB = peak > 0 ? 20 * log10(peak) : -.infinity
        guard peakDB > minimumPeakDBFS else { return false }
        let energies = frameMeanSquares(samples: samples, sampleRate: sampleRate, frameMs: 20)
        guard energies.count >= 5 else { return true }
        let snr = estimateSNR(samples: samples, sampleRate: sampleRate)
        // Very short clips with continuous loud speech across all frames have a
        // high 10th-percentile floor too; allow them if RMS is clearly speech-like.
        let medianRMS = sqrt(Double(energies.sorted()[energies.count / 2]))
        let medianDB = medianRMS > 0 ? 20 * log10(medianRMS) : -.infinity
        return snr >= minimumSNRDB || medianDB > -35
    }

    /// Finds the trimmed sample range `[start, end)` around active speech frames,
    /// preserving `paddingSeconds` of natural context on both ends so leading
    /// consonants and softer trailing words are never clipped.
    public static func adaptiveSpeechBounds(
        samples: [Float],
        sampleRate: Int = 16_000,
        paddingSeconds: Double = 0.45
    ) -> Range<Int>? {
        let hop = max(1, sampleRate / 50) // 20 ms
        let energies = frameMeanSquares(samples: samples, sampleRate: sampleRate, frameMs: 20)
        guard !energies.isEmpty else { return nil }
        let sorted = energies.sorted()
        let floorEnergy = sorted[max(0, Int(Double(sorted.count - 1) * 0.10))]
        let peakEnergy = sorted.last ?? 0
        guard peakEnergy > 1e-8 else { return nil }
        // Keep the threshold ~33 dB below peak (not -20 dB) so softer trailing
        // words spoken after a loud plosive remain well above the cutoff.
        let threshold = max(floorEnergy * 3.0, peakEnergy * 0.0005, 1e-7)

        guard let firstActive = energies.firstIndex(where: { $0 >= threshold }),
              let lastActive = energies.lastIndex(where: { $0 >= threshold }) else {
            return nil
        }

        let padSamples = Int(max(0, paddingSeconds) * Double(sampleRate))
        let start = max(0, firstActive * hop - padSamples)
        let end = min(samples.count, (lastActive + 1) * hop + padSamples)
        return start < end ? start..<end : nil
    }

    /// Computes mean-square energy in fixed millisecond windows.
    public static func frameMeanSquares(
        samples: [Float],
        sampleRate: Int,
        frameMs: Int
    ) -> [Float] {
        let hop = max(1, sampleRate * frameMs / 1_000)
        let steps = samples.count / hop
        guard steps > 0 else { return [] }
        var energies = [Float]()
        energies.reserveCapacity(steps)
        let scale = 1.0 / Float(hop)
        for step in 0..<steps {
            let base = step * hop
            var sum: Float = 0
            for offset in 0..<hop {
                let sample = samples[base + offset]
                sum += sample * sample
            }
            energies.append(sum * scale)
        }
        return energies
    }
}
