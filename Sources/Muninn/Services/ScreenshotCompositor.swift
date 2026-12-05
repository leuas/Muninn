import AppKit
import ImageIO

/// Turns a card's pictures into the single image Anki gets. The collection editor lays out its preview with the
/// same `layoutFrames`, so the saved image matches what was on screen.
enum ScreenshotCompositor {
    /// Longest edge of a finished card image, in pixels; keeps Anki media small.
    static let maxOutputEdge: CGFloat = 1600
    /// Space between pictures, as a fraction of their shared width (stacked) or height (side by side).
    static let gapFraction: CGFloat = 0.015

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

    /// Crops every picture and lays them out at the resolution of the sharpest one (capped at `maxOutputEdge`).
    static func render(parts: [(image: CGImage, cropRect: NormalizedCropRect)], layout: ScreenshotLayout) -> CGImage? {
        let pieces = parts.compactMap { crop($0.image, to: $0.cropRect) }
        guard !pieces.isEmpty else { return nil }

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
        for (piece, frame) in zip(pieces, frames) {
            // CGContext's origin is bottom-left
            let flipped = CGRect(x: frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height)
            context.draw(piece, in: flipped)
        }
        return context.makeImage()
    }

    static func renderPNG(parts: [(image: CGImage, cropRect: NormalizedCropRect)], layout: ScreenshotLayout) -> Data? {
        render(parts: parts, layout: layout).flatMap(pngData)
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
