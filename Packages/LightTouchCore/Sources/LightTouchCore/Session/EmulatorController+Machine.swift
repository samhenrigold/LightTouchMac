import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import Observation

extension EmulatorController {
    // MARK: - Options
    public var localNetworkEnabled: Bool { options.localNetworkEnabled }
    public func toggleLocalNetwork() { options.toggleLocalNetwork() }
    public var microphoneEnabled: Bool { options.microphoneEnabled }
    public func toggleMicrophone() { options.toggleMicrophone() }
    public var cameraEnabled: Bool { options.cameraEnabled }
    public func toggleCamera() { options.toggleCamera() }
    public var debugPortEnabled: Bool { options.debugPortEnabled }
    public func toggleDebugPort() { options.toggleDebugPort() }
    public var debugSocket: String? { options.debugSocket }
    public var lldbAttachCommand: String? { options.lldbAttachCommand }

    // MARK: - Guest package
    public var guestOffer: GuestPackage.Offer? { guestPackage.offer }
    public var guestToolsStatus: GuestPackage.Status { guestPackage.status }
    public func startGuestPackageWatch() { guestPackage.start() }
    private var recordURL: URL { guestPackage.recordURL }
    public var lock: DeviceLock? { guestPackage.lock }

    /// View ▸ Free-Form Screen (issue #21): the record's `panel`, read fresh and written back ("WxH" as the panel
    /// scans; nil, the shipped panel). With `restart`, a running device stops (Stop's hard halt) and a fresh helper
    /// boots on it, since the guest takes its screen size at boot. Returns whether that restart is under way.
    public func setPanel(_ panel: String?, restart: Bool) -> Bool {
        guard var record = try? DeviceInstance.read(recordURL) else { return false }
        if record.panel != panel {
            record.panel = panel
            do {
                try record.write(state: stateDir)
                DeviceLibrary.shared.reload()
            } catch {
                logEvent("display: could not record panel \(panel ?? "native"): \(error.localizedDescription)")
                return false
            }
        }
        instance.panel = panel
        guard restart, canStop else { return false }
        logEvent("display: restarting \(instance.name) at panel \(panel ?? "native")")
        let halt = halt()
        Task { [weak self] in
            guard await halt.value else {
                logEvent("display: the helper didn't stop; not restarting at the new panel")
                self?.onRestartRefused?()
                return
            }
            self?.onRestartRequested?()
        }
        return true
    }

    // MARK: - Machine control
    //
    // pause() and resume() are MachineHost's; Restart and Power On are BootCycle's.
    public var poweringOn: Bool { cycle.poweringOn }
    /// Restart the guest, its filesystem synced first.
    public func reset() { cycle.reset() }
    /// Retain the QEMU main loop at guest power-off; a reset can cold boot it
    /// again without reinitializing QEMU or opening a second NAND writer.
    @discardableResult public func powerOff() -> Task<Bool, Never> { ladder.forceStop() }
    public func powerOn() { cycle.powerOn() }

    public var isReleased: Bool { stopped || releasing }
    public func syncGuest() async throws { try await guestAgent.sync() }
    /// Everything one boot learned about its guest: each boot begins with none of it and each ending drops it
    /// (state audit A-12, A-13), so a dead device never draws as asleep and a Restart never inherits the last boot's
    /// connection issue or its Setup.
    public func forgetBootFacts() {
        didSweepStaging = false
        recovery.forget()
        foreground.forget()
        isSleeping = false
        deviceReachable = nil
        reachableSince = nil
        agentStatus = 0
        agentStaleSince = nil
        tweaks.forgetBoot()
        accessibilityOn = nil
        readSetupExpectation()
    }
    public func endBoot(_ end: BootEnd) { bootWatch.endBoot(end) }

    public func startForegroundWatch() { foreground.start() }
    public var overlay: URL { overlayURL }
    public func foregroundApp() async throws -> (bundleID: String, name: String?) {
        let app = try await guest.foreground()
        if app.bundleID != frontBundleID {
            frontBundleID = app.bundleID
            EmulatorHostServices.current.frontApp(app.bundleID, analyticsParameters)
        }
        return app
    }
    public func applyWebProxy(since applied: Int?, generation: Int) async throws -> Int? {
        try await proxy.apply(
            since: applied,
            isCurrent: { generation == self.bootGeneration },
            setUp: { enabled in
                try await WebProxySetup(
                    services: self.services,
                    guest: self.guest,
                    proxyDirectory: self.proxyDirectory,
                    stoppedTrust: self.trustsStopped
                        ? (self.instance.paths.directory, self.instance.storage.key) : nil,
                    iosVersion: self.iosVersion,
                    reportParameters: self.analyticsParameters
                )
                .configure(enabled: enabled)
            }
        )
    }
    public func setupFinished(generation: Int) { timeZone.schedule(generation: generation) }
    public func applyTweaks(generation: Int) async throws {
        let simulated = tweaks.simulatesLocation
        try await tweaks.apply(guest: guest, isCurrent: { generation == self.bootGeneration })
        // iOS set its zone to the place's, and keeps it: the Mac's again.
        if simulated, !tweaks.simulatesLocation { resyncTimeZone() }
        if let services = try? services { await tweaks.mountDeveloperImage(services: services) }
    }

    public var tweaksCannotWait: Bool { tweaks.cannotWait }

    /// Guest audio for a recording (ScreenMovieWriter). Its clock is the
    /// dylib's: monotonic seconds since the capture started.
    public func startAudioCapture() async throws -> GuestAudioCapture {
        guard let link, !isDead else { throw CaptureError.failed("The device is not ready to record audio.") }
        let origin = ProcessInfo.processInfo.systemUptime
        let capture = GuestAudioCapture(
            clock: { ProcessInfo.processInfo.systemUptime - origin },
            stop: { generation in link.send(.audioStop(generation: generation)) }
        )
        audioSink = { [weak capture] event in capture?.receive(event) }
        guard case .audio(let generation) = try await link.request(.audioStart) else {
            throw CaptureError.failed("The device is not ready to record audio.")
        }
        capture.begin(generation: generation)
        return capture
    }

    // MARK: - Device storage paths

    public var overlayURL: URL { instance.paths.overlay }

    public static let haltBudget: TimeInterval = ShutdownLadder.Budgets().halt
    /// The quit backstop: the halt, then the kill, then the services worker.
    public static let stopBudget: TimeInterval = ShutdownLadder.Budgets().stop
    public var shuttingDown: Bool { ladder.shuttingDown }
    public var halting: Bool { ladder.halting }
    /// A live helper whose VM can be stopped, including mid-boot.
    public var canStop: Bool { ladder.canStop }
    /// Force Stop: Stop's hard halt, also while a Shut Down is under way (one the guest never finishes).
    public var canForceStop: Bool { ladder.canForceStop }
    public var canShutDown: Bool { ladder.canShutDown }
    public var isShuttingDownCleanly: Bool { ladder.isShuttingDownCleanly }
    /// The guest powers itself off, as the slider does; the helper stays, powered off.
    @discardableResult public func shutDown() -> Task<ShutdownOutcome, Never> { ladder.shutDown() }
    /// `completion(true)` iff the helper is gone.
    @discardableResult public func halt() -> Task<Bool, Never> { ladder.halt() }
    public func willStop() {
        AppInstaller.discard(for: instance.id)
        stopTimeZoneSync()
    }

    public func requestFactoryReset() { eraser.request() }
    public var eraseTargets: DeviceErase.Targets { DeviceErase.Targets(instance) }
    public func discardInstalls() { AppInstaller.discard(for: instance.id) }
    public func stopGuestWatches() {
        foreground.stop()
        rotation.stopWatching()
    }
    public func restart() { onRestartRequested?() }
}
