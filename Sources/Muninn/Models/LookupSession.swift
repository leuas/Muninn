import Foundation

/// One lookup can outlive the popup that started it. Only a card inserted by this session
/// is eligible for updates; looking up an existing word must never overwrite the user's card.
@MainActor
final class LookupSession {
    let draft: LookupResult
    let usedOCR: Bool
    private(set) var pictures: [ScreenshotCompositor.Piece]
    private(set) var savedID: UUID?
    private var lastGenerated: LookupResult?

    init(word: String, context: String = "", source: String = "", usedOCR: Bool = false,
         pictures: [ScreenshotCompositor.Piece] = []) {
        self.draft = LookupResult(queryWord: word, lemma: word, phonetic: "", meanings: [],
                                  translation: "", aiExplanation: "", sourceName: "",
                                  contextSentence: context, sourceApp: source)
        self.usedOCR = usedOCR
        self.pictures = pictures
    }

    func save(_ result: LookupResult?, in store: WordStore) {
        guard savedID == nil, !draft.queryWord.isEmpty, !store.contains(word: draft.queryWord) else { return }
        let initial = result ?? draft
        savedID = store.add(from: initial, pictures: pictures).id
        lastGenerated = initial
        pictures = []
    }

    /// Replace only the fields we wrote. Notes, images and manual edits may have changed during the request.
    func apply(_ result: LookupResult, in store: WordStore) {
        guard let id = savedID, let previous = lastGenerated,
              var card = store.words.first(where: { $0.id == id }),
              card.word == previous.queryWord else { return }
        card.word = result.queryWord
        if card.lemma == previous.lemma { card.lemma = result.lemma }
        if card.phonetic == previous.phonetic { card.phonetic = result.phonetic }
        if card.partOfSpeech == previous.primaryPartOfSpeech { card.partOfSpeech = result.primaryPartOfSpeech }
        if card.definition == previous.primaryDefinitionSummary { card.definition = result.primaryDefinitionSummary }
        if card.translation == previous.displayableTranslation { card.translation = result.displayableTranslation }
        if card.contextSentence == previous.primaryExample { card.contextSentence = result.primaryExample }
        lastGenerated = result
        store.update(card)
    }

    /// Correct this lookup, not a new manual query. Reuse the same card and pending image job if saved.
    func corrected(word: String, context: String, in store: WordStore) -> LookupSession? {
        let cleaned = TextCaptureService.lookupText(word)
        guard usedOCR, !cleaned.isEmpty else { return nil }
        let next = LookupSession(word: cleaned, context: context.trimmingCharacters(in: .whitespacesAndNewlines),
                                 source: draft.sourceApp, usedOCR: true, pictures: pictures)
        if let id = savedID {
            guard let card = store.words.first(where: { $0.id == id }),
                  card.word == draft.queryWord, card.contextSentence == lastGenerated?.primaryExample,
                  !store.words.contains(where: { $0.id != id && $0.word.caseInsensitiveCompare(cleaned) == .orderedSame })
            else { return nil }
            next.savedID = id
            next.lastGenerated = lastGenerated
            next.apply(next.draft, in: store)
            lastGenerated = nil // Ignore late callbacks for the old context, even if the spelling didn't change.
        }
        return next
    }
}
