import Foundation

struct SavedWord: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var word: String
    var lemma: String
    var phonetic: String
    var partOfSpeech: String
    var definition: String
    var translation: String
    var contextSentence: String
    var notes: String
    var tags: [String]
    var sourceApp: String
    var screenshotFilename: String?
    var createdAt: Date
    var exportedToAnki: Bool

    init(
        id: UUID = UUID(),
        word: String,
        lemma: String = "",
        phonetic: String = "",
        partOfSpeech: String = "",
        definition: String = "",
        translation: String = "",
        contextSentence: String = "",
        notes: String = "",
        tags: [String] = ["lookupper"],
        sourceApp: String = "",
        screenshotFilename: String? = nil,
        createdAt: Date = Date(),
        exportedToAnki: Bool = false
    ) {
        self.id = id
        self.word = word
        self.lemma = lemma
        self.phonetic = phonetic
        self.partOfSpeech = partOfSpeech
        self.definition = definition
        self.translation = translation
        self.contextSentence = contextSentence
        self.notes = notes
        self.tags = tags
        self.sourceApp = sourceApp
        self.screenshotFilename = screenshotFilename
        self.createdAt = createdAt
        self.exportedToAnki = exportedToAnki
    }

    var tagsString: String {
        get { tags.joined(separator: ", ") }
        set {
            tags = newValue
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "_") }
                .filter { !$0.isEmpty }
        }
    }

    var displayDateGroup: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(createdAt) {
            return "Today"
        } else if calendar.isDateInYesterday(createdAt) {
            return "Yesterday"
        } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: Date()), createdAt >= weekAgo {
            return "This Week"
        } else {
            return "Earlier"
        }
    }
}
