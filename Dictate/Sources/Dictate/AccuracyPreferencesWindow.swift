import AppKit
import DictateSpeechCore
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
                        Text("Base model: Parakeet Ultra 0.6B (offline, SHA-256 verified). Optional models load only when installed locally.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset Defaults") {
                        store.resetToOptimalDefaults()
                    }
                    .controlSize(.regular)
                }

                card(title: "Two-Pass & Long-Form Finalization") {
                    Picker("Live Draft Streaming", selection: $store.settings.liveDraftMode) {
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

                    Divider()

                    Picker("Second-Pass Model", selection: $store.settings.secondPassModel) {
                        ForEach(DictateSecondPassModel.allCases) { model in
                            Text(model.displayName).tag(model)
                        }
                    }

                    if let aux = store.settings.secondPassModel.auxiliaryModel {
                        auxiliaryStatusRow(for: aux)
                    }
                }

                card(title: "Decoding & Compute") {
                    Picker("Language / Script Hint", selection: $store.settings.languageHint) {
                        ForEach(DictateLanguageHint.allCases) { language in
                            Text(language.displayName).tag(language)
                        }
                    }

                    Divider()

                    Picker("Encoder Compute Unit", selection: $store.settings.encoderComputeUnit) {
                        ForEach(DictateEncoderComputeUnit.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }

                    Divider()

                    Picker("Long-Form Mel Context", selection: $store.settings.melChunkContext) {
                        ForEach(DictateMelContextMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Divider()

                    Toggle("Dual-Decode Chunk Arbitration (Long Recordings)", isOn: $store.settings.dualDecodeArbitration)
                    Toggle("Post-Merge Seam-Gap Repair", isOn: $store.settings.seamGapRepair)
                }

                card(title: "Voice Front End, Vocabulary & Formatting") {
                    Toggle("CTC Acoustic Context-Biasing for Custom Words", isOn: $store.settings.enableContextBiasing)
                    auxiliaryStatusRow(for: .ctc110m)

                    Divider()

                    Toggle("VAD Silence Trimming", isOn: $store.settings.enableVADTrimming)
                    vadStatusRow

                    Divider()

                    Picker("Speech Enhancement (LocalVQE)", selection: $store.settings.speechEnhancement) {
                        ForEach(DictateSpeechEnhancementMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    if store.settings.speechEnhancement != .off {
                        HStack {
                            Text("Observation Adding Dry Mix")
                            Spacer()
                            Slider(value: $store.settings.observationAddingDryMix, in: 0...0.6, step: 0.05)
                                .frame(width: 150)
                            Text("\(Int((store.settings.observationAddingDryMix * 100).rounded()))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                        auxiliaryStatusRow(for: .localVQE)
                    }

                    Divider()

                    Toggle("Inverse Text Normalization (WFST ITN)", isOn: $store.settings.enableITN)
                    Text("Converts spoken numbers, dates, and currency into written form while preserving code identifiers, flags, and paths. Off by default.")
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
        .frame(minWidth: 560, minHeight: 520)
        .background {
            LinearGradient(
                colors: [.indigo.opacity(0.14), .clear, .teal.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
    }

    private var vadStatusRow: some View {
        let hasSilero = LocalModelCatalog.isInstalled(.sileroVAD)
        return HStack(spacing: 8) {
            Image(systemName: hasSilero ? "checkmark.circle.fill" : "waveform.path.ecg")
                .foregroundStyle(hasSilero ? .green : .secondary)
            Text(
                hasSilero
                    ? "Local Silero VAD active"
                    : "Using adaptive energy VAD (optional Silero VAD not installed)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer()
            if !hasSilero {
                copyInstallButton(command: LocalAuxiliaryModel.sileroVAD.installHintCommand)
            }
        }
    }

    private func auxiliaryStatusRow(for model: LocalAuxiliaryModel) -> some View {
        let installed = LocalModelCatalog.isInstalled(model)
        return HStack(spacing: 8) {
            Image(systemName: installed ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(installed ? .green : .orange)
            Text(
                installed
                    ? "\(model.displayName) installed locally"
                    : "\(model.displayName) not installed locally — falls back automatically"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer()
            if !installed {
                copyInstallButton(command: model.installHintCommand)
            }
        }
    }

    private func copyInstallButton(command: String) -> some View {
        Button("Copy Install Command") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(command, forType: .string)
        }
        .buttonStyle(.link)
        .font(.caption)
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
            window.setContentSize(NSSize(width: 620, height: 600))
            window.center()
            self.window = window
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
