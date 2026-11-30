import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import Observation

extension EmulatorController {
    // MARK: - App management
    public var canManageApps: Bool { apps.canManageApps }
    public var canReachDevice: Bool { apps.canReachDevice }
    public var canQueueInstall: Bool { apps.canQueueInstall }
    public var isInstalling: Bool { apps.isInstalling }
    public var restartingSpringBoard: Bool { apps.restartingSpringBoard }
    /// The usbmuxd socket to talk to this device on, for the long-lived
    /// notification_proxy watcher (which owns its own session, not a gated one).
    public var usbmuxSession: String? { usbmux.session?.clientSocket }

    /// The guest agent through this device's helper, and the app's operations on it.
    public var guestAgent: GuestAgent { GuestAgent(link: link, cache: agentCache) }
    public var guest: GuestServices { GuestServices(agent: guestAgent, packaged: status?.guestPackage != nil) }
    public var services: DeviceServices { get throws { try apps.services } }
    public var installPipeline: AppInstallPipeline { get throws { try apps.installPipeline } }
    public func deviceReady() async -> Bool { await apps.deviceReady() }
    public func checkDeviceConnection() async throws { try await apps.checkDeviceConnection() }
    public func restartSpringBoard() async throws { try await apps.restartSpringBoard() }
    public var hasSpringBoardServices: Bool { apps.hasSpringBoardServices }
    public func waitForSpringBoard(agentCounts: Bool = false) async throws {
        try await apps.waitForSpringBoard(agentCounts: agentCounts)
    }
    public func install(
        _ ipa: URL,
        placeholderRaised: Bool = false,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> String {
        try await apps.install(ipa, placeholderRaised: placeholderRaised, progress: progress)
    }
    #if os(macOS)
        public func importMedia(
            _ media: PreparedMedia,
            progress: @escaping @Sendable (Double) -> Void,
            willCommit: () -> Void
        ) async throws {
            try await apps.importMedia(media, progress: progress, willCommit: willCommit)
        }
    #endif

    /// The guest's orientation in degrees; nil when this image has no agent.
    /// Failures must not start a second transport.
    public func guestOrientation() async throws -> Int? {
        _ = try services
        guard guestAgent.status != 0 else { return nil }
        return try await guestAgent.orientation()
    }
    public func interfaceOrientation() async throws -> Int { try await services.interfaceOrientation() }
    public var reportedInterfaceOrientation: Int? {
        guestAgent.report.flatMap { $0.isAnswering ? $0.interfaceOrientation : nil }
    }

    /// This device's firmware, from its catalog entry: what an app's minimum
    /// iOS and architecture are checked against.
    private var catalogEntry: FirmwareCatalog.Entry? { FirmwareCatalog.bundled.entry(id: instance.firmware) }
    public var iosVersion: String { catalogEntry?.version ?? "3.1.3" }
    /// "iPod2,1": the model Legacy Store judges apps for, with iosVersion.
    public var productType: String? { catalogEntry?.productType }
    public var guestArch: String { catalogEntry?.recipe?.guest?.arch ?? profile.arch }
    /// What the media gate reads (MediaSupport).
    public var mediaFirmware: MediaSupport.Firmware {
        MediaSupport.Firmware(
            version: iosVersion,
            name: (["iOS \(iosVersion)"] + [catalogEntry?.prereleaseBadge].compactMap { $0 }).joined(separator: " "),
            media: catalogEntry?.media ?? [],
            prerelease: catalogEntry?.prerelease != nil
        )
    }

    // MARK: - Accessibility (Device ▸ Accessibility)

    /// Why this device has no accessibility features; nil where it has them.
    public var accessibilityUnavailable: String? {
        AccessibilityFeature.unavailableReason(board: profile, version: iosVersion)
    }

    /// Reads what the guest has on (its agent), then `done`; a guest without an agent leaves the check marks off.
    public func readAccessibility(_ done: @escaping @MainActor () -> Void = {}) {
        guard isRunning, accessibilityUnavailable == nil, guestAgent.status == 1,
            let services = try? services
        else { return }
        let (guest, version) = (guest, iosVersion)
        Task {
            guard let on = try? await services.accessibility(guest: guest, version: version) else { return }
            accessibilityOn = on
            done()
        }
    }

    /// Turns `feature` on or off as iTunes did; the guest's state is read back once SpringBoard has applied it.
    public func setAccessibility(_ feature: AccessibilityFeature, on: Bool) async throws {
        try await services.setAccessibility(feature, on: on)
        var now = accessibilityOn ?? []
        if on { now.insert(feature) } else { now.remove(feature) }
        accessibilityOn = now
        logEvent("accessibility: \(feature) \(on ? "on" : "off")")
        try? await Task.sleep(for: .seconds(3))
        readAccessibility()
    }

    // MARK: - Activation (prepared offline, completed and verified per boot)
    public func activationState() async -> String? { await (try? services)?.activationState() }
    public func finishActivation() async throws { try await services.finishActivation() }
    public func installProxyReady() async -> Bool { await (try? services)?.installProxyReady() == true }

    // launchApp(_:) is AppLaunchHost's: a sleeping display is woken first.
    public var displaySleeping: Bool? { status?.displaySleeping }
    public func checkServices() throws { _ = try services }
    public func launchInGuest(_ bundleID: String) async throws { try await guest.launch(bundleID) }
}

extension EmulatorController: InstallDevice {
    #if os(macOS)
        public func prepareMedia(_ source: URL) async throws -> PreparedMedia {
            try await PreparedMedia.prepare(source, profile: profile)
        }
    #endif

    public func installPlaceholder(_ action: String, bundleID: String, after previous: Task<Void, Never>?) -> Task<
        Void, Never
    >? {
        (try? installPipeline)?.installPlaceholder(action, bundleID: bundleID, after: previous)
    }

    public func uninstall(_ bundleID: String) async throws { try await services.uninstall(bundleID) }

    public func present(_ error: Error, in window: AnyObject?) {
        EmulatorHostServices.current.presentInstallError(error, window)
    }

    public func warnMayNotLaunch(_ appName: String, in window: AnyObject?) {
        EmulatorHostServices.current.warnAppMayNotLaunch(appName, iosVersion, window)
    }
}
