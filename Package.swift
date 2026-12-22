// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenSwitch",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "ScreenSwitchCore",
            targets: ["ScreenSwitchCore"]
        ),
        .executable(
            name: "ScreenSwitch",
            targets: ["ScreenSwitchApp"]
        )
    ],
    targets: [
        .target(
            name: "ScreenSwitchCore",
            dependencies: [],
            path: "Sources/ScreenSwitchCore"
        ),
        .executableTarget(
            name: "ScreenSwitchApp",
            dependencies: ["ScreenSwitchCore"],
            path: "Sources/ScreenSwitchApp"
        ),
        .testTarget(
            name: "ScreenSwitchCoreTests",
            dependencies: ["ScreenSwitchCore"],
            path: "Tests/ScreenSwitchCoreTests"
        )
    ]
)
