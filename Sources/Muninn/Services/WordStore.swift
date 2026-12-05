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

    /// Decoded screenshots by filename. Changing a screenshot always writes a new filename, so entries never go stale.
    private let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let newDirectory = base.appendingPathComponent("Muninn", isDirectory: true)
        let legacyDirectory = base.appendingPathComponent("LookupperMac", isDirectory: true)
        if !FileManager.default.fileExists(atPath: newDirectory.path),
           FileManager.default.fileExists(atPath: legacyDirectory.path) {
            try? FileManager.default.moveItem(at: legacyDirectory, to: newDirectory)
        }
        self.appSupportDirectory = newDirectory
        self.screenshotsDirectory = appSupportDirectory.appendingPathComponent("screenshots", isDirectory: true)
        self.wordsFileURL = appSupportDirectory.appendingPathComponent("words.json")

        try? FileManager.default.createDirectory(at: screenshotsDirectory, withIntermediateDirectories: true)
        load()
    }

    func contains(word: String) -> Bool {
        let normalized = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return words.contains { $0.word.lowercased() == normalized }
    }

    @discardableResult
    func add(from lookup: LookupResult) -> SavedWord {
        let parts = lookup.screenshotParts.compactMap { captured in
            writeImage(captured.originalPNG, prefix: "orig").map {
                ScreenshotPart(originalFilename: $0, cropRect: captured.cropRect, highlights: captured.highlights)
            }
        }
        let shot = lookup.screenshotPNGData.flatMap { writeImage($0, prefix: "shot") }

        let item = lookup.toSavedWord(screenshotFilename: shot, parts: parts)
        words.insert(item, at: 0)
        save()
        return item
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
        let filename = "\(prefix)_\(UUID().uuidString.prefix(8)).png"
        let url = screenshotsDirectory.appendingPathComponent(filename)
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
    private func save() {
        pendingSave?.cancel()
        let snapshot = words
        let url = wordsFileURL
        let work = DispatchWorkItem { Self.write(snapshot, to: url) }
        pendingSave = work
        saveQueue.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Writes any scheduled save immediately. Call before the app quits.
    func flushPendingSave() {
        guard let work = pendingSave else { return }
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
