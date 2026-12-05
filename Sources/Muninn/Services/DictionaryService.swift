import CoreServices
import Foundation
import NaturalLanguage

final class DictionaryService {
    static let shared = DictionaryService()

    private let dictSession: URLSession
    private let aiSession: URLSession
    /// Bounded, thread-safe lookup cache. Entries never carry screenshots: those belong to a single capture, and
    /// keeping them here grew memory by ~1 MB per lookup for the life of the app.
    private let cache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = 500
        return cache
    }()
    private final class CacheEntry {
        let result: LookupResult
        init(_ result: LookupResult) { self.result = result }
    }
    /// One lemma tagger reused under a lock; creating an NLTagger per call costs ~0.5 ms each time.
    private let lemmaTagger = NLTagger(tagSchemes: [.lemma])
    private let lemmaLock = NSLock()

    private init() {
        let dictConfig = URLSessionConfiguration.default
        dictConfig.timeoutIntervalForRequest = 3.5
        dictConfig.timeoutIntervalForResource = 6.0
        dictConfig.waitsForConnectivity = false
        dictConfig.httpMaximumConnectionsPerHost = 6
        self.dictSession = URLSession(configuration: dictConfig)

        // AI endpoints (DeepSeek, OpenAI, Gemini, Ollama) need a longer timeout than dictionary APIs
        let aiConfig = URLSessionConfiguration.default
        aiConfig.timeoutIntervalForRequest = 25.0
        aiConfig.timeoutIntervalForResource = 30.0
        aiConfig.waitsForConnectivity = false
        self.aiSession = URLSession(configuration: aiConfig)
    }

    /// Pre-loads NLTagger lemmatizer and macOS Dictionary database on a background thread at launch.
    func warmUp() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            _ = self.lemmatize("running")
            _ = self.lookupSystemDictionary(word: "memory")
        }
    }

    private func getCached(_ key: String) -> LookupResult? {
        cache.object(forKey: key as NSString)?.result
    }

    private func setCached(_ key: String, value: LookupResult) {
        let withoutScreenshots = LookupResult(
            queryWord: value.queryWord,
            lemma: value.lemma,
            phonetic: value.phonetic,
            meanings: value.meanings,
            translation: value.translation,
            aiExplanation: value.aiExplanation,
            aiError: value.aiError,
            sourceName: value.sourceName,
            contextSentence: value.contextSentence,
            sourceApp: value.sourceApp,
            screenshotPNGData: nil
        )
        cache.setObject(CacheEntry(withoutScreenshots), forKey: key as NSString)
    }

    /// Instant synchronous offline lookup (~2ms) so the popup displays a definition immediately.
    func instantOfflineLookup(
        word: String,
        contextSentence: String = "",
        sourceApp: String = "",
        screenshotPNGData: Data? = nil,
        originalScreenshotPNGData: Data? = nil,
        initialCropRect: NormalizedCropRect? = nil
    ) -> LookupResult? {
        let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let cacheKey = makeCacheKey(word: cleaned, context: contextSentence)
        if let cached = getCached(cacheKey) {
            return LookupResult(
                queryWord: cleaned,
                lemma: cached.lemma,
                phonetic: cached.phonetic,
                meanings: cached.meanings,
                translation: cached.translation,
                aiExplanation: cached.aiExplanation,
                aiError: cached.aiError,
                sourceName: cached.sourceName,
                contextSentence: contextSentence.isEmpty ? cached.contextSentence : contextSentence,
                sourceApp: sourceApp.isEmpty ? cached.sourceApp : sourceApp,
                screenshotPNGData: screenshotPNGData ?? cached.screenshotPNGData,
                originalScreenshotPNGData: originalScreenshotPNGData ?? cached.originalScreenshotPNGData,
                initialCropRect: initialCropRect ?? cached.initialCropRect
            )
        }

        // When online EN->EN dictionary is enabled, avoid flashing macOS offline text that gets replaced ~150ms later
        if SettingsStore.shared.useOnlineDictionaryAPI {
            return nil
        }

        let lemma = lemmatize(cleaned)
        var systemDef: String? = nil
        for candidate in lookupCandidates(for: cleaned, lemma: lemma) {
            if let found = lookupSystemDictionary(word: candidate) {
                systemDef = found
                break
            }
        }
        guard let systemDef else { return nil }

        let formatted = formatSystemDictionaryText(systemDef)
        return LookupResult(
            queryWord: cleaned,
            lemma: lemma,
            phonetic: "",
            meanings: [WordMeaning(partOfSpeech: "", definitions: formatted, examples: [], synonyms: [])],
            translation: "",
            aiExplanation: "",
            aiError: "",
            sourceName: "macOS Dictionary (Instant Offline)",
            contextSentence: contextSentence,
            sourceApp: sourceApp,
            screenshotPNGData: screenshotPNGData,
            originalScreenshotPNGData: originalScreenshotPNGData,
            initialCropRect: initialCropRect
        )
    }

    /// Progressive lookup: emits offline result immediately, then online EN->EN and AI context meaning in parallel.
    func lookupProgressive(
        word: String,
        contextSentence: String = "",
        sourceApp: String = "",
        screenshotPNGData: Data? = nil,
        originalScreenshotPNGData: Data? = nil,
        initialCropRect: NormalizedCropRect? = nil,
        settings: SettingsStore = .shared,
        onUpdate: @escaping @MainActor (LookupResult, Bool) -> Void
    ) async {
        let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        let cacheKey = makeCacheKey(word: cleaned, context: contextSentence)
        if let cached = getCached(cacheKey),
           (!settings.useAIProvider || !cached.translation.isEmpty || !cached.aiExplanation.isEmpty) {
            let merged = LookupResult(
                queryWord: cleaned,
                lemma: cached.lemma,
                phonetic: cached.phonetic,
                meanings: cached.meanings,
                translation: cached.translation,
                aiExplanation: cached.aiExplanation,
                aiError: "",
                sourceName: cached.sourceName,
                contextSentence: contextSentence.isEmpty ? cached.contextSentence : contextSentence,
                sourceApp: sourceApp.isEmpty ? cached.sourceApp : sourceApp,
                screenshotPNGData: screenshotPNGData ?? cached.screenshotPNGData,
                originalScreenshotPNGData: originalScreenshotPNGData ?? cached.originalScreenshotPNGData,
                initialCropRect: initialCropRect ?? cached.initialCropRect
            )
            await onUpdate(merged, false)
            return
        }

        let lemma = lemmatize(cleaned)

        var currentPhonetic = ""
        var currentMeanings: [WordMeaning] = []
        var currentSource = "macOS Dictionary (Offline)"
        var currentTranslation = ""
        var currentAIExplanation = ""
        var currentAIError = ""

        let shouldFetchOnline = settings.useOnlineDictionaryAPI
        let shouldFetchAI = settings.useAIProvider && !settings.aiEndpointURL.isEmpty

        // Stage 1: Only emit offline macOS Dictionary immediately when online EN->EN is disabled
        if !shouldFetchOnline {
            if let offline = lookupOfflineMeanings(word: cleaned, lemma: lemma) {
                currentMeanings = offline
                currentSource = "macOS Dictionary (Offline)"
                let offlineResult = LookupResult(
                    queryWord: cleaned,
                    lemma: lemma,
                    phonetic: "",
                    meanings: offline,
                    translation: "",
                    aiExplanation: "",
                    aiError: "",
                    sourceName: currentSource,
                    contextSentence: contextSentence,
                    sourceApp: sourceApp,
                    screenshotPNGData: screenshotPNGData
                )
                await onUpdate(offlineResult, shouldFetchAI)
            }
        }

        // Stage 2: Launch online EN->EN dictionary and AI context lookup IN PARALLEL
        let endpoint = settings.aiEndpointURL
        let model = settings.aiModelName
        let apiKey = settings.aiAPIKey
        let targetLang = settings.targetLanguage
        let nativeLang = settings.nativeLanguage

        async let onlineTask: (phonetic: String, meanings: [WordMeaning], source: String)? = shouldFetchOnline
            ? fetchOnlineENtoEN(word: cleaned, lemma: lemma)
            : nil

        async let aiTask: AIResponseOutcome? = shouldFetchAI
            ? fetchFromAIProvider(
                word: cleaned,
                context: contextSentence,
                targetLanguage: targetLang,
                nativeLanguage: nativeLang,
                promptTemplate: settings.aiPromptTemplate,
                endpoint: endpoint,
                model: model,
                apiKey: apiKey
            )
            : nil

        // Update UI once with the final EN->EN dictionary (online first, offline macOS Dictionary fallback if online misses)
        if let online = await onlineTask {
            currentPhonetic = online.phonetic
            currentMeanings = online.meanings
            currentSource = online.source
        } else if currentMeanings.isEmpty, let offline = lookupOfflineMeanings(word: cleaned, lemma: lemma) {
            currentMeanings = offline
            currentSource = "macOS Dictionary (Offline)"
        }

        if !currentMeanings.isEmpty && shouldFetchOnline {
            let partial = LookupResult(
                queryWord: cleaned,
                lemma: lemma,
                phonetic: currentPhonetic,
                meanings: currentMeanings,
                translation: currentTranslation,
                aiExplanation: currentAIExplanation,
                aiError: currentAIError,
                sourceName: currentSource,
                contextSentence: contextSentence,
                sourceApp: sourceApp,
                screenshotPNGData: screenshotPNGData
            )
            await onUpdate(partial, shouldFetchAI)
        }

        // Collect AI contextual meaning & translation
        if let aiOutcome = await aiTask {
            switch aiOutcome {
            case .success(let ai):
                if !ai.explanation.isEmpty { currentAIExplanation = ai.explanation }
                if !ai.translation.isEmpty { currentTranslation = ai.translation }
                if currentPhonetic.isEmpty, !ai.phonetic.isEmpty { currentPhonetic = ai.phonetic }
                if currentMeanings.isEmpty, !ai.explanation.isEmpty {
                    currentMeanings = [WordMeaning(partOfSpeech: ai.partOfSpeech, definitions: [ai.explanation], examples: [], synonyms: [])]
                    currentSource = "AI (\(model))"
                }
            case .failure(let errMsg):
                currentAIError = errMsg
            }
        }

        if currentMeanings.isEmpty {
            currentMeanings = [
                WordMeaning(
                    partOfSpeech: "",
                    definitions: ["No dictionary entry found for \"\(cleaned)\". You can still edit and save this word to your collection."],
                    examples: [],
                    synonyms: []
                )
            ]
        }

        let finalResult = LookupResult(
            queryWord: cleaned,
            lemma: lemma,
            phonetic: currentPhonetic,
            meanings: currentMeanings,
            translation: currentTranslation,
            aiExplanation: currentAIExplanation,
            aiError: currentAIError,
            sourceName: currentSource,
            contextSentence: contextSentence,
            sourceApp: sourceApp,
            screenshotPNGData: screenshotPNGData,
            originalScreenshotPNGData: originalScreenshotPNGData,
            initialCropRect: initialCropRect
        )

        if currentAIError.isEmpty {
            setCached(cacheKey, value: finalResult)
        }

        await onUpdate(finalResult, false)
    }

    func lookup(
        word: String,
        contextSentence: String = "",
        sourceApp: String = "",
        screenshotPNGData: Data? = nil,
        originalScreenshotPNGData: Data? = nil,
        initialCropRect: NormalizedCropRect? = nil,
        settings: SettingsStore = .shared
    ) async -> LookupResult {
        var latest: LookupResult?
        await lookupProgressive(
            word: word,
            contextSentence: contextSentence,
            sourceApp: sourceApp,
            screenshotPNGData: screenshotPNGData,
            settings: settings
        ) { res, _ in
            latest = res
        }
        return latest ?? LookupResult(
            queryWord: word,
            lemma: word,
            phonetic: "",
            meanings: [],
            translation: "",
            aiExplanation: "",
            aiError: "",
            sourceName: "macOS Dictionary",
            contextSentence: contextSentence,
            sourceApp: sourceApp,
            screenshotPNGData: screenshotPNGData,
            originalScreenshotPNGData: originalScreenshotPNGData,
            initialCropRect: initialCropRect
        )
    }

    private func makeCacheKey(word: String, context: String) -> String {
        let w = word.lowercased()
        let c = context.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(80)
        return "\(w)|\(c)"
    }

    private func lookupOfflineMeanings(word: String, lemma: String) -> [WordMeaning]? {
        for candidate in lookupCandidates(for: word, lemma: lemma) {
            if let found = lookupSystemDictionary(word: candidate) {
                let formatted = formatSystemDictionaryText(found)
                if !formatted.isEmpty {
                    return [WordMeaning(partOfSpeech: "", definitions: formatted, examples: [], synonyms: [])]
                }
            }
        }
        return nil
    }

    func hasOfflineDefinition(_ word: String) -> Bool {
        lookupSystemDictionary(word: word) != nil
    }

    /// Generates deduplicated lookup variants for hyphenated words (e.g. "bar-coded" -> ["bar-coded", "barcoded", "bar coded", lemma]).
    private func lookupCandidates(for word: String, lemma: String) -> [String] {
        var candidates: [String] = []
        var seen = Set<String>()
        func add(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            if !trimmed.isEmpty && !seen.contains(key) {
                seen.insert(key)
                candidates.append(trimmed)
            }
        }

        add(word)
        let normalizedHyphen = word
            .replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "\u{00AD}", with: "")
        add(normalizedHyphen)

        if normalizedHyphen.contains("-") {
            let solid = normalizedHyphen.replacingOccurrences(of: "-", with: "")
            add(solid)
            let solidLemma = lemmatize(solid)
            add(solidLemma)
            let spaced = normalizedHyphen.replacingOccurrences(of: "-", with: " ")
            add(spaced)
        }
        add(lemma)
        return candidates
    }

    private func fetchOnlineENtoEN(word: String, lemma: String) async -> (phonetic: String, meanings: [WordMeaning], source: String)? {
        let wordCount = word.split(whereSeparator: { $0.isWhitespace }).count
        // Whole sentences (4+ words) are handled directly by AI without wasting time on single-word dictionary 404s
        if wordCount >= 4 {
            return nil
        }

        let candidates = lookupCandidates(for: word, lemma: lemma)
        if wordCount == 1 {
            for candidate in candidates {
                if let apiResult = await fetchFromFreeDictionaryAPI(word: candidate) {
                    return (apiResult.phonetic, apiResult.meanings, "Free Dictionary API (EN→EN)")
                }
            }
        }
        // Wiktionary supports idioms & phrases (e.g. "bite the bullet") using underscore-joined titles
        for candidate in candidates {
            let wikiQuery = candidate.replacingOccurrences(of: " ", with: "_")
            if let wikiResult = await fetchFromWiktionary(word: wikiQuery) {
                return ("", wikiResult, "Wiktionary (EN→EN)")
            }
        }
        return nil
    }

    func testAIConnection(endpoint: String, model: String, apiKey: String) async -> (Bool, String) {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return (false, "Invalid endpoint URL.")
        }

        let body: [String: Any] = [
            "model": model,
            "temperature": 0.0,
            "max_tokens": 30,
            "messages": [
                ["role": "user", "content": "Reply with OK"]
            ]
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return (false, "Failed to encode request.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = jsonData
        request.timeoutInterval = 15.0

        do {
            let (data, response) = try await aiSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (false, "No HTTP response.")
            }
            if (200...299).contains(http.statusCode) {
                return (true, "Connected successfully (HTTP \(http.statusCode)) using model \(model).")
            } else {
                let msg = String(data: data, encoding: .utf8) ?? ""
                return (false, "HTTP \(http.statusCode): \(msg.prefix(160))")
            }
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - Lemmatization via Apple NaturalLanguage

    private func lemmatize(_ text: String) -> String {
        guard !text.isEmpty, !text.contains(" ") else { return text }
        let lemma = lemmaLock.withLock { () -> String? in
            lemmaTagger.string = text
            let (tag, _) = lemmaTagger.tag(at: text.startIndex, unit: .word, scheme: .lemma)
            return tag?.rawValue
        }
        if let lemma, !lemma.isEmpty {
            return lemma
        }
        return text
    }

    // MARK: - macOS Built-in Dictionary (Offline, ~2ms)

    private func lookupSystemDictionary(word: String) -> String? {
        guard !word.isEmpty else { return nil }
        let nsWord = word as NSString
        let range = CFRange(location: 0, length: nsWord.length)
        guard let unmanaged = DCSCopyTextDefinition(nil, word as CFString, range) else {
            return nil
        }
        let raw = unmanaged.takeRetainedValue() as String
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func formatSystemDictionaryText(_ raw: String) -> [String] {
        let cleaned = raw
            .replacingOccurrences(of: " • ", with: "\n• ")
            .replacingOccurrences(of: " PHRASES ", with: "\nPHRASES: ")
            .replacingOccurrences(of: " ORIGIN ", with: "\nORIGIN: ")
        let lines = cleaned
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(lines.prefix(5))
    }

    // MARK: - Free Dictionary API (https://dictionaryapi.dev)

    private struct FreeDictEntry: Decodable {
        let phonetic: String?
        let phonetics: [FreeDictPhonetic]?
        let meanings: [FreeDictMeaning]?
    }

    private struct FreeDictPhonetic: Decodable {
        let text: String?
    }

    private struct FreeDictMeaning: Decodable {
        let partOfSpeech: String?
        let definitions: [FreeDictDefinition]?
        let synonyms: [String]?
    }

    private struct FreeDictDefinition: Decodable {
        let definition: String
        let example: String?
        let synonyms: [String]?
    }

    private func fetchFromFreeDictionaryAPI(word: String) async -> (phonetic: String, meanings: [WordMeaning])? {
        guard let encoded = word.lowercased().addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.dictionaryapi.dev/api/v2/entries/en/\(encoded)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3.0

        do {
            let (data, response) = try await dictSession.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let entries = try JSONDecoder().decode([FreeDictEntry].self, from: data)
            guard let first = entries.first else { return nil }

            let phonetic = first.phonetic
                ?? first.phonetics?.compactMap { $0.text }.first(where: { !$0.isEmpty })
                ?? ""

            let parsedMeanings: [WordMeaning] = (first.meanings ?? []).map { m in
                let defs = (m.definitions ?? []).map { $0.definition }
                let examples = (m.definitions ?? []).compactMap { $0.example }.filter { !$0.isEmpty }
                let syns = Array(Set((m.synonyms ?? []) + (m.definitions ?? []).flatMap { $0.synonyms ?? [] })).prefix(6)
                return WordMeaning(
                    partOfSpeech: m.partOfSpeech ?? "",
                    definitions: defs,
                    examples: examples,
                    synonyms: Array(syns)
                )
            }
            return parsedMeanings.isEmpty ? nil : (phonetic, parsedMeanings)
        } catch {
            return nil
        }
    }

    // MARK: - Wiktionary REST API Fallback (EN->EN)

    private struct WiktionarySection: Decodable {
        let partOfSpeech: String?
        let definitions: [WiktionaryDef]?
    }

    private struct WiktionaryDef: Decodable {
        let definition: String?
        let examples: [String]?
    }

    private func fetchFromWiktionary(word: String) async -> [WordMeaning]? {
        guard let encoded = word.lowercased().addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://en.wiktionary.org/api/rest_v1/page/definition/\(encoded)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("Muninn/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 3.0

        do {
            let (data, response) = try await dictSession.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let dict = try JSONDecoder().decode([String: [WiktionarySection]].self, from: data)
            guard let enSections = dict["en"], !enSections.isEmpty else { return nil }

            let parsed: [WordMeaning] = enSections.compactMap { section in
                let defs = (section.definitions ?? [])
                    .compactMap { $0.definition }
                    .map(stripHTMLTags)
                    .filter { !$0.isEmpty }
                let examples = (section.definitions ?? [])
                    .flatMap { $0.examples ?? [] }
                    .map(stripHTMLTags)
                    .filter { !$0.isEmpty }
                guard !defs.isEmpty else { return nil }
                return WordMeaning(
                    partOfSpeech: section.partOfSpeech ?? "",
                    definitions: Array(defs.prefix(4)),
                    examples: Array(examples.prefix(2)),
                    synonyms: []
                )
            }
            return parsed.isEmpty ? nil : parsed
        } catch {
            return nil
        }
    }

    private func stripHTMLTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - AI Contextual Meaning & Translation (DeepSeek / OpenAI / Gemini / Ollama)

    private struct AILookupData {
        let partOfSpeech: String
        let phonetic: String
        let explanation: String
        let translation: String
    }

    private enum AIResponseOutcome {
        case success(AILookupData)
        case failure(String)
    }

    private struct AIResponsePayload: Decodable {
        let choices: [AIChoice]?
    }

    private struct AIChoice: Decodable {
        let message: AIMessage?
    }

    private struct AIMessage: Decodable {
        let content: String?
    }

    private struct AIParsedLookup: Decodable {
        let partOfSpeech: String?
        let phonetic: String?
        let explanation: String?
        let translation: String?
    }

    private func fetchFromAIProvider(
        word: String,
        context: String,
        targetLanguage: String,
        nativeLanguage: String,
        promptTemplate: String,
        endpoint: String,
        model: String,
        apiKey: String
    ) async -> AIResponseOutcome {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .failure("Invalid AI endpoint URL.")
        }

        let contextClause = context.isEmpty
            ? "No surrounding sentence was captured."
            : "Context sentence: \"\(context)\""

        let prompt = promptTemplate
            .replacingOccurrences(of: "{{word}}", with: word)
            .replacingOccurrences(of: "{{context}}", with: context)
            .replacingOccurrences(of: "{{contextClause}}", with: contextClause)
            .replacingOccurrences(of: "{{targetLanguage}}", with: targetLanguage)
            .replacingOccurrences(of: "{{nativeLanguage}}", with: nativeLanguage)

        let body: [String: Any] = [
            "model": model,
            "temperature": 0.2,
            "max_tokens": 400,
            "messages": [
                ["role": "system", "content": "You output only compact JSON with keys partOfSpeech, phonetic, explanation, translation. Never output raw JSON inside a value."],
                ["role": "user", "content": prompt]
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure("Could not build AI request.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = jsonData
        request.timeoutInterval = 25.0

        do {
            let (data, response) = try await aiSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure("No response from AI server.")
            }
            guard (200...299).contains(http.statusCode) else {
                let errBody = String(data: data, encoding: .utf8) ?? ""
                return .failure("AI API HTTP \(http.statusCode): \(errBody.prefix(120))")
            }

            let payload = try JSONDecoder().decode(AIResponsePayload.self, from: data)
            guard let rawContent = payload.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawContent.isEmpty else {
                return .failure("AI returned an empty response.")
            }

            if let parsed = lookupData(from: rawContent) {
                return .success(parsed)
            }
            return .failure("AI returned a response that could not be parsed.")
        } catch {
            return .failure("AI error: \(error.localizedDescription)")
        }
    }

    private func lookupData(from rawContent: String) -> AILookupData? {
        let text = stripMarkdownFences(rawContent)
        if let parsed = decodeLookup(fromJSONObjectIn: text) {
            return parsed
        }
        if let repaired = repairTruncatedJSON(text), let parsed = decodeLookup(fromJSONObjectIn: repaired) {
            return parsed
        }
        if let parsed = extractLookupFields(from: text) {
            return parsed
        }
        if looksLikeJSON(text) {
            return nil
        }
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else { return nil }
        return AILookupData(partOfSpeech: "", phonetic: "", explanation: plain, translation: "")
    }

    private func stripMarkdownFences(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if let fence = s.range(of: "```", options: .backwards) {
                s = String(s[..<fence.lowerBound])
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func looksLikeJSON(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.contains("\"partOfSpeech\"") || t.contains("\"translation\"") || t.contains("\"explanation\"")
    }

    private func decodeLookup(fromJSONObjectIn text: String) -> AILookupData? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        let fromStart = String(text[start...])
        guard let end = fromStart.lastIndex(of: "}") else { return nil }
        return decodeLookupJSON(String(fromStart[fromStart.startIndex...end]))
    }

    private func decodeLookupJSON(_ json: String) -> AILookupData? {
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(AIParsedLookup.self, from: data) else {
            return nil
        }
        let exp = parsed.explanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trans = parsed.translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !exp.isEmpty || !trans.isEmpty else { return nil }
        guard !looksLikeJSON(exp), !looksLikeJSON(trans) else { return nil }
        return AILookupData(
            partOfSpeech: parsed.partOfSpeech?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            phonetic: parsed.phonetic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            explanation: exp,
            translation: trans
        )
    }

    private func repairTruncatedJSON(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var s = String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("}") { return s }
        var escaped = false
        var inString = false
        for ch in s {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inString {
                escaped = true
                continue
            }
            if ch == "\"" {
                inString.toggle()
            }
        }
        if inString { s.append("\"") }
        if !s.hasSuffix("}") { s.append("}") }
        return s
    }

    private func extractLookupFields(from text: String) -> AILookupData? {
        func field(_ key: String) -> String {
            let pattern = "\"\(key)\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  let capture = Range(match.range(at: 1), in: text) else {
                return ""
            }
            return String(text[capture])
                .replacingOccurrences(of: "\\\"", with: "\"")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let trans = field("translation")
        let exp = field("explanation")
        guard !trans.isEmpty || !exp.isEmpty else { return nil }
        guard !looksLikeJSON(trans), !looksLikeJSON(exp) else { return nil }
        return AILookupData(
            partOfSpeech: field("partOfSpeech"),
            phonetic: field("phonetic"),
            explanation: exp,
            translation: trans
        )
    }
}
