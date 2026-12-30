import AppKit
import CoreText
import ImageIO
import XCTest
@testable import Muninn

final class OCRRecoveryTests: XCTestCase {
    private typealias OCRLine = TextCaptureService.OCRLine

    private func line(
        _ text: String, x: CGFloat = 100, y: CGFloat = 100,
        width: CGFloat = 300, height: CGFloat = 24, tokenXs: [CGFloat]? = nil
    ) -> OCRLine {
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let nsText = text as NSString
        let matches = try! NSRegularExpression(pattern: "[A-Za-z]+")
            .matches(in: text, range: NSRange(location: 0, length: nsText.length))
        let tokens = matches.enumerated().map { index, match in
            let raw = nsText.substring(with: match.range)
            return TextCaptureService.LineToken(
                word: raw,
                rawToken: raw,
                range: match.range,
                rect: CGRect(x: tokenXs?[index] ?? (x + CGFloat(match.range.location) * 5), y: y, width: CGFloat(raw.count) * 5, height: 24),
                secondaryRect: nil
            )
        }
        return OCRLine(fullLine: text, lineRect: rect, tokens: tokens)
    }

    func testRecoversTruncatedSubtitleAsOneCoherentLine() {
        let original = line("Then immediately goes.", width: 280)
        let recovered = line("Then immediately goes belLy up.", width: 420)
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])

        XCTAssertEqual(merged.map(\.fullLine), [recovered.fullLine])
        XCTAssertEqual(merged[0].tokens.map(\.word), ["Then", "immediately", "goes", "belLy", "up"])
        for token in merged[0].tokens {
            XCTAssertEqual((merged[0].fullLine as NSString).substring(with: token.range), token.rawToken)
        }
    }

    func testRecoversMissingWordsInsideALine() {
        let original = line("Then goes up", width: 400, tokenXs: [100, 185, 240])
        let recovered = line("Then immediately goes belly up", width: 420)
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [recovered.fullLine])
    }

    func testIsolatedWhiteTextOnlyReplacesVisiblyDamagedFullyCoveredRows() {
        let left = line("Tlieii iiiiiiiediatel", width: 170)
        let right = line("gc¢3Q WllOy", x: 295, width: 110)
        let clean = line("Then immediately goes belly up.", width: 320)
        let partial = line("Then immediately goes", width: 230)
        let another = line("A perfectly intact line.", y: 145)
        let repaired = TextCaptureService.repairingOutlines([left, right, another], with: [clean])
        XCTAssertEqual(repaired.map(\.fullLine), [another.fullLine, clean.fullLine])
        XCTAssertEqual(TextCaptureService.repairingOutlines([left, right], with: [partial]).map(\.fullLine),
                       [left.fullLine, right.fullLine])
        XCTAssertEqual(TextCaptureService.repairingOutlines([clean], with: [line("Wrong line altogether")]).first?.fullLine,
                       clean.fullLine)
    }

    func testKeepsOriginalOnTiesShorterResultsAndDisagreements() {
        let original = line("Then immediately goes.")
        for recovered in [
            line("THEN immediately goes."),
            line("Then immediately", width: 220),
            line("Then incorrectly goes belly up.", width: 420)
        ] {
            let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
            XCTAssertEqual(merged.map(\.fullLine), [original.fullLine])
        }
    }

    func testReplacesSeveralFragmentsWithoutDuplicateWords() {
        let originals = [line("Then immediately", width: 80), line("goes", x: 185, width: 20)]
        let recovered = line("Then immediately goes belly up.", width: 420)
        let merged = TextCaptureService.mergingOCRLines(originals, recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [recovered.fullLine])
    }

    func testRejectsMatchingTextAtTheWrongPosition() {
        let original = line("go", x: 180, width: 20)
        let recovered = line("go away", width: 100, tokenXs: [100, 180])
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [original.fullLine])
    }

    func testFindsTheSpatiallyMatchingOccurrenceOfRepeatedWords() {
        let original = line("go", x: 180, width: 20)
        let recovered = line("go go away", width: 150, tokenXs: [100, 180, 210])
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [recovered.fullLine])
    }

    func testJoinsNearbyFragmentsLeftToRightDespiteBaselineDifferences() {
        let original = line("goes", width: 20)
        let recovered = line("belly up", x: 130, y: 101, width: 40)
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), ["goes belly up"])
        for token in merged[0].tokens {
            XCTAssertEqual((merged[0].fullLine as NSString).substring(with: token.range), token.rawToken)
        }
        let boxes = merged[0].tokens.map { token in
            RecognizedWordBox(word: token.word, sentence: merged[0].fullLine, screenRect: token.rect, lineID: 0, rangeInLine: token.range)
        }
        XCTAssertEqual(TextCaptureService.phraseText(for: boxes, in: boxes), "goes belly up")
        XCTAssertEqual(TextCaptureService.shared.buildSurroundingContext(spanning: boxes, in: boxes), "goes belly up")
    }

    func testDoesNotJoinSeparateColumns() {
        let original = line("left column", width: 80)
        let recovered = line("right column", x: 500, y: 101, width: 80)
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [original.fullLine, recovered.fullLine])
    }

    func testDoesNotReplacePartialOverlapWithUnrelatedText() {
        let original = line("Then immediately goes.")
        let recovered = line("Then immediately goes belly up.", x: 350, width: 420)
        let merged = TextCaptureService.mergingOCRLines([original], recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), [original.fullLine])
    }

    func testDoesNotCombineDifferentVisualRows() {
        let originals = [line("Then immediately", width: 200), line("goes", y: 130, width: 60)]
        let recovered = line("Then immediately goes belly up.", width: 420, height: 54)
        let merged = TextCaptureService.mergingOCRLines(originals, recovering: [recovered])
        XCTAssertEqual(merged.map(\.fullLine), originals.map(\.fullLine))
    }

    func testAddsSeparateLinesAndRecoversAnEmptyOriginalPass() {
        let original = line("ordinary words", y: 200)
        let recovered = line("visible subtitle")
        XCTAssertEqual(
            TextCaptureService.mergingOCRLines([original], recovering: [recovered]).map(\.fullLine),
            [original.fullLine, recovered.fullLine]
        )
        XCTAssertEqual(
            TextCaptureService.mergingOCRLines([], recovering: [recovered]).map(\.fullLine),
            [recovered.fullLine]
        )
    }

    func testFastOCRReadsDarkAndLightTextWithoutDuplicates() async throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 900, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 90, width: 900, height: 90))
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 90))
        for (text, y, gray) in [("ordinary words", 120.0, 0.0), ("visible subtitle", 30.0, 1.0)] {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: CTFontCreateWithName("Helvetica" as CFString, 32, nil),
                .foregroundColor: CGColor(gray: gray, alpha: 1)
            ]
            context.textPosition = CGPoint(x: 20, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        }
        let image = try XCTUnwrap(context.makeImage())
        let frame = CGRect(x: -900, y: 200, width: 900, height: 180)
        let words = await TextCaptureService.shared.recognizeScreenWords(in: image, screenFrame: frame, accurate: false)
        XCTAssertEqual(TextCaptureService.readingOrder(words).map { $0.word.lowercased() }, ["ordinary", "words", "visible", "subtitle"])
        XCTAssertTrue(words.allSatisfy { frame.contains($0.screenRect) })
        XCTAssertEqual(Set(words.map(\.lineID)).count, 2)
    }

    /// Run with MUNINN_OCR_FIXTURE=/path/to/frame.png to exercise a private recording without checking it in.
    @MainActor
    func testRecordedSubtitleWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MUNINN_OCR_FIXTURE"] else {
            throw XCTSkip("Set MUNINN_OCR_FIXTURE to the original subtitle frame to run the recording regression.")
        }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let frame = CGRect(x: 0, y: 0, width: image.width / 2, height: image.height / 2)
        let service = TextCaptureService.shared
        let start = Date()
        let words = await service.recognizeScreenWords(in: image, screenFrame: frame, accurate: false)
        print("Recording fast OCR: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        let subtitle = TextCaptureService.readingOrder(words.filter { $0.sentence.lowercased().contains("immediately") })
        XCTAssertEqual(subtitle.map { $0.word.lowercased() }, ["then", "immediately", "goes", "belly", "up"])
        let goes = try XCTUnwrap(subtitle.first { $0.word.lowercased() == "goes" })
        let up = try XCTUnwrap(subtitle.first { $0.word.lowercased() == "up" })
        let overlay = ScreenOCROverlayViewModel(mode: .brushShortcut, image: image, screenFrame: frame, sourceApp: "Recording regression", words: words)
        overlay.continueStroke(to: CGPoint(x: goes.screenRect.midX, y: frame.maxY - goes.screenRect.midY))
        overlay.continueStroke(to: CGPoint(x: up.screenRect.midX, y: frame.maxY - up.screenRect.midY))
        overlay.endStroke()
        XCTAssertEqual(TextCaptureService.readingOrder(overlay.brushedWords).map { $0.word.lowercased() }, ["goes", "belly", "up"])
        let captured = try XCTUnwrap(service.captureSelectionFromOverlay(
            selectedBoxes: overlay.brushedWords, allWords: words, fullImage: image, screenFrame: frame,
            sourceApp: "Recording regression", includeScreenshot: false
        ))
        XCTAssertTrue(captured.word.lowercased().hasPrefix("goes belly up"), captured.word)
        XCTAssertTrue(captured.contextSentence.lowercased().contains("goes belly up"), captured.contextSentence)
        XCTAssertTrue(subtitle.allSatisfy { frame.contains($0.screenRect) })
    }
}
