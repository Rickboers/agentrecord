// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "agentrecord",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "agentrecord",
            path: "Sources/agentrecord",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AppKit"),
                .linkedFramework("Quartz"),
            ]
        )
    ]
)
