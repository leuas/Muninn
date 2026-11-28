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

        let item = lookup.toSavedWord(screenshotFilename: screenshotName)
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
