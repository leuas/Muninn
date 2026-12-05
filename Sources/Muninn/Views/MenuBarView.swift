import SwiftUI

final class MenuBarViewModel: ObservableObject {
    static let shared = MenuBarViewModel()
    @Published var quickWord: String = ""
}

struct MenuBarView: View {
    @ObservedObject var store = WordStore.shared
    @ObservedObject var settings = SettingsStore.shared
    @ObservedObject var vm = MenuBarViewModel.shared

    var onQuickLookup: (String) -> Void
    var onScanScreen: () -> Void
    var onOpenCollection: () -> Void
    var onOpenSettings: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Muninn")
                    .font(.headline)
                Spacer()
                Text(settings.hotkey.displayTitle)
                    .font(.caption.monospaced().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .foregroundColor(.accentColor)
                    .cornerRadius(4)
            }

            HStack(spacing: 6) {
                TextField("Quick lookup…", text: $vm.quickWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { triggerQuickLookup() }
                Button("Go") { triggerQuickLookup() }
                    .disabled(vm.quickWord.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Button {
                onScanScreen()
            } label: {
                Label("Scan Full Screen (Clickable OCR)", systemImage: "text.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)

            Divider()

            if !store.words.isEmpty {
                Text("Recent Saved Words (\(store.words.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)

                ForEach(store.words.prefix(5)) { item in
                    HStack {
                        Text(item.word)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if item.exportedToAnki {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onQuickLookup(item.word)
                    }
                }

                Divider()
            }

            Button {
                onOpenCollection()
            } label: {
                Label("Open Word Collection & Export…", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                onOpenSettings()
            } label: {
                Label("Settings, Shortcuts & AI API…", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Divider()

            Button {
                onQuit()
            } label: {
                Label("Quit Muninn", systemImage: "power")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 290)
    }

    private func triggerQuickLookup() {
        let trimmed = vm.quickWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        vm.quickWord = ""
        onQuickLookup(trimmed)
    }
}
