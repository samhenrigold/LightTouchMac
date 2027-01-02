import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import Observation

extension EmulatorController {
    /// Why the helper died, for the row and the dead overlay.
    public var deathReason: String? { bootWatch.deathReason }
    public func failBoot(_ error: Error) {
        EmulatorHostServices.current.failure("Device.bootFailed", error, analyticsParameters)
        bootWatch.failBoot(error)
    }
    public func startBootWatch() { bootWatch.start() }
    public func abortBoot(_ reason: String) { bootWatch.abort(reason) }

    /// iOS is up: lockdown answered (the helper's uiReady is QEMU's display, lit
    /// by iBoot too). Without a USB bridge (--no-appsync) painting has to do.
    public var bootFinished: Bool { deviceReachable == true || (usbmux.session == nil && state == .running) }

    /// Status is read from the helper's shared block: the old per-frame poll,
    /// now on its own timer so a hidden device (no display link) still flips
    /// booting -> running, notices storage failures and its power-off.
    /// 30 Hz while the screen is on show, 4 Hz otherwise.
    public func startStatusPoll() {
        statusTimer?.invalidate()
        let interval = HostPower.pollInterval(screenVisible: screenVisible)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollStorageFailure() }
        }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    /// The window shows this device's screen (DisplayView: on screen, not occluded, minimized or hidden).
    /// Hidden, the helper publishes a few frames a second and lets the Mac idle-sleep, and the status poll slows.
    public var screenVisible: Bool {
        get { hostPower.screenVisible }
        set { hostPower.screenVisible = newValue }
    }

    /// Restart, Delete, Prepare Again and file system edits: stop this device's tasks and usbmuxd, halt its helper
    /// (stop()'s SIGTERM: a guest that powered off quits at once, a running one is paused, flushed and quit), kill it
    /// if it outlives the halt budget, and wait until it is gone. False if it would not exit. Both signals are the
    /// app's, so the exit reads as stopped, not as a crash (issue 109's Recent errors).
    public func release() async -> Bool {
        releasing = true
        stop()
        guard let process, process.link.pid > 0 else {
            await workers.awaitTeardown(budget: ladder.budgets.serviceTeardown)
            return true
        }
        var exited = await process.waitForExit(timeout: ladder.budgets.halt)
        if !exited {
            logEvent("release: the device helper did not exit in \(Int(ladder.budgets.halt)) s; killing it")
            EmulatorHostServices.current.fault("Device.releaseTimedOut", analyticsParameters)
            process.kill()
            exited = await process.waitForExit(timeout: ladder.budgets.kill)
        }
        await workers.awaitTeardown(budget: ladder.budgets.serviceTeardown)
        return exited
    }

    /// The iPod machine has the guest agent's channel; a stock iPad has none,
    /// so its media import and agent extras are skipped.
    public var hasGuestTools: Bool { profile.hasGuestTools }

    public func stopTimeZoneSync() { timeZone.stop() }
    public func startTimeZoneSync() { timeZone.start() }
    public func setGuestTimeZone(_ identifier: String) async throws {
        // A pinned clock (a dated beta, or Tweaks' Time Machine) is the guest's own: the Mac's would undo it.
        let dated = lock?.pinsClock == true || tweaks.bootClock != nil
        // Put somewhere by its user, it may keep that place's zone.
        let placed =
            tweaks.settings.applied(version: iosVersion).location != nil
            || profile.hasGPS && carrierSettings.location != .mac
        try await services.setTimeZone(identifier, keepClock: dated, guest: placed ? nil : guest, region: .mac)
    }

    /// App quit (after the clean shutdowns) and restarts. The helper gets
    /// SIGTERM: a guest that already powered off quits at once; one that
    /// didn't gets the helper's own bounded clean shutdown after we are gone.
    public func ensureUSBMux() { usbmux.ensureRunning() }

    public func publishDeveloperConnection() {
        guard GuestDeveloperTools.supports(build: instance.firmware.split(separator: "-").last.map(String.init) ?? "")
        else { return }
        guard let socket = usbmux.session?.clientSocket else { return }
        do {
            try DeveloperConnectionProfile.publish(
                instance: instance.id,
                session: bootScope.id,
                socket: socket,
                udid: guestUDID
            )
        } catch { logEvent("developer access: \(error.localizedDescription)") }
    }

    private func retireDeveloperConnection() {
        DeveloperConnectionProfile.retire(instance: instance.id, session: bootScope.id)
    }

    public func retireBoot() {
        guard !bootScope.retired else { return }
        let endpoint = try? services
        retireDeveloperConnection()
        stopTimeZoneSync()
        bootScope.retire()
        workers.chain { await endpoint?.stopWorker() }
    }

    public func stop() {
        stopped = true
        retireBoot()  // cancels every task of this boot (BootSessionScope)
        statusTimer?.invalidate()
        statusTimer = nil
        updateVibration(nil)
        process?.terminate()
        fileWatch = nil
        // Unlink the owned FIFO paths now, keeping readers alive until the
        // helper is finished writing.
        serialCapture?.removeEndpoints()
        usbmux.stop()
        removeSockets()
    }

    /// The boot's web proxy and debug port sockets (usbmuxd's go in usbmux.stop()): a listener keeps its socket open
    /// after its path is gone, and the paths pile up otherwise (HelperSandbox's folder isn't purged).
    private func removeSockets() {
        proxy.forgetEndpoint()
        _ = options.chooseDebugSocket(booting: false)
    }

    /// Booting and recording: a notice (non-blocking) below 2 GB free, gone once there's room.
    /// The volume query (CacheDelete, ~0.1 s) runs off the main thread.
    public func warnIfLowOnSpace() {
        let stateDir = stateDir
        Task {
            let warning = await Self.lowSpaceWarning(at: stateDir)
            if let warning { reportDeviceNotice(warning, for: .lowSpace) } else { resolveDeviceNotice(for: .lowSpace) }
        }
    }
    @concurrent public nonisolated static func unpackGuestTools() async { _ = Bundled.guestRoot }
    @concurrent private nonisolated static func lowSpaceWarning(at url: URL) async -> String? {
        IPSWStore.lowSpaceWarning(at: url)
    }

    /// Whether a helper's death during startup should trip CrashGuard's ANGLE fallback (unexpected exit or closed link
    /// after `.boot` was built with ANGLE, and not a user stop, abort, or preparation/admission failure).
    public static func shouldFallbackFromANGLE(
        guardsANGLE: Bool,
        halting: Bool,
        shuttingDown: Bool,
        isDead: Bool,
        deathReason: String?,
        death: DeviceProcessDeath?
    ) -> Bool {
        guard guardsANGLE, !halting, !shuttingDown, !isDead, deathReason == nil else { return false }
        switch death {
        case .unexpected, .startFailed(.closed): return true
        default: return false
        }
    }

    /// The helper is gone (QEMU returned, it crashed or was killed). Flip to
    /// `.dead`; the window shows a Restart overlay, and the other devices keep running.
    /// If the helper crashed during startup on ANGLE, CrashGuard switches to Legacy OpenGL and restarts once.
    public func helperDied(_ reason: String) {
        var parameters = analyticsParameters
        parameters["exit"] = process?.exitStatus
        // a boot that ended before iOS answered (a stop, a quit, a timeout): how far it got
        if reachableSince == nil { parameters["bootStage"] = "\(bootStage)" }
        let crashedOnANGLE = Self.shouldFallbackFromANGLE(
            guardsANGLE: guardsANGLE,
            halting: halting,
            shuttingDown: shuttingDown,
            isDead: state.isDead,
            deathReason: deathReason,
            death: process?.death
        )
        if crashedOnANGLE {
            guardsANGLE = false
            CrashGuard.recordCrash(.angleRenderer)
            EmulatorHostServices.current.fault("CrashGuard.angleRenderer", parameters)
        }
        if !halting, !shuttingDown, !state.isDead {
            // an aborted boot (BootWatch.abort) has its reason already, and its helper stopped as asked
            if let aborted = deathReason {
                let event =
                    switch aborted {
                    case BootWatch.recoveryReason(profile): "Device.recoveryMode"
                    case BootWatch.panicReason(profile): "Device.panicked"
                    default: "Device.bootTimedOut"
                    }
                EmulatorHostServices.current.failure(event, nil, parameters)
            } else if let death = process?.death, death != .stopped {
                let telemetry = DeviceProcess.deathTelemetry(
                    death: death,
                    termination: process?.termination,
                    qemuExitCode: process?.qemuExitCode,
                    preparationError: process?.preparationError
                )
                parameters.merge(telemetry.parameters) { $1 }
                EmulatorHostServices.current.failure("Device.helperDied", telemetry.error, parameters)
            }
        } else if !state.isDead {
            // how long devices run, and on what
            EmulatorHostServices.current.signal("Device.stopped", parameters, Date().timeIntervalSince(poweredOn))
        }
        bootWatch.helperDied(reason)
        if crashedOnANGLE {
            logEvent("crash guard: restarting \(instance.name) with Legacy OpenGL after ANGLE startup crash")
            onRestartRequested?()
        }
    }

    /// What every device signal carries: its firmware (board, iOS version and build), how it was prepared, its guest
    /// tools and the app in front, nothing of the device's own.
    public var analyticsParameters: [String: String] {
        var parameters = ["board": profile.rawValue, "iosVersion": iosVersion, "firmware": instance.firmware]
        if let lock {
            parameters["jailbreak"] = "\(lock.jailbroken)"
            parameters["skipSetup"] = "\(lock.skippedSetup)"
            parameters["recipe"] = lock.recipeVersion.map(String.init)
        }
        parameters["guestTools"] = guestOffer.map { "\($0.serial)" }
        parameters["network"] = "\(network)"
        parameters["frontApp"] = frontBundleID
        return parameters
    }

    public func releaseBootResources() {
        fileWatch = nil
        statusTimer?.invalidate()
        statusTimer = nil
        updateVibration(nil)
        audioSink?(.audioEnded(generation: 0, failed: true))
        usbmux.stop()
        removeSockets()
        serialCapture?.finish()
        serialCapture = nil
    }
}
