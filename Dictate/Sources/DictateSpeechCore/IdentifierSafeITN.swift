import FluidAudio
import Foundation

/// Deterministic WFST Inverse Text Normalization (ITN) with a code-identifier
/// guard. Spoken numbers, currency, dates, and times convert to written form
/// via FluidAudio's linked NeMo `TextNormalizer` without ever touching
/// `camelCase`, `snake_case`, CLI flags, paths, URLs, or version literals.
public enum IdentifierSafeITN {
    public static var isNativeEngineAvailable: Bool {
        TextNormalizer.shared.isNativeAvailable
    }

    public static func normalize(_ input: String) -> String {
        guard !input.isEmpty, isNativeEngineAvailable else { return input }
        let (masked, placeholders) = maskProtectedTokens(in: input)
        let normalized = TextNormalizer.shared.normalizeSentence(masked)
        return restoreProtectedTokens(in: normalized, placeholders: placeholders)
    }

    /// Exposed for unit testing with deterministic mock normalizers.
    public static func normalize(
        _ input: String,
        using transform: (String) -> String
    ) -> String {
        guard !input.isEmpty else { return input }
        let (masked, placeholders) = maskProtectedTokens(in: input)
        let normalized = transform(masked)
        return restoreProtectedTokens(in: normalized, placeholders: placeholders)
    }

    private struct Placeholder {
        let sentinel: String
        let original: String
    }

    private static func maskProtectedTokens(in input: String) -> (String, [Placeholder]) {
        var placeholders: [Placeholder] = []
        var output = ""
        output.reserveCapacity(input.count)

        var index = input.startIndex
        while index < input.endIndex {
            if input[index].isWhitespace {
                output.append(input[index])
                index = input.index(after: index)
                continue
            }

            var end = index
            while end < input.endIndex, !input[end].isWhitespace {
                end = input.index(after: end)
            }

            let token = String(input[index..<end])
            if shouldProtect(token) {
                let sentinel = "DICTATEPROTECT\(placeholders.count)END"
                placeholders.append(Placeholder(sentinel: sentinel, original: token))
                output.append(sentinel)
            } else {
                output.append(token)
            }
            index = end
        }
        return (output, placeholders)
    }

    private static func restoreProtectedTokens(in input: String, placeholders: [Placeholder]) -> String {
        guard !placeholders.isEmpty else { return input }
        var restored = input
        for placeholder in placeholders {
            restored = restored.replacingOccurrences(of: placeholder.sentinel, with: placeholder.original)
        }
        return restored
    }

    /// Protects code identifiers, flags, file paths, versions, URLs, and
    /// symbol-heavy literals from ITN rewriting.
    static func shouldProtect(_ rawToken: String) -> Bool {
        let trimmed = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"'()[]{}"))
        guard !trimmed.isEmpty else { return false }

        // CLI flags (--foo), paths (/usr/bin), URLs/emails, code operators,
        // snake_case, kebab-case with code markers, hex/version literals.
        if rawToken.hasPrefix("--") || rawToken.hasPrefix("/") || rawToken.contains("://") {
            return true
        }
        if trimmed.contains("_") || trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("::") {
            return true
        }
        if trimmed.contains("@") || trimmed.contains("=") || trimmed.contains("<") || trimmed.contains(">") {
            return true
        }
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            return true
        }
        // Bracketed markers like [BLANK_AUDIO]
        if rawToken.hasPrefix("["), rawToken.hasSuffix("]") {
            return true
        }
        // Internal dot with letters or multi-dot version (foo.bar, v1.2.3)
        let dotParts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        if dotParts.count >= 3 || (dotParts.count == 2 && dotParts.allSatisfy { !$0.isEmpty && $0.contains(where: \.isLetter) }) {
            return true
        }
        // camelCase or PascalCase with internal uppercase after a lowercase letter
        var sawLower = false
        for char in trimmed {
            if char.isLowercase {
                sawLower = true
            } else if char.isUppercase, sawLower {
                return true
            }
        }
        return false
    }
}
