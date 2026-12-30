import AppKit
import SwiftUI

@MainActor
final class LookupPopupViewModel: ObservableObject {
    @Published var queryText: String = ""
    @Published var isLoading: Bool = false
    @Published var isEnriching: Bool = false
    @Published var result: LookupResult?
    @Published var isSaved: Bool = false
    @Published var statusNote: String?

    var onLayoutChange: ((Bool) -> Void)?
    private var activeTask: Task<Void, Never>?
    private var current: LookupSession?
    @Published var isCorrecting = false
    @Published var correctedText = ""
    @Published var correctedContext = ""
    @Published var correctionError: String?
    var canCorrect: Bool { current?.usedOCR == true && current?.draft.queryWord.isEmpty == false }

    var isExpanded: Bool {
        isLoading || result != nil
    }

    /// Multi-word queries (phrases, sentences) get smaller type than a single headword.
    var isPhraseQuery: Bool {
        (result?.queryWord ?? queryText).contains(" ")
    }

    func performLookup(captured: CapturedContext, saveToCollection: Bool = false) {
        let session = LookupSession(word: TextCaptureService.lookupText(captured.word),
                                    context: captured.contextSentence, source: captured.sourceApp,
                                    usedOCR: captured.usedOCR, pictures: captured.pictures)
        start(session, saveToCollection: saveToCollection)
    }

    func lookupManualWord(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        start(LookupSession(word: trimmed))
    }

    func beginCorrection() {
        guard let current, canCorrect else { return }
        correctedText = current.draft.queryWord
        correctedContext = current.draft.contextSentence
        correctionError = nil
        isCorrecting = true
    }

    func applyCorrection() {
        guard let updated = current?.corrected(word: correctedText, context: correctedContext, in: .shared) else {
            correctionError = "Check the text. The card may have changed, been deleted or already exist."
            return
        }
        activeTask?.cancel() // Supersedes an earlier spelling of the same card.
        start(updated)
    }

    func dismiss() {
        if current?.savedID == nil { activeTask?.cancel() }
        current = nil // Release the frozen crop of an unsaved lookup when the panel closes.
        isCorrecting = false
    }

    private func start(_ session: LookupSession, saveToCollection: Bool = false) {
        // Saved lookups keep enriching their own cards independently of the current popup.
        if current?.savedID == nil, current != nil { activeTask?.cancel() }
        current = session
        isCorrecting = false
        let input = session.draft
        queryText = input.queryWord
        guard !queryText.isEmpty else {
            statusNote = "No word detected — type a word above or click Scan Screen."
            result = nil
            isLoading = false
            isEnriching = false
            isSaved = false
            onLayoutChange?(false)
            return
        }

        let settings = SettingsStore.shared
        result = DictionaryService.shared.instantOfflineLookup(
            word: input.queryWord, contextSentence: input.contextSentence, sourceApp: input.sourceApp
        )
        if saveToCollection || settings.autoSaveLookups {
            session.save(result, in: .shared)
        }
        isSaved = WordStore.shared.contains(word: queryText)
        if saveToCollection {
            statusNote = session.savedID == nil ? "Already in your collection." : "Brushed text saved to your collection."
        } else {
            statusNote = session.usedOCR ? "Captured via OCR" : nil
        }
        isLoading = result == nil
        isEnriching = !isLoading && (settings.useOnlineDictionaryAPI || settings.useAIProvider)
        onLayoutChange?(true)

        activeTask = Task { @MainActor [weak self] in
            await DictionaryService.shared.lookupProgressive(
                word: input.queryWord, contextSentence: input.contextSentence, sourceApp: input.sourceApp
            ) { updated, more in
                guard !Task.isCancelled else { return }
                session.apply(updated, in: .shared)
                guard let self, self.current === session else { return }
                self.result = updated
                self.isLoading = false
                self.isEnriching = more
                self.isSaved = WordStore.shared.contains(word: updated.queryWord)
                self.onLayoutChange?(true)
            }
        }
    }

    func saveCurrentWord() {
        guard let current, !isSaved else { return }
        current.save(result, in: .shared)
        isSaved = WordStore.shared.contains(word: current.draft.queryWord)
    }
}

struct LookupPopupView: View {
    @ObservedObject var viewModel: LookupPopupViewModel
    @ObservedObject var settings = SettingsStore.shared

    var onScanScreen: () -> Void
    var onOpenCollection: () -> Void
    var onOpenSettings: () -> Void
    var onClose: () -> Void

    private var correctionEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recognized text").font(.headline)
            TextField("Word or phrase", text: $viewModel.correctedText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
            Text("Context sentence").font(.subheadline.weight(.medium))
            TextEditor(text: $viewModel.correctedContext)
                .font(.body)
                .padding(4)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            Text(viewModel.correctionError ?? "Keeps the screenshot and updates the card saved from this lookup. Use the search bar for a new lookup.")
                .font(.caption)
                .foregroundColor(viewModel.correctionError == nil ? .secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { viewModel.isCorrecting = false }
                Button("Apply & Look Up") { viewModel.applyCorrection() }
                    .buttonStyle(.borderedProminent)
                    .disabled(TextCaptureService.lookupText(viewModel.correctedText).isEmpty)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Type a word and press Return…", text: $viewModel.queryText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .disabled(viewModel.isCorrecting)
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

            if let note = viewModel.statusNote, !viewModel.isCorrecting {
                HStack {
                    Text(note).foregroundColor(.secondary)
                    Spacer()
                    if viewModel.canCorrect {
                        Button("Correct OCR…") { viewModel.beginCorrection() }
                            .buttonStyle(.link)
                    }
                }
                .font(.caption)
            }

            if viewModel.isCorrecting {
                correctionEditor
            } else if viewModel.isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Looking up \"\(viewModel.queryText)\"…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button(viewModel.isSaved ? "Saved to Collection" : "Add to Collection") {
                        viewModel.saveCurrentWord()
                    }
                    .disabled(viewModel.isSaved)
                    .keyboardShortcut("s", modifiers: [.command])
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
