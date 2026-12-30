import AppKit
import SwiftUI

struct AccuracyPreferencesView: View {
    @ObservedObject var store: AccuracySettingsStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Accuracy & Models")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .accessibilityAddTraits(.isHeader)
                        Text("Model: TelegramMessenger/TinyASR en-ru-uk INT4 (offline, SHA-256 verified) with Silero VAD, TinyLID, and TinyPar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset Defaults") {
                        store.resetToOptimalDefaults()
                    }
                    .controlSize(.regular)
                }

                card(title: "Recognition & Streaming") {
                    Picker("Spoken Language", selection: $store.settings.languageHint) {
                        ForEach(DictateLanguageHint.allCases) { language in
                            Text(language.displayName).tag(language)
                        }
                    }

                    Divider()

                    Picker("Live Draft Mode", selection: $store.settings.liveDraftMode) {
                        ForEach(DictateLiveDraftMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Divider()

                    Picker("Final Pass Scope", selection: $store.settings.finalPassMode) {
                        ForEach(DictateFinalPassMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }

                card(title: "Decoding & Performance") {
                    Picker("Beam Search Quality", selection: $store.settings.decodingBeam) {
                        ForEach(DictateDecodingBeam.allCases) { beam in
                            Text(beam.displayName).tag(beam)
                        }
                    }

                    Divider()

                    Picker("Worker Threads", selection: $store.settings.threadCount) {
                        ForEach(DictateThreadCount.allCases) { threads in
                            Text(threads.displayName).tag(threads)
                        }
                    }
                }

                card(title: "Vocabulary & Formatting") {
                    Toggle("Built-in BPE Context Biasing for Custom Words", isOn: $store.settings.enableContextBiasing)
                    Text("Uses TinyASR’s built-in Aho-Corasick BPE shallow fusion to boost rare names and technical terms from Custom Words.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()

                    Toggle("Automatic Paragraph Formatting (TinyPar)", isOn: $store.settings.enableParagraphFormatting)
                    Text(
                        "Inserts paragraph breaks in long dictations (>300 characters). Off by default so Enter keystrokes never submit single-line chat fields unexpectedly."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Text("Changes save automatically and apply to your next recording.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
        }
        .frame(minWidth: 560, minHeight: 460)
        .background {
            LinearGradient(
                colors: [.indigo.opacity(0.14), .clear, .teal.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
    }

    private func card(title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.quaternary, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

@MainActor
final class AccuracyPreferencesWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: AccuracyPreferencesView(store: AccuracySettingsStore())
            ))
            window.title = "Accuracy & Models"
            window.styleMask = [.titled, .closable, .resizable]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 620, height: 520))
            window.center()
            self.window = window
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
