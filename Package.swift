// swift-tools-version: 6.3
import PackageDescription

// The Linux app. The Mac app is built by VideoConverter.xcodeproj and never uses this package.
let strictSettings: [SwiftSetting] = [
    .defaultIsolation(nil),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "Trimcode",
    dependencies: [
        .package(path: "Packages/ConversionKit"),
        .package(url: "https://github.com/makoni/swift-adwaita.git", exact: "2.2.0"),
    ],
    targets: [
        .executableTarget(
            name: "Trimcode",
            dependencies: [
                .product(name: "ConversionCore", package: "ConversionKit"),
                .product(name: "ConversionRuntime", package: "ConversionKit"),
                .product(name: "Adwaita", package: "swift-adwaita"),
            ],
            path: "Linux",
            exclude: ["data", "Tests"],
            // Linux/Shared is a link to VideoConverter/Shared, which the Mac app also compiles.
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "TrimcodeTests",
            dependencies: ["Trimcode"],
            path: "VideoConverterTests",
            exclude: ["StillColorTests.swift"], // Core Video's color spaces.
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "TrimcodeLinuxTests",
            dependencies: ["Trimcode"],
            path: "Linux/Tests",
            swiftSettings: strictSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
