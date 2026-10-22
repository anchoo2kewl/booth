// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Booth",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Booth",
            path: "Sources/Booth",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
