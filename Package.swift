// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Muninn",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Muninn", targets: ["Muninn"])
    ],
    targets: [
        .executableTarget(
            name: "Muninn",
            path: "Sources/Muninn",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Vision"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("CoreServices"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security")
            ]
        ),
        .testTarget(name: "MuninnTests", dependencies: ["Muninn"])
    ]
)
