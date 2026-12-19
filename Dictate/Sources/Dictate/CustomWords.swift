import FluidAudio
import Foundation

/// One user-defined vocabulary entry.
/// - Leave `heard` empty and fill `written` to boost acoustic recognition via
///   CTC context-biasing (e.g. `""` → `"Bloxwap"`).
/// - Fill both `heard` and `written` to boost `written` acoustically (with
///   `heard` as an alias) and also apply an exact post-decode spelling override.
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

    /// Valid for acoustic CTC context-biasing whenever a target spelling exists.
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

/// Converts Dictate's Custom Words list into a FluidAudio `CustomVocabularyContext`
/// for acoustic CTC word spotting.
enum CustomWordVocabularyBuilder {
    static func buildContext(from words: [CustomWord]) -> CustomVocabularyContext? {
        var termsByCanonical: [String: (written: String, aliases: [String])] = [:]
        var orderedKeys: [String] = []

        for word in words where word.isAcousticTerm {
            let written = word.trimmedWritten
            let key = written.lowercased()
            let heard = word.trimmedHeard

            if var existing = termsByCanonical[key] {
                if !heard.isEmpty,
                   heard.lowercased() != key,
                   !existing.aliases.contains(where: { $0.caseInsensitiveCompare(heard) == .orderedSame }) {
                    existing.aliases.append(heard)
                    termsByCanonical[key] = existing
                }
            } else {
                orderedKeys.append(key)
                let aliases = (!heard.isEmpty && heard.lowercased() != key) ? [heard] : []
                termsByCanonical[key] = (written: written, aliases: aliases)
            }
        }

        let terms: [CustomVocabularyTerm] = orderedKeys.compactMap { key in
            guard let entry = termsByCanonical[key] else { return nil }
            return CustomVocabularyTerm(
                text: entry.written,
                aliases: entry.aliases.isEmpty ? nil : entry.aliases
            )
        }
        guard !terms.isEmpty else { return nil }
        return CustomVocabularyContext(terms: terms)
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

/// Applies exact custom-word replacement rules (`heard` → `written`) to
/// recognizer output. Target-only acoustic terms (empty `heard`) are handled
/// by `ContextBiasingService` and ignored here.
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
