// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LegacyStore",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "LegacyStore", targets: ["LegacyStore"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.0.3")
    ],
    targets: [
        .target(
            name: "LegacyStore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto")
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "LegacyStoreTests",
            dependencies: ["LegacyStore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ]
)
