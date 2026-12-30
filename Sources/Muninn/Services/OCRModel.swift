import Combine
import Foundation
import Vision

/// Persist language tags, not display names or the free-form language in the AI prompt.
enum OCRLanguage: String, CaseIterable {
    case english = "en-US"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja-JP"
    case korean = "ko-KR"
    case french = "fr-FR"
    case german = "de-DE"
    case italian = "it-IT"
    case portuguese = "pt-BR"
    case spanish = "es-ES"
    case russian = "ru-RU"
    case ukrainian = "uk-UA"
    case vietnamese = "vi-VN"
    case thai = "th-TH"
    case arabic = "ar-SA"
    case hindi = "hi-IN"

    init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .english
    }

    var title: String {
        switch self {
        case .simplifiedChinese: return "Chinese (Simplified)"
        case .traditionalChinese: return "Chinese (Traditional)"
        default: return Locale(identifier: "en").localizedString(forLanguageCode: rawValue) ?? rawValue
        }
    }

    /// Revision 1 is only a recovery option for users who chose English, not an English
    /// fallback for other languages. Apply this rule both at launch and on live changes.
    func allows(revision: Int) -> Bool {
        revision != VNRecognizeTextRequestRevision1 || self == .english
    }

    /// Vision's region and separator can vary. Keep the identifier Vision returned, and never
    /// substitute one script for another (e.g. Traditional for Simplified Chinese).
    func identifier(in supported: [String]) -> String? {
        if supported.contains(rawValue) { return rawValue }
        let preferred = Locale.Language(identifier: rawValue)
        return supported.first {
            let language = Locale.Language(identifier: $0)
            return language.languageCode == preferred.languageCode && language.script == preferred.script
        }
    }
}

/// Discover support once per level/revision at warm-up, not on each frame or inverted pass.
struct OCRProfile {
    let level: VNRequestTextRecognitionLevel
    let revision: Int
    private let identifiers: [OCRLanguage: String]

    init(level: VNRequestTextRecognitionLevel, revision: Int, supported: [String]) {
        self.level = level
        self.revision = revision
        var identifiers: [OCRLanguage: String] = [:]
        for language in OCRLanguage.allCases where language.allows(revision: revision) {
            identifiers[language] = language.identifier(in: supported)
        }
        self.identifiers = identifiers
    }

    static func discover(level: VNRequestTextRecognitionLevel, revision: Int) -> OCRProfile {
        let request = configuredRequest(level: level, revision: revision)
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        return OCRProfile(level: level, revision: revision, supported: supported)
    }

    func supports(_ language: OCRLanguage) -> Bool { identifiers[language] != nil }

    func languages(for language: OCRLanguage) -> [String] {
        let choices: [OCRLanguage] = language == .english ? [.english] : [language, .english]
        return choices.compactMap { identifiers[$0] }
    }

    private static func configuredRequest(level: VNRequestTextRecognitionLevel, revision: Int) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.revision = revision
        request.recognitionLevel = level
        request.usesLanguageCorrection = level == .accurate
        return request
    }

    func request(language: OCRLanguage, minimumTextHeight: Float) -> VNRecognizeTextRequest {
        let request = Self.configuredRequest(level: level, revision: revision)
        let languages = languages(for: language)
        // If discovery failed, leave Vision's defaults intact rather than passing an unsupported tag.
        if !languages.isEmpty { request.recognitionLanguages = languages }
        request.minimumTextHeight = minimumTextHeight
        return request
    }
}

/// The process may load only one accurate revision. Changing the language can temporarily
/// disable that revision, but never starts another probe or revives a failed model.
struct OCRModel {
    enum Phase {
        case pending
        case loading
        case ready(OCRProfile)
        case unavailable
    }

    private(set) var phase = Phase.pending
    var language = OCRLanguage.english
    var fast = OCRProfile(level: .fast, revision: VNRecognizeTextRequest.defaultRevision, supported: ["en-US"])

    var isLoading: Bool {
        switch phase {
        case .pending, .loading: return true
        case .ready, .unavailable: return false
        }
    }

    var accurate: OCRProfile? {
        guard case let .ready(profile) = phase, language.allows(revision: profile.revision) else { return nil }
        // Don't replace a preview in the requested language with English-only accurate results.
        if language != .english && !profile.supports(language) && fast.supports(language) { return nil }
        return profile
    }

    var active: OCRProfile { accurate ?? fast }

    mutating func begin(language: OCRLanguage) -> Bool {
        guard case .pending = phase else { return false }
        self.language = language
        phase = .loading
        return true
    }

    mutating func finish(_ profile: OCRProfile?) {
        guard case .loading = phase else { return }
        phase = profile.map(Phase.ready) ?? .unavailable
    }

    mutating func fail(revision: Int) -> Bool {
        // A request may still be in flight when the user switches languages.
        guard case let .ready(profile) = phase, profile.revision == revision else { return false }
        phase = .unavailable
        return true
    }
}

/// Keep the existing per-macOS-build record format. A retest is a separate preference so
/// a failure later in the current process cannot consume or overwrite the user's request.
struct AccurateOCRRecord: Codable {
    static let retestKey = "muninn.retestAccurateOCR"
    var osBuild: String
    var working: Int?
    var failed: [Int] = []

    func candidate(for language: OCRLanguage, supported: IndexSet) -> Int? {
        // Keep the proven English recovery order. Revision 2 can also read Chinese and
        // several European languages on systems where revision 3 won't load.
        let candidates = [VNRecognizeTextRequestRevision3, VNRecognizeTextRequestRevision1,
                          VNRecognizeTextRequestRevision2].filter {
            supported.contains($0) && language.allows(revision: $0)
        }
        if let working, candidates.contains(working) { return working }
        return candidates.first { !failed.contains($0) }
    }

    mutating func recordProbe(revision: Int, succeeded: Bool) {
        if succeeded {
            working = revision
        } else if working == revision {
            working = nil // Re-test the remembered model from a clean cache next launch.
        } else {
            failed.append(revision)
        }
    }
}

/// A main-thread snapshot for Settings. Recognition itself never reads UI state.
@MainActor
final class OCRStatus: ObservableObject {
    static let shared = OCRStatus()
    @Published var model = OCRModel()
    @Published var lastRecognitionMilliseconds: Double?
}
