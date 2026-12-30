import Foundation

enum DictateLanguageHint: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Spoken language identification via bundled `tinylid` across the active
    /// TinyASR pack's languages (English, Russian, Ukrainian), falling back to English.
    case automatic
    case english
    case russian
    case ukrainian

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic (English, Russian, Ukrainian)"
        case .english: "English"
        case .russian: "Russian"
        case .ukrainian: "Ukrainian"
        }
    }

    /// Explicit ISO code passed to TinyASR, or `nil` when `tinylid` should detect it.
    var tinyasrCode: String? {
        switch self {
        case .automatic: nil
        case .english: "en"
        case .russian: "ru"
        case .ukrainian: "uk"
        }
    }
}

enum DictateDecodingBeam: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Beam width 4: TinyASR's full-context default (~120x realtime on Apple Silicon).
    case beam4
    /// Beam width 1 (greedy): minimum latency and CPU usage.
    case greedy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .beam4: "Accurate — Beam 4 (Recommended)"
        case .greedy: "Fastest — Greedy (Beam 1)"
        }
    }

    var beamWidth: UInt32 {
        switch self {
        case .beam4: 4
        case .greedy: 1
        }
    }
}

enum DictateThreadCount: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Uses 4 worker threads (capped by active processor count).
    case automatic
    case one
    case two
    case four
    case eight

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic (Up to 4 Threads)"
        case .one: "1 Thread (Low CPU)"
        case .two: "2 Threads"
        case .four: "4 Threads"
        case .eight: "8 Threads"
        }
    }

    var resolvedThreads: UInt32 {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        switch self {
        case .automatic: return UInt32(min(4, cores))
        case .one: return 1
        case .two: return UInt32(min(2, cores))
        case .four: return UInt32(min(4, cores))
        case .eight: return UInt32(min(8, cores))
        }
    }
}

enum DictateLiveDraftMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Native TinyASR streaming session (`tinyasr_session`): 320 ms streaming
    /// chunks with real-time partials and automatic full-context open-sentence
    /// re-decoding + Silero VAD + end-of-turn commit.
    case streaming
    /// Re-decodes the active unlocked window (up to 30 s) on each live draft tick.
    case fullWindow

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .streaming: "TinyASR Native Streaming (Recommended)"
        case .fullWindow: "Full-Context Snapshots"
        }
    }
}

enum DictateFinalPassMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// On release, transcribes the complete recording through TinyASR's
    /// full-context bounded sliding-window decoder (`tinyasr_file`) with beam search.
    case fullRecording
    /// Legacy low-latency path for snapshot drafts: preserves locked live-draft
    /// text and decodes only the audio tail after the last lock point.
    case windowedTailOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fullRecording: "Full Recording (Highest Accuracy)"
        case .windowedTailOnly: "Windowed Tail Only (Fastest Stop)"
        }
    }
}

/// Persisted speech-recognition settings for TinyASR.
struct DictateAccuracySettings: Codable, Equatable, Sendable {
    var languageHint: DictateLanguageHint = .automatic
    var decodingBeam: DictateDecodingBeam = .beam4
    var threadCount: DictateThreadCount = .automatic
    var liveDraftMode: DictateLiveDraftMode = .streaming
    var finalPassMode: DictateFinalPassMode = .fullRecording
    var enableContextBiasing: Bool = true
    var enableParagraphFormatting: Bool = false

    static let `default` = DictateAccuracySettings()

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DictateAccuracySettings()
        languageHint = (try? container.decodeIfPresent(DictateLanguageHint.self, forKey: .languageHint))
            ?? defaults.languageHint
        decodingBeam = (try? container.decodeIfPresent(DictateDecodingBeam.self, forKey: .decodingBeam))
            ?? defaults.decodingBeam
        threadCount = (try? container.decodeIfPresent(DictateThreadCount.self, forKey: .threadCount))
            ?? defaults.threadCount
        liveDraftMode = (try? container.decodeIfPresent(DictateLiveDraftMode.self, forKey: .liveDraftMode))
            ?? defaults.liveDraftMode
        finalPassMode = (try? container.decodeIfPresent(DictateFinalPassMode.self, forKey: .finalPassMode))
            ?? defaults.finalPassMode
        enableContextBiasing = (try? container.decodeIfPresent(Bool.self, forKey: .enableContextBiasing))
            ?? defaults.enableContextBiasing
        enableParagraphFormatting = (try? container.decodeIfPresent(Bool.self, forKey: .enableParagraphFormatting))
            ?? defaults.enableParagraphFormatting
    }
}

enum DictateAccuracyPreference {
    static let defaultsKey = "DictateAccuracySettings"

    static func load(from defaults: UserDefaults = .standard) -> DictateAccuracySettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode(DictateAccuracySettings.self, from: data) else {
            return .default
        }
        return settings
    }

    static func save(_ settings: DictateAccuracySettings, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

@MainActor
final class AccuracySettingsStore: ObservableObject {
    @Published var settings: DictateAccuracySettings {
        didSet { DictateAccuracyPreference.save(settings, to: defaults) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = DictateAccuracyPreference.load(from: defaults)
    }

    func resetToOptimalDefaults() {
        settings = .default
    }
}
