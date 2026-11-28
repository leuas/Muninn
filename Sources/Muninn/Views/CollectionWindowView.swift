import AppKit
import SwiftUI

enum WordFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case unexported = "Unexported"
    case exported = "Exported"

    var id: String { rawValue }
}

final class CollectionViewModel: ObservableObject {
    static let shared = CollectionViewModel()

    @Published var searchText: String = ""
    @Published var filter: WordFilter = .all
    @Published var selectedWordID: UUID? {
        didSet {
            if let id = selectedWordID, let word = WordStore.shared.words.first(where: { $0.id == id }) {
                editorDraft = word
            } else {
                editorDraft = nil
            }
        }
    }
    @Published var editorDraft: SavedWord?
    @Published var showExportSheet: Bool = false
    @Published var showAddManualSheet: Bool = false
    @Published var manualWordText: String = ""

    let exportVM = ExportSheetViewModel()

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
        store.words.filter { item in
            switch vm.filter {
            case .all: break
            case .unexported: if item.exportedToAnki { return false }
            case .exported: if !item.exportedToAnki { return false }
            }

            if vm.searchText.isEmpty { return true }
            let q = vm.searchText.lowercased()
            return item.word.lowercased().contains(q)
                || item.definition.lowercased().contains(q)
                || item.translation.lowercased().contains(q)
                || item.contextSentence.lowercased().contains(q)
                || item.tags.contains(where: { $0.lowercased().contains(q) })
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

                if filteredWords.isEmpty {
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
                    List(selection: $vm.selectedWordID) {
                        ForEach(groupedWords, id: \.0) { groupTitle, items in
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
                                    .contextMenu {
                                        Button("Speak") { SpeechService.shared.speak(item.word) }
                                        Divider()
                                        Button("Delete", role: .destructive) {
                                            if vm.selectedWordID == item.id { vm.selectedWordID = nil }
                                            store.delete(item)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            if vm.editorDraft != nil {
                WordEditorDetailView(
                    vm: vm,
                    onDelete: {
                        if let id = vm.selectedWordID, let word = store.words.first(where: { $0.id == id }) {
                            vm.selectedWordID = nil
                            store.delete(word)
                        }
                    }
                )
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
        .frame(minWidth: 820, minHeight: 580)
    }

    private func addManualWord() {
        let query = vm.manualWordText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        vm.manualWordText = ""
        vm.showAddManualSheet = false

        Task { @MainActor in
            let lookup = await DictionaryService.shared.lookup(word: query)
            let saved = store.add(from: lookup)
            vm.selectedWordID = saved.id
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

                    if let image = WordStore.shared.screenshotImage(for: draft) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Captured Screenshot (Highlighted Word)")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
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
}
