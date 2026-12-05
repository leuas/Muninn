import AppKit
import SwiftUI

/// Look-up mode: the clips brushed since the first brush, waiting to become one card.
/// Each clip is one brush (one frozen frame). Enter turns all of them into a single lookup — phrases joined in order,
/// pictures stacked — so a sentence split across several subtitle frames ends up on one card.
@MainActor
final class BrushSession: ObservableObject {
    struct Clip: Identifiable {
        let id = UUID()
        let phrase: String
        let contextSentence: String
        let sourceApp: String
        let picture: CapturedScreenshotPart?
        let thumbnail: NSImage?
        let anchor: NSPoint
        let screenFrame: CGRect
    }

    @Published private(set) var clips: [Clip] = []
    /// The screen the session started on; it gets the look-up mode outline.
    let screenFrame: CGRect

    init(screenFrame: CGRect) {
        self.screenFrame = screenFrame
    }

    var isEmpty: Bool { clips.isEmpty }

    func add(_ captured: CapturedContext) {
        let picture = captured.screenshotParts.first
        let thumbnail = picture.flatMap { part -> NSImage? in
            guard let original = ScreenshotCompositor.cgImage(fromPNG: part.originalPNG),
                  let marked = ScreenshotCompositor.render(
                      [ScreenshotCompositor.Piece(image: original, cropRect: part.cropRect, highlights: part.highlights)],
                      layout: .stacked
                  ) else { return nil }
            return NSImage(cgImage: marked, size: NSSize(width: marked.width, height: marked.height))
        }
        clips.append(Clip(
            phrase: captured.word,
            contextSentence: captured.contextSentence,
            sourceApp: captured.sourceApp,
            picture: picture,
            thumbnail: thumbnail,
            anchor: captured.cursorLocation,
            screenFrame: captured.screenFrame
        ))
    }

    func remove(_ id: Clip.ID) {
        clips.removeAll { $0.id == id }
    }

    /// Every clip as one lookup: phrases in the order they were brushed, each frame's context once, and the
    /// pictures stacked into one card image.
    func capturedContext(includeScreenshot: Bool) -> CapturedContext? {
        guard let last = clips.last else { return nil }
        let phrase = clips.map(\.phrase).joined(separator: " ")
        var contexts: [String] = []
        for context in clips.map(\.contextSentence) where !context.isEmpty && !contexts.contains(context) {
            contexts.append(context)
        }

        let pictures = includeScreenshot ? clips.compactMap(\.picture) : []
        let decoded = pictures.compactMap { part in
            ScreenshotCompositor.cgImage(fromPNG: part.originalPNG).map {
                ScreenshotCompositor.Piece(image: $0, cropRect: part.cropRect, highlights: part.highlights)
            }
        }
        let cardImage = ScreenshotCompositor.renderPNG(decoded, layout: .stacked)

        return CapturedContext(
            word: phrase,
            contextSentence: contexts.joined(separator: " "),
            sourceApp: clips.first?.sourceApp ?? "",
            screenshotPNGData: cardImage,
            screenshotParts: cardImage == nil ? [] : pictures,
            cursorLocation: last.anchor,
            usedOCR: true,
            screenOCRWords: [],
            fullScreenImage: nil,
            screenFrame: last.screenFrame
        )
    }
}

/// Look-up mode's on-screen sign: a thin glowing outline along the screen edges. It leaves the content — subtitles
/// especially — untouched, and it ignores the mouse.
struct SessionScreenOutlineView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 3)
            .shadow(color: Color.accentColor.opacity(0.7), radius: 6)
            .padding(1)
            .allowsHitTesting(false)
    }
}

/// The small panel at the top of the screen while look-up mode is on.
struct BrushSessionTrayView: View {
    @ObservedObject var session: BrushSession
    @ObservedObject var settings = SettingsStore.shared
    var onRemoveClip: (BrushSession.Clip.ID) -> Void
    var onSave: () -> Void
    var onDiscard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "paintbrush.pointed.fill")
                    .foregroundColor(.accentColor)
                Text("Look-up mode")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(session.clips.count == 1 ? "1 clip" : "\(session.clips.count) clips")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ForEach(Array(session.clips.enumerated()), id: \.element.id) { index, clip in
                HStack(spacing: 8) {
                    Text("\(index + 1)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 14)
                    if let thumbnail = clip.thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 120, maxHeight: 30)
                            .cornerRadius(3)
                    }
                    Text(clip.phrase)
                        .font(.system(size: 12))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        onRemoveClip(clip.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove this clip")
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text("Hold \(settings.brushHotkey.modifierSymbols)\(settings.brushHotkey.keySymbol) to brush more · ↩ save · Esc discard")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Discard", action: onDiscard)
                    .controlSize(.small)
                Button("Save ↩", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 520)
        .background(.regularMaterial)
        .cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}
