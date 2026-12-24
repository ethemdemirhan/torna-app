// swift-tools-version: 6.0
import PackageDescription

// Unchanged source code of two encoders, see README.md. Only the conversion service links them.
let package = Package(
    name: "Engines",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WebPEncoder", targets: ["WebPEncoder"]),
        // Part of the service, not a file of its own: macOS refuses such a file in an app without a developer team.
        .library(name: "Mp3Encoder", targets: ["Mp3Encoder"]),
    ],
    targets: [
        .target(
            name: "WebPEncoder", exclude: ["COPYING", "PATENTS"],
            cSettings: [.headerSearchPath("."), .define("NDEBUG")]),
        .target(
            name: "Mp3Encoder", exclude: ["COPYING", "LICENSE"],
            cSettings: [
                .headerSearchPath("."), .headerSearchPath("libmp3lame"), .define("HAVE_CONFIG_H"), .define("NDEBUG"),
                // The source stays unchanged, so its three harmless warnings are turned off here.
                .unsafeFlags(["-Wno-shorten-64-to-32"]),
            ]),
    ]
)
