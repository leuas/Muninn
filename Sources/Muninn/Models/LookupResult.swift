import Foundation

struct WordMeaning: Identifiable, Equatable {
    let id = UUID()
    let partOfSpeech: String
    let definitions: [String]
    let examples: [String]
    let synonyms: [String]
}

/// One captured picture before it is saved: the wide original (unmarked), the region the card shows from it, and
/// where the brushed words are.
struct CapturedScreenshotPart: Equatable {
    let originalPNG: Data
    let cropRect: NormalizedCropRect
    let highlights: [NormalizedCropRect]
}

struct LookupResult: Equatable {
    let queryWord: String
    let lemma: String
    let phonetic: String
    let meanings: [WordMeaning]
    let translation: String
    let aiExplanation: String
    let aiError: String
    let sourceName: String
    let contextSentence: String
    let sourceApp: String
    /// The finished card image (every part combined)
    let screenshotPNGData: Data?
    /// The pictures `screenshotPNGData` was made from, kept so the card can be re-cropped later
    let screenshotParts: [CapturedScreenshotPart]

    init(
        queryWord: String,
        lemma: String,
        phonetic: String,
        meanings: [WordMeaning],
        translation: String,
        aiExplanation: String,
        aiError: String = "",
        sourceName: String,
        contextSentence: String,
        sourceApp: String,
        screenshotPNGData: Data?,
        screenshotParts: [CapturedScreenshotPart] = []
    ) {
        self.queryWord = queryWord
        self.lemma = lemma
        self.phonetic = phonetic
        self.meanings = meanings
        self.translation = translation
        self.aiExplanation = aiExplanation
        self.aiError = aiError
        self.sourceName = sourceName
        self.contextSentence = contextSentence
        self.sourceApp = sourceApp
        self.screenshotPNGData = screenshotPNGData
        self.screenshotParts = screenshotParts
    }

    var primaryPartOfSpeech: String {
        meanings.first?.partOfSpeech ?? ""
    }

    var displayableTranslation: String { Self.sanitizedAIText(translation) }

    var displayableExplanation: String { Self.sanitizedAIText(aiExplanation) }

    var primaryDefinitionSummary: String {
        var parts: [String] = []
        if !displayableExplanation.isEmpty {
            parts.append(displayableExplanation)
        }
        let dictLines = meanings.prefix(3).flatMap { meaning -> [String] in
            let prefix = meaning.partOfSpeech.isEmpty ? "" : "[\(meaning.partOfSpeech)] "
            return meaning.definitions.prefix(2).map { "\(prefix)\($0)" }
        }
        if !dictLines.isEmpty {
            parts.append(dictLines.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    var primaryExample: String {
        if !contextSentence.isEmpty {
            return contextSentence
        }
        return meanings.flatMap { $0.examples }.first ?? ""
    }

    func toSavedWord(screenshotFilename: String?, parts: [ScreenshotPart]) -> SavedWord {
        SavedWord(
            word: queryWord,
            lemma: lemma,
            phonetic: phonetic,
            partOfSpeech: primaryPartOfSpeech,
            definition: primaryDefinitionSummary,
            translation: displayableTranslation,
            contextSentence: primaryExample,
            notes: "",
            tags: defaultTags,
            sourceApp: sourceApp,
            screenshotFilename: screenshotFilename,
            screenshotParts: parts.isEmpty ? nil : parts,
            screenshotLayout: parts.count > 1 ? .stacked : nil,
            createdAt: Date(),
            exportedToAnki: false
        )
    }

    private static func sanitizedAIText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{")
            || trimmed.contains("\"partOfSpeech\"")
            || trimmed.contains("\"translation\"")
            || trimmed.contains("\"explanation\"") {
            return ""
        }
        return trimmed
    }

    private var defaultTags: [String] {
        var result = ["lookupper"]
        let cleanedApp = sourceApp
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
            .lowercased()
        if !cleanedApp.isEmpty {
            result.append(cleanedApp)
        }
        return result
    }
}
