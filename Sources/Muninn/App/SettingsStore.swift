import AppKit
import Foundation
import Combine

enum CaptureMode: String, CaseIterable, Identifiable, Codable {
    case auto = "Auto (Selection → Cursor OCR)"
    case selectionOnly = "Selected Text Only"
    case ocrOnly = "Cursor OCR Only (Games / Images)"

    var id: String { rawValue }
}

final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard
    private let hotkeyKey = "lookupper.hotkey"
    private let brushHotkeyKey = "muninn.brushHotkey"
    private let ocrLanguageKey = "muninn.ocrLanguage"
    /// Pre-Keychain versions stored the API key in plain text under this UserDefaults key.
    private let legacyAPIKeyDefaultsKey = "lookupper.aiAPIKey"
    private static let apiKeyKeychainAccount = "aiAPIKey"

    @Published var hotkey: HotkeyConfig {
        didSet {
            if let encoded = try? JSONEncoder().encode(hotkey) {
                defaults.set(encoded, forKey: hotkeyKey)
            }
            onHotkeyChanged?(hotkey)
        }
    }

    /// Hold the modifiers to stay in brush mode; hold the key to paint.
    @Published var brushHotkey: HotkeyConfig {
        didSet {
            if let encoded = try? JSONEncoder().encode(brushHotkey) {
                defaults.set(encoded, forKey: brushHotkeyKey)
            }
            onBrushHotkeyChanged?(brushHotkey)
        }
    }

    @Published var captureMode: CaptureMode {
        didSet { defaults.set(captureMode.rawValue, forKey: "lookupper.captureMode") }
    }

    @Published var ocrLanguage: OCRLanguage {
        didSet {
            defaults.set(ocrLanguage.rawValue, forKey: ocrLanguageKey)
            TextCaptureService.shared.setOCRLanguage(ocrLanguage)
        }
    }

    @Published var autoSaveLookups: Bool {
        didSet { defaults.set(autoSaveLookups, forKey: "lookupper.autoSaveLookups") }
    }

    @Published var captureScreenshotOnLookup: Bool {
        didSet { defaults.set(captureScreenshotOnLookup, forKey: "lookupper.captureScreenshot") }
    }

    @Published var defaultDeckName: String {
        didSet { defaults.set(defaultDeckName, forKey: "lookupper.deckName") }
    }

    @Published var targetLanguage: String {
        didSet { defaults.set(targetLanguage, forKey: "lookupper.targetLanguage") }
    }

    @Published var nativeLanguage: String {
        didSet { defaults.set(nativeLanguage, forKey: "lookupper.nativeLanguage") }
    }

    @Published var useOnlineDictionaryAPI: Bool {
        didSet { defaults.set(useOnlineDictionaryAPI, forKey: "lookupper.useOnlineAPI") }
    }

    @Published var useAIProvider: Bool {
        didSet { defaults.set(useAIProvider, forKey: "lookupper.useAIProvider") }
    }

    @Published var aiEndpointURL: String {
        didSet { defaults.set(aiEndpointURL, forKey: "lookupper.aiEndpointURL") }
    }

    @Published var aiModelName: String {
        didSet { defaults.set(aiModelName, forKey: "lookupper.aiModelName") }
    }

    /// Kept in the login keychain, never in UserDefaults. The in-memory value updates on every
    /// keystroke; the keychain write is debounced so typing doesn't hit the keychain per character.
    @Published var aiAPIKey: String {
        didSet { scheduleAPIKeyPersist() }
    }

    @Published var ankiConnectURL: String {
        didSet { defaults.set(ankiConnectURL, forKey: "lookupper.ankiConnectURL") }
    }

    @Published var aiPromptTemplate: String {
        didSet { defaults.set(aiPromptTemplate, forKey: "lookupper.aiPromptTemplate") }
    }

    static let defaultAIPromptTemplate = """
    Captured text (a word, phrase, or sentence; exact spelling; do not switch to a related word or lemma): \"{{word}}\"
    Word language: {{targetLanguage}}
    Translate into: {{nativeLanguage}}
    {{contextClause}}

    Return ONLY minified JSON (no markdown, no code fences) with these string keys:
    - \"partOfSpeech\": one label for THIS text in the sentence (noun, verb, adjective, adverb, idiom, phrase, sentence), or \"\".
    - \"phonetic\": IPA for a single word or short phrase, or \"\" for a sentence.
    - \"translation\": a natural {{nativeLanguage}} translation of this text as used here (2–6 words for a word or phrase; translate a sentence in full).
    - \"explanation\": one short {{targetLanguage}} sentence, max 25 words, of the meaning in this sentence.

    Follow the sentence's sense, not the dictionary's first entry. No other keys.
    """

    private var apiKeyPersistWork: DispatchWorkItem?
    private static let apiKeyPersistDelay: TimeInterval = 0.5

    private func scheduleAPIKeyPersist() {
        apiKeyPersistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushAPIKey() }
        apiKeyPersistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.apiKeyPersistDelay, execute: work)
    }

    /// Writes any pending API key change to the keychain immediately.
    func flushAPIKey() {
        guard let work = apiKeyPersistWork else { return }
        work.cancel()
        apiKeyPersistWork = nil
        KeychainStore.set(aiAPIKey, forAccount: Self.apiKeyKeychainAccount)
    }

    var onHotkeyChanged: ((HotkeyConfig) -> Void)?
    var onBrushHotkeyChanged: ((HotkeyConfig) -> Void)?

    private init() {
        let lookupHotkey: HotkeyConfig
        if let data = defaults.data(forKey: hotkeyKey),
           let decoded = try? JSONDecoder().decode(HotkeyConfig.self, from: data) {
            lookupHotkey = decoded
        } else {
            lookupHotkey = .commandD
        }
        self.hotkey = lookupHotkey

        if let data = defaults.data(forKey: brushHotkeyKey),
           let decoded = try? JSONDecoder().decode(HotkeyConfig.self, from: data) {
            self.brushHotkey = decoded
        } else {
            self.brushHotkey = lookupHotkey.hasSameKeys(as: .brushDefault) ? .brushFallback : .brushDefault
        }

        if let rawMode = defaults.string(forKey: "lookupper.captureMode"),
           let mode = CaptureMode(rawValue: rawMode) {
            self.captureMode = mode
        } else {
            self.captureMode = .auto
        }

        self.ocrLanguage = OCRLanguage(storedValue: defaults.string(forKey: ocrLanguageKey))
        self.autoSaveLookups = defaults.object(forKey: "lookupper.autoSaveLookups") as? Bool ?? false
        self.captureScreenshotOnLookup = defaults.object(forKey: "lookupper.captureScreenshot") as? Bool ?? true
        self.defaultDeckName = defaults.string(forKey: "lookupper.deckName") ?? "Muninn"
        self.targetLanguage = defaults.string(forKey: "lookupper.targetLanguage") ?? "English"
        self.nativeLanguage = defaults.string(forKey: "lookupper.nativeLanguage") ?? "Chinese"
        self.useOnlineDictionaryAPI = defaults.object(forKey: "lookupper.useOnlineAPI") as? Bool ?? true
        self.useAIProvider = defaults.object(forKey: "lookupper.useAIProvider") as? Bool ?? false
        self.aiEndpointURL = defaults.string(forKey: "lookupper.aiEndpointURL") ?? "http://localhost:11434/v1/chat/completions"
        self.aiModelName = defaults.string(forKey: "lookupper.aiModelName") ?? "llama3.2"
        self.aiAPIKey = Self.loadAPIKey(defaults: defaults, legacyKey: legacyAPIKeyDefaultsKey)
        self.ankiConnectURL = defaults.string(forKey: "lookupper.ankiConnectURL") ?? "http://127.0.0.1:8765"
        self.aiPromptTemplate = defaults.string(forKey: "lookupper.aiPromptTemplate") ?? Self.defaultAIPromptTemplate

        // Don't lose a key typed just before quitting.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.flushAPIKey() }
    }

    /// Reads the API key from the keychain, moving a plain-text key left by older versions out of UserDefaults.
    /// The plain-text copy is only deleted once the keychain write succeeded, so a failure can't lose the key.
    private static func loadAPIKey(defaults: UserDefaults, legacyKey: String) -> String {
        if let legacy = defaults.string(forKey: legacyKey) {
            if legacy.isEmpty || KeychainStore.set(legacy, forAccount: apiKeyKeychainAccount) {
                defaults.removeObject(forKey: legacyKey)
            }
            if !legacy.isEmpty { return legacy }
        }
        return KeychainStore.string(forAccount: apiKeyKeychainAccount) ?? ""
    }
}
