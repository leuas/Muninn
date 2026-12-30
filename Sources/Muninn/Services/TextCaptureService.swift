import AppKit
import ApplicationServices
import CoreImage
import Foundation
import ImageIO
import NaturalLanguage
import ScreenCaptureKit
import Vision

struct RecognizedWordBox: Identifiable, Equatable {
    let id = UUID()
    let word: String
    /// Full OCR line text this word was read from
    let sentence: String
    /// Bounding box in AppKit screen coordinates (bottom-left origin)
    let screenRect: CGRect
    /// Second bounding box when a hyphenated word wraps across two lines (e.g. "bar-" + "coded")
    let secondaryRect: CGRect?
    /// Index of the OCR line within one recognition pass (only comparable between words of the same pass)
    let lineID: Int
    /// Raw token range inside `sentence`, used to rebuild brushed phrases with their original punctuation
    let rangeInLine: NSRange

    init(
        word: String,
        sentence: String,
        screenRect: CGRect,
        secondaryRect: CGRect? = nil,
        lineID: Int,
        rangeInLine: NSRange
    ) {
        self.word = word
        self.sentence = sentence
        self.screenRect = screenRect
        self.secondaryRect = secondaryRect
        self.lineID = lineID
        self.rangeInLine = rangeInLine
    }
}

struct CapturedContext {
    let word: String
    let contextSentence: String
    let sourceApp: String
    /// Crops of the frozen frame. PNG encoding is deferred until the user actually saves.
    let pictures: [ScreenshotCompositor.Piece]
    let cursorLocation: NSPoint
    let usedOCR: Bool
    /// Populated when no word is directly under the cursor so the user can click or drag across words on screen
    let screenOCRWords: [RecognizedWordBox]
    let fullScreenImage: CGImage?
    let screenFrame: CGRect

    init(
        word: String,
        contextSentence: String,
        sourceApp: String,
        pictures: [ScreenshotCompositor.Piece] = [],
        cursorLocation: NSPoint,
        usedOCR: Bool,
        screenOCRWords: [RecognizedWordBox],
        fullScreenImage: CGImage?,
        screenFrame: CGRect
    ) {
        self.word = word
        self.contextSentence = contextSentence
        self.sourceApp = sourceApp
        self.pictures = pictures
        self.cursorLocation = cursorLocation
        self.usedOCR = usedOCR
        self.screenOCRWords = screenOCRWords
        self.fullScreenImage = fullScreenImage
        self.screenFrame = screenFrame
    }
}

/// The display cache and OCR model state are protected by separate locks.
final class TextCaptureService: @unchecked Sendable {
    static let shared = TextCaptureService()

    private let displayCacheLock = NSLock()
    private var cachedDisplays: [CGDirectDisplayID: SCDisplay] = [:]
    private var cachedOwnApp: SCRunningApplication?
    /// CIContext is thread-safe; reuse it for the light-on-dark fast-OCR recovery pass.
    private let imageContext = CIContext(options: [.cacheIntermediates: false])

    // MARK: - Which accurate OCR to use
    //
    // Accurate OCR reads words and punctuation noticeably better than fast OCR. On some macOS versions Vision's newest
    // accurate model fails on every request while the older one (English only) still works. Once a model has failed
    // in a process, every accurate model fails for the rest of that process, so models are tested one per launch, in
    // order, and the result is remembered per macOS build:
    //   launch 1 tests the newest model; if it fails, a later launch can test an older compatible revision.
    // A remembered model that later fails is re-tested (from a clean cache) on the next launch.

    private let accurateOCRLock = NSLock()
    private var ocrModel = OCRModel()
    private static let accurateRecordKey = "muninn.accurateOCR"
    private static var osBuild: String { ProcessInfo.processInfo.operatingSystemVersionString }

    var isAccurateOCRAvailable: Bool { modelSnapshot.accurate != nil }

    /// One snapshot per recognition so a live settings change can't mix two languages in a single pass.
    private var modelSnapshot: OCRModel {
        accurateOCRLock.withLock { ocrModel }
    }

    func setOCRLanguage(_ language: OCRLanguage) {
        updateModel { $0.language = language }
    }

    private func updateModel<Result>(_ change: (inout OCRModel) -> Result) -> Result {
        accurateOCRLock.withLock {
            let result = change(&ocrModel)
            #if !OCR_BENCHMARK
            // Enqueue snapshots in lock order so warm-up can't overwrite a newer language selection.
            DispatchQueue.main.async { [ocrModel] in OCRStatus.shared.model = ocrModel }
            #endif
            return result
        }
    }

    func reportRecognitionDuration(_ milliseconds: Double) {
        #if !OCR_BENCHMARK
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        DispatchQueue.main.async { OCRStatus.shared.lastRecognitionMilliseconds = milliseconds }
        #endif
    }

    private static func loadAccurateRecord() -> AccurateOCRRecord {
        if let data = UserDefaults.standard.data(forKey: accurateRecordKey),
           let record = try? JSONDecoder().decode(AccurateOCRRecord.self, from: data),
           record.osBuild == osBuild {
            return record
        }
        return AccurateOCRRecord(osBuild: osBuild, working: nil, failed: [])
    }

    private static func saveAccurateRecord(_ record: AccurateOCRRecord) {
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: accurateRecordKey)
        }
    }

    /// A request with `revision` failed: use fast OCR for the rest of this launch (every accurate model fails once
    /// one has), and if it was the remembered model, re-test it next launch.
    private func accurateOCRFailed(revision: Int, _ error: Error) {
        guard updateModel({ $0.fail(revision: revision) }) else { return }
        #if !OCR_BENCHMARK
        var record = Self.loadAccurateRecord()
        if record.working == revision {
            record.working = nil
            Self.saveAccurateRecord(record)
        }
        #endif
        NSLog("Muninn: accurate OCR (revision %d) failed (%@); using fast OCR until next launch", revision, error.localizedDescription)
    }

    /// Muninn's own cache of compiled Vision models. A compile that failed or was cut short (Muninn quit mid-way)
    /// leaves empty entries that macOS then fails to load — for the older model too, which shares parts with the
    /// newest — without ever recompiling, so each test starts from a clean cache. macOS keys this cache by bundle
    /// identifier, or by program name when running unbundled (`swift run`).
    private func clearCompiledModelCache() {
        let owner = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(
            at: caches.appendingPathComponent(owner).appendingPathComponent("com.apple.e5rt.e5bundlecache")
        )
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearDisplayCache()
        }
    }

    /// Loads the accurate model in the background at launch so the first lookup doesn't pay for it, or — until one
    /// is known to work on this macOS build — tests the next one (see "Which accurate OCR to use"). Loading or
    /// compiling a model can take up to a minute on some systems and holds up every other Vision text request
    /// meanwhile, so it is better done now than on the first ⌘D. Lookups use fast OCR until this finishes.
    /// It needs an image with real text: on a blank image recognition stops early.
    func warmUpOCR(language: OCRLanguage) {
        #if !OCR_BENCHMARK
        guard updateModel({ $0.begin(language: language) }) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            var loaded: OCRProfile?
            defer { updateModel { $0.finish(loaded) } }

            let fast = OCRProfile.discover(level: .fast, revision: VNRecognizeTextRequest.defaultRevision)
            let language = updateModel { model in
                model.fast = fast
                return model.language
            }
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: AccurateOCRRecord.retestKey) {
                defaults.removeObject(forKey: Self.accurateRecordKey)
                defaults.removeObject(forKey: AccurateOCRRecord.retestKey)
            }
            var record = Self.loadAccurateRecord()
            guard let revision = record.candidate(for: language, supported: VNRecognizeTextRequest.supportedRevisions) else {
                return // No compatible model left on this build. Don't try revision 1 for non-English text.
            }

            let width = 480, height = 64
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: CTFontCreateWithName("Helvetica" as CFString, 32, nil),
                .foregroundColor: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Muninn remembers", attributes: attributes))
            ctx.textPosition = CGPoint(x: 12, y: 20)
            CTLineDraw(line, ctx)
            guard let sample = ctx.makeImage() else { return }

            let profile = OCRProfile.discover(level: .accurate, revision: revision)
            guard revision != VNRecognizeTextRequestRevision2 || profile.supports(language) else { return }
            let remembered = record.working == revision
            if !remembered { clearCompiledModelCache() }
            let request = profile.request(language: language, minimumTextHeight: 0)
            do {
                try VNImageRequestHandler(cgImage: sample, options: [:]).perform([request])
                loaded = profile
                if remembered { return }
                NSLog("Muninn: using accurate OCR revision %d on %@", revision, Self.osBuild)
            } catch {
                NSLog("Muninn: accurate OCR revision %d failed (%@); using fast OCR this launch", revision, error.localizedDescription)
            }
            record.recordProbe(revision: revision, succeeded: loaded != nil)
            Self.saveAccurateRecord(record)
        }
        #endif
    }

    #if OCR_BENCHMARK
    /// The benchmark runs one revision per process, never touching the app's preferences or compiled-model cache.
    func prepareBenchmark(revision: Int, sample: CGImage) throws -> Bool {
        guard VNRecognizeTextRequest.supportedRevisions.contains(revision),
              updateModel({ $0.begin(language: .english) }) else { return false }
        let profile = OCRProfile.discover(level: .accurate, revision: revision)
        var recognized = false
        defer { updateModel { $0.finish(recognized ? profile : nil) } }
        let request = profile.request(language: .english, minimumTextHeight: 0)
        try VNImageRequestHandler(cgImage: sample, options: [:]).perform([request])
        recognized = request.results?.isEmpty == false
        return recognized
    }
    #endif

    static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    private struct ScreenSnapshot {
        let cursor: NSPoint
        let frontApp: String
        let screenFrame: CGRect
        let primaryScreenHeight: CGFloat
        let displayID: CGDirectDisplayID?
        let backingScale: CGFloat
    }

    @MainActor
    private func snapshotScreenState() -> ScreenSnapshot {
        let cursor = NSEvent.mouseLocation
        let frontApp = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let activeScreen = NSScreen.screens.first(where: { NSMouseInRect(cursor, $0.frame, false) }) ?? NSScreen.main
        let screenFrame = activeScreen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let displayID = activeScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return ScreenSnapshot(
            cursor: cursor,
            frontApp: frontApp,
            screenFrame: screenFrame,
            primaryScreenHeight: primaryHeight,
            displayID: displayID,
            backingScale: activeScreen?.backingScaleFactor ?? 2
        )
    }

    func capture(mode: CaptureMode, includeScreenshot: Bool) async -> CapturedContext {
        let snap = await snapshotScreenState()
        let cursor = snap.cursor
        let frontApp = snap.frontApp
        let screenFrame = snap.screenFrame

        // 1. FAST PATH: Selected text via Accessibility (~2ms) or fast clipboard poll (~15-30ms)
        if mode == .selectionOnly || mode == .auto {
            if let axResult = captureViaAccessibility() {
                let word = normalizeSelectedWord(axResult.selected)
                if !word.isEmpty {
                    let picture = includeScreenshot ? await captureContextScreenshot(around: cursor, on: snap) : nil
                    return CapturedContext(
                        word: word,
                        contextSentence: axResult.context,
                        sourceApp: frontApp,
                        pictures: picture.map { [$0] } ?? [],
                        cursorLocation: cursor,
                        usedOCR: false,
                        screenOCRWords: [],
                        fullScreenImage: nil,
                        screenFrame: screenFrame
                    )
                }
            }

            if let clipText = await captureViaSimulatedCopy() {
                let word = normalizeSelectedWord(clipText)
                if !word.isEmpty {
                    let context = clipText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let picture = includeScreenshot ? await captureContextScreenshot(around: cursor, on: snap) : nil
                    return CapturedContext(
                        word: word,
                        contextSentence: context.count > word.count ? context : "",
                        sourceApp: frontApp,
                        pictures: picture.map { [$0] } ?? [],
                        cursorLocation: cursor,
                        usedOCR: false,
                        screenOCRWords: [],
                        fullScreenImage: nil,
                        screenFrame: screenFrame
                    )
                }
            }
        }

        // Freeze once. Both OCR attempts and the editable card must refer to the same video frame.
        if mode == .ocrOnly || mode == .auto {
            let stripFrame = Self.band(around: cursor, height: 640, in: screenFrame)
            if !Task.isCancelled,
               let stripImg = await captureRegionImage(cocoaRect: stripFrame, on: snap),
               let (hit, words) = await recognizeCursor(in: stripImg, frame: stripFrame, cursor: cursor) {
                var highlights = [hit.screenRect]
                if let sec = hit.secondaryRect { highlights.append(sec) }
                let picture = includeScreenshot
                    ? screenshotPiece(from: stripImg, imageFrame: stripFrame, targetBoxes: [hit],
                                      allWords: words, highlightRects: highlights)
                    : nil
                return CapturedContext(
                    word: hit.word,
                    contextSentence: buildSurroundingContext(around: hit, in: words),
                    sourceApp: frontApp,
                    pictures: picture.map { [$0] } ?? [],
                    cursorLocation: cursor,
                    usedOCR: true,
                    screenOCRWords: words,
                    fullScreenImage: nil,
                    screenFrame: screenFrame
                )
            }

            // A real miss opens the full screen picker.
            if !Task.isCancelled, let fullImg = await captureRegionImage(cocoaRect: screenFrame, on: snap) {
                let allWords = await recognizeScreenWords(in: fullImg, screenFrame: screenFrame, accurate: false)
                return CapturedContext(
                    word: "",
                    contextSentence: "",
                    sourceApp: frontApp,
                    cursorLocation: cursor,
                    usedOCR: true,
                    screenOCRWords: allWords,
                    fullScreenImage: fullImg,
                    screenFrame: screenFrame
                )
            }
        }

        return CapturedContext(
            word: "",
            contextSentence: "",
            sourceApp: frontApp,
            cursorLocation: cursor,
            usedOCR: false,
            screenOCRWords: [],
            fullScreenImage: nil,
            screenFrame: screenFrame
        )
    }

    /// A frozen frame of the screen under the cursor, taken before any Muninn overlay is shown.
    struct ScreenCapture {
        let image: CGImage
        let screenFrame: CGRect
        let sourceApp: String
        let cursor: NSPoint
    }

    func captureFullScreen() async -> ScreenCapture? {
        let snap = await snapshotScreenState()
        guard let image = await captureRegionImage(cocoaRect: snap.screenFrame, on: snap) else {
            return nil
        }
        return ScreenCapture(image: image, screenFrame: snap.screenFrame, sourceApp: snap.frontApp, cursor: snap.cursor)
    }

    /// Captures are only shrunk for OCR beyond this size. Shrinking a 2560-px Retina screen to 1800 px made fast OCR
    /// miss 9 of 315 words in small UI text, for a saving of 5 ms; this keeps laptop Retina screens at full resolution.
    private static let ocrMaxDimension: CGFloat = 3000

    static func band(around cursor: CGPoint, height: CGFloat, in frame: CGRect) -> CGRect {
        let h = min(height, frame.height)
        return CGRect(x: frame.minX, y: max(frame.minY, min(frame.maxY - h, cursor.y - h / 2)),
                      width: frame.width, height: h)
    }

    /// Don't accept a near miss, a clipped context, or a possible cross-line word from the small crop.
    static func needsWiderBand(for hit: RecognizedWordBox, cursor: CGPoint, band: CGRect, frame: CGRect) -> Bool {
        let rect = hit.screenRect
        let padding = max(16, rect.height) * 2.6
        return !rect.insetBy(dx: -2, dy: -2).contains(cursor)
            || hit.secondaryRect != nil
            || hit.sentence.trimmingCharacters(in: .whitespaces).unicodeScalars.last.map { trailingHyphens.contains($0) } == true
            || (band.minY > frame.minY && rect.minY - padding < band.minY)
            || (band.maxY < frame.maxY && rect.maxY + padding > band.maxY)
    }

    func recognizeCursor(in image: CGImage, frame: CGRect, cursor: CGPoint) async
        -> (hit: RecognizedWordBox, words: [RecognizedWordBox])? {
        let start = DispatchTime.now()
        defer { reportRecognitionDuration(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6) }
        let narrow = Self.band(around: cursor, height: 160, in: frame)
        var provisional: (RecognizedWordBox, [RecognizedWordBox])?
        if narrow != frame, let crop = cropImage(image, screenFrame: frame, to: narrow) {
            let words = await recognizeWords(in: crop, regionFrame: narrow, fastMode: false, cursor: cursor)
            if let hit = Self.hitTest(cursor, in: words, maxDistance: 18) {
                if !Self.needsWiderBand(for: hit, cursor: cursor, band: narrow, frame: frame) {
                    return (hit, words)
                }
                provisional = (hit, words)
            }
        }
        guard !Task.isCancelled else { return nil }
        let words = await recognizeWords(in: image, regionFrame: frame, fastMode: false, cursor: cursor)
        guard let hit = Self.hitTest(cursor, in: words, maxDistance: 18) else { return provisional }
        if let provisional, provisional.0.screenRect.contains(cursor),
           !hit.screenRect.insetBy(dx: -2, dy: -2).contains(cursor) { return provisional }
        return (hit, words)
    }

    /// Fast results populate the overlay, then accurate OCR refines the same frozen image.
    func recognizeScreenWords(in image: CGImage, screenFrame: CGRect, accurate: Bool) async -> [RecognizedWordBox] {
        let start = DispatchTime.now()
        let words = await recognizeWords(in: image, regionFrame: screenFrame, fastMode: !accurate, minimumTextHeight: 0.008)
        reportRecognitionDuration(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
        return words
    }

    func scanFullScreenNow() async -> CapturedContext {
        guard let shot = await captureFullScreen() else {
            let snap = await snapshotScreenState()
            return CapturedContext(
                word: "",
                contextSentence: "",
                sourceApp: snap.frontApp,
                cursorLocation: snap.cursor,
                usedOCR: false,
                screenOCRWords: [],
                fullScreenImage: nil,
                screenFrame: snap.screenFrame
            )
        }

        let allWords = await recognizeScreenWords(in: shot.image, screenFrame: shot.screenFrame, accurate: false)
        return CapturedContext(
            word: "",
            contextSentence: "",
            sourceApp: shot.sourceApp,
            cursorLocation: shot.cursor,
            usedOCR: true,
            screenOCRWords: allWords,
            fullScreenImage: shot.image,
            screenFrame: shot.screenFrame
        )
    }

    /// The part of `fullImage` (which shows `screenFrame`) covering `cropCocoaRect`, both in AppKit screen points.
    private func cropImage(_ fullImage: CGImage, screenFrame: CGRect, to cropCocoaRect: CGRect) -> CGImage? {
        let scaleX = CGFloat(fullImage.width) / max(screenFrame.width, 1)
        let scaleY = CGFloat(fullImage.height) / max(screenFrame.height, 1)

        let pxX = (cropCocoaRect.minX - screenFrame.minX) * scaleX
        let pxY = (screenFrame.maxY - cropCocoaRect.maxY) * scaleY
        let pxW = cropCocoaRect.width * scaleX
        let pxH = cropCocoaRect.height * scaleY

        let pixelCropRect = CGRect(
            x: max(0, pxX),
            y: max(0, pxY),
            width: min(pxW, CGFloat(fullImage.width) - max(0, pxX)),
            height: min(pxH, CGFloat(fullImage.height) - max(0, pxY))
        )
        return fullImage.cropping(to: pixelCropRect)
    }

    /// Returns the horizontal column bounds (minX...maxX) of the paragraph containing `target`, filtering out sidebars.
    private func targetColumnBounds(for target: RecognizedWordBox, in allWords: [RecognizedWordBox]) -> (minX: CGFloat, maxX: CGFloat) {
        let lineHeight = max(target.screenRect.height, 16)
        let sameLineBoxes = allWords.filter { box in
            box.sentence == target.sentence && abs(box.screenRect.midY - target.screenRect.midY) <= lineHeight
        }
        var minX = target.screenRect.minX
        var maxX = target.screenRect.maxX
        if let sec = target.secondaryRect {
            minX = min(minX, sec.minX)
            maxX = max(maxX, sec.maxX)
        }
        for b in sameLineBoxes {
            minX = min(minX, b.screenRect.minX)
            maxX = max(maxX, b.screenRect.maxX)
        }
        // If the target line is short (e.g. last line of a paragraph), expand slightly using immediately adjacent lines
        let nearby = allWords.filter { b in
            abs(b.screenRect.midY - target.screenRect.midY) <= lineHeight * 2.2
                && b.screenRect.minX >= minX - 80
                && b.screenRect.minX <= maxX + 40
        }
        for b in nearby {
            if b.screenRect.minX <= maxX + 20 && b.screenRect.maxX >= minX - 20 {
                minX = min(minX, b.screenRect.minX)
                maxX = max(maxX, b.screenRect.maxX)
            }
        }
        return (minX, maxX)
    }

    /// Computes a tight, balanced crop rect adapted to the detected text column's edges (~2 lines above/below the target word).
    func computeSmartCropRect(around target: RecognizedWordBox, in allWords: [RecognizedWordBox], boundsFrame: CGRect) -> CGRect {
        let lineHeight = max(target.screenRect.height, 16)
        let col = targetColumnBounds(for: target, in: allWords)
        let colMargin = max(lineHeight * 3.0, 56.0)

        var unionRect = target.screenRect
        if let sec = target.secondaryRect {
            unionRect = unionRect.union(sec)
        }

        let targetCenterY = unionRect.midY
        // Collect words in the same column within ~2.4 lines above and below
        for box in allWords {
            let withinY = abs(box.screenRect.midY - targetCenterY) <= lineHeight * 2.6
            let withinCol = box.screenRect.minX >= (col.minX - colMargin) && box.screenRect.maxX <= (col.maxX + colMargin)
            if withinY && withinCol {
                unionRect = unionRect.union(box.screenRect)
            }
        }

        let padX: CGFloat = 26
        let padY: CGFloat = 22
        var cropW = min(max(unionRect.width + padX * 2, 360), min(720, boundsFrame.width))
        var cropH = min(max(unionRect.height + padY * 2, 140), min(290, boundsFrame.height))

        // Always ensure both target rects fit inside
        var mustInclude = target.screenRect
        if let sec = target.secondaryRect { mustInclude = mustInclude.union(sec) }
        cropW = max(cropW, min(mustInclude.width + padX * 2, boundsFrame.width))
        cropH = max(cropH, min(mustInclude.height + padY * 2, boundsFrame.height))

        let centerX = unionRect.midX
        let centerY = mustInclude.midY
        let originX = max(boundsFrame.minX, min(boundsFrame.maxX - cropW, centerX - cropW / 2.0))
        let originY = max(boundsFrame.minY, min(boundsFrame.maxY - cropH, centerY - cropH / 2.0))
        return CGRect(x: originX, y: originY, width: cropW, height: cropH)
    }

    /// Combines the clicked line with the line right above and below it in the SAME text column (filtering out sidebars).
    func buildSurroundingContext(around target: RecognizedWordBox, in allWords: [RecognizedWordBox]) -> String {
        buildSurroundingContext(spanning: [target], in: allWords)
    }

    /// Same as `buildSurroundingContext(around:in:)`, widened to cover every line the picked words sit on
    /// (a brush stroke can span several lines).
    func buildSurroundingContext(spanning targets: [RecognizedWordBox], in allWords: [RecognizedWordBox]) -> String {
        guard let target = targets.first else { return "" }
        let topMidY = targets.map(\.screenRect.midY).max() ?? target.screenRect.midY
        let bottomMidY = targets.map(\.screenRect.midY).min() ?? target.screenRect.midY
        let lineHeight = max(target.screenRect.height, 16)
        let col = targetColumnBounds(for: target, in: allWords)
        let colTolerance = max(lineHeight * 3.0, 60.0)

        var lineMap: [(midY: CGFloat, text: String)] = []
        var seen = Set<String>()
        for box in allWords {
            let sameBand = box.screenRect.midY <= topMidY + lineHeight * 1.9
                && box.screenRect.midY >= bottomMidY - lineHeight * 1.9
            let sameColumn = box.screenRect.minX >= (col.minX - colTolerance) && box.screenRect.maxX <= (col.maxX + colTolerance)
            if sameBand && sameColumn {
                let trimmed = box.sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !seen.contains(trimmed) {
                    seen.insert(trimmed)
                    lineMap.append((box.screenRect.midY, trimmed))
                }
            }
        }
        lineMap.sort { $0.midY > $1.midY }
        let rawJoined = lineMap.map(\.text).joined(separator: " ")
        let joined = rawJoined.replacingOccurrences(
            of: "([A-Za-z])[\\-\u{2010}\u{2011}\u{00AD}]\\s+([A-Za-z])",
            with: "$1-$2",
            options: .regularExpression
        )
        return joined.isEmpty ? target.sentence.trimmingCharacters(in: .whitespacesAndNewlines) : joined
    }

    /// Room the marker leaves around the words, in screen points
    private static let markerPadding = CGSize(width: 3, height: 2)

    /// Cuts a wide (~1080x560 pt) original around the picked words, unmarked, so the card can be re-cropped or zoomed
    /// out later; picks a tight crop of it around the paragraph or phrase; and records where the words are so the
    /// marker is drawn when the card image is rendered. No full-size drawing or PNG work on selection.
    private func screenshotPiece(
        from fullImage: CGImage,
        imageFrame: CGRect,
        targetBoxes: [RecognizedWordBox],
        allWords: [RecognizedWordBox],
        highlightRects: [CGRect]
    ) -> ScreenshotCompositor.Piece? {
        guard let first = targetBoxes.first else { return nil }
        var unionTarget = first.screenRect
        for b in targetBoxes {
            unionTarget = unionTarget.union(b.screenRect)
            if let sec = b.secondaryRect { unionTarget = unionTarget.union(sec) }
        }

        // 1. Tight smart crop rect around the paragraph / phrase
        var tightRect = computeSmartCropRect(around: first, in: allWords, boundsFrame: imageFrame)
        if targetBoxes.count > 1 {
            let expandedTarget = unionTarget.insetBy(dx: -26, dy: -22)
            tightRect = tightRect.union(expandedTarget).intersection(imageFrame)
        }

        // 2. Wide canvas centered on tightRect for later zoom-out / re-cropping
        let wideW = min(max(tightRect.width + 360, 1080), imageFrame.width)
        let wideH = min(max(tightRect.height + 280, 560), imageFrame.height)
        let wideX = max(imageFrame.minX, min(imageFrame.maxX - wideW, tightRect.midX - wideW / 2.0))
        let wideY = max(imageFrame.minY, min(imageFrame.maxY - wideH, tightRect.midY - wideH / 2.0))
        let wideRect = CGRect(x: wideX, y: wideY, width: wideW, height: wideH)

        // Ensure tightRect stays inside wideRect
        let clampedTight = tightRect.intersection(wideRect)
        guard !clampedTight.isNull, clampedTight.width > 8, clampedTight.height > 8,
              let wideImage = cropImage(fullImage, screenFrame: imageFrame, to: wideRect) else {
            return nil
        }

        let crop = Self.normalize(clampedTight, in: wideRect)
        let cropRect = NormalizedCropRect(
            left: max(0.0, min(0.95, crop.left)),
            right: max(0.05, min(1.0, crop.right)),
            top: max(0.0, min(0.95, crop.top)),
            bottom: max(0.05, min(1.0, crop.bottom))
        )
        let pad = Self.markerPadding
        let highlights = highlightRects.map { Self.normalize($0.insetBy(dx: -pad.width, dy: -pad.height), in: wideRect) }

        return ScreenshotCompositor.Piece(image: wideImage, cropRect: cropRect, highlights: highlights)
    }

    /// `rect` (AppKit screen points) as a fraction of `container`, measured from its top-left corner like images are.
    private static func normalize(_ rect: CGRect, in container: CGRect) -> NormalizedCropRect {
        NormalizedCropRect(
            left: Double((rect.minX - container.minX) / max(container.width, 1)),
            right: Double((rect.maxX - container.minX) / max(container.width, 1)),
            top: Double((container.maxY - rect.maxY) / max(container.height, 1)),
            bottom: Double((container.maxY - rect.minY) / max(container.height, 1))
        )
    }

    /// Builds a CapturedContext from one or more words picked on the screen overlay (a click or a brush stroke).
    func captureSelectionFromOverlay(
        selectedBoxes: [RecognizedWordBox],
        allWords: [RecognizedWordBox],
        fullImage: CGImage,
        screenFrame: CGRect,
        sourceApp: String,
        includeScreenshot: Bool
    ) -> CapturedContext? {
        guard !selectedBoxes.isEmpty else { return nil }

        let ordered = Self.readingOrder(selectedBoxes)
        let runs = Self.runs(of: ordered, in: allWords)
        let phrase = Self.phraseText(runs: runs)
        guard !phrase.isEmpty else { return nil }
        // One highlight per run of adjacent words (plus the other half of a word split across lines)
        var highlights: [CGRect] = []
        var unionRect = ordered[0].screenRect
        for run in runs {
            let runRect = run.map(\.screenRect).reduce(run[0].screenRect) { $0.union($1) }
            highlights.append(runRect)
            unionRect = unionRect.union(runRect)
            for sec in run.compactMap(\.secondaryRect) {
                highlights.append(sec)
                unionRect = unionRect.union(sec)
            }
        }

        let fullContext = buildSurroundingContext(spanning: ordered, in: allWords)
        let anchorPoint = NSPoint(x: unionRect.midX, y: unionRect.midY)
        let picture = includeScreenshot
            ? screenshotPiece(
                from: fullImage,
                imageFrame: screenFrame,
                targetBoxes: ordered,
                allWords: allWords,
                highlightRects: highlights
            )
            : nil

        return CapturedContext(
            word: phrase,
            contextSentence: fullContext,
            sourceApp: sourceApp,
            pictures: picture.map { [$0] } ?? [],
            cursorLocation: anchorPoint,
            usedOCR: true,
            screenOCRWords: allWords,
            fullScreenImage: nil,
            screenFrame: screenFrame
        )
    }

    /// Reading order for words from one OCR pass: lines are numbered top-to-bottom, then left-to-right within a line.
    static func readingOrder(_ boxes: [RecognizedWordBox]) -> [RecognizedWordBox] {
        boxes.sorted { a, b in
            a.lineID != b.lineID ? a.lineID < b.lineID : a.rangeInLine.location < b.rangeInLine.location
        }
    }

    /// Splits picked words (in reading order) into runs of words that are next to each other on the same line.
    static func runs(of ordered: [RecognizedWordBox], in allWords: [RecognizedWordBox]) -> [[RecognizedWordBox]] {
        var position: [UUID: Int] = [:]
        for (index, box) in readingOrder(allWords).enumerated() {
            position[box.id] = index
        }
        func isNext(_ box: RecognizedWordBox, after previous: RecognizedWordBox) -> Bool {
            guard box.lineID == previous.lineID else { return false }
            guard let a = position[previous.id], let b = position[box.id] else { return true }
            return b == a + 1
        }

        var runs: [[RecognizedWordBox]] = []
        for box in ordered {
            if let last = runs.last?.last, isNext(box, after: last) {
                runs[runs.count - 1].append(box)
            } else {
                runs.append([box])
            }
        }
        return runs
    }

    static func phraseText(for ordered: [RecognizedWordBox], in allWords: [RecognizedWordBox]) -> String {
        phraseText(runs: runs(of: ordered, in: allWords))
    }

    /// Punctuation that belongs to the word right before / after it, kept with a run of picked words.
    private static let closingPunctuation = CharacterSet(charactersIn: ",.;:!?…)]}\"'”’»」』）。，！？")
    private static let openingPunctuation = CharacterSet(charactersIn: "([{\"'“‘«「『（¿¡")
    private static let danglingPunctuation = CharacterSet(charactersIn: ",;:，").union(.whitespacesAndNewlines)

    /// The text to look up for a picked phrase. A trailing comma/semicolon/colon reads as a cut-off clause, so it is
    /// dropped here — not in `phraseText`, where it still matters when clips from several frames are joined.
    static func lookupText(_ phrase: String) -> String {
        phrase.trimmingCharacters(in: danglingPunctuation)
    }

    /// Rebuilds the picked text from the OCR line strings. Each run of adjacent words is copied from its line with the
    /// punctuation inside and around it ("Well, it's fine." rather than "Well it's fine"), and runs — other lines,
    /// separate strokes — are joined in reading order, so a sentence brushed in pieces keeps its commas. Words
    /// hyphen-stitched across a line break are written once, as their stitched form, even when only one half was picked.
    static func phraseText(runs: [[RecognizedWordBox]]) -> String {
        if runs.count == 1, runs[0].count == 1 { return runs[0][0].word }

        func character(_ line: NSString, at index: Int) -> CharacterSet? {
            guard index >= 0, index < line.length else { return nil }
            return CharacterSet(charactersIn: line.substring(with: NSRange(location: index, length: 1)))
        }

        var segments: [String] = []
        var stitchedWordWritten: String?
        for group in runs {
            guard let first = group.first, let last = group.last else { continue }
            let line = first.sentence as NSString
            var start = first.rangeInLine.location
            var end = NSMaxRange(last.rangeInLine)
            var head = ""
            var tail = ""

            if first.secondaryRect != nil {
                start = NSMaxRange(first.rangeInLine)
                if stitchedWordWritten != first.word { head = first.word }
            } else {
                while let c = character(line, at: start - 1), c.isSubset(of: openingPunctuation) { start -= 1 }
            }
            if last.secondaryRect != nil, last.id != first.id {
                end = last.rangeInLine.location
                tail = last.word
            } else if last.secondaryRect == nil {
                while let c = character(line, at: end), c.isSubset(of: closingPunctuation) { end += 1 }
            }
            stitchedWordWritten = last.secondaryRect != nil ? last.word : nil

            var middle = ""
            end = min(end, line.length)
            if start < end {
                middle = line.substring(with: NSRange(location: start, length: end - start))
            }
            let segment = [head, middle, tail]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !segment.isEmpty { segments.append(segment) }
        }
        return segments
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func captureContextScreenshot(around cursor: NSPoint, on snap: ScreenSnapshot) async -> ScreenshotCompositor.Piece? {
        let screenFrame = snap.screenFrame
        let cropW = min(960, screenFrame.width)
        let cropH = min(480, screenFrame.height)
        let rect = CGRect(
            x: max(screenFrame.minX, min(screenFrame.maxX - cropW, cursor.x - cropW / 2.0)),
            y: max(screenFrame.minY, min(screenFrame.maxY - cropH, cursor.y - cropH / 2.0)),
            width: cropW,
            height: cropH
        )
        guard let img = await captureRegionImage(cocoaRect: rect, on: snap) else { return nil }
        return ScreenshotCompositor.Piece(image: img, cropRect: .full)
    }

    // MARK: - Screen Capture

    /// Captures `cocoaRect` (AppKit screen coordinates) at full Retina resolution.
    /// macOS 14+: ScreenCaptureKit, straight from memory. Otherwise, or if that fails: the `screencapture` tool,
    /// which costs a process launch plus a JPEG round trip (~120–170 ms) and blurs small text.
    private func captureRegionImage(cocoaRect: CGRect, on snap: ScreenSnapshot) async -> CGImage? {
        if #available(macOS 14.0, *), let displayID = snap.displayID,
           let image = await captureWithScreenCaptureKit(
               cocoaRect: cocoaRect,
               screenFrame: snap.screenFrame,
               displayID: displayID,
               scale: snap.backingScale
           ) {
            return image
        }
        return captureWithScreencaptureTool(cocoaRect: cocoaRect, primaryHeight: snap.primaryScreenHeight)
    }

    @available(macOS 14.0, *)
    private func captureWithScreenCaptureKit(
        cocoaRect: CGRect,
        screenFrame: CGRect,
        displayID: CGDirectDisplayID,
        scale: CGFloat
    ) async -> CGImage? {
        guard let (display, ownApp) = await shareableDisplay(for: displayID) else { return nil }

        let config = SCStreamConfiguration()
        // sourceRect is in the display's own points, measured from its top-left corner
        config.sourceRect = CGRect(
            x: cocoaRect.minX - screenFrame.minX,
            y: screenFrame.maxY - cocoaRect.maxY,
            width: cocoaRect.width,
            height: cocoaRect.height
        )
        config.width = max(16, Int((cocoaRect.width * scale).rounded()))
        config.height = max(16, Int((cocoaRect.height * scale).rounded()))
        config.showsCursor = false

        // Leave Muninn's own windows (a popup that is just closing, the overlay) out of the picture
        let filter = ownApp.map { SCContentFilter(display: display, excludingApplications: [$0], exceptingWindows: []) }
            ?? SCContentFilter(display: display, excludingWindows: [])

        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            // The cached display may be stale (sleep, resolution change); look it up again next time.
            clearDisplayCache()
            NSLog("Muninn: ScreenCaptureKit capture failed: %@", error.localizedDescription)
            return nil
        }
    }

    /// Looking up shareable content takes tens of milliseconds, so it is cached until the screen setup changes.
    /// Also returns Muninn's own entry so its windows can be excluded from captures. That entry is looked up among all
    /// apps, not just those with windows on screen: Muninn often has nothing showing when this runs, and missing it
    /// once meant its look-up mode overlay could end up in later screenshots. A result without it is not cached.
    private func shareableDisplay(for displayID: CGDirectDisplayID) async -> (SCDisplay, SCRunningApplication?)? {
        if let cached = cachedDisplay(for: displayID) {
            return cached
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return nil
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApp = content.applications.first { $0.processID == ownPID }
        if ownApp != nil {
            cacheDisplays(content.displays, ownApp: ownApp)
        } else {
            NSLog("Muninn: own app not listed by ScreenCaptureKit; its windows can't be excluded from this capture")
        }
        return content.displays.first { $0.displayID == displayID }.map { ($0, ownApp) }
    }

    private func cachedDisplay(for displayID: CGDirectDisplayID) -> (SCDisplay, SCRunningApplication?)? {
        displayCacheLock.withLock { cachedDisplays[displayID].map { ($0, cachedOwnApp) } }
    }

    private func cacheDisplays(_ displays: [SCDisplay], ownApp: SCRunningApplication?) {
        displayCacheLock.withLock {
            for display in displays { cachedDisplays[display.displayID] = display }
            cachedOwnApp = ownApp
        }
    }

    private func clearDisplayCache() {
        displayCacheLock.withLock {
            cachedDisplays.removeAll()
            cachedOwnApp = nil
        }
    }

    private func captureWithScreencaptureTool(cocoaRect: CGRect, primaryHeight: CGFloat) -> CGImage? {
        let cgX = Int(cocoaRect.minX.rounded())
        let cgY = Int((primaryHeight - cocoaRect.maxY).rounded())
        let cgW = max(16, Int(cocoaRect.width.rounded()))
        let cgH = max(16, Int(cocoaRect.height.rounded()))

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("muninn_cap_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-t", "jpg", "-R", "\(cgX),\(cgY),\(cgW),\(cgH)", tempURL.path]

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let data = try? Data(contentsOf: tempURL),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            return cgImage
        } catch {
            return nil
        }
    }

    private func downscaleForFastOCR(_ image: CGImage, maxDimension: CGFloat) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let longest = max(w, h)
        guard longest > maxDimension else { return image }

        let scale = maxDimension / longest
        let newW = Int((w * scale).rounded())
        let newH = Int((h * scale).rounded())

        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }

    // MARK: - Vision OCR

    struct LineToken {
        var word: String
        let rawToken: String
        let range: NSRange
        let rect: CGRect
        var secondaryRect: CGRect?
    }

    struct OCRLine {
        let fullLine: String
        let lineRect: CGRect
        var tokens: [LineToken]
    }

    /// Keep a line's text and token ranges from the same pass. Replacing only missing word boxes would leave
    /// the context truncated and make phraseText copy ranges from the wrong sentence.
    static func mergingOCRLines(_ original: [OCRLine], recovering recovered: [OCRLine]) -> [OCRLine] {
        var lines = original
        for candidate in recovered {
            let overlapping = lines.indices.filter { index in
                let rect = lines[index].lineRect
                let intersection = rect.intersection(candidate.lineRect)
                return !intersection.isNull
                    && intersection.height >= min(rect.height, candidate.lineRect.height) * 0.5
                    && intersection.width > 0
            }
            guard !overlapping.isEmpty else {
                // Vision can split a row differently between passes. Join nearby, disjoint fragments into one
                // coherent sentence, rather than letting tiny baseline differences reverse their reading order.
                let adjoining = lines.indices.filter { index in
                    let rect = lines[index].lineRect
                    let gap = max(rect.minX - candidate.lineRect.maxX, candidate.lineRect.minX - rect.maxX)
                    return abs(rect.midY - candidate.lineRect.midY) <= min(rect.height, candidate.lineRect.height) * 0.4
                        && gap >= 0 && gap <= max(rect.height, candidate.lineRect.height) * 1.5
                }
                let fragments = (adjoining.map { lines[$0] } + [candidate]).sorted { $0.lineRect.minX < $1.lineRect.minX }
                for index in adjoining.reversed() { lines.remove(at: index) }
                lines.append(joiningOCRLineFragments(fragments))
                continue
            }

            // Prefer the original on ties or disagreements. A replacement must cover every overlapping line,
            // retain its words in order at the same positions, and actually recover additional words.
            let ordered = overlapping.sorted { lines[$0].lineRect.minX < lines[$1].lineRect.minX }
            let existingTokens = ordered.flatMap { lines[$0].tokens }
            var unmatchedTokens = existingTokens[...]
            for token in candidate.tokens {
                guard let original = unmatchedTokens.first, original.word.lowercased() == token.word.lowercased() else { continue }
                let intersection = original.rect.intersection(token.rect)
                let smallerArea = min(original.rect.width * original.rect.height, token.rect.width * token.rect.height)
                if !intersection.isNull, smallerArea > 0, intersection.width * intersection.height >= smallerArea * 0.3 {
                    unmatchedTokens = unmatchedTokens.dropFirst()
                }
            }
            let firstRect = lines[ordered[0]].lineRect
            guard !existingTokens.isEmpty, candidate.tokens.count > existingTokens.count,
                  ordered.allSatisfy({ index in
                      let rect = lines[index].lineRect
                      let verticalOverlap = min(rect.maxY, firstRect.maxY) - max(rect.minY, firstRect.minY)
                      return verticalOverlap >= min(rect.height, firstRect.height) * 0.5
                  }),
                  ordered.allSatisfy({ index in
                      let rect = lines[index].lineRect
                      let intersection = rect.intersection(candidate.lineRect)
                      return intersection.width * intersection.height >= rect.width * rect.height * 0.8
                  }), unmatchedTokens.isEmpty else { continue }

            for index in overlapping.reversed() { lines.remove(at: index) }
            lines.append(candidate)
        }
        return lines
    }

    private static func joiningOCRLineFragments(_ fragments: [OCRLine]) -> OCRLine {
        var text = ""
        var tokens: [LineToken] = []
        var rect = CGRect.null
        for fragment in fragments {
            if !text.isEmpty { text += " " }
            let offset = (text as NSString).length
            tokens += fragment.tokens.map { token in
                LineToken(
                    word: token.word, rawToken: token.rawToken,
                    range: NSRange(location: offset + token.range.location, length: token.range.length),
                    rect: token.rect, secondaryRect: token.secondaryRect
                )
            }
            text += fragment.fullLine
            rect = rect.union(fragment.lineRect)
        }
        return OCRLine(fullLine: text, lineRect: rect, tokens: tokens)
    }

    private static let tokenSeparators = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "()[]{}<>.,;:!?\"`/\\|=+*&^%$#@~，。！？、；：（）「」『』“”《》")
    )
    private static let trailingHyphens = CharacterSet(charactersIn: "-\u{2010}\u{2011}\u{2012}\u{2013}\u{00AD}")

    /// Preserve indices in the original Vision string for bounding boxes and punctuation reconstruction.
    static func tokenRanges(in text: String, language: String) -> [Range<String.Index>] {
        if language.hasPrefix("zh") || language.hasPrefix("ja") || language.hasPrefix("th") {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.setLanguage(NLLanguage(rawValue: language))
            tokenizer.string = text
            let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
            if !ranges.isEmpty { return ranges }
        }
        return text.split { $0.unicodeScalars.allSatisfy(tokenSeparators.contains) }.map { $0.startIndex..<$0.endIndex }
    }

    private static func ocrLines(from observations: [VNRecognizedTextObservation], regionFrame: CGRect, language: String) -> [OCRLine] {
        var lines: [OCRLine] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            func screenRect(_ box: CGRect) -> CGRect {
                CGRect(
                    x: regionFrame.minX + box.minX * regionFrame.width,
                    y: regionFrame.minY + box.minY * regionFrame.height,
                    width: box.width * regionFrame.width,
                    height: box.height * regionFrame.height
                )
            }
            var tokens: [LineToken] = []
            for range in tokenRanges(in: text, language: language) {
                let rawToken = String(text[range])
                let cleaned = normalizeOCRToken(rawToken)
                guard isUsableOCRWord(cleaned, language: language),
                      let box = try? candidate.boundingBox(for: range)?.boundingBox else { continue }
                tokens.append(LineToken(
                    word: cleaned,
                    rawToken: rawToken,
                    range: NSRange(range, in: text),
                    rect: screenRect(box),
                    secondaryRect: nil
                ))
            }
            if !tokens.isEmpty {
                lines.append(OCRLine(fullLine: text, lineRect: screenRect(observation.boundingBox), tokens: tokens))
            }
        }
        return lines
    }

    /// Skip inversion only on a regular, densely filled reading page. Empty/sparse screens, gaps
    /// between paragraphs, unusually large lines and a miss under the pointer all keep recovery.
    static func needsInversion(_ lines: [OCRLine], frame: CGRect, cursor: CGPoint?) -> Bool {
        guard lines.count >= 4, lines.reduce(0, { $0 + $1.tokens.count }) >= 24 else { return true }
        if let cursor, !lines.contains(where: { line in
            line.tokens.contains { $0.rect.insetBy(dx: -2, dy: -2).contains(cursor) }
        }) { return true }

        let rows = lines.map(\.lineRect).sorted { $0.midY < $1.midY }
        let median = rows.map(\.height).sorted()[rows.count / 2]
        let gap = max(48, median * 4)
        // Allow ordinary top/bottom page margins, but not large swaths of unaccounted-for screen.
        let margin = max(gap, frame.height * 0.15)
        var lastY = rows[0].midY
        if lastY - frame.minY > margin { return true }
        for row in rows {
            if row.height > median * 1.6 || row.midY - lastY > gap { return true }
            lastY = row.midY
        }
        return frame.maxY - lastY > margin
    }

    private func invertedLines(in image: CGImage, frame: CGRect, minimumTextHeight: Float, model: OCRModel,
                               isolateWhite: Bool = false) -> [OCRLine] {
        var input = CIImage(cgImage: image)
        if isolateWhite {
            // A heavy black outline cuts into white glyphs on both sides. Isolate the bright
            // interiors, then grow them by ~1.5 screen points before reading black on white.
            let radius = min(3, max(1, (1.5 * CGFloat(image.width) / frame.width).rounded()))
            let extent = input.extent
            input = input.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.78])
                .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": radius])
                .cropped(to: extent)
        }
        guard let inverted = imageContext.createCGImage(input.applyingFilter("CIColorInvert"), from: input.extent) else {
            return []
        }
        let request = model.fast.request(language: model.language, minimumTextHeight: minimumTextHeight)
        do {
            try VNImageRequestHandler(cgImage: inverted, options: [:]).perform([request])
            return Self.ocrLines(from: request.results ?? [], regionFrame: frame, language: model.language.rawValue)
        } catch {
            return [] // Recovery is best effort. Keep everything the first pass could read.
        }
    }

    /// Fast Vision sometimes reads outlined letters as a series of vertical strokes, on both
    /// polarities. A threshold would erase ordinary thin text, so never use it on a normal page.
    static func hasBrokenStrokes(_ line: OCRLine) -> Bool {
        line.fullLine.range(of: #"[iIl1|]{4,}"#, options: .regularExpression) != nil
    }

    static func repairingOutlines(_ lines: [OCRLine], with candidates: [OCRLine]) -> [OCRLine] {
        var result = lines
        for candidate in candidates where candidate.tokens.count >= 3 && !hasBrokenStrokes(candidate) {
            let rect = candidate.lineRect
            let covered = result.indices.filter { result[$0].lineRect.intersects(rect) }
            guard covered.contains(where: { hasBrokenStrokes(result[$0]) }),
                  covered.allSatisfy({ index in
                      let old = result[index].lineRect
                      let overlap = old.intersection(rect)
                      return overlap.width >= old.width * 0.8 && overlap.height >= min(old.height, rect.height) * 0.5
                          && abs(old.midY - rect.midY) < rect.height * 0.5
                  }) else { continue }
            for index in covered.reversed() { result.remove(at: index) }
            result.append(candidate)
        }
        return result
    }

    /// An unrecognized stretch of a brush stroke is stronger evidence than page density.
    /// Retry just those rows, at their original resolution, even on an otherwise dense page.
    func recoverBrushGap(in image: CGImage, frame: CGRect, gap: CGRect,
                         words: [RecognizedWordBox]) async -> [RecognizedWordBox]? {
        let band = Self.band(around: CGPoint(x: gap.midX, y: gap.midY), height: gap.height + 120, in: frame)
        guard let crop = cropImage(image, screenFrame: frame, to: band) else { return nil }
        let model = modelSnapshot
        let recovered = invertedLines(in: crop, frame: band, minimumTextHeight: 0.008, model: model)
            .filter { $0.lineRect.intersects(gap) }
        guard !recovered.isEmpty else { return nil }
        let extra = Self.wordBoxes(from: recovered, language: model.language.rawValue)
        // Give the current words precedence; the inverted pass may only fill gaps.
        let merged = Self.upgradingWords(extra, with: words)
        return merged.count > words.count ? merged : nil
    }

    private func recognizeWords(
        in image: CGImage,
        regionFrame: CGRect,
        fastMode: Bool,
        cursor: CGPoint? = nil,
        minimumTextHeight: Float? = nil
    ) async -> [RecognizedWordBox] {
        guard !Task.isCancelled else { return [] }
        let model = modelSnapshot
        let language = model.language.rawValue
        let textHeight = minimumTextHeight ?? (fastMode ? 0.008 : 0.012)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let cgImage = downscaleForFastOCR(image, maxDimension: Self.ocrMaxDimension) ?? image
                let profile = fastMode ? model.fast : model.active
                var request = profile.request(language: model.language, minimumTextHeight: textHeight)
                do {
                    try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
                } catch {
                    // An accurate model can fail outright ("E5RT ... Code: 13"). Reading the text with fast OCR beats
                    // treating the screen as empty, which sent ⌘D to the full-screen picker.
                    guard request.recognitionLevel == .accurate else {
                        continuation.resume(returning: [])
                        return
                    }
                    accurateOCRFailed(revision: profile.revision, error)
                    request = model.fast.request(language: model.language, minimumTextHeight: textHeight)
                    do {
                        try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
                    } catch {
                        continuation.resume(returning: [])
                        return
                    }
                }

                var lines = Self.ocrLines(from: request.results ?? [], regionFrame: regionFrame, language: language)
                if request.recognitionLevel == .fast, Self.needsInversion(lines, frame: regionFrame, cursor: cursor) {
                    // Fast Vision can stop halfway through white outlined subtitles on a light background,
                    // even when the original request succeeded. Also recover after accurate-model failures.
                    let extra = invertedLines(in: cgImage, frame: regionFrame, minimumTextHeight: textHeight, model: model)
                    lines = Self.mergingOCRLines(lines, recovering: extra)
                    if lines.count <= 8, lines.contains(where: Self.hasBrokenStrokes) {
                        let isolated = invertedLines(in: cgImage, frame: regionFrame, minimumTextHeight: textHeight,
                                                     model: model, isolateWhite: true)
                        lines = Self.repairingOutlines(lines, with: isolated)
                    }
                }

                continuation.resume(returning: Self.wordBoxes(from: lines, language: language))
            }
        }
    }

    private static func wordBoxes(from observations: [OCRLine], language: String) -> [RecognizedWordBox] {
        var lines = observations.sorted { $0.lineRect.midY > $1.lineRect.midY }
        for i in lines.indices {
            let current = lines[i]
            guard let last = current.tokens.indices.last,
                  let scalar = current.tokens[last].rawToken.unicodeScalars.last,
                  trailingHyphens.contains(scalar) else { continue }

            // Find the closest line below in the same column, allowing for indentation.
            var next: Int?
            var bestGap = CGFloat.greatestFiniteMagnitude
            for j in (i + 1)..<lines.count {
                let rect = lines[j].lineRect
                let height = max(current.lineRect.height, rect.height, 12)
                let gap = current.lineRect.minY - rect.maxY
                if gap > height * 2.2 { break }
                guard gap >= -height * 0.4, gap < bestGap,
                      abs(rect.minX - current.lineRect.minX) <= max(height * 3.5, 65),
                      rect.maxX > current.lineRect.minX else { continue }
                bestGap = gap
                next = j
            }
            guard let j = next, let first = lines[j].tokens.first else { continue }
            let a = current.tokens[last].word.trimmingCharacters(in: trailingHyphens)
            let b = first.word.trimmingCharacters(in: trailingHyphens)
            guard a.count >= 2, b.count >= 2, b.first?.isLetter == true else { continue }
            let joined = resolveHyphenatedWord(firstPart: a, secondPart: b)
            lines[i].tokens[last].word = joined
            lines[i].tokens[last].secondaryRect = first.rect
            lines[j].tokens[0].word = joined
            lines[j].tokens[0].secondaryRect = current.tokens[last].rect
        }

        return lines.enumerated().flatMap { id, line in
            line.tokens.compactMap { token -> RecognizedWordBox? in
                let word = token.word.trimmingCharacters(in: trailingHyphens)
                guard isUsableOCRWord(word, language: language) else { return nil }
                return RecognizedWordBox(word: word, sentence: line.fullLine, screenRect: token.rect,
                                         secondaryRect: token.secondaryRect, lineID: id, rangeInLine: token.range)
            }
        }
    }

    private static func normalizeOCRToken(_ raw: String) -> String {
        let keepChars = CharacterSet(charactersIn: "-\u{2010}\u{2011}\u{00AD}'’")
        let punctuation = CharacterSet.punctuationCharacters.subtracting(keepChars)
        let cleaned = raw.trimmingCharacters(in: punctuation.union(.whitespacesAndNewlines))
        if cleaned.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) {
            return ""
        }
        return cleaned
    }

    /// The English noise filter would drop legitimate words like French "à" and Chinese "我".
    static func isUsableOCRWord(_ word: String, language: String) -> Bool {
        if word.count >= 2 { return true }
        guard let ch = word.first, ch.isLetter else { return false }
        return !language.hasPrefix("en") || ch == "a" || ch == "A" || ch == "I"
    }

    private static func resolveHyphenatedWord(firstPart: String, secondPart: String) -> String {
        let solid = firstPart + secondPart
        let hyphenated = "\(firstPart)-\(secondPart)"
        if DictionaryService.shared.hasOfflineDefinition(solid) {
            return solid
        }
        if DictionaryService.shared.hasOfflineDefinition(hyphenated) {
            return hyphenated
        }
        return hyphenated
    }

    // MARK: - Accessibility Selection Capture

    private func captureViaAccessibility() -> (selected: String, context: String)? {
        guard Self.hasAccessibilityPermission(prompt: false) else { return nil }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedObj,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
            return nil
        }
        let focusedElement = focusedObj as! AXUIElement

        var selectedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, &selectedObj) == .success,
              let selectedText = selectedObj as? String else {
            return nil
        }

        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var contextSentence = ""
        var valueObj: CFTypeRef?
        var rangeObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXValueAttribute as CFString, &valueObj) == .success,
           let fullText = valueObj as? String,
           AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextRangeAttribute as CFString, &rangeObj) == .success,
           let axVal = rangeObj,
           CFGetTypeID(axVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange) {
                contextSentence = Self.extractSentence(from: fullText, around: cfRange)
            }
        }

        return (trimmed, contextSentence)
    }

    /// Accessibility ranges and NSString use UTF-16. Don't index a Swift Character array with these offsets.
    static func extractSentence(from text: String, around range: CFRange) -> String {
        let nsText = text as NSString
        guard nsText.length > 0,
              range.location >= 0,
              range.length >= 0,
              range.location < nsText.length else { return "" }

        let safeLen = min(range.length, nsText.length - range.location)
        let searchStart = max(0, range.location - 200)
        let endAnchor = range.location + safeLen
        let searchEnd = min(nsText.length, endAnchor + 200)
        let delimiters = CharacterSet(charactersIn: ".!?\n\r。！？")
        let before = nsText.rangeOfCharacter(from: delimiters, options: .backwards,
                                            range: NSRange(location: searchStart, length: range.location - searchStart))
        let after = nsText.rangeOfCharacter(from: delimiters, options: [],
                                           range: NSRange(location: endAnchor, length: searchEnd - endAnchor))
        let start = before.location == NSNotFound ? searchStart : NSMaxRange(before)
        let end = after.location == NSNotFound ? searchEnd : NSMaxRange(after)
        let sentence = nsText.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        return nsText.substring(with: sentence).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Fast Polling Clipboard Fallback (~15-30ms, strictly on @MainActor for NSPasteboard safety)

    @MainActor
    private func captureViaSimulatedCopy() async -> String? {
        guard Self.hasAccessibilityPermission(prompt: false) else { return nil }

        let pasteboard = NSPasteboard.general
        let priorChangeCount = pasteboard.changeCount
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }

        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: true) // C
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)

        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 15_000_000)
            if pasteboard.changeCount != priorChangeCount {
                break
            }
        }

        var copied: String?
        if pasteboard.changeCount != priorChangeCount {
            copied = pasteboard.string(forType: .string)
            pasteboard.clearContents()
            let restoredItems: [NSPasteboardItem] = savedItems.map { dict in
                let item = NSPasteboardItem()
                for (type, data) in dict {
                    item.setData(data, forType: type)
                }
                return item
            }
            if !restoredItems.isEmpty {
                pasteboard.writeObjects(restoredItems)
            }
        }

        return copied
    }

    private func normalizeSelectedWord(_ raw: String) -> String {
        // Stitch line-break hyphenated selections such as "bar-\ncoded" -> "bar-coded"
        let dewrapped = raw.replacingOccurrences(
            of: "([A-Za-z])[\\-\u{2010}\u{2011}\u{00AD}]\\s*[\\r\\n]+\\s*([A-Za-z])",
            with: "$1-$2",
            options: .regularExpression
        )
        let trimmed = dewrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let punctuation = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-'’"))
        let cleaned = trimmed
            .trimmingCharacters(in: punctuation.union(.whitespacesAndNewlines))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-\u{2010}\u{2011}\u{00AD}"))
        // Support single words, idioms/phrases ("bite the bullet"), and whole sentences (up to 240 chars)
        let collapsed = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if collapsed.count > 240 {
            return String(collapsed.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return collapsed
    }
}