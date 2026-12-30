# Muninn OCR benchmark

Run from the repository root on macOS with Command Line Tools installed:

```bash
RUNS=1 bash Benchmarks/run.sh fast        # smoke test
bash Benchmarks/run.sh                   # 20 runs each: fast, rev1, rev2, rev3
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk RUNS=30 bash Benchmarks/run.sh fast rev3
```

The script uses `swiftc -O` (no SwiftPM or XCTest), with the current macOS SDK unless `SDKROOT` is set. The executable and Swift module cache go under `TMPDIR`. It runs one process per model, without launching the app or its OCR warm-up. A failed probe, loss of accurate OCR, or empty light baseline fails that process. Other requested models still run; the script exits nonzero if any failed. A failed accurate pass is never scored as accurate.

Inputs are in-memory 1280×800 pt scenes: 2× CoreText prose on light and dark, outlined subtitles across a contrast change, 9 pt print, and a 1× composite of three labelled first-frame crops from `docs/demo-*.gif`. No screen capture, clipboard, network, app settings, Keychain, private recording or cache clearing is needed. No frames or results are written to disk.

- `screen` and `cursor`: nearest-rank p50/p95 in milliseconds for `recognizeScreenWords` and `recognizeCursor` respectively. Each scene has one untimed warm-up of both calls. The cursor gets a pre-cropped 640 pt band. Timings exclude capture, fixture generation, band cropping and scoring. Use at least 20 runs for p95; compare the same run count, SDK, macOS build and hardware.
- `words` counts reference words per scene. `WER` is word edit distance in app reading order divided by reference length. `centers` measures the fraction of known word centers returning the correct word from `hitTest` on the screen pass. Both use all timed runs and ignore case and edge punctuation.
- `brush` counts exact phrases (including punctuation and case) from the real overlay model, stroking the last six words of each line or the whole line if shorter. `cursorHit` counts correct returned words from the cursor pipeline, one target per timed run spaced evenly through the reference. As with `centers`, a missing or wrong word is a miss.
