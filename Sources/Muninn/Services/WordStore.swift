import AppKit
import Foundation

final class WordStore: ObservableObject {
    static let shared = WordStore()

    @Published private(set) var words: [SavedWord] = []

    let appSupportDirectory: URL
    let screenshotsDirectory: URL
    private let wordsFileURL: URL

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
        var screenshotName: String? = nil
        if let pngData = lookup.screenshotPNGData {
            let filename = "shot_\(UUID().uuidString.prefix(8)).png"
            let url = screenshotsDirectory.appendingPathComponent(filename)
            if (try? pngData.write(to: url)) != nil {
                screenshotName = filename
            }
        }

        var originalName: String? = nil
        if let origData = lookup.originalScreenshotPNGData {
            let filename = "orig_\(UUID().uuidString.prefix(8)).png"
            let url = screenshotsDirectory.appendingPathComponent(filename)
            if (try? origData.write(to: url)) != nil {
                originalName = filename
            }
        }

        let item = lookup.toSavedWord(screenshotFilename: screenshotName, originalScreenshotFilename: originalName)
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
            if let file = word.screenshotFilename {
                try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(file))
            }
            if let orig = word.originalScreenshotFilename {
                try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(orig))
            }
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
        guard let url = screenshotURL(for: word) else { return nil }
        return NSImage(contentsOf: url)
    }

    func originalScreenshotImage(for word: SavedWord) -> NSImage? {
        guard let filename = word.originalScreenshotFilename else { return nil }
        let url = screenshotsDirectory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return NSImage(contentsOf: url)
    }

    /// Saves a non-destructive crop: updates the displayed/exported `shot_` image and remembers `cropRect`,
    /// while keeping the larger `orig_` image intact so the user can zoom back out or re-crop later.
    @discardableResult
    func applyNonDestructiveCrop(for wordID: UUID, croppedPNGData: Data, cropRect: NormalizedCropRect) -> SavedWord? {
        guard let index = words.firstIndex(where: { $0.id == wordID }) else { return nil }
        let oldShot = words[index].screenshotFilename

        // If this word predated non-destructive originals, promote its current screenshot to orig_ once
        if words[index].originalScreenshotFilename == nil, let oldShot {
            let oldURL = screenshotsDirectory.appendingPathComponent(oldShot)
            let promotedName = "orig_\(UUID().uuidString.prefix(8)).png"
            let promotedURL = screenshotsDirectory.appendingPathComponent(promotedName)
            if (try? FileManager.default.copyItem(at: oldURL, to: promotedURL)) != nil {
                words[index].originalScreenshotFilename = promotedName
            }
        }

        let newShot = "shot_\(UUID().uuidString.prefix(8)).png"
        let newURL = screenshotsDirectory.appendingPathComponent(newShot)
        guard (try? croppedPNGData.write(to: newURL, options: .atomic)) != nil else { return nil }

        if let oldShot {
            try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(oldShot))
        }
        words[index].screenshotFilename = newShot
        words[index].screenshotCropRect = cropRect
        save()
        return words[index]
    }

    @discardableResult
    func replaceScreenshot(for wordID: UUID, with pngData: Data) -> SavedWord? {
        guard let index = words.firstIndex(where: { $0.id == wordID }) else { return nil }
        let oldShot = words[index].screenshotFilename
        let oldOrig = words[index].originalScreenshotFilename

        let newShot = "shot_\(UUID().uuidString.prefix(8)).png"
        let newOrig = "orig_\(UUID().uuidString.prefix(8)).png"
        guard (try? pngData.write(to: screenshotsDirectory.appendingPathComponent(newShot), options: .atomic)) != nil,
              (try? pngData.write(to: screenshotsDirectory.appendingPathComponent(newOrig), options: .atomic)) != nil else {
            return nil
        }

        if let oldShot { try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(oldShot)) }
        if let oldOrig { try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(oldOrig)) }
        words[index].screenshotFilename = newShot
        words[index].originalScreenshotFilename = newOrig
        words[index].screenshotCropRect = .full
        save()
        return words[index]
    }

    @discardableResult
    func removeScreenshot(for wordID: UUID) -> SavedWord? {
        guard let index = words.firstIndex(where: { $0.id == wordID }) else { return nil }
        if let oldShot = words[index].screenshotFilename {
            try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(oldShot))
        }
        if let oldOrig = words[index].originalScreenshotFilename {
            try? FileManager.default.removeItem(at: screenshotsDirectory.appendingPathComponent(oldOrig))
        }
        words[index].screenshotFilename = nil
        words[index].originalScreenshotFilename = nil
        words[index].screenshotCropRect = nil
        save()
        return words[index]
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

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(words) {
            try? data.write(to: wordsFileURL, options: .atomic)
        }
    }
}
