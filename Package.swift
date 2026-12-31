// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchFlow",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NotchCapabilities", targets: ["NotchCapabilities"])
    ],
    targets: [
        // The permissively licensed C libraries behind the File tray's
        // conversions (see THIRD_PARTY_NOTICES.md). The Xcode app target
        // compiles the same files and finds the same module map through
        // SWIFT_INCLUDE_PATHS.
        .target(
            name: "NotchConversionLibraries",
            path: "Vendor/ConversionLibraries",
            exclude: [
                "cmark/COPYING", "libwebp/AUTHORS", "libwebp/COPYING",
                "libwebp/PATENTS", "libyaml/License",
            ],
            cSettings: [
                .headerSearchPath("libwebp"),
                .headerSearchPath("cmark/src/include"),
                .headerSearchPath("cmark/extensions/include"),
            ]
        ),
        .target(
            name: "NotchCapabilities",
            dependencies: ["NotchConversionLibraries"],
            path: "NotchFlow/Sources/Capabilities"
        ),
        .testTarget(name: "NotchCapabilityTests", dependencies: ["NotchCapabilities"])
    ]
)
