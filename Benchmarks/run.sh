#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
build="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}/MuninnOCRBenchmark-build"
mkdir -p "$build"
sources=()
while IFS= read -r file; do
    sources+=("$file")
done < <(find Sources/Muninn -name '*.swift' ! -name MuninnApp.swift | LC_ALL=C sort)

echo "Building OCR benchmark: swiftc -O, $(uname -m), $(basename "$SDKROOT")"
swiftc -O -D OCR_BENCHMARK -swift-version 5 -parse-as-library \
    -sdk "$SDKROOT" -target "$(uname -m)-apple-macosx13.0" \
    -module-cache-path "$build/modules" -lsqlite3 \
    "${sources[@]}" Benchmarks/*.swift -o "$build/MuninnOCRBenchmark"

# A failed accurate model can poison subsequent Vision requests in the same process.
if [[ $# == 0 ]]; then set -- fast rev1 rev2 rev3; fi
status=0
for model in "$@"; do
    "$build/MuninnOCRBenchmark" "$model" "${RUNS:-20}" || status=1
done
exit "$status"
