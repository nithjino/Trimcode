// swift-tools-version: 6.2
import PackageDescription

// Pinned per docs/TOOLCHAIN.md: Swift 6 language mode, explicit nonisolated default
// isolation, warnings (including strict-concurrency diagnostics) treated as errors.
let strictSettings: [SwiftSetting] = [
    .defaultIsolation(nil),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "ConversionKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ConversionCore", targets: ["ConversionCore"]),
        .library(name: "ConversionRuntime", targets: ["ConversionRuntime"]),
    ],
    targets: [
        .target(
            name: "ConversionCore",
            swiftSettings: strictSettings
        ),
        .target(
            name: "ConversionRuntime",
            dependencies: ["ConversionCore"],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "ConversionCoreTests",
            dependencies: ["ConversionCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "ConversionRuntimeTests",
            dependencies: ["ConversionRuntime", "ConversionCore"],
            swiftSettings: strictSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
