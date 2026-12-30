import Foundation
import HostRuntime

/// Host-specific vibration motor audio playback (e.g. AVFoundation on macOS).
@MainActor public protocol HostVibrationSink: AnyObject {
    func update(running: Bool, pulses: UInt64)
    func stop()
}

/// Platform-specific services injected into `EmulatorController` by the host frontend at startup.
/// Defaults are no-ops so headless callers, tests, and new frontends work out of the box.
@MainActor public struct EmulatorHostServices {
    public var signal: (_ name: String, _ parameters: [String: String], _ value: Double?) -> Void
    public var fault: (_ name: String, _ parameters: [String: String]) -> Void
    public var failure: (_ name: String, _ error: Error?, _ parameters: [String: String]) -> Void
    public var breadcrumb: (_ message: String) -> Void
    public var frontApp: (_ bundleID: String, _ parameters: [String: String]) -> Void
    public var freeSpace: () -> String
    public var makeVibrationSink: () -> (any HostVibrationSink)?
    public var onGuestPasteboard: (_ text: String, _ controller: EmulatorController) -> Void
    public var presentInstallError: (_ error: Error, _ window: AnyObject?) -> Void
    public var warnAppMayNotLaunch: (_ appName: String, _ iosVersion: String, _ window: AnyObject?) -> Void
    public var firmwareJob: (_ firmwareID: String) -> FirmwareJob?
    public var resolveNetworkAccess: (_ profile: Board) -> Bool
    /// The boot as built, before the helper takes it: a headless caller sends its sound to a file here.
    public var bootConfiguration: (_ built: BootConfig) -> BootConfig
    /// Registers host sleep/wake observers and returns a cancellation closure invoked in `deinit`.
    public var observeHostSleep:
        (
            _ onWillSleep: @escaping @MainActor () -> Void,
            _ onDidWake: @escaping @MainActor () -> Void
        ) -> (@Sendable () -> Void)

    public init(
        signal: @escaping (_ name: String, _ parameters: [String: String], _ value: Double?) -> Void = { _, _, _ in },
        fault: @escaping (_ name: String, _ parameters: [String: String]) -> Void = { _, _ in },
        failure: @escaping (_ name: String, _ error: Error?, _ parameters: [String: String]) -> Void = { _, _, _ in },
        breadcrumb: @escaping (_ message: String) -> Void = { _ in },
        frontApp: @escaping (_ bundleID: String, _ parameters: [String: String]) -> Void = { _, _ in },
        freeSpace: @escaping () -> String = { "" },
        makeVibrationSink: @escaping () -> (any HostVibrationSink)? = { nil },
        onGuestPasteboard: @escaping (_ text: String, _ controller: EmulatorController) -> Void = { _, _ in },
        presentInstallError: @escaping (_ error: Error, _ window: AnyObject?) -> Void = { _, _ in },
        warnAppMayNotLaunch: @escaping (_ appName: String, _ iosVersion: String, _ window: AnyObject?) -> Void = {
            _, _, _ in
        },
        firmwareJob: @escaping (_ firmwareID: String) -> FirmwareJob? = { _ in nil },
        resolveNetworkAccess: @escaping (_ profile: Board) -> Bool = { _ in true },
        bootConfiguration: @escaping (_ built: BootConfig) -> BootConfig = { $0 },
        observeHostSleep:
            @escaping (
                _ onWillSleep: @escaping @MainActor () -> Void,
                _ onDidWake: @escaping @MainActor () -> Void
            ) -> (@Sendable () -> Void) = { _, _ in {} }
    ) {
        self.signal = signal
        self.fault = fault
        self.failure = failure
        self.breadcrumb = breadcrumb
        self.frontApp = frontApp
        self.freeSpace = freeSpace
        self.makeVibrationSink = makeVibrationSink
        self.onGuestPasteboard = onGuestPasteboard
        self.presentInstallError = presentInstallError
        self.warnAppMayNotLaunch = warnAppMayNotLaunch
        self.firmwareJob = firmwareJob
        self.resolveNetworkAccess = resolveNetworkAccess
        self.bootConfiguration = bootConfiguration
        self.observeHostSleep = observeHostSleep
    }

    public static var current = EmulatorHostServices()
}
