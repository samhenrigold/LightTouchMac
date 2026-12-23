// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LightTouchSwiftBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LightTouchSwiftBridge", type: .dynamic, targets: ["LightTouchSwiftBridge"])
    ],
    dependencies: [
        .package(path: "../../Packages/DeviceRuntime"),
        .package(path: "../../Packages/FirmwareKit"),
        .package(path: "../../Packages/HostRuntime"),
        .package(path: "../../Packages/LegacyStore"),
        .package(path: "../../Packages/LightTouchCore"),
        .package(path: "../../Packages/LightTouchPresentation"),
        .package(path: "../../Packages/ZipArchive")
    ],
    targets: [
        .target(
            name: "LightTouchSwiftBridge",
            dependencies: [
                .product(name: "DeviceRuntime", package: "DeviceRuntime"),
                .product(name: "FirmwareSchema", package: "FirmwareKit"),
                .product(name: "HostRuntime", package: "HostRuntime"),
                .product(name: "LegacyStore", package: "LegacyStore"),
                .product(name: "LightTouchCore", package: "LightTouchCore"),
                .product(name: "LightTouchPresentation", package: "LightTouchPresentation"),
                .product(name: "ZipArchive", package: "ZipArchive")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
