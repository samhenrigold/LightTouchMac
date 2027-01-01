// Tweaks (Tweaks.swift) for one device: its saved TweakSettings, and on a running device the foreground watch's
// apply (DeviceTweaks.apply), which brings the guest to them whenever they change, and once at every start.

import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceWire
import Observation

@Observable public final class DeviceTweaks {
    @ObservationIgnored private let settingsFile: DeviceSettingsFile
    /// The device's firmware version ("4.2.1").
    public let version: String
    /// The board runs Light Touch's guest tools (the agent): no iPhone OS 1.x.
    public let guestTools: Bool
    /// The base pins its own clock (a beta kept inside its release window): Time Machine stays off.
    public let clockPinned: Bool
    /// The board has a cellular modem: the status bar has cellular bars.
    public let cellular: Bool

    /// Prototype Settings is for jailbroken devices: the others don't show it.
    private let offersPrototypeSettings: Bool
    /// The device's guest tools can open the prototype settings, and from iOS 8 change a preference.
    private let hasNewGuestTools: Bool

    /// The Developer Disk Image Developer Settings mounts: the app's for this version; nil where none fits.
    public let developerImage: URL?

    /// `lock`: its base's. `guestRoot`: the unpacked guest archive, which holds the app's Developer Disk Images.
    public init(
        settings: DeviceSettingsFile,
        version: String,
        guestTools: Bool,
        lock: DeviceLock?,
        cellular: Bool = true,
        guestRoot: URL? = Bundled.guestRoot
    ) {
        settingsFile = settings
        self.version = version
        self.guestTools = guestTools
        clockPinned = lock?.pinsClock == true
        let jailbroken = lock?.jailbroken == true
        offersPrototypeSettings = jailbroken
        // A jailbroken iPhone 4 can write its system volume: it takes the new guest package as it starts.
        hasNewGuestTools =
            (lock?.systemPreparation ?? 0) >= PreparationChanges.prototypeSettings
            || jailbroken && lock?.board == Board.n90.rawValue
        self.cellular = cellular
        developerImage = DeveloperDiskImage.image(version: version, in: guestRoot)
    }

    public var settings: TweakSettings {
        var settings = settingsFile.value.tweaks ?? TweakSettings()
        if !offersPrototypeSettings { settings.on.remove(.prototypeSettings) }
        return settings
    }

    /// The switches the device's panel has, those off for its version included.
    public var offered: [Tweak] { Tweak.allCases.filter { $0 != .prototypeSettings || offersPrototypeSettings } }

    public func change(_ change: (inout TweakSettings) -> Void) {
        settingsFile.change { s in
            var t = s.tweaks ?? TweakSettings()
            change(&t)
            s.tweaks = t
        }
    }

    public func isAvailable(_ tweak: Tweak) -> Bool {
        if tweak == .developerSettings, developerImage == nil { return false }
        if tweak == .prototypeSettings, !offersPrototypeSettings { return false }
        if needsNewGuestTools(tweak) { return false }
        return tweak.isAvailable(version: version, guestTools: guestTools, clockPinned: clockPinned)
    }

    /// The device was prepared with guest tools that can't do it, and keeps them.
    private func needsNewGuestTools(_ tweak: Tweak) -> Bool {
        guard !hasNewGuestTools else { return false }
        return tweak == .prototypeSettings || tweak.setsPreference && !TweakSettings.before(version, "8.0")
    }

    /// The row's note: why it's off, or that it takes effect at the next start (Tweak.note).
    public func note(_ tweak: Tweak) -> String? {
        if needsNewGuestTools(tweak),
            tweak.isAvailable(version: version, guestTools: guestTools, clockPinned: clockPinned)
        {
            return "Delete this device and prepare it again to use this."
        }
        if let why = tweak.note(version: version, guestTools: guestTools, clockPinned: clockPinned) { return why }
        return tweak == .developerSettings && developerImage == nil ? "No Developer Disk Image for this version." : nil
    }

    /// The next start's clock (Time Machine), as PreparedDeviceBoot takes it.
    public var bootClock: Date? { settings.clock(clockPinned: clockPinned) }

    // MARK: Applying

    /// What this boot last sent; nil until its first apply.
    @ObservationIgnored private var applied: TweakSettings.Applied?
    /// The applies in a row that failed: a busy device's agent can miss one.
    @ObservationIgnored private var failures = 0
    /// The tweaks the running guest's agent can't apply (an older guest package), for the panel.
    public private(set) var needsNewerGuestTools: [Tweak] = []
    /// The last apply's failure, for the panel.
    public private(set) var failure: String?

    public func forgetBoot() {
        applied = nil
        failures = 0
        mountedImage = false
        mountFailure = nil
        needsNewerGuestTools = []
        failure = nil
    }

    // MARK: Developer Settings

    /// This boot mounted (or tried) the Developer Disk Image.
    @ObservationIgnored private var mountedImage = false

    /// Mounts the version's Developer Disk Image once per boot while Developer Settings is on. A mounted image stays
    /// until the device restarts: the mounter of these versions has no unmount.
    public func mountDeveloperImage(services: DeviceServices) async {
        guard settings.isOn(.developerSettings), isAvailable(.developerSettings), let image = developerImage,
            !mountedImage
        else { return }
        mountedImage = true
        do {
            let mounted = try await services.mountDeveloperImage(image)
            logEvent("tweaks: Developer Disk Image \(mounted ? "mounted" : "already mounted"): \(image.path)")
            mountFailure = nil
        } catch {
            mountFailure = error.localizedDescription
            logEvent("tweaks: \(error)")
        }
    }
    /// This boot's mount failure, for the panel (an apply after it doesn't clear it).
    public private(set) var mountFailure: String?

    /// The last write into the stopped device (writeStopped) failed: for the panel, until the next start's write.
    public private(set) var stoppedFailure: String?

    /// iPhone OS 1.x, before each start: the keys its settings ask for (and the removal of those it wrote and no longer
    /// wants) go into the stopped device through `write` (FirmwareTool.writePreferences), which SpringBoard and
    /// MobileSafari read as they start. Nothing to do while none is on and none was written; a failure leaves the
    /// device starting as it is.
    public func writeStopped(_ write: ([GuestDefault]) async throws -> Bool) async {
        guard !guestTools, Tweak.writtenWhileStopped(version: version) else { return }
        let settings = settings
        let changes = settings.changes(version: version)
        guard !changes.isEmpty else { return }
        do {
            if try await write(changes) { logEvent("tweaks: \(changes.map(\.id)) written into the stopped device") }
            let written = settings.defaults(version: version).map(\.id)
            if written != settings.written { change { $0.written = written } }
            stoppedFailure = nil
        } catch {
            stoppedFailure = "The tweaks weren’t written: \(error.localizedDescription)"
            logEvent("tweaks: \(error)")
        }
    }

    /// What doesn't wait for a device that is ready and awake: a change since this boot's last apply (a restarted
    /// SpringBoard's lock screen is asleep again in seconds), and Prototype Settings turned off, one of which may be
    /// what keeps SpringBoard from starting.
    public var cannotWait: Bool {
        guestTools
            && (settings.leavesPrototypeSettings(version: version)
                || applied.map { $0 != settings.applied(version: version) } ?? false)
    }

    /// The device was told a simulated location and has it.
    public var simulatesLocation: Bool { applied?.location != nil }

    /// Brings the running guest to the saved settings when they changed since this boot's last apply (or at its
    /// first). `isCurrent` says the boot is still this one.
    public func apply(guest: GuestServices, isCurrent: () -> Bool) async throws {
        guard guestTools else { return }
        let settings = settings
        let target = settings.applied(version: version)
        guard target != applied else {
            if (try? await TweakApplier.restoreStatusBar(settings, version: version, guest: guest)) == true {
                logEvent("tweaks: the status bar's overrides posted again (SpringBoard restarted)")
            }
            return
        }
        // Noted before they are written: a restart in between leaves them on the device.
        let asked = settings.defaults(version: version).map(\.id).filter { !settings.written.contains($0) }
        if !asked.isEmpty { change { $0.written += asked } }
        do {
            let result = try await TweakApplier.apply(
                settings,
                version: version,
                guest: guest,
                again: applied != nil || failures > 0,
                retry: failures > 0
            )
            if target.location != applied?.location {
                try await guest.simulateLocation(target.location, localTool: GuestServices.locationTool)
            }
            guard isCurrent() else { throw CancellationError() }
            applied = target
            failures = 0
            needsNewerGuestTools = result.missing
            failure = nil
            if result.written != settings.written { change { $0.written = result.written } }
            if result.resprung { logEvent("tweaks: SpringBoard restarted for \(settings.on.map(\.rawValue).sorted())") }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard isCurrent() else { throw CancellationError() }
            logEvent("tweaks: \(error)")
            failures += 1
            guard failures == 3 else { return }
            failures = 0
            applied = target  // not again every poll: the next change, or the next start, tries again
            failure = error.localizedDescription
        }
    }
}
