import DictateSpeechCore
import FluidAudio
import Foundation

enum DictateEncoderComputeUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Apple Neural Engine: optimal throughput and lowest footprint for Parakeet
    /// Ultra's int8 encoder across short and long-form dictations.
    case neuralEngine
    /// Apple Silicon GPU: marginally lower single-window latency (~8% faster on
    /// short clips) with higher memory/power draw.
    case gpu

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .neuralEngine: "Neural Engine (Recommended)"
        case .gpu: "GPU (Low-Latency Short Clips)"
        }
    }
}

enum DictateMelContextMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// FluidAudio model default (no-mel silence-aligned chunking on Parakeet v3/Ultra).
    case automatic
    /// Enables 80 ms mel-context prepend; improves English conversational
    /// numbers/names at the cost of multilingual drift risk.
    case enabled
    /// Always disable 80 ms mel-context prepend.
    case disabled

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic (Multilingual Safe)"
        case .enabled: "Enabled (English Conversational)"
        case .disabled: "Disabled (No-Mel)"
        }
    }

    var asrConfigOverride: Bool? {
        switch self {
        case .automatic: nil
        case .enabled: true
        case .disabled: false
        }
    }
}

enum DictateLanguageHint: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case english
    case spanish
    case french
    case german
    case italian
    case portuguese
    case dutch
    case polish
    case russian
    case ukrainian
    case greek
    case czech
    case swedish
    case danish
    case finnish
    case romanian

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic (25 Languages)"
        case .english: "English"
        case .spanish: "Spanish"
        case .french: "French"
        case .german: "German"
        case .italian: "Italian"
        case .portuguese: "Portuguese"
        case .dutch: "Dutch"
        case .polish: "Polish"
        case .russian: "Russian"
        case .ukrainian: "Ukrainian"
        case .greek: "Greek"
        case .czech: "Czech"
        case .swedish: "Swedish"
        case .danish: "Danish"
        case .finnish: "Finnish"
        case .romanian: "Romanian"
        }
    }

    var fluidLanguage: Language? {
        switch self {
        case .automatic: nil
        case .english: .english
        case .spanish: .spanish
        case .french: .french
        case .german: .german
        case .italian: .italian
        case .portuguese: .portuguese
        case .dutch: .dutch
        case .polish: .polish
        case .russian: .russian
        case .ukrainian: .ukrainian
        case .greek: .greek
        case .czech: .czech
        case .swedish: .swedish
        case .danish: .danish
        case .finnish: .finnish
        case .romanian: .romanian
        }
    }

    var canaryLanguage: CanaryLanguage {
        switch self {
        case .automatic, .english: .english
        case .spanish: .spanish
        case .french: .french
        case .german: .german
        case .italian: .italian
        case .portuguese: .portuguese
        case .dutch: .dutch
        case .polish: .polish
        case .russian: .russian
        case .ukrainian: .ukrainian
        case .greek: .greek
        case .czech: .czech
        case .swedish: .swedish
        case .danish: .danish
        case .finnish: .finnish
        case .romanian: .romanian
        }
    }

    var cohereLanguage: CohereAsrConfig.Language {
        switch self {
        case .automatic, .english: .english
        case .spanish: .spanish
        case .french: .french
        case .german: .german
        case .italian: .italian
        case .portuguese: .portuguese
        case .dutch: .dutch
        case .polish: .polish
        case .greek: .greek
        case .russian, .ukrainian, .czech, .swedish, .danish, .finnish, .romanian: .english
        }
    }

    var lfm3LanguageName: String? {
        switch self {
        case .automatic: nil
        default: displayName
        }
    }
}

enum DictateLiveDraftMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Hybrid sliding-window live drafts: locks completed `4 s` chunks (`2 s`
    /// left / `0.5 s` right context) while decoding the bounded growing tail
    /// every ~0.2 s so words appear in the live overlay after ~0.3 s and long
    /// dictations never re-encode more than `6.5 s`. Key-up finalization still
    /// runs the authoritative full recording pass by default.
    case slidingWindow4s
    /// Re-transcribes the active unlocked window (up to 30 s) on every live
    /// draft tick using the native Accelerate TDT decoder and completed-chunk cache.
    case fullWindow

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .slidingWindow4s: "Hybrid 4s Sliding Window (Recommended)"
        case .fullWindow: "Full-Window Re-decode (Every Pass)"
        }
    }
}

enum DictateFinalPassMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// On release, transcribes the complete recording through FluidAudio's
    /// overlap-merged `ChunkProcessor` + `seamGapRepair`, eliminating mid-recording
    /// zero-overlap draft cut artifacts on >30 s dictations.
    case fullRecording
    /// Legacy low-latency path: preserves locked live-draft text and only
    /// decodes the audio tail after the last lock point on release.
    case windowedTailOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fullRecording: "Full Recording (Highest Accuracy)"
        case .windowedTailOnly: "Windowed Tail Only (Fastest Stop)"
        }
    }
}

enum DictateSpeechEnhancementMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Raw microphone signal (default; guarantees zero enhancement artifacts on clean mics).
    case off
    /// Runs LocalVQE only when estimated SNR < 20 dB and blends 25% dry audio
    /// (Observation Adding) to suppress spectral artifacts.
    case adaptive
    /// Always runs LocalVQE with 25% dry Observation Adding blend.
    case always

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: "Off (Raw Microphone)"
        case .adaptive: "Adaptive (Noisy Rooms Only)"
        case .always: "Always On (With Dry Blend)"
        }
    }
}

enum DictateSecondPassModel: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Single-pass Parakeet Ultra for both live drafts and final output.
    case none
    /// Non-verbatim English checkpoint that strips fillers ("um", "uh") and false starts.
    case bark3Clean
    /// Liquid AI LFM3-Audio-2B audio LLM (highest accuracy on English, requires local install).
    case lfm3Audio
    /// NVIDIA Canary-1B-v2 AED (explicit language conditioning, requires local install).
    case canary
    /// Cohere Transcribe AED (high accuracy, slower 35 s window, requires local install).
    case cohere

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: "Parakeet Ultra (Default)"
        case .bark3Clean: "Bark 3.0 Clean (Drop Fillers)"
        case .lfm3Audio: "LFM3-Audio-2B (Audio LLM)"
        case .canary: "Canary-1B-v2 (Language-Conditioned AED)"
        case .cohere: "Cohere Transcribe (AED)"
        }
    }

    var auxiliaryModel: LocalAuxiliaryModel? {
        switch self {
        case .none: nil
        case .bark3Clean: .bark3Clean
        case .lfm3Audio: .lfm3Audio
        case .canary: .canary
        case .cohere: .cohere
        }
    }
}

/// Persisted speech-recognition accuracy settings. Defaults keep Dictate
/// verbatim, fast, and offline on the pinned Parakeet Ultra bundle while
/// fixing long-form chunking and enabling safe acoustic features when present.
struct DictateAccuracySettings: Codable, Equatable, Sendable {
    var encoderComputeUnit: DictateEncoderComputeUnit = .neuralEngine
    var melChunkContext: DictateMelContextMode = .automatic
    var dualDecodeArbitration: Bool = false
    var seamGapRepair: Bool = true
    var languageHint: DictateLanguageHint = .automatic
    var liveDraftMode: DictateLiveDraftMode = .slidingWindow4s
    var finalPassMode: DictateFinalPassMode = .fullRecording
    var enableVADTrimming: Bool = true
    var enableContextBiasing: Bool = true
    var enableITN: Bool = false
    var speechEnhancement: DictateSpeechEnhancementMode = .off
    var observationAddingDryMix: Float = 0.25
    var secondPassModel: DictateSecondPassModel = .none

    static let `default` = DictateAccuracySettings()

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DictateAccuracySettings()
        encoderComputeUnit = try container.decodeIfPresent(DictateEncoderComputeUnit.self, forKey: .encoderComputeUnit)
            ?? defaults.encoderComputeUnit
        melChunkContext = try container.decodeIfPresent(DictateMelContextMode.self, forKey: .melChunkContext)
            ?? defaults.melChunkContext
        dualDecodeArbitration = try container.decodeIfPresent(Bool.self, forKey: .dualDecodeArbitration)
            ?? defaults.dualDecodeArbitration
        seamGapRepair = try container.decodeIfPresent(Bool.self, forKey: .seamGapRepair)
            ?? defaults.seamGapRepair
        languageHint = try container.decodeIfPresent(DictateLanguageHint.self, forKey: .languageHint)
            ?? defaults.languageHint
        liveDraftMode = try container.decodeIfPresent(DictateLiveDraftMode.self, forKey: .liveDraftMode)
            ?? defaults.liveDraftMode
        finalPassMode = try container.decodeIfPresent(DictateFinalPassMode.self, forKey: .finalPassMode)
            ?? defaults.finalPassMode
        enableVADTrimming = try container.decodeIfPresent(Bool.self, forKey: .enableVADTrimming)
            ?? defaults.enableVADTrimming
        enableContextBiasing = try container.decodeIfPresent(Bool.self, forKey: .enableContextBiasing)
            ?? defaults.enableContextBiasing
        enableITN = try container.decodeIfPresent(Bool.self, forKey: .enableITN)
            ?? defaults.enableITN
        speechEnhancement = try container.decodeIfPresent(DictateSpeechEnhancementMode.self, forKey: .speechEnhancement)
            ?? defaults.speechEnhancement
        observationAddingDryMix = try container.decodeIfPresent(Float.self, forKey: .observationAddingDryMix)
            ?? defaults.observationAddingDryMix
        secondPassModel = try container.decodeIfPresent(DictateSecondPassModel.self, forKey: .secondPassModel)
            ?? defaults.secondPassModel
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
