import AppKit
import SwiftUI

final class LookupPopupViewModel: ObservableObject {
    @Published var queryText: String = ""
    @Published var isLoading: Bool = false
    @Published var isEnriching: Bool = false
    @Published var result: LookupResult?
    @Published var isSaved: Bool = false
    @Published var statusNote: String?

    var onLayoutChange: ((Bool) -> Void)?
    private var activeTask: Task<Void, Never>?
    private var savedItemIDForCurrentLookup: UUID?
    /// Brushed selections are saved once the lookup (including the AI translation) finishes.
    private var saveWhenComplete = false

    var isExpanded: Bool {
        isLoading || result != nil
    }

    /// Multi-word queries (phrases, sentences) get smaller type than a single headword.
    var isPhraseQuery: Bool {
        (result?.queryWord ?? queryText).contains(" ")
    }

    func performLookup(captured: CapturedContext, saveToCollection: Bool = false) {
        activeTask?.cancel()
        self.savedItemIDForCurrentLookup = nil
        self.saveWhenComplete = saveToCollection
        self.queryText = captured.word
        if captured.word.isEmpty {
            self.statusNote = "No word detected — type a word above or click Scan Screen."
        } else if saveToCollection {
            self.statusNote = "Brushed text — it will be saved to your collection once translated."
        } else {
            self.statusNote = captured.usedOCR ? "Captured via OCR" : nil
        }

        guard !captured.word.isEmpty else {
            self.result = nil
            self.isLoading = false
            self.isEnriching = false
            self.isSaved = false
            onLayoutChange?(false)
            return
        }

        if let instant = DictionaryService.shared.instantOfflineLookup(
            word: captured.word,
            contextSentence: captured.contextSentence,
            sourceApp: captured.sourceApp,
            screenshotPNGData: captured.screenshotPNGData,
            originalScreenshotPNGData: captured.originalScreenshotPNGData,
            initialCropRect: captured.initialCropRect
        ) {
            self.result = instant
            self.isLoading = false
            self.isEnriching = SettingsStore.shared.useOnlineDictionaryAPI || SettingsStore.shared.useAIProvider
        } else {
            self.result = nil
            self.isLoading = true
            self.isEnriching = false
        }

        self.isSaved = WordStore.shared.contains(word: captured.word)
        onLayoutChange?(true)

        activeTask = Task { @MainActor [weak self] in
            await DictionaryService.shared.lookupProgressive(
                word: captured.word,
                contextSentence: captured.contextSentence,
                sourceApp: captured.sourceApp,
                screenshotPNGData: captured.screenshotPNGData,
                originalScreenshotPNGData: captured.originalScreenshotPNGData,
                initialCropRect: captured.initialCropRect
            ) { updated, stillLoadingMore in
                guard let self, !Task.isCancelled else { return }
                self.handleProgressiveUpdate(updated, stillLoadingMore: stillLoadingMore)
            }
        }
    }

    func lookupManualWord(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeTask?.cancel()
        self.savedItemIDForCurrentLookup = nil
        self.saveWhenComplete = false
        self.queryText = trimmed
        self.statusNote = nil

        if let instant = DictionaryService.shared.instantOfflineLookup(word: trimmed) {
            self.result = instant
            self.isLoading = false
            self.isEnriching = SettingsStore.shared.useOnlineDictionaryAPI || SettingsStore.shared.useAIProvider
        } else {
            self.result = nil
            self.isLoading = true
            self.isEnriching = false
        }

        self.isSaved = WordStore.shared.contains(word: trimmed)
        onLayoutChange?(true)

        activeTask = Task { @MainActor [weak self] in
            await DictionaryService.shared.lookupProgressive(word: trimmed) { updated, stillLoadingMore in
                guard let self, !Task.isCancelled else { return }
                self.handleProgressiveUpdate(updated, stillLoadingMore: stillLoadingMore)
            }
        }
    }

    private func handleProgressiveUpdate(_ updated: LookupResult, stillLoadingMore: Bool) {
        self.result = updated
        self.isLoading = false
        self.isEnriching = stillLoadingMore
        self.isSaved = WordStore.shared.contains(word: updated.queryWord)
        self.onLayoutChange?(true)

        // If the user already clicked Save before AI finished, enrich the saved word with AI translation & context meaning
        if let savedID = savedItemIDForCurrentLookup,
           var existing = WordStore.shared.words.first(where: { $0.id == savedID }) {
            if !updated.displayableTranslation.isEmpty { existing.translation = updated.displayableTranslation }
            if !updated.displayableExplanation.isEmpty { existing.definition = updated.primaryDefinitionSummary }
            if existing.phonetic.isEmpty && !updated.phonetic.isEmpty { existing.phonetic = updated.phonetic }
            WordStore.shared.update(existing)
        } else if !stillLoadingMore && (SettingsStore.shared.autoSaveLookups || saveWhenComplete) && !self.isSaved {
            let saved = WordStore.shared.add(from: updated)
            self.savedItemIDForCurrentLookup = saved.id
            self.isSaved = true
            if saveWhenComplete {
                self.statusNote = "Brushed text saved to your collection."
            }
        }
    }

    func saveCurrentWord() {
        guard let result, !isSaved else { return }
        let saved = WordStore.shared.add(from: result)
        savedItemIDForCurrentLookup = saved.id
        isSaved = true
    }
}

struct LookupPopupView: View {
    @ObservedObject var viewModel: LookupPopupViewModel
    @ObservedObject var settings = SettingsStore.shared

    var onScanScreen: () -> Void
    var onOpenCollection: () -> Void
    var onOpenSettings: () -> Void
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Type a word and press Return…", text: $viewModel.queryText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .onSubmit {
                        viewModel.lookupManualWord(viewModel.queryText)
                    }

                Button {
                    onScanScreen()
                } label: {
                    Label("Scan Screen", systemImage: "text.viewfinder")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("OCR all words on screen so you can click any word")

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)

            if let note = viewModel.statusNote {
                Text(note)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if viewModel.isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Looking up \"\(viewModel.queryText)\"…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result = viewModel.result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // Header row: word, IPA, speak button
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(result.queryWord)
                                .font(.system(size: viewModel.isPhraseQuery ? 16 : 22, weight: viewModel.isPhraseQuery ? .semibold : .bold))
                                .fixedSize(horizontal: false, vertical: true)
                            if !result.phonetic.isEmpty {
                                Text(result.phonetic)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            if viewModel.isEnriching {
                                ProgressView()
                                    .controlSize(.mini)
                                    .help("Fetching richer online definitions / AI context…")
                            }
                            Spacer()
                            Button {
                                SpeechService.shared.speak(result.queryWord)
                            } label: {
                                Image(systemName: "speaker.wave.2.fill")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                            .help("Pronounce word")
                        }

                        // AI translation first, then contextual meaning
                        if !result.displayableTranslation.isEmpty || !result.displayableExplanation.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 5) {
                                    Image(systemName: "sparkles")
                                        .font(.caption2)
                                        .foregroundColor(.accentColor)
                                    Text("In this context")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                }
                                if !result.displayableTranslation.isEmpty {
                                    Text(result.displayableTranslation)
                                        .font(.system(size: viewModel.isPhraseQuery ? 16 : 20, weight: .bold))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                                if !result.displayableExplanation.isEmpty {
                                    Text(result.displayableExplanation)
                                        .font(.system(size: 13))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.12))
                            .cornerRadius(8)
                        } else if !result.aiError.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                Text(result.aiError)
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.1))
                            .cornerRadius(6)
                        } else if settings.useAIProvider && viewModel.isEnriching {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Asking AI (\(settings.aiModelName)) for meaning in this context…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.08))
                            .cornerRadius(6)
                        } else if !settings.useAIProvider {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkles")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text("Want AI context meaning & translation?")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button("API Settings") {
                                    onOpenSettings()
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color(nsColor: .quaternaryLabelColor).opacity(0.12))
                            .cornerRadius(6)
                        }

                        if !result.lemma.isEmpty && result.lemma.lowercased() != result.queryWord.lowercased() {
                            Text("Base form: \(result.lemma)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        // EN -> EN Meanings
                        ForEach(result.meanings.prefix(4)) { meaning in
                            VStack(alignment: .leading, spacing: 5) {
                                if !meaning.partOfSpeech.isEmpty {
                                    Text(meaning.partOfSpeech)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14))
                                        .foregroundColor(.accentColor)
                                        .cornerRadius(4)
                                }

                                ForEach(Array(meaning.definitions.prefix(4).enumerated()), id: \.offset) { idx, def in
                                    Text("\(idx + 1). \(def)")
                                        .font(.system(size: 13))
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if let example = meaning.examples.first {
                                    Text("“\(example)”")
                                        .font(.system(size: 12))
                                        .italic()
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if !meaning.synonyms.isEmpty {
                                    Text("Synonyms: \(meaning.synonyms.joined(separator: ", "))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        if !result.contextSentence.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Captured Context")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.secondary)
                                Text(result.contextSentence)
                                    .font(.caption)
                                    .padding(7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(nsColor: .quaternaryLabelColor).opacity(0.15))
                                    .cornerRadius(6)
                            }
                        }

                        HStack {
                            Text(result.sourceName)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if !result.sourceApp.isEmpty {
                                Text("• \(result.sourceApp)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }

                Divider()

                // Action footer
                HStack {
                    Button {
                        viewModel.saveCurrentWord()
                    } label: {
                        Label(
                            viewModel.isSaved ? "Saved to Collection" : "Add to Collection",
                            systemImage: viewModel.isSaved ? "checkmark.circle.fill" : "plus.circle.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(viewModel.isSaved ? .green : .accentColor)
                    .disabled(viewModel.isSaved)
                    .keyboardShortcut("s", modifiers: [.command])

                    Spacer()

                    Button("Collection") {
                        onOpenCollection()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(width: 460, height: viewModel.isExpanded ? 460 : 110, alignment: .top)
        .background(.regularMaterial)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}
