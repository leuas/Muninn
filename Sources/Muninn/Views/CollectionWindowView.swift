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
    @Published var showCropSheet: Bool = false
    @Published var manualWordText: String = ""
    @Published var screenshotNotice: String?

    let exportVM = ExportSheetViewModel()
    let cropVM = ScreenshotCropViewModel()

    func openCropSheet(for word: SavedWord) {
        let canvasImage = WordStore.shared.originalScreenshotImage(for: word) ?? WordStore.shared.screenshotImage(for: word)
        guard let canvasImage else { return }
        let initialCrop = word.originalScreenshotFilename != nil ? (word.screenshotCropRect ?? .full) : .full
        cropVM.load(image: canvasImage, wordID: word.id, initialRect: initialCrop)
        showCropSheet = true
    }

    func applyCroppedScreenshot(_ pngData: Data, cropRect: NormalizedCropRect, for wordID: UUID) {
        if let updated = WordStore.shared.applyNonDestructiveCrop(for: wordID, croppedPNGData: pngData, cropRect: cropRect) {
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
                    List(selection: $vm.selectedWordID) {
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
        .sheet(isPresented: $vm.showCropSheet) {
            ScreenshotCropSheetView(
                cropVM: vm.cropVM,
                onApply: { pngData, cropRect in
                    if let wordID = vm.cropVM.wordID {
                        vm.applyCroppedScreenshot(pngData, cropRect: cropRect, for: wordID)
                    }
                    vm.showCropSheet = false
                },
                onCancel: {
                    vm.showCropSheet = false
                }
            )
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
                            Text("Captured Screenshot")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                            Spacer()
                            if screenshot != nil {
                                Button {
                                    vm.openCropSheet(for: draft)
                                } label: {
                                    Label("Crop", systemImage: "crop")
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
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

final class ScreenshotCropViewModel: ObservableObject {
    @Published var sourceImage: NSImage?
    @Published var wordID: UUID?
    /// Normalized crop edges in [0, 1] relative to the image
    @Published var left: Double = 0.0
    @Published var right: Double = 1.0
    @Published var top: Double = 0.0
    @Published var bottom: Double = 1.0

    private var initialRect: NormalizedCropRect = .full

    func load(image: NSImage, wordID: UUID, initialRect: NormalizedCropRect = .full) {
        self.sourceImage = image
        self.wordID = wordID
        self.initialRect = initialRect
        self.left = initialRect.left
        self.right = initialRect.right
        self.top = initialRect.top
        self.bottom = initialRect.bottom
    }

    var currentCropRect: NormalizedCropRect {
        NormalizedCropRect(left: left, right: right, top: top, bottom: bottom)
    }

    func resetToFullFrame() {
        left = 0.0
        right = 1.0
        top = 0.0
        bottom = 1.0
    }

    func resetToInitial() {
        left = initialRect.left
        right = initialRect.right
        top = initialRect.top
        bottom = initialRect.bottom
    }

    var pixelDimensionsLabel: String {
        guard let cg = sourceImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return ""
        }
        let w = max(1, Int((Double(cg.width) * max(0.02, right - left)).rounded()))
        let h = max(1, Int((Double(cg.height) * max(0.02, bottom - top)).rounded()))
        return "\(w) × \(h) px"
    }

    func renderCroppedPNG() -> Data? {
        guard let cg = sourceImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let imgW = CGFloat(cg.width)
        let imgH = CGFloat(cg.height)
        let x = max(0, min(imgW - 4, CGFloat(left) * imgW))
        let y = max(0, min(imgH - 4, CGFloat(top) * imgH))
        let w = max(4, min(imgW - x, CGFloat(right - left) * imgW))
        let h = max(4, min(imgH - y, CGFloat(bottom - top) * imgH))

        guard let cropped = cg.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else {
            return nil
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cropped, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

private struct ScreenshotCropSheetView: View {
    @ObservedObject var cropVM: ScreenshotCropViewModel
    var onApply: (Data, NormalizedCropRect) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Crop Screenshot")
                    .font(.title3.bold())
                Spacer()
                Text(cropVM.pixelDimensionsLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            Text("Drag directly on the image to select the area to keep, or trim edges with the sliders below (great for hiding a second subtitle line).")
                .font(.caption)
                .foregroundColor(.secondary)

            if let image = cropVM.sourceImage {
                GeometryReader { geo in
                    let aspect = image.size.width / max(image.size.height, 1)
                    let fitWidth = min(geo.size.width, geo.size.height * aspect)
                    let fitHeight = fitWidth / max(aspect, 0.01)

                    ZStack {
                        Color.black.opacity(0.85)
                            .cornerRadius(8)

                        ZStack(alignment: .topLeading) {
                            Image(nsImage: image)
                                .resizable()
                                .frame(width: fitWidth, height: fitHeight)

                            // Dimmed margins outside the crop rectangle
                            let cropX = CGFloat(cropVM.left) * fitWidth
                            let cropY = CGFloat(cropVM.top) * fitHeight
                            let cropW = max(8, CGFloat(cropVM.right - cropVM.left) * fitWidth)
                            let cropH = max(8, CGFloat(cropVM.bottom - cropVM.top) * fitHeight)

                            // Top mask
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: fitWidth, height: max(0, cropY))
                            // Bottom mask
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: fitWidth, height: max(0, fitHeight - (cropY + cropH)))
                                .offset(y: cropY + cropH)
                            // Left mask
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: max(0, cropX), height: cropH)
                                .offset(y: cropY)
                            // Right mask
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: max(0, fitWidth - (cropX + cropW)), height: cropH)
                                .offset(x: cropX + cropW, y: cropY)

                            // Active crop border
                            Rectangle()
                                .stroke(Color.yellow, lineWidth: 2)
                                .frame(width: cropW, height: cropH)
                                .offset(x: cropX, y: cropY)
                        }
                        .frame(width: fitWidth, height: fitHeight)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { value in
                                    let sx = max(0.0, min(1.0, Double(value.startLocation.x / fitWidth)))
                                    let sy = max(0.0, min(1.0, Double(value.startLocation.y / fitHeight)))
                                    let ex = max(0.0, min(1.0, Double(value.location.x / fitWidth)))
                                    let ey = max(0.0, min(1.0, Double(value.location.y / fitHeight)))
                                    let minX = min(sx, ex)
                                    let maxX = max(sx, ex)
                                    let minY = min(sy, ey)
                                    let maxY = max(sy, ey)
                                    if maxX - minX > 0.04 {
                                        cropVM.left = minX
                                        cropVM.right = maxX
                                    }
                                    if maxY - minY > 0.04 {
                                        cropVM.top = minY
                                        cropVM.bottom = maxY
                                    }
                                }
                        )
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .frame(height: 300)
            }

            // Quick edge trim sliders (super fast for trimming bottom subtitles)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Top").font(.caption).foregroundColor(.secondary)
                    Slider(value: Binding(
                        get: { cropVM.top },
                        set: { cropVM.top = min($0, cropVM.bottom - 0.08) }
                    ), in: 0...0.92)
                    Text("Bottom").font(.caption).foregroundColor(.secondary)
                    Slider(value: Binding(
                        get: { 1.0 - cropVM.bottom },
                        set: { cropVM.bottom = max(cropVM.top + 0.08, 1.0 - $0) }
                    ), in: 0...0.92)
                }
                GridRow {
                    Text("Left").font(.caption).foregroundColor(.secondary)
                    Slider(value: Binding(
                        get: { cropVM.left },
                        set: { cropVM.left = min($0, cropVM.right - 0.08) }
                    ), in: 0...0.92)
                    Text("Right").font(.caption).foregroundColor(.secondary)
                    Slider(value: Binding(
                        get: { 1.0 - cropVM.right },
                        set: { cropVM.right = max(cropVM.left + 0.08, 1.0 - $0) }
                    ), in: 0...0.92)
                }
            }

            HStack {
                Button("Full Frame") {
                    cropVM.resetToFullFrame()
                }
                Button("Reset") {
                    cropVM.resetToInitial()
                }
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button("Apply Crop") {
                    if let png = cropVM.renderCroppedPNG() {
                        onApply(png, cropVM.currentCropRect)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 620, height: 520)
    }
}
