// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SkyDiveClone",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "skydive", targets: ["SkyDiveClone"])
    ],
    targets: [
        .executableTarget(
            name: "SkyDiveClone",
            path: "Sources/SkyDiveClone",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon")
            ]
        )
    ],
    swiftLanguageVersions: [.v5]
)
