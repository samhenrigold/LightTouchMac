// swift-tools-version: 6.2
// OfflineChecks: Swift Testing over code that lives in the app's executable targets (the app, the helper, the services
// worker), which no package exports. Each fixture target under Sources/ holds symlinks to the production files it
// tests, compiled whole, beside the stand-ins for what those files reach into (the hub classes, the C library);
// OfflineTests drives them. No window is ordered in, no emulator runs. The Unit test plan runs it.
import PackageDescription

let settings: [SwiftSetting] = [
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances")
]

/// The vendored, patched libimobiledevice and libplist headers (build/vendor, the link scripts/vendor-check points at
/// the current pins' vendor directory), for the modules that import the engine.
let vendorInclude = Context.packageDirectory + "/../../build/vendor/include"
let imobiledevice = ["-Xcc", "-I" + vendorInclude]

let package = Package(
    name: "OfflineChecks",
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(path: "../../Packages/HostRuntime"),
        .package(path: "../../Packages/DeviceRuntime"),
        .package(path: "../../Packages/DeviceServices")
    ],
    targets: [
        // The helper's (LightTouchDevice's) own code that stands alone: the libqemu binding.
        .target(
            name: "Helper",
            dependencies: [
                .product(name: "DeviceRuntime", package: "DeviceRuntime"),
                .product(name: "HostRuntime", package: "HostRuntime")
            ],
            swiftSettings: settings
        ),
        // The helper's servers for its guest, the web proxy and Siri's (WebProxy.swift and SiriServer.swift with what they
        // reach: GuestTLS.c as CGuestTLS for its bridging header), compiled as the helper target is, nonisolated in Swift 6.
        .target(name: "CGuestTLS"),
        .target(
            name: "HelperProxy",
            dependencies: [
                "CGuestTLS",
                .product(name: "DeviceRuntime", package: "DeviceRuntime"),
                .product(name: "HostRuntime", package: "HostRuntime")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6), .unsafeFlags(["-Xfrontend", "-import-module", "-Xfrontend", "CGuestTLS"])
            ]
        ),
        // The services helper's engine (LightTouchServices/Engine) over a libimobiledevice of the tests' own
        // (tests/fixtures/imobiledevice-fake.swift), with the vendored libimobiledevice's headers.
        .target(
            name: "CIMobileDevice",
            cSettings: [.unsafeFlags(["-I" + vendorInclude])]
        ),
        .target(
            name: "Engine",
            dependencies: ["CIMobileDevice", .product(name: "HostServiceWire", package: "DeviceServices")],
            swiftSettings: settings + [
                .unsafeFlags(imobiledevice + ["-Xfrontend", "-import-module", "-Xfrontend", "CIMobileDevice"])
            ]
        ),
        // A private home and app state for the test process (LightTouchCore's own, Tests/TestIsolation).
        .target(name: "OfflineIsolation"),
        .testTarget(
            name: "OfflineTests",
            dependencies: [
                "Engine", "Helper", "HelperProxy", "OfflineIsolation",
                .product(name: "DeviceRuntime", package: "DeviceRuntime")
            ],
            swiftSettings: settings + [.unsafeFlags(imobiledevice)]
        )
    ],
    swiftLanguageModes: [.v5]
)
