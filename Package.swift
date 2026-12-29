// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "FrameExtractor",
    platforms: [.macOS("26.0")],
    targets: [
        .target(
            name: "CLossless",
            cSettings: [.unsafeFlags(["-O3"])],
            linkerSettings: [.unsafeFlags(["-LVendor/x265"]), .linkedLibrary("x265"), .linkedLibrary("c++")]),
        .target(name: "FrameEngine", dependencies: ["CLossless"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "framex", dependencies: ["FrameEngine"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "FrameExtractorApp", dependencies: ["FrameEngine"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "FrameExtractorTests", dependencies: ["FrameEngine", "FrameExtractorApp"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
