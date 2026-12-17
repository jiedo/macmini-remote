// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacMiniClient",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MacMiniClient", targets: ["MacMiniClient"])
    ],
    targets: [
        .executableTarget(
            name: "MacMiniClient",
            path: "Sources/MacMiniClient",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("Network"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("VideoToolbox")
            ]
        )
    ]
)
