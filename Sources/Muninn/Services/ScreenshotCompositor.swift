import AppKit
import ImageIO

/// Turns a card's pictures into the single image Anki gets. The collection editor lays out its preview with the
/// same `layoutFrames`, so the saved image matches what was on screen.
enum ScreenshotCompositor {
    /// One picture to place: an original image, the region of it to show, and the areas to mark.
    struct Piece {
        let image: CGImage
        let cropRect: NormalizedCropRect
        var highlights: [NormalizedCropRect] = []
    }

    /// Longest edge of a finished card image, in pixels; keeps Anki media small.
    static let maxOutputEdge: CGFloat = 1600
    /// Space between pictures, as a fraction of their shared width (stacked) or height (side by side).
    static let gapFraction: CGFloat = 0.015
    /// The marker drawn behind brushed words: a translucent highlighter band, no outline, so the text stays easy to
    /// read on light and dark pages alike.
    static let markerColor = CGColor(red: 1.0, green: 0.84, blue: 0.1, alpha: 0.34)

    /// Where each picture goes when they share `commonLength` (width when stacked, height side by side).
    /// `aspects` are width / height. Frames use a top-left origin.
    static func layoutFrames(
        aspects: [CGFloat],
        layout: ScreenshotLayout,
        commonLength: CGFloat
    ) -> (size: CGSize, frames: [CGRect]) {
        guard !aspects.isEmpty else { return (.zero, []) }
        let gap = aspects.count > 1 ? commonLength * gapFraction : 0
        var frames: [CGRect] = []
        var offset: CGFloat = 0
        for aspect in aspects {
            let aspect = max(aspect, 0.01)
            switch layout {
            case .stacked:
                let height = commonLength / aspect
                frames.append(CGRect(x: 0, y: offset, width: commonLength, height: height))
                offset += height + gap
            case .sideBySide:
                let width = commonLength * aspect
                frames.append(CGRect(x: offset, y: 0, width: width, height: commonLength))
                offset += width + gap
            }
        }
        let total = offset - gap
        let size = layout == .stacked
            ? CGSize(width: commonLength, height: total)
            : CGSize(width: total, height: commonLength)
        return (size, frames)
    }

    /// The part of `image` that `rect` covers.
    static func crop(_ image: CGImage, to rect: NormalizedCropRect) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let pixels = CGRect(
            x: rect.left * width,
            y: rect.top * height,
            width: rect.width * width,
            height: rect.height * height
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        return image.cropping(to: pixels)
    }

    /// Crops every picture, marks its highlights, and lays them out at the resolution of the sharpest one (capped at
    /// `maxOutputEdge`).
    static func render(_ parts: [Piece], layout: ScreenshotLayout) -> CGImage? {
        let cropped = parts.compactMap { part in crop(part.image, to: part.cropRect).map { (part, $0) } }
        guard !cropped.isEmpty else { return nil }
        let pieces = cropped.map(\.1)

        let aspects = pieces.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) }
        var commonLength = layout == .stacked
            ? CGFloat(pieces.map(\.width).max() ?? 1)
            : CGFloat(pieces.map(\.height).max() ?? 1)
        var (size, frames) = layoutFrames(aspects: aspects, layout: layout, commonLength: commonLength)
        let longestEdge = max(size.width, size.height)
        if longestEdge > maxOutputEdge {
            commonLength *= maxOutputEdge / longestEdge
            (size, frames) = layoutFrames(aspects: aspects, layout: layout, commonLength: commonLength)
        }

        let canvasWidth = Int(size.width.rounded())
        let canvasHeight = Int(size.height.rounded())
        guard canvasWidth > 0, canvasHeight > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: canvasWidth,
                  height: canvasHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.interpolationQuality = .high
        for ((part, piece), frame) in zip(cropped, frames) {
            // CGContext's origin is bottom-left
            let flipped = CGRect(x: frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height)
            context.draw(piece, in: flipped)
            drawMarkers(part.highlights, of: part.cropRect, in: flipped, context: context)
        }
        return context.makeImage()
    }

    /// Where `highlight` (normalized to the original) lands inside a picture showing `cropRect` at `frame`, using a
    /// top-left origin like the frames from `layoutFrames`.
    static func markerRect(_ highlight: NormalizedCropRect, of cropRect: NormalizedCropRect, in frame: CGRect) -> CGRect {
        let scaleX = frame.width / CGFloat(max(cropRect.width, 0.0001))
        let scaleY = frame.height / CGFloat(max(cropRect.height, 0.0001))
        return CGRect(
            x: frame.minX + CGFloat(highlight.left - cropRect.left) * scaleX,
            y: frame.minY + CGFloat(highlight.top - cropRect.top) * scaleY,
            width: CGFloat(highlight.width) * scaleX,
            height: CGFloat(highlight.height) * scaleY
        )
    }

    /// `frame` here is in CGContext's bottom-left coordinates.
    private static func drawMarkers(
        _ highlights: [NormalizedCropRect],
        of cropRect: NormalizedCropRect,
        in frame: CGRect,
        context: CGContext
    ) {
        guard !highlights.isEmpty else { return }
        context.saveGState()
        context.clip(to: frame)
        context.setFillColor(markerColor)
        for highlight in highlights {
            let topLeft = markerRect(highlight, of: cropRect, in: CGRect(origin: .zero, size: frame.size))
            let rect = CGRect(
                x: frame.minX + topLeft.minX,
                y: frame.maxY - topLeft.maxY,
                width: topLeft.width,
                height: topLeft.height
            )
            let radius = min(rect.height * 0.2, 6)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        }
        // One fill for all bands, so where two overlap they don't come out darker
        context.fillPath()
        context.restoreGState()
    }

    static func renderPNG(_ parts: [Piece], layout: ScreenshotLayout) -> Data? {
        render(parts, layout: layout).flatMap(pngData)
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func cgImage(fromPNG data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
