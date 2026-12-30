#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Muninn"
BUNDLE_ID="com.muninn.app"
BUILD_DIR="build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
BIN_PATH="${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
VERSION="1.2.0"

# Build a universal binary (Apple Silicon + Intel) by default.
# Override with e.g. ARCHS="arm64" ./build_app.sh for a faster single-arch build.
ARCHS="${ARCHS:-arm64 x86_64}"
SDK_PATH="$(xcrun --show-sdk-path)"

echo "🔨 Compiling ${APP_NAME} for ${ARCHS} (macOS 13+)..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

# Copy app icon into bundle Resources
if [[ -f "AppIcon.icns" ]]; then
    cp "AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

# Copy menu bar template icon into bundle Resources
if [[ -f "MenuBarIcon.png" ]]; then
    cp "MenuBarIcon.png" "${APP_BUNDLE}/Contents/Resources/MenuBarIcon.png"
fi

SWIFT_FILES=()
while IFS= read -r file; do
    SWIFT_FILES+=("$file")
done < <(find Sources/Muninn -name '*.swift' | sort)

if [[ ${#SWIFT_FILES[@]} -eq 0 ]]; then
    echo "❌ No Swift source files found under Sources/Muninn"
    exit 1
fi

ARCH_BINARIES=()
for ARCH in ${ARCHS}; do
    ARCH_BIN="${BUILD_DIR}/${APP_NAME}-${ARCH}"
    swiftc \
        -O \
        -swift-version 5 \
        -parse-as-library \
        -sdk "${SDK_PATH}" \
        -target "${ARCH}-apple-macosx13.0" \
        -framework AppKit \
        -framework SwiftUI \
        -framework Carbon \
        -framework CoreImage \
        -framework Vision \
        -framework AVFoundation \
        -framework NaturalLanguage \
        -framework CoreServices \
        -framework ScreenCaptureKit \
        -framework Security \
        -lsqlite3 \
        "${SWIFT_FILES[@]}" \
        -o "${ARCH_BIN}"
    ARCH_BINARIES+=("${ARCH_BIN}")
done

lipo -create "${ARCH_BINARIES[@]}" -output "${BIN_PATH}"
rm -f "${ARCH_BINARIES[@]}"

chmod +x "${BIN_PATH}"

echo "📦 Writing Info.plist..."
cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>Muninn needs Accessibility access to read selected text and context sentences from other apps when you press the global lookup shortcut.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Muninn needs Screen Recording access for Vision OCR on non-copyable text (games, images, PDFs) and to save context screenshots for Anki cards.</string>
</dict>
</plist>
EOF

echo "🔏 Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"
touch "${APP_BUNDLE}"

echo ""
echo "✅ Done! App bundle created at: ${APP_BUNDLE}"
echo "To install:  cp -R \"${APP_BUNDLE}\" /Applications/"
echo "To launch:   open \"${APP_BUNDLE}\""
