// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "LightTouchGTK",
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(url: "https://codeberg.org/aparoksha/adwaita-swift", branch: "main"),
        .package(path: "../DeviceRuntime"),
        .package(path: "../FirmwareKit"),
        .package(path: "../HostRuntime"),
        .package(path: "../LegacyStore"),
        .package(path: "../LightTouchCore"),
        .package(path: "../LightTouchPresentation")
    ],
    targets: [
        .systemLibrary(
            name: "CAdwaita",
            pkgConfig: "libadwaita-1",
            providers: [.apt(["libadwaita-1-dev", "libgtk-4-dev"])]
        ),
        .target(
            name: "CGtkShim",
            dependencies: ["CAdwaita"]
        ),
        .executableTarget(
            name: "LightTouchGTK",
            dependencies: [
                "CGtkShim",
                .product(name: "Adwaita", package: "adwaita-swift"),
                .product(name: "DeviceRuntime", package: "DeviceRuntime"),
                .product(name: "FirmwareSchema", package: "FirmwareKit"),
                .product(name: "HostRuntime", package: "HostRuntime"),
                .product(name: "LegacyStore", package: "LegacyStore"),
                .product(name: "LightTouchCore", package: "LightTouchCore"),
                .product(name: "LightTouchPresentation", package: "LightTouchPresentation")
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ]
)
