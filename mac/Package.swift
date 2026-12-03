// swift-tools-version:5.9
// mac/Package.swift — Laptap Battery Logger for macOS 12+ (Intel + Apple Silicon, one universal app).
// No third-party packages. The core (rules, engine, report, server, battery, updater) is a library so `swift test`
// can exercise it; the app target is the window, menu and Dock around it.
import PackageDescription

let package = Package(
    name: "LaptapBatteryLogger",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "LaptapBatteryLogger", targets: ["LaptapBatteryLogger"]),
    ],
    targets: [
        .target(
            name: "LaptapBatteryLoggerCore",
            path: "Sources/LaptapBatteryLoggerCore",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CryptoKit"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "LaptapBatteryLogger",
            dependencies: ["LaptapBatteryLoggerCore"],
            path: "Sources/LaptapBatteryLogger",
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("WebKit")]
        ),
        .testTarget(
            name: "LaptapBatteryLoggerTests",
            dependencies: ["LaptapBatteryLoggerCore"],
            path: "Tests/LaptapBatteryLoggerTests"   // reads the shared fixtures in ../tests/fixtures/shared by path
        ),
    ]
)
