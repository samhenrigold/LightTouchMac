// One device the frontend can show: its record and the controller that runs it.
//
// DeviceSessionHost owns the sessions. Each running device is its own
// LightTouchDevice helper (DeviceProcess), so any number can run at once, a
// dead one restarts without the app, and the others never notice.

import FirmwareSchema
import Foundation
import HostRuntime

/// A started device: its record and the controller that runs its helper.
/// A restart replaces the whole session (DeviceSessionHost.restart).
/// Its state is the controller's, observable: observers track what they show (ObservationLoop).
@MainActor public final class DeviceSession {
    public var instance: DeviceInstance { emulator.instance }
    public let emulator: EmulatorController
    public var profile: Board { emulator.profile }
    /// Opaque frontend-owned view/workspace container (e.g. `DeviceWorkspace` on macOS).
    public var platformWorkspace: AnyObject?

    public init(emulator: EmulatorController) { self.emulator = emulator }

    public var phase: SessionPhase {
        if emulator.isDead {
            return .dead(
                emulator.baseImageMismatch
                    ? "This \(profile.shortName)’s data was made with an older system image."
                    : emulator.deathReason ?? profile.stoppedReason
            )
        }
        if emulator.isErasing || (emulator.shuttingDown && !emulator.isPoweredOff) { return .stopping }
        return emulator.isPoweredOff ? .stopped : .running
    }
}

extension DeviceSession: LibrarySession {
    public var ladder: ShutdownLadder { emulator.ladder }
    public func release() async -> Bool { await emulator.release() }
}

/// Every session this process has started, the library rows, and the one
/// launch-selection default.
@MainActor public final class DeviceSessionHost {
    /// Posted on the main actor when the session collection changes.
    public static let didChangeNotification = Notification.Name("DeviceSessionHostDidChange")
    private static let lastDeviceKey = "lastDevice"

    public let library: DeviceLibrary
    public let catalog: FirmwareCatalog
    public private(set) var sessions: [DeviceSession] = []

    /// The one host this process runs (AppDelegate's), for the places that
    /// need every running device rather than their own: "Install on ▸".
    public private(set) static weak var shared: DeviceSessionHost?

    public init(library: DeviceLibrary = .shared, catalog: FirmwareCatalog = .bundled) {
        self.library = library
        self.catalog = catalog
        Self.shared = self
        libraryObserver = NotificationCenter.default.addObserver(
            forName: DeviceLibrary.didChangeNotification,
            object: library,
            queue: nil
        ) { [weak self] _ in MainActor.assumeIsolated { self?.stopVanished() } }
    }

    // MARK: Vanished folders

    private var libraryObserver: NSObjectProtocol?
    private let vanished = VanishedDevices()

    /// A device folder left Devices/ behind the app's back: its session stops and goes (VanishedDevices).
    private func stopVanished() {
        vanished.stop(sessions, library: library) { [weak self] session in
            guard let self else { return }
            sessions.removeAll { $0 === session }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func session(for entry: FirmwareCatalog.Entry) -> DeviceSession? {
        sessions.first { $0.instance.firmware == entry.id }
    }

    /// The device a row runs: its session's, else the newest record. One per entry for now.
    public func instance(for entry: FirmwareCatalog.Entry) -> DeviceInstance? {
        session(for: entry)?.instance ?? library.instances(firmware: entry.id).last
    }

    public func row(for entry: FirmwareCatalog.Entry) -> DeviceRow {
        let instance = instance(for: entry)
        let lock = instance.map { lockFacts.facts(base: $0.paths.base, device: $0.paths.directory) }
        return DeviceRow(
            entry: entry,
            instanceID: instance?.id,
            session: session(for: entry)?.phase,
            job: EmulatorHostServices.current.firmwareJob(entry.id),
            downloaded: entry.source.sha1.map { IPSWStore.shared.existing($0) != nil } ?? false,
            preparedWithoutActivation: lock?.lacksActivation ?? false,
            baseRecipe: lock?.recipe,
            busy: storageWork.busy[entry.id]
        )
    }

    /// The base locks' facts the rows show, read once per base.
    private let lockFacts = BaseLockFacts()

    // MARK: Launch

    /// The last selected entry, persisted on every selection change.
    public var lastSelection: FirmwareCatalog.Entry? {
        get { UserDefaults.standard.string(forKey: Self.lastDeviceKey).flatMap(catalog.entry(id:)) }
        set { UserDefaults.standard.set(newValue?.id, forKey: Self.lastDeviceKey) }
    }

    /// The last selection, else the catalog's first-run device.
    public var launchSelection: FirmwareCatalog.Entry? { lastSelection ?? catalog.firstRunEntry }

    // MARK: Starting

    /// Starts the entry's device in its own helper. The session reports any
    /// boot failure through its controller. Any number of devices can run at once.
    @discardableResult
    public func start(_ entry: FirmwareCatalog.Entry) -> DeviceSession? {
        if let session = session(for: entry) { return session }
        guard !storageWork.contains(entry.id) else { return nil }
        library.reload()  // offline publication may have selected another generation
        guard let instance = instance(for: entry), let profile = entry.profile else { return nil }
        let network = EmulatorHostServices.current.resolveNetworkAccess(profile)
        let session = DeviceSession(
            emulator: EmulatorController(instance: instance, profile: profile, network: network)
        )
        sessions.append(session)
        session.emulator.onStorageGenerationChanged = { [weak self] in
            self?.lockFacts.forget()
            self?.library.reload()
        }
        session.emulator.onRestartRequested = { [weak self, weak session] in
            if let self, let session { restart(session) }
        }
        // Before any workspace exists: the inspector checks the usbmux
        // session when its view loads.
        session.emulator.start()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        return session
    }

    /// Replaces a session with a fresh helper: the dead overlay's Restart, a
    /// restore that never came alive, and the boot after an erase. The old
    /// helper is gone before the new one opens the same overlay; nothing else
    /// (the app, the other devices) stops.
    public func restart(_ session: DeviceSession) {
        let id = session.instance.id
        guard sessions.contains(where: { $0 === session }), !restarting.contains(id),
            let entry = catalog.entry(id: session.instance.firmware)
        else {
            session.emulator.onRestartRefused?()
            return
        }
        restarting.insert(id)
        logEvent("device: restarting \(session.instance.name)")
        Task {
            let released = await session.emulator.release()
            restarting.remove(id)
            guard released else {
                session.emulator.onRestartRefused?()
                logEvent(
                    "device: \(session.instance.name)'s helper did not exit; not starting a second one on its storage"
                )
                return
            }
            sessions.removeAll { $0 === session }
            start(entry)?.emulator.bootWatch.startedAgain = session.emulator.bootWatch.startedAgain
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Drop a shut-down or dead session before its storage changes (offline editing, Delete, Prepare Again); the next
    /// launch loads the newly published record rather than its cached generation. False while it runs.
    public func releaseStopped(for entry: FirmwareCatalog.Entry) async -> Bool {
        guard let session = session(for: entry) else { return true }
        guard await session.releaseIfStopped() else { return false }
        sessions.removeAll { $0 === session }
        library.reload()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        return true
    }

    private var restarting: Set<UUID> = []

    // MARK: Deleting and erasing

    /// Deletions and erases of devices with no running session; their rows show Deleting or Erasing and can't start.
    public private(set) lazy var storageWork: DeviceStorageWork = {
        let work = DeviceStorageWork()
        work.onChange = { [weak self] in
            guard let self else { return }
            library.reload()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
        return work
    }()

    /// Erase All Content and Settings for a device with no session, off the main actor (a session's erase is its
    /// controller's, DeviceErase). Its row says Erasing until the task ends; a failure throws.
    @discardableResult
    public func erase(_ instance: DeviceInstance) -> Task<Void, Error> {
        let targets = DeviceErase.Targets(instance)
        let erase = storageWork.run(instance.firmware, as: .erasing) { try targets.remove() }
        return Task {
            try await erase.value
            let settings = DeviceSettingsFile(directory: instance.paths.directory)
            DeviceErase.erased(
                DeviceNotices(settings: settings, shortName: "", storageFailed: { false }), settings: settings)
        }
    }

    /// Removes a device off the main actor: its directory (record, base, overlay, pairing), its logs and its
    /// settings. A shut-down or dead session is released first; a running one throws DeviceInUse. Its row says
    /// Deleting from now until the task ends.
    @discardableResult
    public func delete(_ instance: DeviceInstance) -> Task<Void, Error> {
        let state = library.state
        let logs = instance.paths.logs
        let entry = catalog.entry(id: instance.firmware)
        return storageWork.run(
            instance.firmware,
            release: { [weak self] in
                guard let self, let entry else { return true }
                return await releaseStopped(for: entry)
            },
            {
                try DeviceStateStorage.removeDevice(instance.id, state: state)
                try? DeviceStateStorage.removeTree(logs)
            }
        )
    }
}
