import Foundation

/// A region of an image in normalized coordinates (0...1), measured from the top-left corner.
struct NormalizedCropRect: Codable, Equatable, Hashable {
    var left: Double
    var right: Double
    var top: Double
    var bottom: Double

    static let full = NormalizedCropRect(left: 0.0, right: 1.0, top: 0.0, bottom: 1.0)
    /// Smallest width/height a crop can shrink to.
    static let minimumSize = 0.04

    var width: Double { right - left }
    var height: Double { bottom - top }

    /// Zooms around the center, keeping the shape; `factor` > 1 zooms in. Stays inside the image.
    func zoomed(by factor: Double) -> NormalizedCropRect {
        guard factor > 0, width > 0, height > 0 else { return self }
        let scale = min(max(1 / factor, Self.minimumSize / min(width, height)), 1 / max(width, height))
        let centerX = (left + right) / 2
        let centerY = (top + bottom) / 2
        let newWidth = width * scale
        let newHeight = height * scale
        return NormalizedCropRect(
            left: centerX - newWidth / 2,
            right: centerX + newWidth / 2,
            top: centerY - newHeight / 2,
            bottom: centerY + newHeight / 2
        ).movedInside()
    }

    /// Moves the region by a fraction of the image size, without resizing, stopping at the image edges.
    func panned(dx: Double, dy: Double) -> NormalizedCropRect {
        NormalizedCropRect(left: left + dx, right: right + dx, top: top + dy, bottom: bottom + dy).movedInside()
    }

    private func movedInside() -> NormalizedCropRect {
        var rect = self
        if rect.left < 0 { rect.right -= rect.left; rect.left = 0 }
        if rect.right > 1 { rect.left -= rect.right - 1; rect.right = 1 }
        if rect.top < 0 { rect.bottom -= rect.top; rect.top = 0 }
        if rect.bottom > 1 { rect.top -= rect.bottom - 1; rect.bottom = 1 }
        rect.left = max(0, rect.left)
        rect.top = max(0, rect.top)
        return rect
    }
}

/// One picture in a card's screenshot: the wide original capture, the region of it that is shown, and where the
/// brushed words are (drawn as a marker when the card image is rendered, so the original stays clean).
struct ScreenshotPart: Codable, Equatable, Hashable {
    var originalFilename: String
    var cropRect: NormalizedCropRect
    /// Highlighted areas, normalized to the original like `cropRect`. Cards captured before highlights were stored
    /// separately have none here — their highlight is part of the original image.
    var highlights: [NormalizedCropRect]

    init(originalFilename: String, cropRect: NormalizedCropRect, highlights: [NormalizedCropRect] = []) {
        self.originalFilename = originalFilename
        self.cropRect = cropRect
        self.highlights = highlights
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        originalFilename = try container.decode(String.self, forKey: .originalFilename)
        cropRect = try container.decode(NormalizedCropRect.self, forKey: .cropRect)
        highlights = try container.decodeIfPresent([NormalizedCropRect].self, forKey: .highlights) ?? []
    }
}

/// How a card with several pictures combines them into its one Anki image.
enum ScreenshotLayout: String, Codable, CaseIterable, Identifiable {
    case stacked
    case sideBySide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stacked: return "Stacked"
        case .sideBySide: return "Side by Side"
        }
    }
}

struct SavedWord: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var word: String
    var lemma: String
    var phonetic: String
    var partOfSpeech: String
    var definition: String
    var translation: String
    var contextSentence: String
    var notes: String
    var tags: [String]
    var sourceApp: String
    /// The finished card image (all parts combined); this is what Anki gets.
    var screenshotFilename: String?
    /// Pictures the card image is made from, in order. `nil` for cards saved before multi-picture cards,
    /// which describe their single picture with `originalScreenshotFilename` + `screenshotCropRect`.
    var screenshotParts: [ScreenshotPart]?
    var screenshotLayout: ScreenshotLayout?
    var originalScreenshotFilename: String?
    var screenshotCropRect: NormalizedCropRect?
    var createdAt: Date
    var exportedToAnki: Bool

    init(
        id: UUID = UUID(),
        word: String,
        lemma: String = "",
        phonetic: String = "",
        partOfSpeech: String = "",
        definition: String = "",
        translation: String = "",
        contextSentence: String = "",
        notes: String = "",
        tags: [String] = ["lookupper"],
        sourceApp: String = "",
        screenshotFilename: String? = nil,
        screenshotParts: [ScreenshotPart]? = nil,
        screenshotLayout: ScreenshotLayout? = nil,
        createdAt: Date = Date(),
        exportedToAnki: Bool = false
    ) {
        self.id = id
        self.word = word
        self.lemma = lemma
        self.phonetic = phonetic
        self.partOfSpeech = partOfSpeech
        self.definition = definition
        self.translation = translation
        self.contextSentence = contextSentence
        self.notes = notes
        self.tags = tags
        self.sourceApp = sourceApp
        self.screenshotFilename = screenshotFilename
        self.screenshotParts = screenshotParts
        self.screenshotLayout = screenshotLayout
        self.createdAt = createdAt
        self.exportedToAnki = exportedToAnki
    }

    /// The pictures the card image is made from, including cards saved in the older single-picture form.
    /// A card with only a finished image uses that image as its one, uncropped picture.
    var pictureParts: [ScreenshotPart] {
        if let screenshotParts, !screenshotParts.isEmpty {
            return screenshotParts
        }
        if let originalScreenshotFilename {
            return [ScreenshotPart(originalFilename: originalScreenshotFilename, cropRect: screenshotCropRect ?? .full)]
        }
        if let screenshotFilename {
            return [ScreenshotPart(originalFilename: screenshotFilename, cropRect: .full)]
        }
        return []
    }

    /// Every screenshot file this card owns.
    var screenshotFiles: Set<String> {
        var files = Set(pictureParts.map(\.originalFilename))
        if let screenshotFilename { files.insert(screenshotFilename) }
        if let originalScreenshotFilename { files.insert(originalScreenshotFilename) }
        return files
    }

    var tagsString: String {
        get { tags.joined(separator: ", ") }
        set {
            tags = newValue
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "_") }
                .filter { !$0.isEmpty }
        }
    }

    var displayDateGroup: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(createdAt) {
            return "Today"
        } else if calendar.isDateInYesterday(createdAt) {
            return "Yesterday"
        } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: Date()), createdAt >= weekAgo {
            return "This Week"
        } else {
            return "Earlier"
        }
    }
}
