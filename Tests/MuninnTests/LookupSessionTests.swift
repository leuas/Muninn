import AppKit
import XCTest
@testable import Muninn

final class LookupSessionTests: XCTestCase {
    private func result(_ word: String, _ translation: String, context: String = "") -> LookupResult {
        LookupResult(queryWord: word, lemma: word, phonetic: "IPA", meanings: [], translation: translation,
                     aiExplanation: "Definition of \(word)", sourceName: "Test", contextSentence: context, sourceApp: "Test")
    }

    @MainActor
    func testConsecutiveSavesDoNotDependOnResponseOrderOrOverwriteEdits() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WordStore(directory: directory)
        defer { store.flushPendingSave(); try? FileManager.default.removeItem(at: directory) }
        let first = LookupSession(word: "first", context: "First sentence.", usedOCR: true)
        let second = LookupSession(word: "second")
        first.save(nil, in: store)
        second.save(nil, in: store)
        XCTAssertEqual(store.words.map(\.word), ["second", "first"])
        var edited = try XCTUnwrap(store.words.last)
        edited.definition = "My own note"
        store.update(edited)
        second.apply(result("second", "第二"), in: store)
        first.apply(result("first", "第一", context: "First sentence."), in: store)
        XCTAssertEqual(store.words.map(\.translation), ["第二", "第一"])
        XCTAssertEqual(store.words.last?.definition, "My own note")
        XCTAssertNil(first.corrected(word: "second", context: "", in: store))
        let duplicate = LookupSession(word: "FIRST")
        duplicate.save(nil, in: store)
        duplicate.apply(result("FIRST", "wrong"), in: store)
        XCTAssertEqual(store.words.count, 2)
        XCTAssertEqual(store.words.last?.translation, "第一")
        store.delete(edited)
        first.apply(result("first", "late"), in: store)
        XCTAssertEqual(store.words.map(\.word), ["second"])
    }

    @MainActor
    func testCorrectionKeepsCardAndPicturesAcrossSaveAndReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WordStore(directory: directory)
        defer { store.flushPendingSave(); try? FileManager.default.removeItem(at: directory) }
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let image = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let box = RecognizedWordBox(word: "hel1o", sentence: "Say hel1o.",
                                    screenRect: CGRect(x: 380, y: 280, width: 50, height: 15),
                                    lineID: 0, rangeInLine: NSRange(location: 4, length: 5))
        let clip = try XCTUnwrap(TextCaptureService.shared.captureSelectionFromOverlay(
            selectedBoxes: [box], allWords: [box], fullImage: image, screenFrame: frame, sourceApp: "Reader", includeScreenshot: true
        ))
        let tray = BrushSession(screenFrame: frame)
        tray.add(clip)
        tray.add(clip)
        XCTAssertTrue(tray.capturedContext(includeScreenshot: false)?.pictures.isEmpty == true)
        let capture = try XCTUnwrap(tray.capturedContext(includeScreenshot: true))
        let original = LookupSession(word: capture.word, context: capture.contextSentence, source: capture.sourceApp,
                                     usedOCR: true, pictures: capture.pictures)
        original.save(nil, in: store)
        let id = try XCTUnwrap(original.savedID)
        let corrected = try XCTUnwrap(original.corrected(word: "hello hello", context: "Say hello.", in: store))
        original.apply(result("hel1o hel1o", "stale"), in: store)
        corrected.apply(result("hello hello", "你好", context: "Say hello."), in: store)
        await store.finishSavingPictures()
        store.flushPendingSave()
        let restored = WordStore(directory: directory)
        XCTAssertEqual(restored.words.count, 1)
        let saved = try XCTUnwrap(restored.words.first)
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.word, "hello hello")
        XCTAssertEqual(saved.contextSentence, "Say hello.")
        XCTAssertEqual(saved.sourceApp, "Reader")
        XCTAssertEqual(saved.translation, "你好")
        XCTAssertEqual(saved.pictureParts.count, 2)
        XCTAssertEqual(saved.screenshotLayout, .stacked)
        XCTAssertTrue(saved.pictureParts.allSatisfy { $0.highlights.count == 1 })
        XCTAssertNotNil(restored.screenshotURL(for: saved))
        XCTAssertEqual(saved.screenshotFiles.count, 3)

        let other = LookupSession(word: "deleted", pictures: capture.pictures)
        other.save(nil, in: store)
        store.delete(ids: [try XCTUnwrap(other.savedID)])
        await store.finishSavingPictures()
        let files = try FileManager.default.contentsOfDirectory(atPath: store.screenshotsDirectory.path)
        XCTAssertEqual(Set(files), saved.screenshotFiles)
    }
}
