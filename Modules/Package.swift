// swift-tools-version: 6.0
import PackageDescription

// Async functions stay on the caller's executor unless marked @concurrent.
let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "Modules",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AppModules", targets: ["Clipboard", "Core", "FileSecurity", "Localization", "Observability", "ServiceBridge", "ToolPlan", "Wheel"]),
        .library(name: "ServiceModules", targets: ["Converters", "FileSecurity", "Observability", "ServiceBridge", "ToolPlan"]),
    ],
    // Third-party code needs explicit approval and is kept in Engines. scripts/lint.sh enforces this.
    dependencies: [.package(path: "../Engines")],
    targets: [
        .target(name: "Observability", swiftSettings: strict),
        // Geometry and drag rules only. Drawing lives in the app.
        .target(name: "Wheel", dependencies: ["Observability"], swiftSettings: strict),
        .target(name: "Localization", dependencies: ["Observability"], swiftSettings: strict),
        // Not called "Security": that name belongs to Apple's framework.
        .target(name: "FileSecurity", dependencies: ["Observability"], swiftSettings: strict),
        // Parameters of the tools, shared by the app and the service.
        .target(name: "ToolPlan", dependencies: ["Observability"], swiftSettings: strict),
        .target(name: "ServiceBridge", dependencies: ["Observability", "ToolPlan"], swiftSettings: strict),
        .target(name: "Core", dependencies: ["FileSecurity", "Observability", "ToolPlan"], swiftSettings: strict),
        .target(name: "Clipboard", dependencies: ["FileSecurity", "Observability"], swiftSettings: strict),
        .target(
            name: "Converters",
            dependencies: [
                "FileSecurity", "Observability", "ServiceBridge", "ToolPlan",
                .product(name: "WebPEncoder", package: "Engines"), .product(name: "Mp3Encoder", package: "Engines"),
            ],
            swiftSettings: strict),
        .testTarget(name: "ObservabilityTests", dependencies: ["Observability"], swiftSettings: strict),
        .testTarget(name: "LocalizationTests", dependencies: ["Localization", "Observability"], swiftSettings: strict),
        .testTarget(name: "FileSecurityTests", dependencies: ["FileSecurity", "Observability"], swiftSettings: strict),
        .testTarget(name: "ClipboardTests", dependencies: ["Clipboard", "FileSecurity", "Observability"], swiftSettings: strict),
        .testTarget(name: "ToolPlanTests", dependencies: ["Observability", "ToolPlan"], swiftSettings: strict),
        .testTarget(name: "WheelTests", dependencies: ["Wheel"], swiftSettings: strict),
        .testTarget(
            name: "ConvertersTests", dependencies: ["Converters", "FileSecurity", "Observability", "ServiceBridge", "ToolPlan"],
            resources: [.copy("Samples")], swiftSettings: strict),
        .testTarget(name: "CoreTests", dependencies: ["Core", "FileSecurity", "Observability", "ToolPlan"], swiftSettings: strict),
        .testTarget(
            name: "ServiceBridgeTests",
            dependencies: ["Converters", "Core", "FileSecurity", "Observability", "ServiceBridge", "ToolPlan"],
            swiftSettings: strict),
    ]
)
