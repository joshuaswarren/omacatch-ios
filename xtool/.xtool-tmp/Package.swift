// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "OmacatchApp-Builder",
    platforms: [
        .iOS("17.0"),
    ],
    dependencies: [
        .package(name: "RootPackage", path: "../.."),
    ],
    targets: [
        .executableTarget(
    name: "OmacatchApp-App",
    dependencies: [
        .product(name: "OmacatchApp", package: "RootPackage"),
    ],
    linkerSettings:         [
            .unsafeFlags([
                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
            ]),
        ]
)
    ]
)
