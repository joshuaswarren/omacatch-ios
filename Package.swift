// swift-tools-version:6.0
import PackageDescription

// The UI targets (SwiftUI app, share extension, widgets) compile only on
// Apple hosts (xtool on the mac builds them with the iOS SDK); Linux hosts
// verify the persistence core and its tests.
#if os(Linux)
let uiTargets: [Target] = []
let products: [Product] = [
    .library(name: "OmacatchCore", targets: ["OmacatchCore"]),
]
#else
let uiTargets: [Target] = [
    .target(name: "OmacatchApp", dependencies: ["OmacatchCore"],
            path: "Sources/OmacatchApp",
            // Info.plist belongs to the xtool bundle, not the resource
            // bundle: SwiftPM forbids a top-level Info.plist resource.
            exclude: ["Resources/Info.plist"],
            resources: [.process("Resources")]),
    .target(name: "CaptureShareExtension", dependencies: ["OmacatchCore"],
            path: "Sources/CaptureShareExtension"),
    .target(name: "CaptureWidgets", dependencies: ["OmacatchCore"],
            path: "Sources/CaptureWidgets"),
]
let products: [Product] = [
    .library(name: "OmacatchCore", targets: ["OmacatchCore"]),
    .library(name: "OmacatchApp", targets: ["OmacatchApp"]),
]
#endif
let coreDeps: [Target.Dependency] = ["CSQLite"]

let package = Package(
    name: "Omacatch",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: products,
    targets: [
        // System SQLite for Linux hosts (Apple SDKs ship their own SQLite3
        // module; NoteStore imports conditionally).
        .systemLibrary(
            name: "CSQLite",
            path: "Sources/CSQLite",
            pkgConfig: "sqlite3"),
        // The store, sync client, and models: platform-free so the
        // persistence contract runs its crash-loop tests on any host.
        .target(name: "OmacatchCore", dependencies: coreDeps,
                path: "Sources/OmacatchCore"),
        .testTarget(name: "OmacatchCoreTests", dependencies: ["OmacatchCore"],
                    path: "Tests/OmacatchCoreTests"),
    ] + uiTargets
)
