import CTinyASR
import Foundation

public enum TinyASRError: Error, LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case lidLoadFailed(String)
    case paragraphModelFailed(String)
    case sessionCreationFailed(String)
    case fileCreationFailed(String)
    case notLoaded

    public var errorDescription: String? {
        switch self {
        case let .loadFailed(reason): "TinyASR model load failed: \(reason)"
        case let .lidLoadFailed(reason): "TinyLID model load failed: \(reason)"
        case let .paragraphModelFailed(reason): "TinyPar model load failed: \(reason)"
        case let .sessionCreationFailed(reason): "TinyASR session creation failed: \(reason)"
        case let .fileCreationFailed(reason): "TinyASR file transcription failed: \(reason)"
        case .notLoaded: "TinyASR models are not loaded"
        }
    }
}

public struct TinyASRWord: Decodable, Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let join: Bool

    private enum CodingKeys: String, CodingKey {
        case text
        case start
        case end
        case join
    }

    public init(text: String, start: Double, end: Double, join: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        start = try container.decode(Double.self, forKey: .start)
        end = try container.decode(Double.self, forKey: .end)
        join = try container.decodeIfPresent(Bool.self, forKey: .join) ?? false
    }

    /// Joins TinyASR words honoring `join: true` (no leading space) and
    /// suppressing spaces immediately following line/paragraph breaks.
    public static func renderText(_ words: [TinyASRWord]) -> String {
        var output = ""
        var suppressNextSpace = true
        for word in words where !word.text.isEmpty {
            if !suppressNextSpace, !word.join {
                output.append(" ")
            }
            output.append(word.text)
            suppressNextSpace = word.text.hasSuffix("\n")
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct TinyASRTranscriptionResult: Equatable, Sendable {
    public let text: String
    public let language: String
    public let words: [TinyASRWord]
    public let processingTime: TimeInterval

    public init(text: String, language: String, words: [TinyASRWord], processingTime: TimeInterval) {
        self.text = text
        self.language = language
        self.words = words
        self.processingTime = processingTime
    }
}

public struct TinyASRLanguageDetection: Equatable, Sendable {
    public let language: String
    public let probability: Float

    public init(language: String, probability: Float) {
        self.language = language
        self.probability = probability
    }
}

public enum TinyASRContextFormatting {
    /// Formats custom target phrases for TinyASR's title context-biasing channel.
    /// Joining with `" | "` lets TinyASR extract multi-word bigrams within each
    /// entry while preventing accidental cross-entry bigrams (the 1-char `"|"`
    /// token resets TinyASR's title bigram window).
    public static func titleString(from phrases: [String]) -> String? {
        var seen: Set<String> = []
        var unique: [String] = []
        for raw in phrases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                unique.append(trimmed)
            }
        }
        guard !unique.isEmpty else { return nil }
        return unique.joined(separator: " | ")
    }
}

/// Immutable loaded TinyASR + optional TinyLID + optional TinyPar handle.
/// Safe to share across concurrent sessions and file transcriptions once
/// initialized; all `tinyasr_set_*` configuration happens inside `init`.
public final class TinyASRLoadedModels: @unchecked Sendable {
    fileprivate let asrHandle: OpaquePointer
    private let lidHandle: OpaquePointer?

    public let supportedLanguages: [String]
    public let chunkDurationMilliseconds: UInt32
    public let threadCount: UInt32
    public let paragraphFormattingEnabled: Bool
    public let hasLanguageIdentifier: Bool

    public static var libraryVersion: UInt32 {
        tinyasr_version()
    }

    public init(
        asrPath: URL,
        vadPath: URL,
        lidPath: URL? = nil,
        paraPath: URL? = nil,
        threads: UInt32 = 4
    ) throws {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let loadedASR: OpaquePointer? = asrPath.path.withCString { asrCPath in
            vadPath.path.withCString { vadCPath in
                tinyasr_load_file(asrCPath, vadCPath, &errorBuffer, errorBuffer.count)
            }
        }
        guard let asr = loadedASR else {
            throw TinyASRError.loadFailed(Self.readCString(errorBuffer))
        }

        let clampedThreads = max(1, threads)
        tinyasr_set_threads(asr, clampedThreads)

        var paraLoaded = false
        if let paraPath {
            var paraErr = [CChar](repeating: 0, count: 512)
            let status = paraPath.path.withCString { paraCPath in
                tinyasr_set_para_file(asr, paraCPath, &paraErr, paraErr.count)
            }
            if status != 1 {
                tinyasr_free(asr)
                throw TinyASRError.paragraphModelFailed(Self.readCString(paraErr))
            }
            paraLoaded = true
        }

        var loadedLID: OpaquePointer?
        if let lidPath {
            let lidData: Data
            do {
                lidData = try Data(contentsOf: lidPath)
            } catch {
                tinyasr_free(asr)
                throw TinyASRError.lidLoadFailed("Cannot read \(lidPath.lastPathComponent)")
            }
            let lidPtr: OpaquePointer? = lidData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return tinylid_load(base, rawBuf.count)
            }
            guard let lid = lidPtr else {
                tinyasr_free(asr)
                throw TinyASRError.lidLoadFailed("Invalid tinylid model data")
            }
            if let vadData = try? Data(contentsOf: vadPath) {
                _ = vadData.withUnsafeBytes { rawBuf -> Int32 in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    return tinylid_set_vad(lid, base, rawBuf.count)
                }
            }
            tinylid_set_threads(lid, clampedThreads)
            loadedLID = lid
        }

        asrHandle = asr
        lidHandle = loadedLID
        threadCount = clampedThreads
        paragraphFormattingEnabled = paraLoaded
        hasLanguageIdentifier = loadedLID != nil
        chunkDurationMilliseconds = tinyasr_chunk_ms(asr)

        let count = tinyasr_lang_count(asr)
        var langs: [String] = []
        langs.reserveCapacity(Int(count))
        for index in 0..<count {
            if let cStr = tinyasr_lang(asr, index) {
                langs.append(String(cString: cStr))
            }
        }
        supportedLanguages = langs
    }

    deinit {
        if let lidHandle {
            tinylid_free(lidHandle)
        }
        tinyasr_free(asrHandle)
    }

    /// Detects the most likely spoken language among `candidates` (defaults to
    /// this model's supported languages) from 16 kHz mono float samples.
    public func detectLanguage(
        samples: [Float],
        candidates: [String]? = nil
    ) -> TinyASRLanguageDetection? {
        guard let lidHandle, !samples.isEmpty else { return nil }
        let candidateList = (candidates ?? supportedLanguages).joined(separator: ",")
        guard !candidateList.isEmpty else { return nil }

        var langOut = [CChar](repeating: 0, count: 64)
        var probability: Float = 0
        let status: Int32 = samples.withUnsafeBufferPointer { pcmBuf in
            guard let base = pcmBuf.baseAddress else { return -1 }
            return candidateList.withCString { cCandidates in
                tinylid_detect(lidHandle, base, pcmBuf.count, cCandidates, &langOut, langOut.count, &probability)
            }
        }
        guard status == 1 else { return nil }
        let detected = Self.readCString(langOut)
        guard !detected.isEmpty else { return nil }
        return TinyASRLanguageDetection(language: detected, probability: probability)
    }

    /// Runs full-context bounded-window recognition over 16 kHz mono float PCM.
    public func transcribeFile(
        samples: [Float],
        language: String,
        beam: UInt32 = 4,
        contextPhrases: [String] = []
    ) throws -> TinyASRTranscriptionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let handle: OpaquePointer? = language.withCString { cLang in
            tinyasr_file_new(asrHandle, cLang, beam, &errorBuffer, errorBuffer.count)
        }
        guard let fileHandle = handle else {
            throw TinyASRError.fileCreationFailed(Self.readCString(errorBuffer))
        }
        defer { tinyasr_file_free(fileHandle) }

        if let title = TinyASRContextFormatting.titleString(from: contextPhrases) {
            title.withCString { cTitle in
                tinyasr_file_set_context(fileHandle, cTitle, nil, nil, 0)
            }
        }

        let resolvedLanguage = tinyasr_file_lang(fileHandle).map { String(cString: $0) } ?? language
        let decoder = JSONDecoder()
        var allWords: [TinyASRWord] = []

        func drainReadyPieces() throws {
            while let jsonPtr = tinyasr_file_next(fileHandle) {
                try Task.checkCancellation()
                let data = Data(String(cString: jsonPtr).utf8)
                if let piece = try? decoder.decode([TinyASRWord].self, from: data) {
                    allWords.append(contentsOf: piece)
                }
            }
        }

        // Feed in 1-second chunks so cancellation can interrupt long files promptly.
        let chunkSize = 16_000
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, samples.count)
            samples.withUnsafeBufferPointer { pcmBuf in
                guard let base = pcmBuf.baseAddress else { return }
                tinyasr_file_push(fileHandle, base.advanced(by: offset), end - offset)
            }
            try drainReadyPieces()
            offset = end
        }

        try Task.checkCancellation()
        tinyasr_file_finish(fileHandle)
        try drainReadyPieces()

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return TinyASRTranscriptionResult(
            text: TinyASRWord.renderText(allWords),
            language: resolvedLanguage,
            words: allWords,
            processingTime: elapsed
        )
    }

    /// Creates a streaming recognition session bound strongly to `self`.
    public func makeStreamingSession(
        language: String,
        beam: UInt32 = 4,
        lowCPU: Bool = false,
        contextPhrases: [String] = []
    ) throws -> TinyASRStreamHandle {
        try TinyASRStreamHandle(
            models: self,
            language: language,
            beam: beam,
            lowCPU: lowCPU,
            contextPhrases: contextPhrases
        )
    }

    fileprivate static func readCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }
}

public enum TinyASRStreamEvent: Equatable, Sendable {
    case commit([TinyASRWord])
    case replace([TinyASRWord])
    case partial(open: [TinyASRWord], tail: [TinyASRWord])
    case endOfUtterance(timestamp: Double, probability: Double)
}

private struct RawStreamEvent: Decodable {
    let type: String
    let words: [TinyASRWord]?
    let open: [TinyASRWord]?
    let tail: [TinyASRWord]?
    let timestamp: Double?
    let probability: Double?

    private enum CodingKeys: String, CodingKey {
        case type
        case words
        case open
        case tail
        case timestamp = "at"
        case probability = "p"
    }
}

/// Owns a single `tinyasr_session *` and strongly retains its parent
/// `TinyASRLoadedModels` so C lifetimes are always sound. Not thread-safe;
/// callers must serialize access (e.g. inside an actor).
public final class TinyASRStreamHandle {
    private let models: TinyASRLoadedModels
    private var handle: OpaquePointer?
    private let decoder = JSONDecoder()

    public let language: String

    fileprivate init(
        models: TinyASRLoadedModels,
        language: String,
        beam: UInt32,
        lowCPU: Bool,
        contextPhrases: [String]
    ) throws {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let sessionPtr: OpaquePointer? = language.withCString { cLang in
            tinyasr_session_new(
                models.asrHandle,
                cLang,
                nil,
                beam,
                lowCPU ? 1 : 0,
                &errorBuffer,
                errorBuffer.count
            )
        }
        guard let session = sessionPtr else {
            throw TinyASRError.sessionCreationFailed(TinyASRLoadedModels.readCString(errorBuffer))
        }
        self.models = models
        handle = session
        self.language = tinyasr_session_lang(session).map { String(cString: $0) } ?? language

        if let title = TinyASRContextFormatting.titleString(from: contextPhrases) {
            title.withCString { cTitle in
                tinyasr_session_set_context(session, cTitle, nil, nil, 0)
            }
        }
    }

    deinit {
        close()
    }

    public func push(samples: [Float]) -> [TinyASRStreamEvent] {
        guard let handle, !samples.isEmpty else { return [] }
        let jsonPtr: UnsafePointer<CChar>? = samples.withUnsafeBufferPointer { pcmBuf in
            guard let base = pcmBuf.baseAddress else { return nil }
            return tinyasr_session_push(handle, base, pcmBuf.count)
        }
        return parseEvents(jsonPtr)
    }

    public func finish() -> [TinyASRStreamEvent] {
        guard let handle else { return [] }
        let jsonPtr = tinyasr_session_finish(handle)
        return parseEvents(jsonPtr)
    }

    public func close() {
        if let handle {
            tinyasr_session_free(handle)
            self.handle = nil
        }
    }

    private func parseEvents(_ jsonPtr: UnsafePointer<CChar>?) -> [TinyASRStreamEvent] {
        guard let jsonPtr else { return [] }
        let data = Data(String(cString: jsonPtr).utf8)
        guard let rawEvents = try? decoder.decode([RawStreamEvent].self, from: data) else {
            return []
        }
        return rawEvents.compactMap { raw in
            switch raw.type {
            case "commit":
                .commit(raw.words ?? [])
            case "replace":
                .replace(raw.words ?? [])
            case "partial":
                .partial(open: raw.open ?? [], tail: raw.tail ?? [])
            case "eou":
                .endOfUtterance(timestamp: raw.timestamp ?? 0, probability: raw.probability ?? 0)
            default:
                nil
            }
        }
    }
}
