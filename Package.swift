// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MonitorLux",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MonitorLuxCore", targets: ["MonitorLuxCore"]),
        .executable(name: "MonitorLux", targets: ["MonitorLuxApp"]),
        .executable(name: "monitorlux-cli", targets: ["MonitorLuxCLI"])
    ],
    targets: [
        .target(
            name: "MonitorLuxAudioBridgeC",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio")
            ]
        ),
        .target(
            name: "MonitorLuxCore",
            dependencies: ["MonitorLuxAudioBridgeC"],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ColorSync"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "MonitorLuxApp",
            dependencies: ["MonitorLuxCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Carbon")
            ]
        ),
        .executableTarget(
            name: "MonitorLuxCLI",
            dependencies: ["MonitorLuxCore"]
        ),
        .testTarget(
            name: "MonitorLuxCoreTests",
            dependencies: ["MonitorLuxCore", "MonitorLuxAudioBridgeC"]
        )
    ]
)
