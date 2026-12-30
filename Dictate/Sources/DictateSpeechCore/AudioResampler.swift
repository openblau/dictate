@preconcurrency import AVFoundation
import Foundation

public enum AudioResamplerError: Error, LocalizedError, Sendable {
    case unreadableFile(URL)
    case invalidFormat
    case converterCreationFailed
    case conversionFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .unreadableFile(url):
            "Could not open audio file at \(url.lastPathComponent)"
        case .invalidFormat:
            "Unsupported or invalid audio format"
        case .converterCreationFailed:
            "Could not create 16 kHz mono audio converter"
        case let .conversionFailed(reason):
            "Audio resampling failed: \(reason)"
        }
    }
}

/// Pure AVFoundation 16 kHz mono Float32 audio loader and resampler.
public enum Mono16kAudioResampler {
    public static let targetSampleRate: Double = 16_000

    public static func loadMono16k(from url: URL) throws -> [Float] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw AudioResamplerError.unreadableFile(url)
        }
        let format = file.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioResamplerError.invalidFormat
        }
        let totalFrames = AVAudioFrameCount(max(0, file.length))
        guard totalFrames > 0 else { return [] }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            throw AudioResamplerError.invalidFormat
        }
        try file.read(into: inputBuffer, frameCount: totalFrames)
        let readFrames = Int(inputBuffer.frameLength)
        guard readFrames > 0 else { return [] }

        if format.sampleRate == targetSampleRate,
           format.channelCount == 1,
           let channel = inputBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: readFrames))
        }

        return try convertBufferToMono16k(inputBuffer)
    }

    public static func resample(_ samples: [Float], from sampleRate: Double) throws -> [Float] {
        guard sampleRate > 0 else { throw AudioResamplerError.invalidFormat }
        guard !samples.isEmpty else { return [] }
        if sampleRate == targetSampleRate {
            return samples
        }
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
            let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: inputFormat,
                frameCapacity: AVAudioFrameCount(samples.count)
            ),
            let channel = inputBuffer.floatChannelData?[0] else {
            throw AudioResamplerError.invalidFormat
        }
        inputBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel.update(from: base, count: samples.count)
        }
        return try convertBufferToMono16k(inputBuffer)
    }

    private static func convertBufferToMono16k(_ inputBuffer: AVAudioPCMBuffer) throws -> [Float] {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioResamplerError.invalidFormat
        }
        guard let converter = AVAudioConverter(from: inputBuffer.format, to: targetFormat) else {
            throw AudioResamplerError.converterCreationFailed
        }

        let ratio = targetSampleRate / inputBuffer.format.sampleRate
        let estimatedFrames = max(1_024, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 1_024)
        var output: [Float] = []
        output.reserveCapacity(estimatedFrames)

        let chunkCapacity: AVAudioFrameCount = 16_384
        guard let chunkBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkCapacity) else {
            throw AudioResamplerError.invalidFormat
        }

        final class InputBox: @unchecked Sendable {
            var delivered = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(inputBuffer)

        while true {
            chunkBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: chunkBuffer, error: &conversionError) { _, outStatus in
                if box.delivered {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                box.delivered = true
                outStatus.pointee = .haveData
                return box.buffer
            }
            if let conversionError {
                throw AudioResamplerError.conversionFailed(conversionError.localizedDescription)
            }
            let produced = Int(chunkBuffer.frameLength)
            if produced > 0, let channel = chunkBuffer.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            switch status {
            case .haveData:
                continue
            case .endOfStream, .inputRanDry:
                return output
            case .error:
                throw AudioResamplerError.conversionFailed("AVAudioConverter returned error status")
            @unknown default:
                return output
            }
        }
    }
}
