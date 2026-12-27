// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LegacyStore",
    platforms: [.macOS("14.4")],
    products: [.library(name: "LegacyStore", targets: ["LegacyStore"])],
    targets: [
        .target(name: "LegacyStore", swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(
            name: "LegacyStoreTests",
            dependencies: ["LegacyStore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ]
)
