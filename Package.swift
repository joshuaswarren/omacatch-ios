// swift-tools-version:6.0
import PackageDescription

// The UI targets (SwiftUI app, share extension, widgets) compile only on
// Apple hosts (xtool on the mac builds them with the iOS SDK); Linux hosts
// verify the persistence core and its tests.
#if os(Linux)
let uiTargets: [Target] = []
let coreDeps: [Target.Dependency] = ["CSQLite"]
#else
let uiTargets: [Target] = [
    .target(name: "OmaspoolApp", dependencies: ["OmaspoolCore"],
            path: "Sources/OmaspoolApp",
            resources: [.process("Resources")]),
    .target(name: "CaptureShareExtension", dependencies: ["OmaspoolCore"],
            path: "Sources/CaptureShareExtension"),
    .target(name: "CaptureWidgets", dependencies: ["OmaspoolCore"],
            path: "Sources/CaptureWidgets"),
]
let coreDeps: [Target.Dependency] = ["CSQLite"]
#endif

#if os(Linux)
let products: [Product] = [
    .library(name: "OmaspoolCore", targets: ["OmaspoolCore"]),
]
#else
let products: [Product] = [
    .library(name: "OmaspoolCore", targets: ["OmaspoolCore"]),
    .library(name: "OmaspoolApp", targets: ["OmaspoolApp"]),
]
#endif

let package = Package(
    name: "Omaspool",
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
        .target(name: "OmaspoolCore", dependencies: coreDeps,
                path: "Sources/OmaspoolCore"),
        .testTarget(name: "OmaspoolCoreTests", dependencies: ["OmaspoolCore"],
                    path: "Tests/OmaspoolCoreTests"),
    ] + uiTargets
)
