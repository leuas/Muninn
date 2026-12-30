import Foundation

extension TextCaptureService {
    /// `point` and the word boxes are both in AppKit screen points. A little slack helps in the
    /// whitespace between glyphs, but a neighbor's slack must never beat an actual hit.
    static func hitTest(
        _ point: CGPoint, in boxes: [RecognizedWordBox], maxDistance: CGFloat? = nil
    ) -> RecognizedWordBox? {
        var closest: RecognizedWordBox?
        var best = (Int.max, CGFloat.infinity, CGFloat.infinity)
        let limit = max(0, maxDistance ?? 10)
        for box in boxes {
            let rect = box.screenRect
            guard !rect.isEmpty else { continue }
            let tolerance = min(limit, max(2, rect.height / 3))
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = dx * dx + dy * dy
            guard distance <= tolerance * tolerance else { continue }

            // Use the center only to break ties, e.g. where two Vision boxes overlap.
            let x = point.x - rect.midX
            let y = point.y - rect.midY
            let score = (rect.contains(point) ? 0 : 1, distance, x * x + y * y)
            if score < best {
                best = score
                closest = box
            }
        }
        return closest
    }

    /// Line IDs and token ranges are local to a single pass. Use the same conservative line recovery
    /// as fast OCR, but make accurate OCR the authority and fast OCR the source of missing coverage.
    static func upgradingWords(_ fast: [RecognizedWordBox], with accurate: [RecognizedWordBox]) -> [RecognizedWordBox] {
        guard !accurate.isEmpty else { return fast }
        guard !fast.isEmpty else { return accurate }

        let primary = selectionLines(accurate)
        let candidates = selectionLines(fast).compactMap { recoveryCandidate($0, for: primary) }
        var lines = mergingOCRLines(primary, recovering: candidates)
            .sorted { a, b in
                if a.lineRect.midY == b.lineRect.midY { return a.lineRect.minX < b.lineRect.minX }
                return a.lineRect.midY > b.lineRect.midY
            }
        reconnectWrappedWords(in: &lines)
        return lines.enumerated().flatMap { lineID, line in
            line.tokens.map { token in
                RecognizedWordBox(
                    word: token.word, sentence: line.fullLine, screenRect: token.rect,
                    secondaryRect: token.secondaryRect, lineID: lineID, rangeInLine: token.range
                )
            }
        }
    }

    private static func selectionLines(_ boxes: [RecognizedWordBox]) -> [OCRLine] {
        let rows = Dictionary(grouping: boxes, by: \.lineID)
        return rows.sorted { $0.key < $1.key }.map { row in
            let words = readingOrder(row.value)
            let text = words[0].sentence
            let tokens = words.map { box in
                LineToken(
                    word: box.word, rawToken: (text as NSString).substring(with: box.rangeInLine),
                    range: box.rangeInLine, rect: box.screenRect, secondaryRect: box.secondaryRect
                )
            }
            let bounds = words.reduce(CGRect.null) { $0.union($1.screenRect) }
            return OCRLine(fullLine: text, lineRect: bounds, tokens: tokens)
        }
    }

    /// A wrapped word normally has reciprocal boxes. If only one row was recovered, the other
    /// pass may have read just the bare half. Keep the link only if the pieces still spell the word.
    private static func reconnectWrappedWords(in lines: inout [OCRLine]) {
        for (i, line) in lines.enumerated() {
            for (j, token) in line.tokens.enumerated() {
                guard let second = token.secondaryRect else { continue }
                let point = CGPoint(x: second.midX, y: second.midY)
                guard let row = lines.firstIndex(where: { $0.lineRect.contains(point) }),
                      let column = lines[row].tokens.firstIndex(where: { $0.rect.contains(point) }) else { continue }
                let other = lines[row].tokens[column]
                guard other.secondaryRect == nil else { continue }

                let part = token.rawToken.trimmingCharacters(in: .punctuationCharacters)
                let (first, last) = i < row ? (part, other.word) : (other.word, part)
                if token.word == first + last || token.word == first + "-" + last {
                    lines[i].tokens[j].secondaryRect = other.rect
                    lines[row].tokens[column].word = token.word
                    lines[row].tokens[column].secondaryRect = token.rect
                } else {
                    lines[i].tokens[j].word = part
                    lines[i].tokens[j].secondaryRect = nil
                }
            }
        }
    }

    /// A longer fast line can also contain spelling mistakes. Correct it *before* asking the line
    /// merger to verify that it's a superset. Require an agreeing word and alignment in screen
    /// order: two bad fragments under a single corrected word aren't extra coverage.
    private static func recoveryCandidate(_ fast: OCRLine, for accurate: [OCRLine]) -> OCRLine? {
        struct Match: Equatable {
            let row: Int
            let index: Int
        }
        var corrections: [Int: Match] = [:]
        for (row, line) in accurate.enumerated() {
            let overlap = fast.lineRect.intersection(line.lineRect)
            guard overlap.width > 0, overlap.height >= min(fast.lineRect.height, line.lineRect.height) * 0.5 else {
                continue
            }
            guard fast.tokens.count > line.tokens.count else { return nil }
            var matched = 0
            var agrees = false
            for (i, token) in fast.tokens.enumerated() {
                guard let index = line.tokens.firstIndex(where: { other in
                    let width = token.rect.intersection(other.rect).width
                    return width >= min(token.rect.width, other.rect.width) * 0.5
                }) else { continue }
                let match = Match(row: row, index: index)
                guard corrections[i] == nil else { return nil }
                if corrections[i - 1] != match {
                    guard index == matched else { return nil }
                    matched += 1
                }
                if token.word.lowercased() == line.tokens[index].word.lowercased() { agrees = true }
                corrections[i] = match
            }
            guard agrees, matched == line.tokens.count else { return nil }
        }
        guard !corrections.isEmpty else { return fast }
        guard corrections.count < fast.tokens.count else { return nil }

        // Copy punctuation from the accurate pass inside each corrected run, but from the
        // complete line at a gap. In particular, don't turn "goes." into "goes. belly up".
        func gap(in line: OCRLine, before index: Int) -> String {
            let start = index == 0 ? 0 : NSMaxRange(line.tokens[index - 1].range)
            let end = index == line.tokens.count ? line.fullLine.utf16.count : line.tokens[index].range.location
            return (line.fullLine as NSString).substring(with: NSRange(location: start, length: end - start))
        }

        var text = ""
        var tokens: [LineToken] = []
        for i in fast.tokens.indices {
            let correction = corrections[i]
            if let correction, correction == corrections[i - 1] { continue }
            if let correction, i == 0 || correction.row == corrections[i - 1]?.row {
                text += gap(in: accurate[correction.row], before: correction.index)
            } else {
                text += gap(in: fast, before: i)
            }
            let token = correction.map { accurate[$0.row].tokens[$0.index] } ?? fast.tokens[i]
            tokens.append(LineToken(
                word: token.word, rawToken: token.rawToken,
                range: NSRange(location: text.utf16.count, length: token.range.length),
                rect: token.rect, secondaryRect: token.secondaryRect
            ))
            text += token.rawToken
        }
        let last = corrections[fast.tokens.count - 1].map { accurate[$0.row] } ?? fast
        text += gap(in: last, before: last.tokens.count)
        let bounds = tokens.reduce(CGRect.null) { $0.union($1.rect) }
        return OCRLine(fullLine: text, lineRect: bounds, tokens: tokens)
    }
}
