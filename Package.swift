// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Crosspoint",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "Crosspoint", targets: ["Crosspoint"]),
        .executable(name: "CrosspointBridge", targets: ["CrosspointBridge"]),
    ],
    targets: [
        // Platform-free routing model. No Apple frameworks beyond Foundation.
        .target(name: "RouteCore"),

        // Real-time safe mixing primitives in C.
        .target(
            name: "RTAudio",
            cSettings: [.unsafeFlags(["-O2"])]
        ),

        // Core Audio implementation of the platform layer.
        .target(
            name: "AudioPlatform",
            dependencies: ["RouteCore", "RTAudio"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreBluetooth"),
            ]
        ),

        // Socket server the browser extension's native host connects to.
        .target(
            name: "BrowserBridge",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),

        // Native messaging host launched by Chromium browsers.
        .executableTarget(
            name: "CrosspointBridge",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),

        // The menu bar app.
        .executableTarget(
            name: "Crosspoint",
            dependencies: ["RouteCore", "AudioPlatform", "BrowserBridge"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),

        .testTarget(name: "RouteCoreTests", dependencies: ["RouteCore"]),
        .testTarget(name: "RTAudioTests", dependencies: ["RTAudio"]),
        .testTarget(name: "BrowserBridgeTests", dependencies: ["BrowserBridge"]),
    ]
)
