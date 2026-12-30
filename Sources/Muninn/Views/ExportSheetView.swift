import AppKit
import SwiftUI

final class ExportSheetViewModel: ObservableObject {
    @Published var format: AnkiExportFormat = .apkg
    @Published var deckName: String = SettingsStore.shared.defaultDeckName
    @Published var onlyUnexported: Bool = true
    @Published var includeScreenshots: Bool = true
    @Published var markAsExported: Bool = true
    @Published var statusMessage: String?
    @Published var isError: Bool = false
    @Published var isSyncingAnkiConnect: Bool = false
}

struct ExportSheetView: View {
    @ObservedObject var store: WordStore
    @ObservedObject var settings = SettingsStore.shared
    @ObservedObject var vm: ExportSheetViewModel
    var onDismiss: () -> Void

    private var wordsToExport: [SavedWord] {
        vm.onlyUnexported ? store.words.filter { !$0.exportedToAnki } : store.words
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Word Collection to Anki")
                .font(.title2.bold())

            Form {
                Picker("Export Format", selection: $vm.format) {
                    ForEach(AnkiExportFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }

                TextField("Anki Deck Name", text: $vm.deckName)

                Toggle("Export only unexported words (\(store.words.filter { !$0.exportedToAnki }.count) of \(store.words.count))", isOn: $vm.onlyUnexported)

                if vm.format == .apkg {
                    Toggle("Embed captured screenshots in Anki cards", isOn: $vm.includeScreenshots)
                }

                Toggle("Mark exported words as exported", isOn: $vm.markAsExported)
            }
            .formStyle(.grouped)

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text(formatHelpTitle)
                        .font(.caption.weight(.semibold))
                    Text(formatHelpBody)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            if store.hasPendingPictures {
                Text("Finishing captured screenshots…").font(.caption)
            } else if let statusMessage = vm.statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundColor(vm.isError ? .red : .green)
            }

            HStack {
                Button {
                    syncViaAnkiConnect()
                } label: {
                    if vm.isSyncingAnkiConnect {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sync via AnkiConnect", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(wordsToExport.isEmpty || vm.isSyncingAnkiConnect || store.hasPendingPictures)
                .help("Requires Anki Desktop running with AnkiConnect add-on (2055492159)")

                Spacer()

                Button("Close") { onDismiss() }

                Button("Export \(wordsToExport.count) Words…") {
                    exportFile()
                }
                .buttonStyle(.borderedProminent)
                .disabled(wordsToExport.isEmpty || store.hasPendingPictures)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var formatHelpTitle: String {
        switch vm.format {
        case .apkg: return "Native Anki Package (.apkg)"
        case .tsv: return "Anki Text Import (.tsv)"
        case .csv: return "CSV Table (.csv)"
        }
    }

    private var formatHelpBody: String {
        switch vm.format {
        case .apkg:
            return "Double-click the exported .apkg file (or open Anki → File → Import) to import the complete deck with styled front/back cards and embedded screenshots."
        case .tsv:
            return "Open Anki → File → Import and select the .tsv file. Includes Anki 2.1.54+ headers (#separator:tab, #html:true, #deck) for automatic field mapping."
        case .csv:
            return "Exports every field (word, lemma, phonetic, definition, translation, context, notes, tags) for spreadsheets, Notion, or Quizlet."
        }
    }

    private func exportFile() {
        let items = wordsToExport
        guard !items.isEmpty else { return }

        settings.defaultDeckName = vm.deckName

        let panel = NSSavePanel()
        panel.title = "Export Anki File"
        panel.nameFieldStringValue = "\(vm.deckName.replacingOccurrences(of: " ", with: "_")).\(vm.format.fileExtension)"
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            switch vm.format {
            case .apkg:
                try AnkiExporter.shared.exportAPKG(
                    words: items,
                    deckName: vm.deckName,
                    includeScreenshots: vm.includeScreenshots,
                    wordStore: store,
                    to: url
                )
            case .tsv:
                try AnkiExporter.shared.exportTSV(words: items, deckName: vm.deckName, to: url)
            case .csv:
                try AnkiExporter.shared.exportCSV(words: items, to: url)
            }

            if vm.markAsExported {
                store.markExported(ids: Set(items.map(\.id)))
            }

            vm.isError = false
            vm.statusMessage = "Exported \(items.count) words to \(url.lastPathComponent)."
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            vm.isError = true
            vm.statusMessage = error.localizedDescription
        }
    }

    private func syncViaAnkiConnect() {
        let items = wordsToExport
        guard !items.isEmpty else { return }
        vm.isSyncingAnkiConnect = true
        vm.statusMessage = nil

        Task { @MainActor in
            defer { vm.isSyncingAnkiConnect = false }
            do {
                let count = try await AnkiExporter.shared.syncToAnkiConnect(
                    words: items,
                    deckName: vm.deckName,
                    urlString: settings.ankiConnectURL
                )
                if vm.markAsExported {
                    store.markExported(ids: Set(items.map(\.id)))
                }
                vm.isError = false
                vm.statusMessage = "Synced \(count) new notes directly into Anki deck \"\(vm.deckName)\"."
            } catch {
                vm.isError = true
                vm.statusMessage = "Could not connect to AnkiConnect (\(error.localizedDescription)). Make sure Anki is open with AnkiConnect installed."
            }
        }
    }
}
