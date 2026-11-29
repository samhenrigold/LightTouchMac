// Shared observable presentation model for the device sidebar / library: owns the ordered list of added
// firmware catalog entries, custom names, selection, owned-device adoption, and batch-deletion planning.

import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchCore
import Observation

@MainActor @Observable public final class DeviceLibraryModel {
    /// What Delete does with several rows: rows with nothing on disk leave the list, prepared devices are deleted
    /// (after one question for the lot), running ones and ones with a job in flight are skipped.
    public struct DeletionBatch: Sendable {
        public var remove: [FirmwareCatalog.Entry] = []
        public var delete: [FirmwareCatalog.Entry] = []
        public var skipped: [FirmwareCatalog.Entry] = []
        public var isEmpty: Bool { remove.isEmpty && delete.isEmpty }

        public init(
            remove: [FirmwareCatalog.Entry] = [],
            delete: [FirmwareCatalog.Entry] = [],
            skipped: [FirmwareCatalog.Entry] = []
        ) {
            self.remove = remove
            self.delete = delete
            self.skipped = skipped
        }
    }

    @ObservationIgnored public let host: DeviceSessionHost
    @ObservationIgnored public let jobs: FirmwareJobs
    @ObservationIgnored public let defaults: UserDefaults
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var sessionTracking: ObservationLoop?

    public private(set) var list: SidebarList
    public private(set) var entries: [FirmwareCatalog.Entry] = []
    /// Bumped whenever device instances, jobs, sessions, or name style change so observers re-read row states.
    public private(set) var stateRevision = 0
    public var selectedEntryIDs: Set<String> = []

    public var isEmpty: Bool { entries.isEmpty }

    public var selectedEntries: [FirmwareCatalog.Entry] {
        entries.filter { selectedEntryIDs.contains($0.id) }
    }

    public var primarySelection: FirmwareCatalog.Entry? {
        selectedEntries.count == 1 ? selectedEntries.first : nil
    }

    public init(
        host: DeviceSessionHost,
        jobs: FirmwareJobs,
        defaults: UserDefaults = .standard,
        schedule: @escaping ObservationLoop.Scheduler = { work in Task { @MainActor in work() } }
    ) {
        self.host = host
        self.jobs = jobs
        self.defaults = defaults
        let loaded = SidebarList.load(defaults, catalog: host.catalog) { entry in
            host.instance(for: entry) != nil || jobs.jobs[entry.id] != nil
        }
        self.list = loaded
        self.entries = loaded.entries(in: host.catalog)

        observers = [
            DeviceLibrary.didChangeNotification,
            FirmwareJobs.didChangeNotification,
            IPSWStore.didChangeNotification,
            Board.NameStyle.didChangeNotification
        ].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.adoptOwned()
                    self?.stateRevision += 1
                }
            }
        }
        observers.append(
            NotificationCenter.default.addObserver(
                forName: DeviceSessionHost.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sessionTracking?.rearm()
                    self?.stateRevision += 1
                }
            }
        )
        sessionTracking = ObservationLoop(
            schedule: schedule,
            read: { [weak self] in
                guard let self else { return }
                for session in self.host.sessions {
                    _ = session.phase
                }
            },
            onChange: { [weak self] in
                self?.stateRevision += 1
            }
        )
    }

    /// Tears down notification and session observers.
    public func invalidate() {
        sessionTracking?.cancel()
        sessionTracking = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    /// The row's custom name in titles and alerts, else nil.
    public func customName(for entry: FirmwareCatalog.Entry) -> String? {
        list.names[entry.id]
    }

    /// What the row says; the window's title and subtitle say the same.
    public func label(for entry: FirmwareCatalog.Entry) -> SidebarList.Label {
        list.label(for: entry)
    }

    /// The row in an alert or a panel: "Lab iPad", else iPad iOS 3.2.2.
    public func displayName(for entry: FirmwareCatalog.Entry) -> String {
        SidebarList.reference(for: entry, name: customName(for: entry))
    }

    /// Adds catalog entry IDs (e.g. from `DeviceCreationModel`) and selects the first added entry.
    public func add(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        list.add(ids)
        persistAndRefresh()
        if let first = ids.first, entries.contains(where: { $0.id == first }) {
            selectedEntryIDs = [first]
        }
    }

    /// Removes an entry from the sidebar list and dismisses any failed firmware job for it.
    public func removeFromList(_ entry: FirmwareCatalog.Entry) {
        let index = entries.firstIndex { $0.id == entry.id }
        jobs.dismissFailure(entry)
        list.remove(entry.id)
        persistAndRefresh()
        if selectedEntryIDs.remove(entry.id) != nil, selectedEntryIDs.isEmpty, let index, !entries.isEmpty {
            selectedEntryIDs = [entries[min(index, entries.count - 1)].id]
        }
    }

    /// Renames a sidebar entry (empty/whitespace clears the custom name back to the marketing name).
    public func rename(_ entry: FirmwareCatalog.Entry, to rawName: String) {
        let defaultTitle = SidebarList.label(for: entry, name: nil).title
        list.rename(entry.id, to: rawName, defaultTitle: defaultTitle)
        persistAndRefresh()
    }

    /// A device prepared, a download started, or an IPSW dropped for an entry not in the list joins the list.
    public func adoptOwned() {
        let running = jobs.jobs.compactMap { id, job -> String? in
            if case .failed = job { nil } else { id }
        }
        let owned = host.library.instances.map(\.firmware) + running
        if list.add(owned.filter { host.catalog.entry(id: $0) != nil }) {
            persistAndRefresh()
        }
    }

    /// Splits a multi-row selection into sidebar-only removals, prepared-device deletions, and skipped entries.
    public func deletionBatch(
        for targets: [FirmwareCatalog.Entry],
        canDelete: (FirmwareCatalog.Entry) -> Bool
    ) -> DeletionBatch {
        var batch = DeletionBatch()
        for entry in targets {
            let hasInstance = host.instance(for: entry) != nil
            let job = jobs.jobs[entry.id]
            let isInFlight: Bool =
                switch job {
                case nil, .failed: false
                default: true
                }
            let isRunning = host.session(for: entry)?.emulator.isRunning == true
            let canRemoveFromSidebar = !isInFlight && !isRunning
            if hasInstance, canRemoveFromSidebar, canDelete(entry) {
                batch.delete.append(entry)
            } else if !hasInstance, canRemoveFromSidebar {
                batch.remove.append(entry)
            } else {
                batch.skipped.append(entry)
            }
        }
        return batch
    }

    private func persistAndRefresh() {
        list.save(defaults)
        NotificationCenter.default.post(name: SidebarList.didChangeNotification, object: nil)
        entries = list.entries(in: host.catalog)
        stateRevision += 1
    }
}
