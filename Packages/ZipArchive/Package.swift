// swift-tools-version: 6.0
// ZipArchive: a ZIP / ZIP64 reader and writer on zlib.
import PackageDescription

let package = Package(
    name: "ZipArchive",
    platforms: [.macOS(.v13)],
    products: [.library(name: "ZipArchive", targets: ["ZipArchive"])],
    targets: [
        .target(name: "ZipArchive", linkerSettings: [.linkedLibrary("z")]),
        .testTarget(name: "ZipArchiveTests", dependencies: ["ZipArchive"])
    ]
)
