import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum WordFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case unexported = "Unexported"
    case exported = "Exported"

    var id: String { rawValue }
}

@MainActor
final class CollectionViewModel: ObservableObject {
    static let shared = CollectionViewModel()

    @Published var searchText: String = ""
    @Published var filter: WordFilter = .all
    /// The editor shows only when exactly one word is selected.
    @Published var selectedWordIDs: Set<UUID> = [] {
        didSet {
            if selectedWordIDs.count == 1,
               let id = selectedWordIDs.first,
               let word = WordStore.shared.words.first(where: { $0.id == id }) {
                editorDraft = word
            } else {
                editorDraft = nil
            }
        }
    }
    @Published var editorDraft: SavedWord?
    @Published var showExportSheet: Bool = false
    @Published var showAddManualSheet: Bool = false
    @Published var showScreenshotEditor: Bool = false
    /// Only multi-word deletes need confirmation.
    @Published var pendingDeleteIDs: Set<UUID> = []
    @Published var manualWordText: String = ""
    @Published var screenshotNotice: String?

    let exportVM = ExportSheetViewModel()
    let screenshotEditorVM = ScreenshotEditorViewModel()

    func openScreenshotEditor(for word: SavedWord) {
        guard screenshotEditorVM.load(word) else {
            screenshotNotice = "This card's screenshot files are missing."
            return
        }
        showScreenshotEditor = true
    }

    func applyScreenshotEdit(parts: [ScreenshotPart], layout: ScreenshotLayout, png: Data) {
        guard let wordID = screenshotEditorVM.wordID else { return }
        if let updated = WordStore.shared.applyScreenshotEdit(for: wordID, parts: parts, layout: layout, renderedPNG: png) {
            editorDraft = updated
            screenshotNotice = nil
        }
    }

    func applyNewScreenshotData(_ pngData: Data, for wordID: UUID) {
        if let updated = WordStore.shared.replaceScreenshot(for: wordID, with: pngData) {
            editorDraft = updated
            screenshotNotice = nil
        }
    }

    func removeScreenshot(for wordID: UUID) {
        if let updated = WordStore.shared.removeScreenshot(for: wordID) {
            editorDraft = updated
            screenshotNotice = nil
        }
    }

    func deleteWords(ids: Set<UUID>) {
        selectedWordIDs.subtract(ids)
        WordStore.shared.delete(ids: ids)
    }

    func saveDraft(_ updated: SavedWord) {
        WordStore.shared.update(updated)
    }

    func openExport() {
        exportVM.deckName = SettingsStore.shared.defaultDeckName
        exportVM.statusMessage = nil
        showExportSheet = true
    }
}

struct CollectionWindowView: View {
    @ObservedObject var store = WordStore.shared
    @ObservedObject var vm = CollectionViewModel.shared

    var onOpenSettings: () -> Void

    private var filteredWords: [SavedWord] {
        let query = vm.searchText
        func matches(_ text: String) -> Bool {
            text.range(of: query, options: .caseInsensitive) != nil
        }
        return store.words.filter { item in
            switch vm.filter {
            case .all: break
            case .unexported: if item.exportedToAnki { return false }
            case .exported: if !item.exportedToAnki { return false }
            }

            if query.isEmpty { return true }
            return matches(item.word)
                || matches(item.definition)
                || matches(item.translation)
                || matches(item.contextSentence)
                || item.tags.contains(where: matches)
        }
    }

    private var groupedWords: [(String, [SavedWord])] {
        let order = ["Today", "Yesterday", "This Week", "Earlier"]
        let dict = Dictionary(grouping: filteredWords) { $0.displayDateGroup }
        return order.compactMap { key in
            guard let items = dict[key], !items.isEmpty else { return nil }
            return (key, items)
        }
    }

    var body: some View {
        // Filtered once per render; the editor re-renders this view on every keystroke.
        let groups = groupedWords
        // Selected words hidden by the search/filter are left out so they can't be deleted unseen.
        let visibleIDs = Set(groups.flatMap { $0.1.map(\.id) })
        let selectedVisibleIDs = vm.selectedWordIDs.intersection(visibleIDs)
        NavigationSplitView {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("Search words, tags, definitions…", text: $vm.searchText)
                            .textFieldStyle(.plain)
                    }
                    .padding(6)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(6)

                    Picker("Filter", selection: $vm.filter) {
                        ForEach(WordFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(10)

                Divider()

                if groups.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "book.closed")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text(store.words.isEmpty ? "No Saved Words Yet" : "No Matching Words")
                            .font(.headline)
                        Text("Select any word in any app and press \(SettingsStore.shared.hotkey.displayTitle) to look it up and save it here.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $vm.selectedWordIDs) {
                        ForEach(groups, id: \.0) { groupTitle, items in
                            Section(groupTitle) {
                                ForEach(items) { item in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(item.word)
                                                    .font(.headline)
                                                if !item.partOfSpeech.isEmpty {
                                                    Text(item.partOfSpeech)
                                                        .font(.caption2)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.accentColor.opacity(0.14))
                                                        .foregroundColor(.accentColor)
                                                        .cornerRadius(3)
                                                }
                                            }
                                            Text(item.definition.replacingOccurrences(of: "\n", with: " "))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if item.exportedToAnki {
                                            Image(systemName: "checkmark.seal.fill")
                                                .foregroundColor(.green)
                                                .help("Already exported to Anki")
                                        }
                                    }
                                    .tag(item.id)
                                }
                            }
                        }
                    }
                    // Right-clicking a selected row targets the whole selection; otherwise just that row.
                    .contextMenu(forSelectionType: UUID.self) { selection in
                        let ids = selection.intersection(visibleIDs)
                        if ids.count == 1, let id = ids.first, let word = store.words.first(where: { $0.id == id }) {
                            Button("Speak") { SpeechService.shared.speak(word.word) }
                            Divider()
                        }
                        if !ids.isEmpty {
                            Button(ids.count > 1 ? "Delete \(ids.count) Words" : "Delete", role: .destructive) {
                                requestDelete(ids)
                            }
                        }
                    }
                    .onDeleteCommand {
                        requestDelete(selectedVisibleIDs)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            if vm.editorDraft != nil {
                WordEditorDetailView(
                    vm: vm,
                    onDelete: { vm.deleteWords(ids: vm.selectedWordIDs) }
                )
            } else if selectedVisibleIDs.count > 1 {
                VStack(spacing: 12) {
                    Image(systemName: "checklist")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("\(selectedVisibleIDs.count) words selected")
                        .font(.title3)
                        .foregroundColor(.secondary)
                    Button(role: .destructive) {
                        requestDelete(selectedVisibleIDs)
                    } label: {
                        Label("Delete \(selectedVisibleIDs.count) Words", systemImage: "trash")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "rectangle.stack.badge.plus")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Select a word to edit its Anki card fields")
                        .font(.title3)
                        .foregroundColor(.secondary)
                    Text("\(store.words.count) saved words (\(store.words.filter { !$0.exportedToAnki }.count) unexported)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    vm.showAddManualSheet = true
                } label: {
                    Label("Add Word", systemImage: "plus")
                }

                Button {
                    vm.openExport()
                } label: {
                    Label("Export to Anki", systemImage: "square.and.arrow.up")
                }
                .disabled(store.words.isEmpty)

                Button {
                    onOpenSettings()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $vm.showExportSheet) {
            ExportSheetView(
                store: store,
                vm: vm.exportVM,
                onDismiss: { vm.showExportSheet = false }
            )
        }
        .sheet(isPresented: $vm.showAddManualSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Look Up & Add Word")
                    .font(.headline)
                TextField("Enter word…", text: $vm.manualWordText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addManualWord() }
                HStack {
                    Spacer()
                    Button("Cancel") {
                        vm.manualWordText = ""
                        vm.showAddManualSheet = false
                    }
                    Button("Look Up & Add") { addManualWord() }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.manualWordText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(isPresented: $vm.showScreenshotEditor) {
            ScreenshotEditorSheet(
                vm: vm.screenshotEditorVM,
                onApply: { parts, layout, png in
                    vm.applyScreenshotEdit(parts: parts, layout: layout, png: png)
                    vm.showScreenshotEditor = false
                },
                onCancel: {
                    vm.showScreenshotEditor = false
                }
            )
        }
        .confirmationDialog(
            "Delete \(vm.pendingDeleteIDs.count) words?",
            isPresented: Binding(
                get: { !vm.pendingDeleteIDs.isEmpty },
                set: { if !$0 { vm.pendingDeleteIDs = [] } }
            ),
            titleVisibility: .visible,
            presenting: vm.pendingDeleteIDs
        ) { ids in
            Button("Delete \(ids.count) Words", role: .destructive) {
                vm.deleteWords(ids: ids)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This also removes their screenshots and can't be undone.")
        }
        .frame(minWidth: 820, minHeight: 580)
    }

    /// A single word is deleted right away, as before; several ask for confirmation first.
    private func requestDelete(_ ids: Set<UUID>) {
        if ids.count > 1 {
            vm.pendingDeleteIDs = ids
        } else if !ids.isEmpty {
            vm.deleteWords(ids: ids)
        }
    }

    private func addManualWord() {
        let query = vm.manualWordText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        vm.manualWordText = ""
        vm.showAddManualSheet = false

        Task { @MainActor in
            let lookup = await DictionaryService.shared.lookup(word: query)
            let saved = store.add(from: lookup)
            vm.selectedWordIDs = [saved.id]
        }
    }
}

private struct WordEditorDetailView: View {
    @ObservedObject var vm: CollectionViewModel
    var onDelete: () -> Void

    private func binding<T>(_ keyPath: WritableKeyPath<SavedWord, T>, default defaultValue: T) -> Binding<T> {
        Binding(
            get: { vm.editorDraft?[keyPath: keyPath] ?? defaultValue },
            set: { newVal in
                guard var draft = vm.editorDraft else { return }
                draft[keyPath: keyPath] = newVal
                vm.editorDraft = draft
                vm.saveDraft(draft)
            }
        )
    }

    var body: some View {
        if let draft = vm.editorDraft {
            let screenshot = WordStore.shared.screenshotImage(for: draft)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(draft.word)
                            .font(.title.bold())
                        Button {
                            SpeechService.shared.speak(draft.word)
                        } label: {
                            Image(systemName: "speaker.wave.2.fill")
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                        Toggle("Exported", isOn: binding(\.exportedToAnki, default: false))
                            .toggleStyle(.checkbox)
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(draft.pictureParts.count > 1 ? "Captured Screenshots (\(draft.pictureParts.count))" : "Captured Screenshot")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                            Spacer()
                            if screenshot != nil {
                                Button {
                                    vm.openScreenshotEditor(for: draft)
                                } label: {
                                    Label("Edit", systemImage: "crop")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button {
                                pickReplacementImage(for: draft.id)
                            } label: {
                                Label("Replace…", systemImage: "photo")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                pasteImageFromClipboard(for: draft.id)
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if screenshot != nil {
                                Button(role: .destructive) {
                                    vm.removeScreenshot(for: draft.id)
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Remove screenshot")
                            }
                        }

                        if let notice = vm.screenshotNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundColor(.orange)
                        }

                        if let image = screenshot {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 320, alignment: .leading)
                                .cornerRadius(8)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                                )
                        }
                    }

                    Group {
                        fieldRow("Word", text: binding(\.word, default: ""))
                        HStack(spacing: 12) {
                            fieldRow("Base Form (Lemma)", text: binding(\.lemma, default: ""))
                            fieldRow("Phonetic / IPA", text: binding(\.phonetic, default: ""))
                            fieldRow("Part of Speech", text: binding(\.partOfSpeech, default: ""))
                        }
                        multilineField("Definition & Context Meaning", text: binding(\.definition, default: ""), minHeight: 90)
                        multilineField("Translation", text: binding(\.translation, default: ""), minHeight: 55)
                        multilineField("Context Sentence", text: binding(\.contextSentence, default: ""), minHeight: 65)
                        multilineField("Personal Notes", text: binding(\.notes, default: ""), minHeight: 50)
                        HStack(spacing: 12) {
                            fieldRow("Tags (comma-separated)", text: binding(\.tagsString, default: ""))
                            fieldRow("Source App", text: binding(\.sourceApp, default: ""))
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private func fieldRow(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            TextField(label, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func multilineField(_ label: String, text: Binding<String>, minHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            TextEditor(text: text)
                .font(.body)
                .frame(minHeight: minHeight)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )
        }
    }

    private func pickReplacementImage(for wordID: UUID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Replacement Screenshot"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK,
              let url = panel.url,
              let nsImage = NSImage(contentsOf: url),
              let pngData = encodeImageAsPNG(nsImage) else {
            return
        }
        vm.applyNewScreenshotData(pngData, for: wordID)
    }

    private func pasteImageFromClipboard(for wordID: UUID) {
        let pb = NSPasteboard.general
        if let nsImage = NSImage(pasteboard: pb), let pngData = encodeImageAsPNG(nsImage) {
            vm.applyNewScreenshotData(pngData, for: wordID)
            return
        }
        if let tiff = pb.data(forType: .tiff),
           let nsImage = NSImage(data: tiff),
           let pngData = encodeImageAsPNG(nsImage) {
            vm.applyNewScreenshotData(pngData, for: wordID)
            return
        }
        vm.screenshotNotice = "No image found on the clipboard."
    }

    private func encodeImageAsPNG(_ image: NSImage) -> Data? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap(ScreenshotCompositor.pngData)
    }
}
