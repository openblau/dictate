import DictateSpeechCore
import FluidAudio
import Foundation
import os

private let biasingLogger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "context-biasing")

struct ContextBiasingOutcome: Sendable {
    let text: String
    let appliedTerms: [String]
}

/// Offline CTC acoustic context-biasing backed by FluidAudio's
/// `VocabularyBoostingSession`. Loads the local `parakeet-ctc-110m` bundle
/// only if already present on disk—never downloads at runtime—and uses
/// dictation-calibrated thresholds (`cbw: 0, minSimilarity: 0.7`) so common
/// words are not falsely overwritten.
actor ContextBiasingService {
    private struct SessionKey: Equatable {
        let terms: [String]
        let aliases: [[String]]
        let itnEnabled: Bool
    }

    private var ctcModels: CtcModels?
    private var modelChecked = false
    private var cachedKey: SessionKey?
    private var cachedSession: VocabularyBoostingSession?

    func rescore(
        recognizedText: String,
        tokenTimings: [TokenTiming],
        audioSamples: [Float],
        customWords: [CustomWord],
        itnEnabled: Bool
    ) async -> ContextBiasingOutcome {
        guard !tokenTimings.isEmpty,
              !audioSamples.isEmpty,
              let vocabulary = CustomWordVocabularyBuilder.buildContext(from: customWords),
              let session = await sessionFor(vocabulary: vocabulary, itnEnabled: itnEnabled) else {
            return ContextBiasingOutcome(text: recognizedText, appliedTerms: [])
        }

        // Fast preflight skips CTC inference when no candidate term is relevant.
        guard session.hasCTCRescoringCandidates(text: recognizedText, tokenTimings: tokenTimings) else {
            return ContextBiasingOutcome(text: recognizedText, appliedTerms: [])
        }

        guard let output = await session.rescore(
            text: recognizedText,
            tokenTimings: tokenTimings,
            audioSamples: audioSamples
        ), output.wasModified else {
            return ContextBiasingOutcome(text: recognizedText, appliedTerms: [])
        }

        let applied = output.replacements
            .filter(\.shouldReplace)
            .compactMap(\.replacementWord)
        biasingLogger.notice("CTC context-biasing applied \(applied.count, privacy: .public) replacement(s)")
        return ContextBiasingOutcome(text: output.text, appliedTerms: applied)
    }

    private func sessionFor(
        vocabulary: CustomVocabularyContext,
        itnEnabled: Bool
    ) async -> VocabularyBoostingSession? {
        let key = SessionKey(
            terms: vocabulary.terms.map(\.text),
            aliases: vocabulary.terms.map { $0.aliases ?? [] },
            itnEnabled: itnEnabled
        )
        if key == cachedKey, let cachedSession {
            return cachedSession
        }
        guard let models = await loadCtcModelsIfPresent() else { return nil }
        do {
            // Dictation-calibrated thresholds (#967): acoustic evidence alone
            // must justify replacing a heard word.
            let thresholds = VocabularyBoostingSession.Thresholds(cbw: 0.0, minSimilarity: 0.70)
            let config: VocabularyRescorer.Config = itnEnabled ? VocabularyBoostingSession.itnDefaultConfig : .default
            let session = try await VocabularyBoostingSession(
                vocabulary: vocabulary,
                ctcModels: models,
                config: config,
                thresholds: thresholds
            )
            cachedKey = key
            cachedSession = session
            return session
        } catch {
            biasingLogger.debug("Could not initialize CTC vocabulary boosting session")
            return nil
        }
    }

    private func loadCtcModelsIfPresent() async -> CtcModels? {
        if let ctcModels { return ctcModels }
        guard !modelChecked else { return nil }
        modelChecked = true
        guard let directory = LocalModelCatalog.locate(.ctc110m) else { return nil }
        do {
            let loaded = try await CtcModels.loadDirect(from: directory, variant: .ctc110m)
            ctcModels = loaded
            biasingLogger.notice("Loaded local CTC-110M context-biasing model")
            return loaded
        } catch {
            biasingLogger.debug("Local CTC-110M model failed to load")
            return nil
        }
    }
}
