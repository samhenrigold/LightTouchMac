// Shared observable presentation model for Settings ▸ Storage: measures allocated disk bytes off the main thread
// and owns storage cleanup actions (IPSWs, IPAs, unused apps), with error presentation injected by the host UI.

import FirmwareSchema
import Foundation
import LightTouchCore
import Observation

/// What Storage shows, measured off the main thread; measured again when its pane is shown, and while it is shown when
/// the devices, their sessions or the firmware jobs change (which also asks canDelete again).
@MainActor @Observable public final class StorageUsage {
    public nonisolated struct DeviceUsage: Sendable {
        public let instance: DeviceInstance
        public let base: Int64
        public let data: Int64
        public let snapshot: Int64

        public init(instance: DeviceInstance, base: Int64, data: Int64, snapshot: Int64) {
            self.instance = instance
            self.base = base
            self.data = data
            self.snapshot = snapshot
        }
    }

    /// One app in the library, as Settings ▸ Storage lists it.
    public nonisolated struct LibraryApp: Identifiable, Sendable {
        public let sha256: String
        public let bundleID: String
        public let name: String?
        public let version: String?
        public let minOS: String?
        public let size: Int64
        public var id: String { sha256 }

        public init(
            sha256: String,
            bundleID: String,
            name: String?,
            version: String?,
            minOS: String?,
            size: Int64
        ) {
            self.sha256 = sha256
            self.bundleID = bundleID
            self.name = name
            self.version = version
            self.minOS = minOS
            self.size = size
        }
    }

    public nonisolated struct Usage: Sendable {
        public var devices: [DeviceUsage] = []
        /// Entry id, file, allocated bytes, and the user's file an import from another volume refers to.
        public var ipsws: [(entry: String, url: URL, bytes: Int64, referenced: URL?)] = []
        /// The firmware this app ships prepared (the catalog's `bundled`): entry id, its packed base, its bytes.
        public var builtIn: [(entry: String, url: URL, bytes: Int64)] = []
        public var decrypted: Int64 = 0
        public var logs: Int64 = 0
        /// The library's apps by name, those a device has (the device copies are clones of them), and those no device
        /// has and nobody kept, with their bytes.
        public var apps: [LibraryApp] = []
        /// How many devices have each app, by sha256 (none: absent).
        public var appDevices: [String: Int] = [:]
        public var unusedApps: Set<String> = []
        public var unusedBytes: Int64 = 0
        /// Whether this is a measurement, not the empty Usage before the first one: the empty states wait for it.
        public var measured = false

        public init(
            devices: [DeviceUsage] = [],
            ipsws: [(entry: String, url: URL, bytes: Int64, referenced: URL?)] = [],
            builtIn: [(entry: String, url: URL, bytes: Int64)] = [],
            decrypted: Int64 = 0,
            logs: Int64 = 0,
            apps: [LibraryApp] = [],
            appDevices: [String: Int] = [:],
            unusedApps: Set<String> = [],
            unusedBytes: Int64 = 0,
            measured: Bool = false
        ) {
            self.devices = devices
            self.ipsws = ipsws
            self.builtIn = builtIn
            self.decrypted = decrypted
            self.logs = logs
            self.apps = apps
            self.appDevices = appDevices
            self.unusedApps = unusedApps
            self.unusedBytes = unusedBytes
            self.measured = measured
        }
    }

    public private(set) var usage = Usage()
    /// Bumped when a device's name changes (a rename, Device Name Style), which the view reads to draw them again.
    public private(set) var nameRevision = 0
    @ObservationIgnored public let catalog: FirmwareCatalog
    @ObservationIgnored public let jobs: FirmwareJobs
    /// MainWindowController's Delete Device for one record (its confirmation included), and whether it may run now.
    @ObservationIgnored public let delete: (DeviceInstance) -> Void
    @ObservationIgnored public let canDelete: (DeviceInstance) -> Bool
    /// The sidebar's label for the record its row runs (the user's name, or the marketing name, over the version); nil
    /// for any other record.
    @ObservationIgnored public let label: (DeviceInstance) -> SidebarList.Label?
    /// Host error presentation (e.g. `NSApp.presentError` on macOS).
    @ObservationIgnored public let onError: (Error) -> Void
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Whether Storage is on screen: changes measure again only then (a download changes its job many times a second).
    @ObservationIgnored public var isShown: () -> Bool = { false }
    /// A preview's fixed usage: never measured, and its actions touch nothing.
    @ObservationIgnored private var isPreview = false

    public init(
        catalog: FirmwareCatalog = .bundled,
        jobs: FirmwareJobs,
        delete: @escaping (DeviceInstance) -> Void,
        canDelete: @escaping (DeviceInstance) -> Bool,
        label: @escaping (DeviceInstance) -> SidebarList.Label? = { _ in nil },
        onError: @escaping (Error) -> Void = { EmulatorHostServices.current.presentInstallError($0, nil) }
    ) {
        self.catalog = catalog
        self.jobs = jobs
        self.delete = delete
        self.canDelete = canDelete
        self.label = label
        self.onError = onError
        observers = [
            DeviceLibrary.didChangeNotification, FirmwareJobs.didChangeNotification,
            DeviceSessionHost.didChangeNotification, IPSWStore.didChangeNotification
        ].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.isShown() == true { self?.reload() } }
            }
        }
        // A rename or Device Name Style: the names are read again at once, nothing measured.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: SidebarList.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.nameRevision += 1
                }
            }
        )
    }

    /// `usage` as given, for a preview: nothing is measured, watched or deleted.
    public init(
        preview usage: Usage,
        catalog: FirmwareCatalog = .bundled,
        jobs: FirmwareJobs,
        canDelete: @escaping (DeviceInstance) -> Bool = { _ in true },
        label: @escaping (DeviceInstance) -> SidebarList.Label? = { _ in nil }
    ) {
        self.catalog = catalog
        self.jobs = jobs
        delete = { _ in }
        self.canDelete = canDelete
        self.label = label
        onError = { _ in }
        isPreview = true
        self.usage = usage
    }

    public func reload() {
        guard !isPreview else { return }
        loading?.cancel()
        let instances = DeviceLibrary.shared.instances
        let catalog = catalog
        let store = IPSWStore.shared
        let builtIn = catalog.entries.compactMap { entry in
            FirmwareJobs.bundledBlob(entry).map { url in
                (entry.id, url)
            }
        }
        let index = IPALibrary.index
        let library = index.map { sha256, entry in
            LibraryApp(
                sha256: sha256,
                bundleID: entry.bundleID,
                name: entry.name,
                version: entry.version,
                minOS: entry.minOS,
                size: entry.size
            )
        }
        loading = Task { [weak self] in
            let usage = await Self.measure(
                instances,
                catalog: catalog,
                store: store,
                apps: index,
                library: library,
                builtIn: builtIn
            )
            guard !Task.isCancelled else { return }
            self?.usage = usage
        }
    }

    // MARK: - Measuring

    /// Allocated bytes of a file or a whole tree (links not followed); a cancelled measure stops walking.
    public nonisolated static func allocated(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey, .isDirectoryKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else {
            return Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        var total: Int64 = 0
        let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while !Task.isCancelled, let item = walk?.nextObject() as? URL {
            let rv = try? item.resourceValues(forKeys: keys)
            total += Int64(rv?.totalFileAllocatedSize ?? rv?.fileSize ?? 0)
        }
        return total
    }

    /// Off the main actor: it walks every device's files.
    @concurrent public nonisolated static func measure(
        _ instances: [DeviceInstance],
        catalog: FirmwareCatalog,
        store: IPSWStore,
        apps: [String: IPALibrary.Entry],
        library: [LibraryApp],
        builtIn: [(String, URL)]
    ) async -> Usage {
        var usage = Usage(measured: true)
        for instance in instances {
            let paths = instance.paths
            let nor =
                paths.writableNOR.flatMap { $0.path.hasPrefix(paths.overlay.path + "/") ? nil : allocated($0) } ?? 0
            let snapshot = [paths.snapshot, paths.snapshotMeta, paths.snapshotTmp, paths.snapshotBad].map(allocated)
                .reduce(0, +)
            usage.devices.append(
                .init(
                    instance: instance,
                    base: allocated(paths.base),
                    data: allocated(paths.overlay) + nor,
                    snapshot: snapshot
                )
            )
        }
        for entry in catalog.entries {
            guard let sha1 = entry.source.sha1 else { continue }
            _ = store.existing(sha1)  // drops a reference whose file is gone or changed
            for url in [store.download(sha1), store.imported(sha1)]
            where FileManager.default.fileExists(atPath: url.path) {
                let referenced = url == store.imported(sha1) ? store.referenced(sha1) : nil
                usage.ipsws.append((entry.id, url, referenced == nil ? allocated(url) : 0, referenced))
            }
        }
        usage.decrypted = allocated(IPSWStore.cachesDirectory.appendingPathComponent("Decrypted", isDirectory: true))
        usage.logs = allocated(Bundled.logsDirectory)
        usage.builtIn = builtIn.map { id, url in
            (id, url, allocated(url))
        }
        usage.apps = library.sorted { a, b in
            (a.name ?? a.bundleID).localizedStandardCompare(b.name ?? b.bundleID) == .orderedAscending
        }
        usage.appDevices = IPALibrary.deviceCounts(apps, devices: instances)
        let unused = IPALibrary.unused(apps, devices: instances)
        usage.unusedApps = Set(unused.keys)
        usage.unusedBytes = unused.keys.reduce(0) { $0 + allocated(IPALibrary.blob($1)) }
        return usage
    }

    // MARK: - Actions

    public func removeIPSW(_ url: URL) {
        guard !isPreview else { return }
        let sha1 = url.deletingPathExtension().lastPathComponent
        do {
            // A job that started since the pane was drawn may read it.
            guard !jobs.ipswsInUse.contains(sha1) else { return reload() }
            try IPSWStore.shared.remove(sha1)
            logEvent("storage: removed IPSW \(sha1)")
            jobs.pruneDecrypted(sha1)
        } catch { onError(error) }
        reload()
    }

    /// Add IPSW…, Add App… and files dropped on Settings: IPSWs stored, apps kept; false when there's neither.
    public func add(_ urls: [URL]) -> Bool {
        let ipsws = urls.filter { url in
            url.pathExtension.lowercased() == "ipsw"
        }
        let ipas = urls.filter { url in
            url.pathExtension.lowercased() == "ipa"
        }
        if !ipsws.isEmpty {
            addIPSWs(ipsws)
        }
        if !ipas.isEmpty {
            addApps(ipas)
        }
        return !ipsws.isEmpty || !ipas.isEmpty
    }

    /// Add IPSW…: stored, not prepared; matched to the catalog off the main thread (the store's change measures again).
    public func addIPSWs(_ urls: [URL]) {
        guard !isPreview else { return }
        jobs.importIPSWs(urls, prepare: false)
    }

    /// Add App…: each kept in the library without installing it.
    public func addApps(_ urls: [URL]) {
        guard !isPreview else { return }
        Task {
            for url in urls {
                do {
                    try await IPALibrary.keep(url)
                } catch {
                    onError(error)
                }
            }
            reload()
        }
    }

    /// Copy into Light Touch: an IPSW kept as a reference to a file elsewhere is copied in, off the main thread.
    public func copyIn(_ url: URL) {
        guard !isPreview else { return }
        let sha1 = url.deletingPathExtension().lastPathComponent
        Task {
            do {
                try await Task.detached {
                    try IPSWStore.shared.copyIn(sha1)
                }
                .value
                logEvent("storage: copied IPSW \(sha1) in")
            } catch {
                onError(error)
            }
        }
    }

    /// Delete for apps no device has: gone from the library; the user's own files elsewhere stay.
    public func removeApps(_ sha256s: [String]) {
        guard !isPreview else { return }
        do {
            try IPALibrary.remove(sha256s)
            logEvent("storage: removed \(sha256s.count) IPAs")
        } catch {
            onError(error)
        }
        reload()
    }

    public func removeUnusedIPAs() {
        guard !isPreview else { return }
        do {
            try IPALibrary.removeUnused(devices: DeviceLibrary.shared.instances)
            logEvent("storage: removed the IPAs no device has")
        } catch { onError(error) }
        reload()
    }
}
