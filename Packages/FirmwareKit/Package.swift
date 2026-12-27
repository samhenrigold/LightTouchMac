// swift-tools-version: 6.0
// FirmwareKit: IPSW -> emulated device preparation.
// Dependencies are pinned to exact versions, with their licenses in build-support/dependencies.json.
import PackageDescription

let package = Package(
    name: "FirmwareKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "FirmwareKit", targets: ["FirmwareKit"]),
        .library(name: "FirmwareSchema", type: .static, targets: ["FirmwareSchema"]),
        .executable(name: "firmwarekit", targets: ["FirmwareKitCLI"])
    ],
    dependencies: [
        .package(path: "../HostRuntime"),
        .package(path: "../ZipArchive"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.2"),
        .package(url: "https://github.com/mtgto/Unrar.swift.git", exact: "0.5.4"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/apple/swift-binary-parsing.git", exact: "0.0.4")
    ],
    targets: [
        .target(
            name: "FirmwareSchema",
            dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .target(name: "CActivation", cSettings: [.define("LT_ACTIVATION_LIBRARY")]),
        .target(name: "CSQLiteDefense", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(
            name: "FirmwareKit",
            dependencies: [
                "CActivation", "CSQLiteDefense", "FirmwareSchema", "HostRuntime", "ZipArchive",
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "Unrar", package: "Unrar.swift"),
                .product(name: "BinaryParsing", package: "swift-binary-parsing")
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .executableTarget(
            name: "FirmwareKitCLI",
            dependencies: [
                "FirmwareKit", "HostRuntime", .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),
        .testTarget(
            name: "FirmwareKitTests",
            dependencies: ["FirmwareKit", "FirmwareSchema", "CSQLiteDefense", "HostRuntime", "ZipArchive"],
            exclude: ["iboot-trees"]  // KBootIBootTests reads them from the source tree
        )
    ]
)
