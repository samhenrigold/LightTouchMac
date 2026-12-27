// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [
    .library(name: "DeviceRuntime", type: .static, targets: ["DeviceRuntime"])
]
var targets: [Target] = [
    .target(name: "LTMLinkC", publicHeadersPath: "."),
    .target(name: "DeviceRuntime", dependencies: ["HostRuntime", "LTMLinkC"]),
    .executableTarget(name: "RendezvousTestPeer", dependencies: ["LTMLinkC"])
]
var testDependencies: [Target.Dependency] = ["DeviceRuntime", "RendezvousTestPeer"]

#if !os(macOS)
    products.append(.executable(name: "LightTouchDevice", targets: ["LightTouchDeviceHelper"]))
    targets.append(
        .executableTarget(
            name: "LightTouchDeviceHelper",
            dependencies: ["DeviceRuntime", "HostRuntime", "LTMLinkC"],
            linkerSettings: [
                .unsafeFlags(
                    ["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"],
                    .when(platforms: [.windows])
                )
            ]
        )
    )
    // Windows: linked into the test bundle, the helper brings its /ENTRY along and the bundle has no main. The tests
    // start the built program instead (swift build --product LightTouchDevice first, as CI does).
    #if !os(Windows)
        testDependencies.append("LightTouchDeviceHelper")
    #endif
#endif

targets.append(.testTarget(name: "DeviceRuntimeTests", dependencies: testDependencies))

let package = Package(
    name: "DeviceRuntime",
    platforms: [.macOS(.v13)],
    products: products,
    dependencies: [.package(path: "../HostRuntime")],
    targets: targets
)
