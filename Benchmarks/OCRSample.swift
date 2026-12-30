import AppKit
import CoreText
import ImageIO

struct OCRSample {
    struct Word {
        let text: String
        let point: CGPoint  // AppKit screen coordinates, independent of the OCR boxes
    }

    static let frame = CGRect(x: -1280, y: 160, width: 1280, height: 800)
    let name: String
    let image: CGImage
    let rows: [[Word]]

    /// Simulate the already captured cursor band, including clamping at either screen edge.
    func band(around point: CGPoint) -> (image: CGImage, frame: CGRect) {
        let screen = Self.frame
        let frame = TextCaptureService.band(around: CGPoint(x: point.x, y: point.y.rounded()), height: 640, in: screen)
        let scale = CGFloat(image.width) / screen.width
        let pixels = CGRect(x: 0, y: (screen.maxY - frame.maxY) * scale,
                            width: screen.width * scale, height: frame.height * scale)
        return (image.cropping(to: pixels)!, frame)
    }

    static func corpus() -> [OCRSample] {
        let prose = [
            "At first light, the train crossed the river and passed a row of quiet houses.",
            "From the last carriage I could see small boats moving slowly through the fog.",
            "The conductor opened a window, checked his watch and waved to the guard.",
            "We found a folded map tucked inside the cover of an old blue notebook.",
            "Beyond the station, narrow paths climbed the hill towards a stone bridge.",
            "After lunch we walked along the shore and counted the birds on the water.",
            "Clouds gathered over the distant hills, but the air was still warm and dry.",
            "A bell rang twice. Soon the little ferry would be ready to leave for home."
        ]
        let dense = Array(repeating: prose, count: 4).flatMap { $0 }
        return [
            render("light", dense, size: 14),
            render("dark", dense, size: 14, dark: true),
            render("outline", ["Everything looks fine at first,", "Then immediately goes belly up."],
                   size: 34, dark: true, outlined: true),
            render("small", prose, size: 9),
            demoCrops()
        ]
    }

    private static func canvas(scale: CGFloat, background: CGFloat) -> CGContext {
        let ctx = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -frame.minX, y: -frame.minY)
        ctx.setFillColor(CGColor(gray: background, alpha: 1))
        ctx.fill(frame)
        return ctx
    }

    private static func render(_ name: String, _ lines: [String], size: CGFloat,
                               dark: Bool = false, outlined: Bool = false) -> OCRSample {
        let ctx = canvas(scale: 2, background: dark ? 0.1 : 0.98)
        let font = CTFontCreateWithName((outlined ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: CGColor(gray: dark ? 1 : 0.08, alpha: 1)
        ]
        if outlined {
            // White subtitles cross from dark to light scenery.
            ctx.setFillColor(CGColor(gray: 0.86, alpha: 1))
            ctx.fill(frame.divided(atDistance: frame.width / 2, from: .maxXEdge).slice)
            attributes[.strokeWidth] = -6.0
            attributes[.strokeColor] = CGColor(gray: 0, alpha: 1)
        }
        let rows = lines.enumerated().map { index, text in
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let x = outlined ? frame.midX - width / 2 : frame.minX + 80
            let y = (outlined ? frame.minY + 110 : frame.midY + CGFloat(lines.count) * size * 0.75)
                - CGFloat(index) * size * 1.5
            precondition(x + width <= frame.maxX && y >= frame.minY && y + size <= frame.maxY)
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, ctx)
            return text.split(separator: " ").map { token in
                let range = NSRange(token.startIndex..<token.endIndex, in: text)
                let left = CTLineGetOffsetForStringIndex(line, range.location, nil)
                let right = CTLineGetOffsetForStringIndex(line, NSMaxRange(range), nil)
                let point = CGPoint(x: x + (left + right) / 2, y: y + CTFontGetXHeight(font) / 2)
                return Word(text: String(token), point: point)
            }
        }
        return OCRSample(name: name, image: ctx.makeImage()!, rows: rows)
    }

    private static func demoCrops() -> OCRSample {
        // First-frame crop (top-left pixels) and hand-labelled word centres in the original GIF.
        let clips: [(String, CGRect, String, [CGFloat])] = [
            ("brush-phrase", CGRect(x: 278, y: 253, width: 180, height: 24),
             "Kim topped her wish with a cherry:", [290, 321, 349, 372, 399, 415, 437]),
            ("lookup", CGRect(x: 146, y: 212, width: 422, height: 22),
             "The team had returned from the retreat, and straight to the grind of",
             [163, 194, 223, 264, 309, 337, 370, 408, 446, 479, 498, 527, 554]),
            ("brush-multi", CGRect(x: 70, y: 309, width: 548, height: 26),
             "their service. But at the time, USHG was still a fledgling organisation,",
             [95, 145, 194, 219, 242, 277, 329, 372, 405, 428, 469, 555])
        ]
        let ctx = canvas(scale: 1, background: 0.08)
        let rows = clips.enumerated().map { index, clip in
            let (file, rect, text, centers) = clip
            let url = URL(fileURLWithPath: "docs/demo-\(file).gif")
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let crop = CGImageSourceCreateImageAtIndex(source, 0, nil)?.cropping(to: rect) else {
                fatalError("Cannot load \(url.lastPathComponent)")
            }
            let origin = CGPoint(x: frame.midX - rect.width / 2, y: frame.midY + CGFloat(1 - index) * 80)
            let dest = CGRect(origin: origin, size: rect.size)
            ctx.draw(crop, in: dest)
            let words = text.split(separator: " ")
            precondition(words.count == centers.count)
            return zip(words, centers).map { text, x in
                Word(text: String(text), point: CGPoint(x: dest.minX + x - rect.minX, y: dest.midY))
            }
        }
        return OCRSample(name: "gifs", image: ctx.makeImage()!, rows: rows)
    }
}
