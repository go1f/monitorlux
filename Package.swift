// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "LumaBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LumaCore", targets: ["LumaCore"]),
        .executable(name: "LumaBar", targets: ["LumaBarApp"]),
        .executable(name: "luma-cli", targets: ["luma-cli"])
    ],
    targets: [
        .target(
            name: "LumaCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ColorSync"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "LumaBarApp",
            dependencies: ["LumaCore"],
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
            name: "luma-cli",
            dependencies: ["LumaCore"]
        ),
        .testTarget(
            name: "LumaCoreTests",
            dependencies: ["LumaCore"]
        )
    ]
)
