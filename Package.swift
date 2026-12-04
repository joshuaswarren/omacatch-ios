// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Omacatch",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "OmacatchCore", targets: ["OmacatchCore"]),
        .library(name: "OmacatchApp", targets: ["OmacatchApp"]),
    ],
    targets: [
        // The vendored SQLite amalgamation: one C target that compiles on
        // every host and cross-compiles into the iOS binary (the Linux
        // system libsqlite3 cannot cross-link into an iOS arm64 image).
        .target(name: "CSQLite", path: "Sources/CSQLite",
                cSettings: [
                    .define("SQLITE_ENABLE_FTS5"),
                    .define("SQLITE_ENABLE_RTREE"),
                ]),
        // The store, sync client, and models: platform-free so the
        // persistence contract runs its crash-loop tests on any host.
        .target(name: "OmacatchCore", dependencies: ["CSQLite"],
                path: "Sources/OmacatchCore"),
        .testTarget(name: "OmacatchCoreTests", dependencies: ["OmacatchCore"],
                    path: "Tests/OmacatchCoreTests"),
        // The app + the extension/widget shells build through xtool.
        .target(
            name: "OmacatchApp",
            dependencies: ["OmacatchCore"],
            path: "Sources/OmacatchApp",
            // Info.plist belongs to the xtool bundle, not the resource
            // bundle: SwiftPM forbids a top-level Info.plist resource.
            exclude: ["Resources/Info.plist"],
            resources: [.process("Resources")]),
        .target(
            name: "CaptureShareExtension",
            dependencies: ["OmacatchCore"],
            path: "Sources/CaptureShareExtension"),
        .target(
            name: "CaptureWidgets",
            dependencies: ["OmacatchCore"],
            path: "Sources/CaptureWidgets"),
    ]
)
