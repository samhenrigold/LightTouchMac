// swift-tools-version: 6.0
// ZipArchive: unified cross-platform ZIP / ZIP64 reader and writer backed by zlib
// across macOS, Linux, and Windows.
import PackageDescription

let package = Package(
    name: "ZipArchive",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ZipArchive", targets: ["ZipArchive"])
    ],
    targets: [
        .target(
            name: "CZipZlib",
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "ZipArchive",
            dependencies: [
                .target(name: "CZipZlib", condition: .when(platforms: [.linux, .windows, .android, .openbsd]))
            ]
        ),
        .testTarget(
            name: "ZipArchiveTests",
            dependencies: ["ZipArchive"]
        )
    ]
)
