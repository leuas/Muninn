import AppKit
import XCTest
@testable import Muninn

final class CapturePolicyTests: XCTestCase {
    private let frame = CGRect(x: -1280, y: 100, width: 1280, height: 640)
    private let cursor = CGPoint(x: -600, y: 420)

    func testNarrowBandStaysOnDisplayAndExpandsOnlyOnUncertainHits() {
        let narrow = TextCaptureService.band(around: cursor, height: 160, in: frame)
        XCTAssertEqual(narrow, CGRect(x: -1280, y: 340, width: 1280, height: 160))
        let edge = TextCaptureService.band(around: CGPoint(x: -5, y: 738), height: 160, in: frame)
        XCTAssertEqual(edge.maxY, frame.maxY)
        XCTAssertEqual(TextCaptureService.band(around: cursor, height: 640, in: narrow), narrow)
        func expand(_ text: String, height: CGFloat = 14, dx: CGFloat = 0, secondary: CGRect? = nil) -> Bool {
            let box = RecognizedWordBox(word: "word", sentence: text,
                                        screenRect: CGRect(x: cursor.x + dx, y: cursor.y - height / 2, width: 40, height: height),
                                        secondaryRect: secondary, lineID: 0, rangeInLine: NSRange(location: 0, length: 4))
            return TextCaptureService.needsWiderBand(for: box, cursor: cursor, band: narrow, frame: frame)
        }
        XCTAssertFalse(expand("word in a sentence"))
        XCTAssertTrue(expand("word in a sentence", dx: 6))
        XCTAssertTrue(expand("word on a large subtitle", height: 35))
        XCTAssertTrue(expand("word with a line break-"))
        XCTAssertTrue(expand("word", secondary: .zero))
    }

    func testInversionIsSkippedOnlyOnWellCoveredText() {
        let area = CGRect(x: 0, y: 0, width: 900, height: 160)
        let rows = (0..<6).map { i -> TextCaptureService.OCRLine in
            let rect = CGRect(x: 100, y: 12 + i * 25, width: 400, height: 12)
            let tokens = (0..<6).map { j in
                TextCaptureService.LineToken(word: "text", rawToken: "text",
                                             range: NSRange(location: j * 5, length: 4),
                                             rect: CGRect(x: 100 + j * 60, y: 12 + i * 25, width: 40, height: 12),
                                             secondaryRect: nil)
            }
            return TextCaptureService.OCRLine(fullLine: "text text text text text text", lineRect: rect, tokens: tokens)
        }
        XCTAssertFalse(TextCaptureService.needsInversion(rows, frame: area, cursor: nil))
        XCTAssertFalse(TextCaptureService.needsInversion(rows, frame: area, cursor: CGPoint(x: 115, y: 15)))
        XCTAssertTrue(TextCaptureService.needsInversion(rows, frame: area, cursor: CGPoint(x: 515, y: 15)))
        XCTAssertTrue(TextCaptureService.needsInversion([], frame: area, cursor: nil))
        XCTAssertTrue(TextCaptureService.needsInversion([rows[0]], frame: area, cursor: nil))
        XCTAssertTrue(TextCaptureService.needsInversion([rows[0], rows[1], rows[4], rows[5]], frame: area, cursor: nil))
    }

    func testAccessibilityUsesUTF16EvenBeforeEmojiAndCombiningMarks() {
        for prefix in ["👋🏽 Hello.", "🇨🇦. 👩‍💻.", "e\u{301}😀😀😀。"] {
            let text = "\(prefix) Hi. Later today."
            let range = (text as NSString).range(of: "Hi")
            XCTAssertEqual(TextCaptureService.extractSentence(from: text, around: CFRange(location: range.location, length: range.length)), "Hi.")
        }
        XCTAssertEqual(TextCaptureService.extractSentence(from: "Hi!", around: CFRange(location: -1, length: 1)), "")
    }

    func testLanguageAwareTokensPreserveOriginalOffsets() {
        let text = "It's bar-coded, bar-coded."
        let ranges = TextCaptureService.tokenRanges(in: text, language: "en-US")
        XCTAssertEqual(ranges.map { String(text[$0]) }, ["It's", "bar-coded", "bar-coded"])
        XCTAssertEqual(ranges.map { NSRange($0, in: text).location }, [0, 5, 16])
        for (input, language) in [("我喜欢学习中文", "zh-Hans"), ("今日は日本語を勉強します", "ja-JP")] {
            let tokens = TextCaptureService.tokenRanges(in: input, language: language)
            XCTAssertTrue(tokens.count > 1)
            XCTAssertEqual(tokens.map { String(input[$0]) }.joined(), input)
        }
        XCTAssertTrue(TextCaptureService.isUsableOCRWord("我", language: "zh-Hans"))
        XCTAssertTrue(TextCaptureService.isUsableOCRWord("à", language: "fr-FR"))
        XCTAssertFalse(TextCaptureService.isUsableOCRWord("x", language: "en-US"))
    }
}
