import Accelerate
import Darwin
import Foundation

protocol ActiveRecordingSnapshotting: Sendable {
    /// Copies the audio currently flushed by the recorder into a standalone WAV
    /// file. An active AVAudioRecorder can leave RIFF length fields stale until
    /// it is stopped, so implementations must finalize those fields in the copy.
    func createSnapshot(from sourceURL: URL, at destinationURL: URL) async -> Bool
}

struct ActiveWAVRecordingSnapshotter: ActiveRecordingSnapshotting {
    func createSnapshot(from sourceURL: URL, at destinationURL: URL) async -> Bool {
        let worker = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled,
                  var data = try? Data(contentsOf: sourceURL),
                  Self.finalizeActiveWAV(&data),
                  !Task.isCancelled else {
                return false
            }

            do {
                try data.write(to: destinationURL, options: .atomic)
                return true
            } catch {
                return false
            }
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Produces a self-contained PCM WAV using only complete audio frames. The
    /// recorder remains untouched, so preview generation never pauses the mic.
    static func finalizeActiveWAV(_ data: inout Data) -> Bool {
        let riff = Data("RIFF".utf8)
        let wave = Data("WAVE".utf8)
        let formatChunk = Data("fmt ".utf8)
        let audioChunk = Data("data".utf8)

        guard data.count >= 44,
              data.subdata(in: 0..<4) == riff,
              data.subdata(in: 8..<12) == wave else {
            return false
        }

        var blockAlignment: Int?
        var offset = 12
        while offset + 8 <= data.count {
            let identifier = data.subdata(in: offset..<(offset + 4))
            let declaredSize = Int(readLittleEndianUInt32(from: data, at: offset + 4))
            let contentsOffset = offset + 8

            if identifier == formatChunk {
                guard declaredSize >= 16, contentsOffset + 16 <= data.count else {
                    return false
                }
                blockAlignment = Int(readLittleEndianUInt16(from: data, at: contentsOffset + 12))
            } else if identifier == audioChunk {
                guard let blockAlignment, blockAlignment > 0 else {
                    return false
                }
                let availableBytes = data.count - contentsOffset
                let completeAudioBytes = availableBytes - (availableBytes % blockAlignment)
                guard completeAudioBytes > 0,
                      completeAudioBytes <= Int(UInt32.max),
                      contentsOffset + completeAudioBytes - 8 <= Int(UInt32.max) else {
                    return false
                }

                data.removeSubrange((contentsOffset + completeAudioBytes)..<data.count)
                writeLittleEndianUInt32(UInt32(completeAudioBytes), to: &data, at: offset + 4)
                writeLittleEndianUInt32(UInt32(data.count - 8), to: &data, at: 4)
                return true
            }

            let paddedSize = declaredSize + (declaredSize % 2)
            guard contentsOffset + paddedSize > offset,
                  contentsOffset + paddedSize <= data.count else {
                return false
            }
            offset = contentsOffset + paddedSize
        }

        return false
    }

    private static func readLittleEndianUInt16(from data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLittleEndianUInt32(from data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func writeLittleEndianUInt32(_ value: UInt32, to data: inout Data, at offset: Int) {
        data[offset] = UInt8(truncatingIfNeeded: value)
        data[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        data[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        data[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }
}

/// Fast zero-copy-to-disk reader for active 16 kHz mono 16-bit signed LE PCM WAV
/// recordings written by `CapturedAudioSink`. Reads only newly appended bytes
/// via `pread` and converts Int16 -> Float32 with Accelerate (`vDSP_vflt16`),
/// matching CoreAudio's exact `Int16 / 32768.0` scaling.
enum DirectPCM16WAVReader {
    struct Header: Equatable, Sendable {
        let dataOffset: Int
        let sampleRate: Double
    }

    static func readHeader(descriptor: Int32) -> Header? {
        // CoreAudio's AVAudioFile writes a ~4 KB FLLR chunk before `data` (offset 4096).
        var headerBytes = [UInt8](repeating: 0, count: 16_384)
        let bytesRead = headerBytes.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return pread(descriptor, base, buf.count, 0)
        }
        guard bytesRead >= 44 else { return nil }
        guard headerBytes[0] == 0x52, headerBytes[1] == 0x49, headerBytes[2] == 0x46, headerBytes[3] == 0x46,
              headerBytes[8] == 0x57, headerBytes[9] == 0x41, headerBytes[10] == 0x56, headerBytes[11] == 0x45 else {
            return nil
        }

        var isPCM16Mono = false
        var sampleRate: Double = 0
        var offset = 12
        while offset + 8 <= bytesRead {
            let byte0 = headerBytes[offset]
            let byte1 = headerBytes[offset + 1]
            let byte2 = headerBytes[offset + 2]
            let byte3 = headerBytes[offset + 3]
            let declaredSize = Int(readLE32(headerBytes, offset + 4))
            let contentsOffset = offset + 8

            // "fmt "
            if byte0 == 0x66, byte1 == 0x6D, byte2 == 0x74, byte3 == 0x20 {
                guard declaredSize >= 16, contentsOffset + 16 <= bytesRead else { return nil }
                let audioFormat = readLE16(headerBytes, contentsOffset)
                let channels = readLE16(headerBytes, contentsOffset + 2)
                let rate = readLE32(headerBytes, contentsOffset + 4)
                let blockAlign = readLE16(headerBytes, contentsOffset + 12)
                let bitsPerSample = readLE16(headerBytes, contentsOffset + 14)
                guard audioFormat == 1, channels == 1, bitsPerSample == 16, blockAlign == 2, rate > 0 else {
                    return nil
                }
                isPCM16Mono = true
                sampleRate = Double(rate)
            } else if byte0 == 0x64, byte1 == 0x61, byte2 == 0x74, byte3 == 0x61 {
                // "data"
                guard isPCM16Mono else { return nil }
                return Header(dataOffset: contentsOffset, sampleRate: sampleRate)
            }

            let paddedSize = declaredSize + (declaredSize % 2)
            guard contentsOffset + paddedSize > offset, contentsOffset + paddedSize <= bytesRead else {
                return nil
            }
            offset = contentsOffset + paddedSize
        }
        return nil
    }

    static func appendNewSamples(
        from url: URL,
        header: inout Header?,
        into samples: inout [Float]
    ) -> RecordingAudioWindow.Layout? {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var fileStat = stat()
        guard fstat(descriptor, &fileStat) == 0 else { return nil }
        let fileSize = Int(fileStat.st_size)

        if header == nil {
            header = readHeader(descriptor: descriptor)
        }
        guard let resolved = header, fileSize > resolved.dataOffset else { return nil }
        let totalFrames = (fileSize - resolved.dataOffset) / 2
        guard totalFrames > 0 else { return nil }

        let existing = samples.count
        if totalFrames > existing {
            let newFrames = totalFrames - existing
            let byteOffset = off_t(resolved.dataOffset + existing * 2)
            let bytesNeeded = newFrames * 2
            var raw = [Int16](repeating: 0, count: newFrames)
            let bytesRead = raw.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                var total = 0
                while total < bytesNeeded {
                    let chunkRead = pread(descriptor, base.advanced(by: total), bytesNeeded - total, byteOffset + off_t(total))
                    if chunkRead <= 0 { break }
                    total += chunkRead
                }
                return total
            }
            let readFrames = bytesRead / 2
            if readFrames > 0 {
                let start = samples.count
                samples.append(contentsOf: repeatElement(0 as Float, count: readFrames))
                var scale: Float = 1.0 / 32768.0
                samples.withUnsafeMutableBufferPointer { dstBuf in
                    raw.withUnsafeBufferPointer { srcBuf in
                        guard let src = srcBuf.baseAddress,
                              let dst = dstBuf.baseAddress?.advanced(by: start) else { return }
                        vDSP_vflt16(src, 1, dst, 1, vDSP_Length(readFrames))
                        vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(readFrames))
                    }
                }
            }
        }
        return RecordingAudioWindow.Layout(frameCount: samples.count, sampleRate: resolved.sampleRate)
    }

    static func readDeltaSamples(
        from url: URL,
        header: inout Header?,
        consumedFrames: inout Int
    ) -> (samples: [Float], sampleRate: Double)? {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var fileStat = stat()
        guard fstat(descriptor, &fileStat) == 0 else { return nil }
        let fileSize = Int(fileStat.st_size)

        if header == nil {
            header = readHeader(descriptor: descriptor)
        }
        guard let resolved = header, fileSize > resolved.dataOffset else { return nil }
        let totalFrames = (fileSize - resolved.dataOffset) / 2
        guard totalFrames > consumedFrames else { return ([], resolved.sampleRate) }

        let newFrames = totalFrames - consumedFrames
        let byteOffset = off_t(resolved.dataOffset + consumedFrames * 2)
        let bytesNeeded = newFrames * 2
        var raw = [Int16](repeating: 0, count: newFrames)
        let bytesRead = raw.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            var total = 0
            while total < bytesNeeded {
                let chunkRead = pread(descriptor, base.advanced(by: total), bytesNeeded - total, byteOffset + off_t(total))
                if chunkRead <= 0 { break }
                total += chunkRead
            }
            return total
        }
        let readFrames = bytesRead / 2
        guard readFrames > 0 else { return ([], resolved.sampleRate) }
        consumedFrames += readFrames
        var output = [Float](repeating: 0, count: readFrames)
        var scale: Float = 1.0 / 32768.0
        output.withUnsafeMutableBufferPointer { dstBuf in
            raw.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                vDSP_vflt16(src, 1, dst, 1, vDSP_Length(readFrames))
                vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(readFrames))
            }
        }
        return (output, resolved.sampleRate)
    }

    static func readAll(from url: URL) -> (samples: [Float], sampleRate: Double)? {
        var header: Header?
        var samples: [Float] = []
        guard let layout = appendNewSamples(from: url, header: &header, into: &samples),
              !samples.isEmpty else {
            return nil
        }
        return (samples, layout.sampleRate)
    }

    private static func readLE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
