// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacMiniRemote",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MacMiniRemote", targets: ["MacMiniRemote"])
    ],
    targets: [
        .executableTarget(
            name: "MacMiniRemote",
            path: "Sources/MacMiniRemote",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("VideoToolbox")
            ]
        )
    ]
)
