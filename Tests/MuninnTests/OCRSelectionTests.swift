import AppKit
import XCTest
@testable import Muninn

final class OCRSelectionTests: XCTestCase {
    // A secondary display, so a local overlay point is never also a valid screen point.
    private let frame = CGRect(x: -600, y: 100, width: 600, height: 300)

    private func line(
        _ text: String, id: Int = 0, x: CGFloat = -500, y: CGFloat = 200, height: CGFloat = 18,
        offsets: [CGFloat]? = nil
    ) -> [RecognizedWordBox] {
        let nsText = text as NSString
        let matches = try! NSRegularExpression(pattern: "[\\p{L}'’-]+")
            .matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return matches.enumerated().map { i, match in
            let start = offsets?[i] ?? CGFloat(match.range.location) * 7
            return RecognizedWordBox(
                word: nsText.substring(with: match.range), sentence: text,
                screenRect: CGRect(x: x + start, y: y, width: CGFloat(match.range.length) * 7, height: height),
                lineID: id, rangeInLine: match.range
            )
        }
    }

    @MainActor
    private func overlay(_ words: [RecognizedWordBox]) throws -> ScreenOCROverlayViewModel {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return ScreenOCROverlayViewModel(
            mode: .scan, image: try XCTUnwrap(context.makeImage()), screenFrame: frame, sourceApp: "Test", words: words
        )
    }

    private func localPoint(_ box: RecognizedWordBox) -> CGPoint {
        CGPoint(x: box.screenRect.midX - frame.minX, y: frame.maxY - box.screenRect.midY)
    }

    @MainActor
    func testClickAndHoverPreferAnActualHitThenTheNearestEdge() async throws {
        let boxes = line("it a", offsets: [0, 18])
        let overlay = try overlay(boxes)
        let hit = CGPoint(x: 118.5, y: 191)
        overlay.pointerMoved(to: hit)
        XCTAssertEqual(overlay.hoveredWordID, boxes[1].id)
        let click = await overlay.finalSelection(clickAt: hit)
        XCTAssertEqual(click, [boxes[1]])

        // Inside both expanded boxes but not on either word.
        let gap = CGPoint(x: -483, y: 209)
        XCTAssertEqual(TextCaptureService.hitTest(gap, in: boxes), boxes[1])
        XCTAssertEqual(TextCaptureService.hitTest(gap, in: boxes.reversed(), maxDistance: 18), boxes[1])
        XCTAssertNil(TextCaptureService.hitTest(gap, in: boxes, maxDistance: 0))
    }

    func testToleranceScalesWithTypeAndRespectsTheDistanceLimit() {
        let small = line("word", height: 9)
        let large = line("word", height: 48)
        let point = CGPoint(x: -505, y: 202)
        XCTAssertNil(TextCaptureService.hitTest(point, in: small, maxDistance: 18))
        XCTAssertNotNil(TextCaptureService.hitTest(point, in: large))
        XCTAssertNil(TextCaptureService.hitTest(point, in: large, maxDistance: 4))
        XCTAssertNil(TextCaptureService.hitTest(CGPoint(x: -519, y: 202), in: line("word", height: 80), maxDistance: 18))
    }

    @MainActor
    func testBrushGapIgnoresSpacesAndLocatesMissingTailInScreenCoordinates() throws {
        let boxes = line("then goes")
        let overlay = try overlay(boxes)
        overlay.continueStroke(to: localPoint(boxes[0]))
        overlay.continueStroke(to: localPoint(boxes[1]))
        XCTAssertNil(overlay.brushGap())
        let end = CGPoint(x: 235, y: 191)
        overlay.continueStroke(to: end)
        overlay.endStroke()
        let gap = try XCTUnwrap(overlay.brushGap())
        XCTAssertTrue(gap.contains(CGPoint(x: frame.minX + end.x, y: frame.maxY - end.y)))
        XCTAssertFalse(gap.intersects(boxes[0].screenRect))
        overlay.clearStrokes()
        overlay.continueStroke(to: end)
        XCTAssertNotNil(overlay.brushGap())
    }

    @MainActor
    func testTruncatedAccurateSubtitleKeepsTheWholeBrushedPhraseAndClickTargets() async throws {
        let text = "Then immediately goes belly up"
        let fast = line(text)
        let overlay = try overlay(fast)
        overlay.continueStroke(to: localPoint(fast[2]))
        overlay.continueStroke(to: localPoint(fast[4]))
        overlay.endStroke()
        overlay.pointerMoved(to: localPoint(fast[3]))
        XCTAssertEqual(overlay.brushedWords.map(\.word), ["goes", "belly", "up"])

        overlay.applyAccurateWords(line("Then immediately goes."))
        let selected = await overlay.finalSelection(clickAt: nil)
        XCTAssertEqual(selected.map(\.word), ["goes", "belly", "up"])
        XCTAssertEqual(overlay.words.map(\.word), fast.map(\.word))
        XCTAssertEqual(Set(overlay.words.map(\.lineID)).count, 1)
        XCTAssertEqual(overlay.words.first { $0.id == overlay.hoveredWordID }?.word, "belly")
        let click = await overlay.finalSelection(clickAt: localPoint(fast[4]))
        XCTAssertEqual(click.map(\.word), ["up"])
        let capture = try XCTUnwrap(TextCaptureService.shared.captureSelectionFromOverlay(
            selectedBoxes: selected, allWords: overlay.words, fullImage: overlay.image,
            screenFrame: frame, sourceApp: "Test", includeScreenshot: false
        ))
        XCTAssertEqual(capture.word, "goes belly up")
        XCTAssertEqual(capture.contextSentence, text)
    }

    @MainActor
    func testShortWordsInsideAStrokeSurviveAMissingMiddleAndEmptyUpdate() async throws {
        let fast = line("take a bite of it")
        let overlay = try overlay(fast)
        overlay.continueStroke(to: localPoint(fast[0]))
        overlay.continueStroke(to: localPoint(fast[4]))
        overlay.endStroke()
        overlay.applyAccurateWords(line("take bite it", offsets: [0, 49, 105]))
        overlay.applyAccurateWords([])
        XCTAssertEqual(overlay.brushedWords.map(\.word), ["take", "a", "bite", "of", "it"])
        XCTAssertEqual(TextCaptureService.phraseText(for: overlay.brushedWords, in: overlay.words), "take a bite of it")
    }

    @MainActor
    func testMissedRegionAndShiftedCorrectionStaySelectedInScreenOrder() async throws {
        let top = line("First line", y: 260)
        let bottom = line("wrod", id: 1)
        let overlay = try overlay(top + bottom)
        overlay.continueStroke(to: CGPoint(x: 101, y: 191))
        overlay.endStroke()
        overlay.continueStroke(to: localPoint(top[1]))
        overlay.endStroke()

        // Accurate OCR didn't see the first line at all and its second line moved off the stroke.
        overlay.applyAccurateWords(line("word!", x: -494))
        let selected = await overlay.finalSelection(clickAt: nil)
        XCTAssertEqual(TextCaptureService.readingOrder(selected).map(\.word), ["line", "word"])
        XCTAssertEqual(Set(overlay.words.map(\.lineID)).count, 2)
        XCTAssertEqual(TextCaptureService.phraseText(for: selected, in: overlay.words), "line word!")
    }

    func testPartialCorrectionKeepsAccurateSpellingAndPunctuationWithoutATruncatedFullStop() {
        let words = TextCaptureService.upgradingWords(
            line("Then immediatcly goes belly up?"),
            with: line("Then, immediately goes.", offsets: [0, 35, 119])
        )
        let text = "Then, immediately goes belly up?"
        XCTAssertEqual(words.map(\.word), ["Then", "immediately", "goes", "belly", "up"])
        XCTAssertEqual(TextCaptureService.phraseText(for: words, in: words), text)
        for box in words {
            XCTAssertEqual(box.sentence, text)
            XCTAssertEqual((box.sentence as NSString).substring(with: box.rangeInLine), box.word)
        }
    }

    func testAccurateCorrectionBeatsBadOverlappingFastFragments() {
        let accurate = line("Go somewhere!")
        let words = TextCaptureService.upgradingWords(line("Go some where"), with: accurate)
        XCTAssertEqual(words.map(\.word), ["Go", "somewhere"])
        XCTAssertEqual(TextCaptureService.phraseText(for: words, in: words), "Go somewhere!")

        let extended = TextCaptureService.upgradingWords(line("Go some where now"), with: accurate)
        XCTAssertEqual(extended.map(\.word), ["Go", "somewhere", "now"])
        XCTAssertEqual(TextCaptureService.phraseText(for: extended, in: extended), "Go somewhere now")
    }

    @MainActor
    func testAccurateSplitKeepsOnlyTheWordTouchedByTheStroke() async throws {
        let overlay = try overlay(line("aswell"))
        overlay.continueStroke(to: CGPoint(x: 104, y: 191))
        overlay.endStroke()
        overlay.applyAccurateWords(line("as well"))
        XCTAssertEqual(overlay.brushedWords.map(\.word), ["as"])
    }

    func testMissingWrappedWordIsStillWrittenOnlyOnce() {
        let halves = line("bar-", y: 250) + line("coded", id: 1)
        let fast = halves.enumerated().map { i, part in
            RecognizedWordBox(
                word: "bar-coded", sentence: part.sentence, screenRect: part.screenRect,
                secondaryRect: halves[1 - i].screenRect, lineID: part.lineID, rangeInLine: part.rangeInLine
            )
        }
        for accurate in [line("Elsewhere", y: 320), line("coded", x: -498)] {
            let words = TextCaptureService.upgradingWords(fast, with: accurate)
            let selected = words.filter { $0.secondaryRect != nil }
            XCTAssertEqual(selected.count, 2)
            XCTAssertEqual(selected.first?.secondaryRect, selected.last?.screenRect)
            XCTAssertEqual(TextCaptureService.phraseText(for: selected, in: words), "bar-coded")
        }
    }
}
