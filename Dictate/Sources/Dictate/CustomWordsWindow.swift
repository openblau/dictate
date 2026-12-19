import AppKit
import DictateSpeechCore
import SwiftUI

/// Holds the editable list and persists every change, so there is no Save step.
@MainActor
final class CustomWordStore: ObservableObject {
    @Published var words: [CustomWord] {
        didSet { CustomWordPreference.save(words, to: defaults) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        words = CustomWordPreference.load(from: defaults)
    }

    func add() {
        words.append(CustomWord(heard: "", written: ""))
    }

    func remove(_ word: CustomWord) {
        words.removeAll { $0.id == word.id }
    }
}

struct CustomWordsView: View {
    @ObservedObject var store: CustomWordStore

    @FocusState private var focusedWrittenWord: UUID?

    private var hasAcousticBooster: Bool {
        LocalModelCatalog.isInstalled(.ctc110m)
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom Words")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .accessibilityAddTraits(.isHeader)
                        Label(
                            hasAcousticBooster
                                ? "CTC acoustic context-biasing active + exact spelling overrides"
                                : "Exact overrides active (install CTC-110M via dictate-bench for acoustic biasing)",
                            systemImage: hasAcousticBooster ? "waveform.badge.magnifyingglass" : "textformat.abc"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    addButton
                }

                if store.words.isEmpty {
                    ContentUnavailableView(
                        "No custom words yet",
                        systemImage: "character.book.closed",
                        description: Text("Add a target term for acoustic context-biasing, or pair a heard phrase with an exact spelling.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            HStack(spacing: 12) {
                                Text("When Dictate hears (optional)")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Spacer().frame(width: 16)
                                Text("Write / boost term")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Spacer().frame(width: 26)
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)

                            ForEach($store.words) { $word in
                                Divider()
                                HStack(spacing: 12) {
                                    TextField("Optional heard phrase", text: $word.heard)
                                        .accessibilityLabel("Optional heard phrase")
                                    Image(systemName: word.trimmedHeard.isEmpty ? "waveform" : "arrow.right")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16)
                                        .accessibilityHidden(true)
                                    TextField("Target spelling (e.g. Bloxwap)", text: $word.written)
                                        .focused($focusedWrittenWord, equals: word.id)
                                        .accessibilityLabel("Target spelling")
                                    Button {
                                        store.remove(word)
                                    } label: {
                                        Image(systemName: "minus.circle")
                                            .frame(width: 26, height: 26)
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .help("Remove word")
                                    .accessibilityLabel(word.trimmedWritten.isEmpty ? "Remove word" : "Remove \(word.trimmedWritten)")
                                }
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.large)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .id(word.id)
                            }
                        }
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(.quaternary, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                }

                Text(
                    "Leave the left column blank for CTC acoustic biasing only, or fill both columns to also enforce an exact replacement. Changes apply on your next recording."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .onChange(of: store.words.count) { oldCount, newCount in
                guard newCount > oldCount, let added = store.words.last else { return }
                scroll.scrollTo(added.id, anchor: .bottom)
                focusedWrittenWord = added.id
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
        }
        .frame(minWidth: 540, minHeight: 300)
        .background {
            LinearGradient(
                colors: [.indigo.opacity(0.15), .clear, .teal.opacity(0.09)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var addButton: some View {
        let button = Button(action: store.add) {
            Label("Add Word", systemImage: "plus")
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)

        if #available(macOS 26, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }
}

/// Dictate is a menu-bar-only app with no window scenes, so the editor lives in
/// one AppKit window that is created on first use and reused afterwards.
@MainActor
final class CustomWordsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: CustomWordsView(store: CustomWordStore())
            ))
            window.title = "Custom Words"
            window.styleMask = [.titled, .closable, .resizable]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 600, height: 350))
            window.center()
            self.window = window
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
