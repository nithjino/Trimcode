// swift-tools-version: 6.2
import PackageDescription

// Pinned per docs/TOOLCHAIN.md: Swift 6 language mode, explicit nonisolated default
// isolation, warnings (including strict-concurrency diagnostics) treated as errors.
let strictSettings: [SwiftSetting] = [
    .defaultIsolation(nil),
    .treatAllWarnings(as: .error),
]

// Pango, Cairo, Fontconfig, GLib, and a few GNU calls. The Mac build never sees this target.
#if os(Linux)
let linuxTargets: [Target] = [.systemLibrary(name: "CLinux", pkgConfig: "pangocairo", providers: [.yum(["pango-devel", "fontconfig-devel"])])]
let linuxDependencies: [Target.Dependency] = ["CLinux"]
#else
let linuxTargets: [Target] = []
let linuxDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "ConversionKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ConversionCore", targets: ["ConversionCore"]),
        .library(name: "ConversionRuntime", targets: ["ConversionRuntime"]),
    ],
    targets: linuxTargets + [
        .target(
            name: "ConversionCore",
            swiftSettings: strictSettings
        ),
        .target(
            name: "ConversionRuntime",
            dependencies: ["ConversionCore"] + linuxDependencies,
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
