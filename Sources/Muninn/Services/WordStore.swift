import AppKit
import Foundation

final class WordStore: ObservableObject {
    static let shared = WordStore()

    @Published private(set) var words: [SavedWord] = []

    let appSupportDirectory: URL
    let screenshotsDirectory: URL
    private let wordsFileURL: URL

    /// Writes are coalesced and done off the main thread: the collection editor saves on every keystroke.
    private let saveQueue = DispatchQueue(label: "com.muninn.wordstore.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private static let saveDelay: TimeInterval = 0.5
    @Published private var pendingPictures: [UUID: Task<Void, Never>] = [:]
    var hasPendingPictures: Bool { !pendingPictures.isEmpty }

    /// Decoded screenshots by filename. Changing a screenshot always writes a new filename, so entries never go stale.
    private let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let newDirectory = base.appendingPathComponent("Muninn", isDirectory: true)
        let legacyDirectory = base.appendingPathComponent("LookupperMac", isDirectory: true)
        if !FileManager.default.fileExists(atPath: newDirectory.path),
           FileManager.default.fileExists(atPath: legacyDirectory.path) {
            try? FileManager.default.moveItem(at: legacyDirectory, to: newDirectory)
        }
        self.init(directory: newDirectory)
    }

    init(directory: URL) {
        self.appSupportDirectory = directory
        self.screenshotsDirectory = appSupportDirectory.appendingPathComponent("screenshots", isDirectory: true)
        self.wordsFileURL = appSupportDirectory.appendingPathComponent("words.json")

        try? FileManager.default.createDirectory(at: screenshotsDirectory, withIntermediateDirectories: true)
        load()
    }

    func contains(word: String) -> Bool {
        let normalized = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return words.contains { $0.word.lowercased() == normalized }
    }

    /// A confirmed word must not depend on the lifetime of the popup, the network, or image rendering.
    @MainActor @discardableResult
    func add(from lookup: LookupResult, pictures: [ScreenshotCompositor.Piece] = []) -> SavedWord {
        let item = lookup.toSavedWord()
        words.insert(item, at: 0)
        save(immediately: true)
        if !pictures.isEmpty {
            let id = item.id
            let directory = screenshotsDirectory
            pendingPictures[id] = Task {
                defer { pendingPictures[id] = nil }
                guard !Task.isCancelled else { return }
                let stored = await Task.detached(priority: .utility) {
                    Self.storePictures(pictures, in: directory)
                }.value
                guard let stored else {
                    NSLog("Muninn: could not save the captured image; the word was saved without it")
                    return
                }
                guard !Task.isCancelled, let index = words.firstIndex(where: { $0.id == id }),
                      words[index].screenshotFiles.isEmpty else {
                    // Deleted or manually replaced while encoding. Never resurrect the original.
                    removeFiles(Set(stored.parts.map(\.originalFilename) + [stored.shot]))
                    return
                }
                var word = words[index]
                word.screenshotFilename = stored.shot
                word.screenshotParts = stored.parts.isEmpty ? nil : stored.parts
                word.screenshotLayout = stored.parts.count > 1 ? .stacked : nil
                words[index] = word
                save(immediately: true)
            }
        }
        return item
    }

    @MainActor
    func finishSavingPictures() async {
        while let task = pendingPictures.values.first { await task.value }
    }

    /// Encode each unmarked original once and render the final card directly from the in-memory crops.
    private static func storePictures(_ pictures: [ScreenshotCompositor.Piece], in directory: URL)
        -> (shot: String, parts: [ScreenshotPart])? {
        if pictures.count == 1, let only = pictures.first, only.cropRect == .full, only.highlights.isEmpty {
            // An Accessibility selection is already the finished card.
            guard let data = ScreenshotCompositor.pngData(only.image),
                  let shot = writeImage(data, prefix: "shot", in: directory) else { return nil }
            return (shot, [])
        }
        guard let rendered = ScreenshotCompositor.renderPNG(pictures, layout: .stacked),
              let shot = writeImage(rendered, prefix: "shot", in: directory) else { return nil }
        var parts: [ScreenshotPart] = []
        for piece in pictures {
            guard let png = ScreenshotCompositor.pngData(piece.image),
                  let filename = writeImage(png, prefix: "orig", in: directory) else {
                // Keep the complete card, not a misleading partial set of editable frames.
                for part in parts {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(part.originalFilename))
                }
                return (shot, [])
            }
            parts.append(ScreenshotPart(originalFilename: filename, cropRect: piece.cropRect, highlights: piece.highlights))
        }
        return (shot, parts)
    }

    func addManual(_ item: SavedWord) {
        words.insert(item, at: 0)
        save()
    }

    func update(_ updated: SavedWord) {
        guard let index = words.firstIndex(where: { $0.id == updated.id }) else { return }
        words[index] = updated
        save()
    }

    func delete(ids: Set<UUID>) {
        for word in words where ids.contains(word.id) {
            pendingPictures[word.id]?.cancel()
            removeFiles(word.screenshotFiles)
        }
        words.removeAll { ids.contains($0.id) }
        save()
    }

    func delete(_ word: SavedWord) {
        delete(ids: [word.id])
    }

    func markExported(ids: Set<UUID>) {
        for idx in words.indices where ids.contains(words[idx].id) {
            words[idx].exportedToAnki = true
        }
        save()
    }

    func screenshotURL(for word: SavedWord) -> URL? {
        guard let filename = word.screenshotFilename else { return nil }
        let url = screenshotsDirectory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func screenshotImage(for word: SavedWord) -> NSImage? {
        cachedImage(named: word.screenshotFilename)
    }

    /// A screenshot file by name, e.g. a picture part's original.
    func image(named filename: String) -> NSImage? {
        cachedImage(named: filename)
    }

    private func cachedImage(named filename: String?) -> NSImage? {
        guard let filename else { return nil }
        if let cached = imageCache.object(forKey: filename as NSString) {
            return cached
        }
        let url = screenshotsDirectory.appendingPathComponent(filename)
        guard let image = NSImage(contentsOf: url) else { return nil }
        imageCache.setObject(image, forKey: filename as NSString)
        return image
    }

    // MARK: Editing a card's pictures
    //
    // Every change writes its new files first, then points the card at them, then deletes only the files the card
    // no longer references. Older cards whose finished image is also their only original keep it that way.

    /// Saves edited pictures (crops, layout, removed parts) together with the image rendered from them.
    @discardableResult
    func applyScreenshotEdit(
        for wordID: UUID,
        parts: [ScreenshotPart],
        layout: ScreenshotLayout,
        renderedPNG: Data
    ) -> SavedWord? {
        guard let shot = writeImage(renderedPNG, prefix: "shot") else { return nil }
        return changeScreenshots(of: wordID) { word in
            word.screenshotFilename = shot
            word.screenshotParts = parts
            word.screenshotLayout = layout
        }
    }

    /// Replaces all pictures with one new image (picked from disk or pasted).
    @discardableResult
    func replaceScreenshot(for wordID: UUID, with pngData: Data) -> SavedWord? {
        guard let original = writeImage(pngData, prefix: "orig"),
              let shot = writeImage(pngData, prefix: "shot") else { return nil }
        return changeScreenshots(of: wordID) { word in
            word.screenshotFilename = shot
            word.screenshotParts = [ScreenshotPart(originalFilename: original, cropRect: .full)]
            word.screenshotLayout = nil
        }
    }

    @discardableResult
    func removeScreenshot(for wordID: UUID) -> SavedWord? {
        changeScreenshots(of: wordID) { word in
            word.screenshotFilename = nil
            word.screenshotParts = nil
            word.screenshotLayout = nil
        }
    }

    private func changeScreenshots(of wordID: UUID, _ change: (inout SavedWord) -> Void) -> SavedWord? {
        guard let index = words.firstIndex(where: { $0.id == wordID }) else { return nil }
        pendingPictures[wordID]?.cancel()
        let filesBefore = words[index].screenshotFiles
        var word = words[index]
        change(&word)
        // The legacy single-picture fields are folded into `screenshotParts` by any edit
        word.originalScreenshotFilename = nil
        word.screenshotCropRect = nil
        words[index] = word
        removeFiles(filesBefore.subtracting(word.screenshotFiles))
        save()
        return word
    }

    private func writeImage(_ pngData: Data, prefix: String) -> String? {
        Self.writeImage(pngData, prefix: prefix, in: screenshotsDirectory)
    }

    private static func writeImage(_ pngData: Data, prefix: String, in directory: URL) -> String? {
        let filename = "\(prefix)_\(UUID().uuidString).png"
        let url = directory.appendingPathComponent(filename)
        return (try? pngData.write(to: url, options: .atomic)) != nil ? filename : nil
    }

    private func removeFiles(_ filenames: Set<String>) {
        for filename in filenames {
            try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(filename))
            imageCache.removeObject(forKey: filename as NSString)
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: wordsFileURL.path),
              let data = try? Data(contentsOf: wordsFileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([SavedWord].self, from: data) {
            self.words = decoded
        }
    }

    /// Schedules a write of the current collection; bursts of edits produce a single write.
    private func save(immediately: Bool = false) {
        pendingSave?.cancel()
        let snapshot = words
        let url = wordsFileURL
        if immediately {
            pendingSave = nil
            saveQueue.async { Self.write(snapshot, to: url) }
            return
        }
        let work = DispatchWorkItem { Self.write(snapshot, to: url) }
        pendingSave = work
        saveQueue.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Writes any scheduled save immediately. Call before the app quits.
    func flushPendingSave() {
        guard let work = pendingSave else {
            saveQueue.sync {} // Drain any non-debounced inserts and screenshot updates.
            return
        }
        work.cancel()
        pendingSave = nil
        let snapshot = words
        let url = wordsFileURL
        saveQueue.sync { Self.write(snapshot, to: url) }
    }

    private static func write(_ words: [SavedWord], to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(words) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
