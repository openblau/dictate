import Foundation

/// One user-defined vocabulary entry.
/// - Leave `heard` empty and fill `written` to boost recognition via TinyASR's
///   built-in BPE shallow-fusion context biasing (e.g. `""` -> `"Bloxwap"`).
/// - Fill both `heard` and `written` to boost `written` during beam search and
///   also apply an exact post-decode spelling override.
struct CustomWord: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var heard: String
    var written: String

    var trimmedHeard: String {
        heard.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedWritten: String {
        written.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Valid for TinyASR shallow-fusion context biasing whenever a target spelling exists.
    var isAcousticTerm: Bool {
        !trimmedWritten.isEmpty
    }

    /// Valid for post-decode exact regex replacement when both columns are filled.
    var isReplacementRule: Bool {
        !trimmedHeard.isEmpty && !trimmedWritten.isEmpty
    }

    /// Retained for compatibility: an entry is usable if it provides a spelling.
    var isUsable: Bool {
        isAcousticTerm
    }
}

/// Extracts deduplicated target spellings from Dictate's Custom Words list for
/// TinyASR's built-in Aho-Corasick BPE context biasing.
enum CustomWordContextBuilder {
    static func phrases(from words: [CustomWord]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for word in words where word.isAcousticTerm {
            let written = word.trimmedWritten
            if seen.insert(written.lowercased()).inserted {
                result.append(written)
            }
        }
        return result
    }
}

/// The custom-words window writes this key; the engine reads it when each
/// recording starts, so an edit applies to the very next dictation.
enum CustomWordPreference {
    static let defaultsKey = "DictateCustomWords"

    static func load(from defaults: UserDefaults = .standard) -> [CustomWord] {
        guard let data = defaults.data(forKey: defaultsKey),
              let words = try? JSONDecoder().decode([CustomWord].self, from: data) else {
            return []
        }
        return words
    }

    static func save(_ words: [CustomWord], to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(words) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

/// Applies exact custom-word replacement rules (`heard` -> `written`) to
/// recognizer output. Target-only terms (empty `heard`) are handled by
/// TinyASR's built-in BPE context biasing and ignored here.
struct CustomWordReplacer: Sendable {
    private struct Rule: @unchecked Sendable {
        let expression: NSRegularExpression
        let template: String
    }

    private let rules: [Rule]

    var isEmpty: Bool { rules.isEmpty }

    init(words: [CustomWord]) {
        // Longest phrase first, so a short rule cannot consume part of the
        // text a longer rule was written for.
        let usable = words.filter(\.isReplacementRule).sorted { $0.heard.count > $1.heard.count }
        rules = usable.compactMap { word in
            let parts = word.heard
                .split(whereSeparator: { $0.isWhitespace || $0 == "-" })
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !parts.isEmpty else { return nil }
            let pattern = #"(?<![\p{L}\p{N}])"# + parts.joined(separator: #"[\s\-]*"#) + #"(?![\p{L}\p{N}])"#
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            let written = word.trimmedWritten
            return Rule(expression: expression, template: NSRegularExpression.escapedTemplate(for: written))
        }
    }

    func apply(to text: String) -> String {
        rules.reduce(text) { current, rule in
            rule.expression.stringByReplacingMatches(
                in: current,
                range: NSRange(current.startIndex..., in: current),
                withTemplate: rule.template
            )
        }
    }
}
