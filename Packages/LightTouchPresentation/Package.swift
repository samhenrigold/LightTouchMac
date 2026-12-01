// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LightTouchPresentation",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "LightTouchPresentation", targets: ["LightTouchPresentation"])
    ],
    dependencies: [
        .package(path: "../DeviceRuntime"),
        .package(path: "../FirmwareKit"),
        .package(path: "../HostRuntime"),
        .package(path: "../LegacyStore"),
        .package(path: "../LightTouchCore"),
        .package(path: "../ZipArchive")
    ],
    targets: [
        .target(
            name: "LightTouchPresentation",
            dependencies: [
                .product(name: "DeviceRuntime", package: "DeviceRuntime"),
                .product(name: "FirmwareSchema", package: "FirmwareKit"),
                .product(name: "HostRuntime", package: "HostRuntime"),
                .product(name: "LegacyStore", package: "LegacyStore"),
                .product(name: "LightTouchCore", package: "LightTouchCore"),
                .product(name: "ZipArchive", package: "ZipArchive")
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "LightTouchPresentationTests",
            dependencies: [
                "LightTouchPresentation",
                .product(name: "FirmwareSchema", package: "FirmwareKit"),
                .product(name: "HostRuntime", package: "HostRuntime"),
                .product(name: "LegacyStore", package: "LegacyStore"),
                .product(name: "LightTouchCore", package: "LightTouchCore")
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ]
)
