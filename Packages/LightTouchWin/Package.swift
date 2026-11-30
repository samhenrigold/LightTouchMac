// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LightTouchWin",
    platforms: [.macOS("14.4")],
    products: [
        .executable(name: "LightTouchWin", targets: ["LightTouchWin"])
    ],
    dependencies: [
        .package(path: "../FirmwareKit"),
        .package(path: "../HostRuntime"),
        .package(path: "../LightTouchCore"),
        .package(path: "../LightTouchPresentation")
    ],
    targets: [
        .target(
            name: "CWinRT",
            linkerSettings: [.linkedLibrary("ole32"), .linkedLibrary("runtimeobject")]
        ),
        .target(
            name: "CWinUIHelper",
            linkerSettings: [.linkedLibrary("ole32")]
        ),
        .target(
            name: "WindowsFoundation",
            dependencies: ["CWinRT"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "UWP",
            dependencies: ["CWinRT", "WindowsFoundation"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "WinAppSDK",
            dependencies: ["CWinRT", "WindowsFoundation", "UWP"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "WinUI",
            dependencies: ["CWinRT", "WindowsFoundation", "UWP", "WinAppSDK"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "LightTouchWin",
            dependencies: [
                "CWinRT",
                "CWinUIHelper",
                "WindowsFoundation",
                "UWP",
                "WinAppSDK",
                "WinUI",
                .product(name: "FirmwareSchema", package: "FirmwareKit"),
                .product(name: "HostRuntime", package: "HostRuntime"),
                .product(name: "LightTouchCore", package: "LightTouchCore"),
                .product(name: "LightTouchPresentation", package: "LightTouchPresentation")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
