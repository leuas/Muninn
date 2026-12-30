import Foundation
import Vision
import XCTest
@testable import Muninn

/// Use local state and supplied capability lists. No settings singleton, Keychain, or model compilation.
final class OCRModelTests: XCTestCase {
    func testLanguagePreferenceUsesStableTagsAndDefaultsToEnglish() {
        XCTAssertEqual(OCRLanguage(storedValue: nil), .english)
        XCTAssertEqual(OCRLanguage(storedValue: "unknown"), .english)
        XCTAssertEqual(OCRLanguage(storedValue: "ja-JP"), .japanese)
        for language in OCRLanguage.allCases {
            XCTAssertEqual(OCRLanguage(storedValue: language.rawValue), language)
        }
    }

    func testLanguageOrderingAndSupportAreSpecificToTheRequest() {
        let fast = OCRProfile(level: .fast, revision: 3, supported: ["en-US", "fr-FR"])
        let accurate = OCRProfile(level: .accurate, revision: 3, supported: ["en-US", "ja-JP", "zh-Hans"])
        let preview = fast.request(language: .japanese, minimumTextHeight: 0.008)
        let final = accurate.request(language: .japanese, minimumTextHeight: 0.012)
        XCTAssertEqual(preview.recognitionLanguages, ["en-US"])
        XCTAssertEqual(final.recognitionLanguages, ["ja-JP", "en-US"])
        XCTAssertEqual(preview.recognitionLevel, .fast)
        XCTAssertFalse(preview.usesLanguageCorrection)
        XCTAssertEqual(final.recognitionLevel, .accurate)
        XCTAssertTrue(final.usesLanguageCorrection)
        XCTAssertEqual(final.minimumTextHeight, 0.012)
        XCTAssertEqual(accurate.languages(for: .english), ["en-US"])
        XCTAssertEqual(accurate.languages(for: .simplifiedChinese), ["zh-Hans", "en-US"])
        XCTAssertEqual(accurate.languages(for: .traditionalChinese), ["en-US"])
    }

    func testUsesVisionSpellingWithoutInventingUnsupportedIdentifiers() {
        let profile = OCRProfile(level: .accurate, revision: 3, supported: ["zh_TW", "ja", "en-GB"])
        XCTAssertEqual(profile.languages(for: .traditionalChinese), ["zh_TW", "en-GB"])
        XCTAssertEqual(profile.languages(for: .japanese), ["ja", "en-GB"])
        XCTAssertEqual(profile.languages(for: .simplifiedChinese), ["en-GB"])
        let noEnglish = OCRProfile(level: .fast, revision: 3, supported: ["fr-FR"])
        XCTAssertEqual(noEnglish.languages(for: .french), ["fr-FR"])
        XCTAssertTrue(noEnglish.languages(for: .japanese).isEmpty)
    }

    func testRevisionsProgressAcrossLaunchesAndRetestRememberedFailures() {
        var record = AccurateOCRRecord(osBuild: "test")
        let supported = IndexSet([1, 3])
        XCTAssertEqual(record.candidate(for: .english, supported: supported), 3)
        XCTAssertNil(record.candidate(for: .japanese, supported: IndexSet([1])))
        record.recordProbe(revision: 3, succeeded: false)
        XCTAssertEqual(record.candidate(for: .simplifiedChinese, supported: IndexSet([1, 2, 3])), 2)
        XCTAssertEqual(record.candidate(for: .english, supported: IndexSet([1, 2, 3])), 1)
        XCTAssertNil(record.candidate(for: .japanese, supported: supported))
        XCTAssertEqual(record.candidate(for: .english, supported: supported), 1)
        record.recordProbe(revision: 1, succeeded: true)
        XCTAssertNil(record.candidate(for: .simplifiedChinese, supported: supported))
        record.recordProbe(revision: 1, succeeded: false)
        XCTAssertNil(record.working)
        XCTAssertEqual(record.candidate(for: .english, supported: supported), 1)
        record.recordProbe(revision: 1, succeeded: false)
        XCTAssertNil(record.candidate(for: .english, supported: supported))
    }

    func testLanguageChangeDuringWarmUpCannotActivateEnglishOnlyRevision() {
        var model = OCRModel()
        XCTAssertTrue(model.begin(language: .english))
        XCTAssertTrue(model.isLoading)
        XCTAssertNil(model.accurate)
        model.language = .japanese
        XCTAssertFalse(model.begin(language: .english))
        model.finish(OCRProfile(level: .accurate, revision: 1, supported: ["en-US"]))
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.language, .japanese)
        XCTAssertEqual(model.active.level, .fast)
        model.language = .english
        XCTAssertEqual(model.accurate?.revision, 1)
        model.language = .japanese
        XCTAssertTrue(model.fail(revision: 1)) // An earlier English request failed in flight.
        model.language = .english
        XCTAssertNil(model.accurate)
        XCTAssertFalse(model.begin(language: .english))
    }

    func testLiveLanguageSwitchPrefersACompatiblePreviewAndNeverReprobes() {
        var model = OCRModel()
        model.fast = OCRProfile(level: .fast, revision: 3, supported: ["en-US", "fr-FR"])
        XCTAssertTrue(model.begin(language: .english))
        model.finish(OCRProfile(level: .accurate, revision: 3, supported: ["en-US", "ja-JP"]))
        model.language = .french
        XCTAssertEqual(model.active.level, .fast)
        model.language = .japanese
        XCTAssertEqual(model.active.level, .accurate)
        XCTAssertFalse(model.fail(revision: 1))
        XCTAssertTrue(model.fail(revision: 3))
        XCTAssertFalse(model.begin(language: .english))
        XCTAssertEqual(model.active.level, .fast)
    }

    func testUnsuccessfulWarmUpStaysOnFastForThisProcess() {
        var model = OCRModel()
        XCTAssertTrue(model.begin(language: .japanese))
        model.finish(nil)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.active.languages(for: model.language), ["en-US"])
        model.language = .english
        XCTAssertFalse(model.begin(language: .english))
        XCTAssertNil(model.accurate)
    }
}
