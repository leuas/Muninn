import AppKit
import SwiftUI

/// State for the full-screen word overlay. It is shown in two ways:
/// - `.scan`: from Scan Screen (or a lookup with no word under the cursor). Click a word to look it up, or
///   drag across words with the mouse and let go to translate & save them.
/// - `.brushShortcut`: from the brush shortcut (default ⌃⌥D). While its modifiers are held the overlay stays up;
///   holding its key puts the pen down and the brush follows the pointer, letting go lifts it. Strokes made in
///   different places are combined, and releasing the modifiers adds what was brushed as a clip of the look-up
///   session (see `BrushSession`).
///
/// Fast OCR fills in word boxes right away. Accurate OCR improves spelling and punctuation, but can
/// miss parts of the screen that were already readable (and may already have been brushed).
@MainActor
final class ScreenOCROverlayViewModel: ObservableObject {
    enum Mode {
        case scan
        case brushShortcut
    }

    static let brushWidth: CGFloat = 18
    /// Spacing between interpolated stroke samples, so fast strokes can't skip short words like "a" or "of".
    private static let sampleSpacing: CGFloat = 3

    let mode: Mode
    let image: CGImage
    let backgroundImage: NSImage
    let screenFrame: CGRect
    let sourceApp: String

    @Published private(set) var words: [RecognizedWordBox]
    @Published private(set) var isReadingText = false
    @Published private(set) var strokes: [[CGPoint]] = []
    @Published private(set) var brushedWordIDs: Set<UUID> = []
    @Published private(set) var pointer: CGPoint?
    @Published private(set) var hoveredWordID: UUID?
    /// `.brushShortcut`: whether the pen key is held, so moving the pointer paints.
    @Published private(set) var isPenDown = false
    /// Set while the final text is being read, so the HUD can say so.
    @Published var isCommitting = false

    private var isStroking = false
    private var recognitionTask: Task<Void, Never>?

    init(mode: Mode, image: CGImage, screenFrame: CGRect, sourceApp: String, words: [RecognizedWordBox] = []) {
        self.mode = mode
        self.image = image
        self.backgroundImage = NSImage(cgImage: image, size: screenFrame.size)
        self.screenFrame = screenFrame
        self.sourceApp = sourceApp
        self.words = words
    }

    // MARK: OCR

    func startRecognition() {
        guard recognitionTask == nil else { return }
        let image = self.image
        let frame = screenFrame
        // The screen picker already ran Fast, even when that pass returned no boxes.
        let needsFastPass = mode == .brushShortcut && words.isEmpty
        isReadingText = true

        recognitionTask = Task { [weak self] in
            if needsFastPass {
                let fast = await TextCaptureService.shared.recognizeScreenWords(in: image, screenFrame: frame, accurate: false)
                guard !Task.isCancelled else { return }
                if !fast.isEmpty { self?.replaceWords(fast) }
            }
            // Without accurate OCR (broken on this system) a second pass would only repeat the fast one
            guard TextCaptureService.shared.isAccurateOCRAvailable else {
                self?.isReadingText = false
                return
            }
            let accurate = await TextCaptureService.shared.recognizeScreenWords(in: image, screenFrame: frame, accurate: true)
            guard let self, !Task.isCancelled else { return }
            self.isReadingText = false
            self.applyAccurateWords(accurate)
        }
    }

    func cancelRecognition() {
        recognitionTask?.cancel()
    }

    /// Waits for the accurate OCR pass, then returns the picked words: the word at `clickPoint`, or
    /// every brushed word when there is no click.
    func finalSelection(clickAt clickPoint: CGPoint?) async -> [RecognizedWordBox] {
        let clickedBeforeUpgrade = clickPoint.flatMap { word(at: $0) }
        await recognitionTask?.value
        if let clickPoint {
            let hit = word(at: clickPoint) ?? clickedBeforeUpgrade.flatMap(replacement) ?? clickedBeforeUpgrade
            return hit.map { [$0] } ?? []
        }
        if recognitionTask?.isCancelled == false, let gap = brushGap(),
           let filled = await TextCaptureService.shared.recoverBrushGap(in: image, frame: screenFrame, gap: gap, words: words),
           recognitionTask?.isCancelled == false {
            replaySelection(on: filled)
        }
        return brushedWords
    }

    /// Normal spaces between words don't need another pass. A whole missed stroke or a longer
    /// contiguous gap does, for example when only the end of an outlined subtitle disappeared.
    func brushGap() -> CGRect? {
        let covered = brushedWords.map(brushHitRect)
        var missing = CGRect.null
        for stroke in strokes {
            var run = CGRect.null
            var touched = false
            for point in stroke {
                if covered.contains(where: { $0.contains(point) }) {
                    touched = true
                    run = .null
                } else {
                    run = run.union(CGRect(origin: point, size: CGSize(width: 1, height: 1)))
                    if max(run.width, run.height) >= Self.brushWidth { missing = missing.union(run) }
                }
            }
            if !touched { missing = missing.union(run) }
        }
        guard !missing.isNull else { return nil }
        return CGRect(x: screenFrame.minX + missing.minX, y: screenFrame.maxY - missing.maxY,
                      width: missing.width, height: missing.height).insetBy(dx: -3, dy: -4)
    }

    func applyAccurateWords(_ accurate: [RecognizedWordBox]) {
        guard !accurate.isEmpty else { return }
        replaySelection(on: TextCaptureService.upgradingWords(words, with: accurate))
    }

    private func replaySelection(on upgraded: [RecognizedWordBox]) {
        let picked = brushedWords
        replaceWords(upgraded)

        // Replaying the strokes picks up newly recognized words. Only fall back to the old center
        // for a miss: if one word split into two, keep just the half the stroke actually touched.
        let replayed = brushedWords
        var ids = brushedWordIDs
        for box in picked where !replayed.contains(where: { $0.screenRect.intersects(box.screenRect) }) {
            if let match = replacement(for: box) { ids.insert(match.id) }
        }
        if ids != brushedWordIDs { brushedWordIDs = ids }
    }

    private func replacement(for box: RecognizedWordBox) -> RecognizedWordBox? {
        let center = CGPoint(x: box.screenRect.midX, y: box.screenRect.midY)
        return TextCaptureService.hitTest(center, in: words, maxDistance: 0)
    }

    private func replaceWords(_ newWords: [RecognizedWordBox]) {
        words = newWords
        hoveredWordID = pointer.flatMap { word(at: $0)?.id }
        brushedWordIDs = []
        markBrushedWords(touchedBy: strokes.flatMap { $0 })
    }

    // MARK: Geometry (local overlay coordinates, top-left origin)

    func localRect(for box: RecognizedWordBox) -> CGRect {
        CGRect(
            x: box.screenRect.minX - screenFrame.minX,
            y: screenFrame.maxY - box.screenRect.maxY,
            width: box.screenRect.width,
            height: box.screenRect.height
        )
    }

    func word(at point: CGPoint) -> RecognizedWordBox? {
        let screenPoint = CGPoint(x: screenFrame.minX + point.x, y: screenFrame.maxY - point.y)
        return TextCaptureService.hitTest(screenPoint, in: words)
    }

    /// A brush sample picks a word when it lands on the word itself; the vertical slack is kept small so
    /// brushing along one line doesn't pull in the lines above and below.
    private func brushHitRect(for box: RecognizedWordBox) -> CGRect {
        let rect = localRect(for: box)
        return rect.insetBy(dx: -2, dy: -min(4, rect.height * 0.25))
    }

    // MARK: Brush

    var hasStrokes: Bool { !strokes.isEmpty }

    /// The brush tip follows the pointer while brushing with the shortcut; in the word picker (`.scan`) it only
    /// appears while dragging across words, so the picker doesn't look like brush mode.
    var showsBrushTip: Bool {
        mode == .brushShortcut || isStroking
    }

    /// Word boxes are outlined only in the word picker (`.scan`), where you click or drag onto them. With the
    /// brush shortcut the ink and the HUD's live "Brushing: …" preview show what was picked, so the screen
    /// stays free of boxes.
    var showsWordBoxes: Bool {
        mode == .scan
    }

    var brushedWords: [RecognizedWordBox] {
        words.filter { brushedWordIDs.contains($0.id) }
    }

    func continueStroke(to point: CGPoint) {
        var newSamples: [CGPoint]
        if isStroking, let last = strokes.last?.last {
            let distance = hypot(point.x - last.x, point.y - last.y)
            guard distance >= 1 else { return }
            let steps = Int((distance / Self.sampleSpacing).rounded(.up))
            newSamples = (1...steps).map { step in
                let t = CGFloat(step) / CGFloat(steps)
                return CGPoint(x: last.x + (point.x - last.x) * t, y: last.y + (point.y - last.y) * t)
            }
            strokes[strokes.count - 1].append(contentsOf: newSamples)
        } else {
            isStroking = true
            newSamples = [point]
            strokes.append(newSamples)
        }
        markBrushedWords(touchedBy: newSamples)
    }

    func endStroke() {
        isStroking = false
    }

    func clearStrokes() {
        strokes = []
        brushedWordIDs = []
    }

    /// `.brushShortcut`: putting the pen down starts a new stroke at the pointer; lifting it ends the stroke.
    func setPen(down: Bool) {
        guard down != isPenDown else { return }
        isPenDown = down
        if down {
            if let pointer { continueStroke(to: pointer) }
        } else {
            endStroke()
        }
    }

    /// `.brushShortcut`: follows the pointer (AppKit screen coordinates) and paints while the pen is down.
    func trackPointer(atScreenPoint screenPoint: NSPoint) {
        let local = CGPoint(x: screenPoint.x - screenFrame.minX, y: screenFrame.maxY - screenPoint.y)
        guard local != pointer else { return }
        pointerMoved(to: local)
        if isPenDown {
            continueStroke(to: local)
        }
    }

    private func markBrushedWords(touchedBy samples: [CGPoint]) {
        guard !samples.isEmpty else { return }
        var ids = brushedWordIDs
        for box in words where !ids.contains(box.id) {
            let hitRect = brushHitRect(for: box)
            if samples.contains(where: { hitRect.contains($0) }) {
                ids.insert(box.id)
            }
        }
        if ids != brushedWordIDs {
            brushedWordIDs = ids
        }
    }

    // MARK: Pointer & HUD

    func pointerMoved(to point: CGPoint?) {
        pointer = point
        let id = point.flatMap { word(at: $0)?.id }
        if id != hoveredWordID {
            hoveredWordID = id
        }
    }

    var hudText: String {
        if isCommitting {
            return "Reading the brushed text…"
        }
        if words.isEmpty {
            return isReadingText ? "Reading screen text…" : "No text found on this screen"
        }
        let brushed = brushedWords
        let preview = brushed.isEmpty
            ? ""
            : TextCaptureService.phraseText(for: TextCaptureService.readingOrder(brushed), in: words)

        switch mode {
        case .brushShortcut:
            let shortcut = SettingsStore.shared.brushHotkey
            let modeKeys = shortcut.modifierSymbols, pen = shortcut.keySymbol
            if isPenDown {
                return preview.isEmpty
                    ? "Brushing — move over words; let go of \(pen) to pause"
                    : "Brushing: \(preview)"
            }
            if preview.isEmpty {
                return "Hold \(pen) and move over words to brush — release \(modeKeys) when done"
            }
            return "Release \(modeKeys) to add this to the card, or hold \(pen) to add more: \(preview)"
        case .scan:
            if !preview.isEmpty {
                return "Release to translate & save: \(preview)"
            }
            if let id = hoveredWordID, let hovered = words.first(where: { $0.id == id }) {
                return "Click to look up “\(hovered.word)”, or drag across words to translate & save"
            }
            return "Click a word, or drag across a phrase or sentence to translate & save"
        }
    }
}

struct ScreenOCROverlayView: View {
    @ObservedObject var vm: ScreenOCROverlayViewModel
    /// A click (no drag) in `.scan` mode, in local overlay coordinates.
    var onClick: (CGPoint) -> Void
    /// A finished mouse stroke in `.scan` mode. (`.brushShortcut` commits when its modifiers are released.)
    var onCommitBrush: () -> Void
    var onCancel: () -> Void

    private static let inkColor = Color(red: 1.0, green: 0.84, blue: 0.1)

    var body: some View {
        ZStack(alignment: .top) {
            Image(nsImage: vm.backgroundImage)
                .resizable()
                .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)

            // One Canvas draws the scrim, the word boxes (word picker only), the ink and the brush tip, instead of one view per word.
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.28)))

                for box in vm.words where vm.showsWordBoxes {
                    let path = Path(roundedRect: vm.localRect(for: box).insetBy(dx: -3, dy: -2), cornerRadius: 4)
                    let isBrushed = vm.brushedWordIDs.contains(box.id)
                    let isHovered = box.id == vm.hoveredWordID
                    if isBrushed || isHovered {
                        ctx.fill(path, with: .color(Color.accentColor.opacity(isBrushed ? 0.42 : 0.32)))
                        ctx.stroke(path, with: .color(.accentColor), lineWidth: 2)
                    } else {
                        ctx.fill(path, with: .color(Color.yellow.opacity(0.16)))
                        ctx.stroke(path, with: .color(Color.yellow.opacity(0.75)), lineWidth: 1)
                    }
                }

                let ink = StrokeStyle(lineWidth: ScreenOCROverlayViewModel.brushWidth, lineCap: .round, lineJoin: .round)
                for stroke in vm.strokes {
                    guard let first = stroke.first else { continue }
                    var path = Path()
                    path.addLines(stroke)
                    // A zero-length segment so a single tap still leaves a round dot of ink
                    if stroke.count == 1 { path.addLine(to: first) }
                    ctx.stroke(path, with: .color(Self.inkColor.opacity(0.5)), style: ink)
                }

                if let tip = vm.pointer, vm.showsBrushTip {
                    let radius = ScreenOCROverlayViewModel.brushWidth / 2
                    let circle = Path(ellipseIn: CGRect(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2))
                    ctx.fill(circle, with: .color(Self.inkColor.opacity(0.3)))
                    ctx.stroke(circle, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
                }
            }
            .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    vm.pointerMoved(to: location)
                    switch vm.mode {
                    case .brushShortcut: NSCursor.brush.set()
                    case .scan: (vm.hoveredWordID == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
                    }
                case .ended:
                    vm.pointerMoved(to: nil)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        vm.continueStroke(to: value.location)
                        vm.pointerMoved(to: value.location)
                    }
                    .onEnded { value in
                        vm.endStroke()
                        guard vm.mode == .scan, !vm.isCommitting else { return }
                        let moved = hypot(value.translation.width, value.translation.height)
                        if moved < 8 {
                            onClick(value.location)
                        } else {
                            onCommitBrush()
                        }
                    }
            )

            // Floating top HUD
            HStack(spacing: 12) {
                Image(systemName: vm.mode == .brushShortcut ? "paintbrush.pointed.fill" : "text.viewfinder")
                    .foregroundColor(.accentColor)
                if vm.isReadingText || vm.isCommitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(vm.hudText)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 720, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                Button("Cancel (Esc)") {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThickMaterial)
            .cornerRadius(20)
            .shadow(radius: 10)
            .padding(.top, 28)
        }
        .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)
    }
}

/// Hosts the overlay so the first click/drag lands even though the panel never activates the app.
/// `cursor`, when set, is shown over the whole view (the brush, while brushing with the shortcut).
final class ScreenOverlayHostingView<Content: View>: NSHostingView<Content> {
    var cursor: NSCursor? {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        if let cursor {
            addCursorRect(bounds, cursor: cursor)
        } else {
            super.resetCursorRects()
        }
    }
}

extension NSCursor {
    /// A paintbrush whose tip is the hot spot, outlined so it reads on light and dark content.
    static let brush: NSCursor = {
        let size = NSSize(width: 28, height: 28)
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        let base = NSImage(systemSymbolName: "paintbrush.pointed.fill", accessibilityDescription: "Brush")
        guard let fill = base?.withSymbolConfiguration(config.applying(.init(paletteColors: [.white]))),
              let outline = base?.withSymbolConfiguration(config.applying(.init(paletteColors: [.black]))) else {
            return .crosshair
        }
        let origin = NSPoint(x: 3, y: 3)
        let image = NSImage(size: size, flipped: false) { _ in
            for (dx, dy) in [(-1.0, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, 1.0)] {
                outline.draw(at: NSPoint(x: origin.x + dx, y: origin.y + dy), from: .zero, operation: .sourceOver, fraction: 0.85)
            }
            fill.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        // The brush tip sits at the glyph's bottom-left corner; hot spots are measured from the top-left.
        return NSCursor(image: image, hotSpot: NSPoint(x: origin.x + 1, y: size.height - origin.y - 1))
    }()
}
