import AppKit

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

private func normalized(_ text: String) -> String {
    text.lowercased().trimmingCharacters(in: .punctuationCharacters)
}

/// Word-level Levenshtein distance. Insertions (including duplicate reads) count too.
private func wordErrors(_ reference: [String], _ recognized: [String]) -> Int {
    var previous = Array(0...recognized.count)
    for (i, expected) in reference.enumerated() {
        var row = [i + 1]
        for (j, actual) in recognized.enumerated() {
            let substitution = previous[j] + (expected == actual ? 0 : 1)
            row.append(min(previous[j + 1] + 1, row[j] + 1, substitution))
        }
        previous = row
    }
    return previous.last!
}

@MainActor
private func brushMatches(_ sample: OCRSample, boxes: [RecognizedWordBox]) -> Int {
    let overlay = ScreenOCROverlayViewModel(mode: .brushShortcut, image: sample.image,
                                           screenFrame: OCRSample.frame, sourceApp: "Benchmark", words: boxes)
    var matches = 0
    for row in sample.rows {
        let phrase = row.suffix(6)
        overlay.trackPointer(atScreenPoint: phrase.first!.point)
        overlay.setPen(down: true)
        overlay.trackPointer(atScreenPoint: phrase.last!.point)
        overlay.setPen(down: false)
        let picked = TextCaptureService.readingOrder(overlay.brushedWords)
        let text = TextCaptureService.phraseText(for: picked, in: boxes)
        if text == phrase.map(\.text).joined(separator: " ") { matches += 1 }
        overlay.clearStrokes()
    }
    return matches
}

private func percent(_ count: Int, of total: Int) -> String {
    String(format: "%.1f%%", 100 * Double(count) / Double(total))
}

private func latency(_ ms: [Double]) -> String {
    let sorted = ms.sorted()
    func rank(_ percentile: Int) -> Double { sorted[(percentile * sorted.count - 1) / 100] }
    return String(format: "%.1f/%.1fms", rank(50), rank(95))
}

@main
@MainActor
enum OCRBenchmark {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 3, let revision = ["fast": 0, "rev3": 3, "rev2": 2, "rev1": 1][args[1]],
              let runs = Int(args[2]), runs > 0 else {
            fail("Usage: RUNS=20 bash Benchmarks/run.sh [fast|rev3|rev2|rev1 ...]")
        }
        let model = args[1]
        let service = TextCaptureService.shared
        let samples = OCRSample.corpus()
        let accurate = revision != 0
        func checkModel() {
            if accurate && !service.isAccurateOCRAvailable {
                fail("\(model): accurate OCR disabled; discarding the pass rather than scoring Fast fallback")
            }
        }
        if accurate {
            do {
                guard try service.prepareBenchmark(revision: revision, sample: samples[0].image) else {
                    fail("\(model): accurate OCR probe failed")
                }
            } catch {
                fail("\(model): accurate OCR probe failed: \(error)")
            }
            checkModel()
        }

        print("\(model) | \(ProcessInfo.processInfo.operatingSystemVersionString) | \(runs) timed runs, p50/p95")
        for (index, sample) in samples.enumerated() {
            let labels = sample.rows.flatMap { $0 }
            let reference = labels.map { normalized($0.text) }
            var scanTimes = [Double](), cursorTimes = [Double]()
            var errors = 0, centers = 0, brushed = 0, hits = 0
            for pass in 0...runs {
                let start = ContinuousClock.now
                let boxes = await service.recognizeScreenWords(in: sample.image, screenFrame: OCRSample.frame, accurate: accurate)
                let scanMS = (ContinuousClock.now - start) / .milliseconds(1)
                checkModel()
                if index == 0 && boxes.isEmpty { fail("\(model): no words on the light baseline; check Vision") }

                // One untimed warm-up, then evenly spaced targets in reference reading order.
                let target = pass == 0 ? 0 : ((pass - 1) * labels.count + labels.count / 2) / runs
                let point = labels[target].point
                let band = sample.band(around: point)
                let cursorStart = ContinuousClock.now
                let result = await service.recognizeCursor(in: band.image, frame: band.frame, cursor: point)
                let cursorMS = (ContinuousClock.now - cursorStart) / .milliseconds(1)
                checkModel()
                if pass == 0 { continue }

                scanTimes.append(scanMS)
                cursorTimes.append(cursorMS)
                if let result, normalized(result.hit.word) == reference[target] { hits += 1 }
                errors += wordErrors(reference, TextCaptureService.readingOrder(boxes).map { normalized($0.word) })
                for (label, expected) in zip(labels, reference) {
                    if let box = TextCaptureService.hitTest(label.point, in: boxes), normalized(box.word) == expected {
                        centers += 1
                    }
                }
                brushed += brushMatches(sample, boxes: boxes)
            }
            let words = reference.count * runs
            print("\(model) \(sample.name) words=\(reference.count) screen=\(latency(scanTimes))"
                + " WER=\(percent(errors, of: words)) centers=\(percent(centers, of: words))"
                + " brush=\(brushed)/\(sample.rows.count * runs)"
                + " cursor=\(latency(cursorTimes)) cursorHit=\(hits)/\(runs)")
        }
    }
}
