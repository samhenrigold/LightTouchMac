import DeviceRuntime
import Dispatch
import FirmwareSchema
import Foundation
import HostRuntime
import LegacyStore
import LightTouchCore
import LightTouchPresentation
import WinSDK
import ZipArchive

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - JSON Snapshot DTOs

private struct DeviceDTO: Codable {
    let id: String
    let displayName: String
    let modelName: String
    let osVersion: String
    let board: String
    let build: String
    let status: String
    let isBootableLocally: Bool
    let isLiveQemuRunning: Bool
    let hasCellular: Bool
    let isIPad: Bool
    let screenWidth: Int
    let screenHeight: Int
    let isPreparing: Bool
    let prepProgress: Double
    let prepPhase: String
}

private struct CatalogEntryDTO: Codable {
    let id: String
    let board: String
    let build: String
    let version: String
    let downloadBytes: Int64
    let isExperimental: Bool
    let isAdded: Bool
    let statusText: String
    let featuresSummary: String
}

private struct CatalogGroupDTO: Codable {
    let id: String
    let name: String
    let productType: String
    let entries: [CatalogEntryDTO]
}

private struct StoreAppDTO: Codable {
    let ipaID: Int
    let bundleID: String
    let name: String
    let developer: String
    let version: String
    let minOS: String
    let size: Int64
    let subtitle: String
    let compatible: Bool
    let reason: String
    let downloadURL: String
    let iconURL: String
    let iconPath: String?
}

private struct StoreStateDTO: Codable {
    let query: String
    let isSearching: Bool
    let failed: Bool
    let statusText: String
    let apps: [StoreAppDTO]
}

private struct StorageDeviceDTO: Codable {
    let id: String
    let name: String
    let baseBytes: Int64
    let dataBytes: Int64
    let snapshotBytes: Int64
}

private struct StorageSnapshotDTO: Codable {
    let measured: Bool
    let totalBytes: Int64
    let devicesBytes: Int64
    let ipswBytes: Int64
    let decryptedBytes: Int64
    let logsBytes: Int64
    let appsBytes: Int64
    let devices: [StorageDeviceDTO]
}

private struct GuestFileEntryDTO: Codable {
    let name: String
    let path: String
    let isDir: Bool
    let size: Int64
}

private struct GuestAppEntryDTO: Codable {
    let bundleID: String
    let name: String
    let version: String
    var sizeBytes: Int64
    var subtitle: String
    let containerPath: String?
    let iconPath: String?
}

private struct GuestStateDTO: Codable {
    let agentAlive: Bool
    let agentStatus: Int
    let locked: Bool
    let frontmost: String
    let filesPath: String
    let filesStatus: String
    let files: [GuestFileEntryDTO]
    let fileContainers: [GuestFileContainer]
    let freeSpaceBytes: Int64
    let showHiddenFiles: Bool
    let appsStatus: String
    let apps: [GuestAppEntryDTO]
    let transferStatus: String
}

// MARK: - Active Out-of-Process Device Session (DeviceRuntime.DeviceLink)

private final class ActiveSession: @unchecked Sendable {
    let deviceID: String
    let board: Board
    let iosVersion: String
    let build: String
    let baseDirectoryURL: URL
    let overlayDirectoryURL: URL
    let link: DeviceLink
    let serialLogPath: String
    let agentCache = GuestAgentCache()
    let webProxy: CrossPlatformWebProxy
    var packaged = false
    var isBooted = false
    var tweakSettings = TweakSettings()
    var filesPath = "/var/mobile/Media"
    var filesStatus = ""
    var files: [GuestFileEntryDTO] = []
    var fileContainers: [GuestFileContainer] = [
        GuestFileContainer(title: "Media", rootPath: "/var/mobile/Media"),
        GuestFileContainer(title: "File System", rootPath: "/")
    ]
    var freeSpaceBytes: Int64 = 0
    var showHiddenFiles = false
    var appsStatus = ""
    var apps: [GuestAppEntryDTO] = []
    var transferStatus = ""
    var guestClipboard = ""
    var guestClipboardSerial: UInt64 = 0
    var walkTask: Task<Void, Never>?
    var walkOrigin = GPSLocation(latitude: 37.33182, longitude: -122.03118)
    var walkAngle = 0.0
    var isWalkingGPS = false
    var postBootTask: Task<Void, Never>?

    init(
        deviceID: String,
        board: Board,
        iosVersion: String,
        build: String,
        baseDirectoryURL: URL,
        overlayDirectoryURL: URL,
        link: DeviceLink,
        serialLogPath: String
    ) {
        self.deviceID = deviceID
        self.board = board
        self.iosVersion = iosVersion
        self.build = build
        self.baseDirectoryURL = baseDirectoryURL
        self.overlayDirectoryURL = overlayDirectoryURL
        self.link = link
        self.serialLogPath = serialLogPath
        self.webProxy = CrossPlatformWebProxy(
            caDirectory: overlayDirectoryURL.appendingPathComponent("web-proxy", isDirectory: true)
        )
    }

    deinit {
        walkTask?.cancel()
        postBootTask?.cancel()
        webProxy.stop()
    }
}

private final class StoreSessionState {
    var query: String = ""
    var isSearching: Bool = false
    var failed: Bool = false
    var statusText: String = ""
    var apps: [CatalogApp] = []
    var task: Task<Void, Never>?
}

// MARK: - Bridge State (called on Host UI STA Thread)

public typealias LTStateCallback = @convention(c) (UnsafeMutableRawPointer?) -> Void

@MainActor
private final class BridgeContext {
    let stateRootURL: URL
    let catalog: FirmwareCatalog
    let library: DeviceLibrary
    let host: DeviceSessionHost
    let jobs: FirmwareJobs
    let model: DeviceLibraryModel
    let storageUsage: StorageUsage
    let callback: LTStateCallback?
    let userData: UnsafeMutableRawPointer?

    nonisolated let stateLock = NSLock()
    nonisolated let console = CrossPlatformConsole()
    nonisolated(unsafe) var sessions: [String: ActiveSession] = [:]
    nonisolated(unsafe) var storeStates: [String: StoreSessionState] = [:]
    nonisolated(unsafe) var lastError: String = ""
    private var notificationObservers: [NSObjectProtocol] = []

    init(
        stateRootPath: String,
        catalogPath: String,
        callback: LTStateCallback?,
        userData: UnsafeMutableRawPointer?
    ) throws {
        self.callback = callback
        self.userData = userData
        let stateURL = URL(fileURLWithPath: stateRootPath, isDirectory: true)
        self.stateRootURL = stateURL
        try? FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)
        let catURL = URL(fileURLWithPath: catalogPath)
        self.catalog = try FirmwareCatalog.load(from: catURL)
        self.library = DeviceLibrary(state: stateURL)
        self.host = DeviceSessionHost(library: library, catalog: catalog)

        let preparerURL = Self.resolveFirmwareKit()
        let store = IPSWStore(
            downloads: stateURL.appendingPathComponent("Caches/IPSW", isDirectory: true),
            imports: stateURL.appendingPathComponent("IPSW", isDirectory: true)
        )
        var errorSink: ((String) -> Void)?
        self.jobs = FirmwareJobs(
            catalog: catalog,
            store: store,
            state: stateURL,
            logs: stateURL.appendingPathComponent("Logs", isDirectory: true),
            caches: stateURL.appendingPathComponent("Caches", isDirectory: true),
            preparer: preparerURL,
            library: library,
            sweep: true,
            presentError: { err in errorSink?(err.localizedDescription) }
        )
        let cb = callback
        let ud = userData
        self.model = DeviceLibraryModel(
            host: host,
            jobs: jobs,
            defaults: .standard,
            schedule: { work in
                MainActor.assumeIsolated {
                    work()
                    cb?(ud)
                }
            }
        )
        self.storageUsage = StorageUsage(
            catalog: catalog,
            jobs: jobs,
            delete: { _ in },
            canDelete: { _ in true },
            onError: { err in errorSink?(err.localizedDescription) }
        )
        errorSink = { [weak self] msg in
            MainActor.assumeIsolated {
                self?.lastError = msg
                self?.callback?(self?.userData)
            }
        }
        notificationObservers = [
            FirmwareJobs.didChangeNotification,
            FirmwareJobs.didPublishNotification,
            DeviceLibrary.didChangeNotification,
            IPSWStore.didChangeNotification
        ].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.model.adoptOwned()
                    self.callback?(self.userData)
                }
            }
        }
        for _ in 0..<8 {
            _ = RunLoop.main.run(mode: .default, before: Date())
        }

        // Seed default devices once on first run (never resurrect user-deleted devices)
        let seededKey = "LightTouchWin.DidSeedDefaults"
        if !UserDefaults.standard.bool(forKey: seededKey) && model.entries.count < 3 {
            var seeds: [String] = []
            let existing = Set(model.entries.map(\.id))
            if let n72 = catalog.entries.first(where: { $0.board == "n72ap" && $0.build == "7E18" }),
                !existing.contains(n72.id)
            {
                seeds.append(n72.id)
            }
            if let k48 = catalog.entries.first(where: { $0.board == "k48ap" && $0.build == "7B500" }),
                !existing.contains(k48.id)
            {
                seeds.append(k48.id)
            }
            if let n90 = catalog.entries.first(where: { $0.board == "n90ap" }),
                !existing.contains(n90.id)
            {
                seeds.append(n90.id)
            }
            if !seeds.isEmpty {
                model.add(seeds)
            }
            UserDefaults.standard.set(true, forKey: seededKey)
        }
    }

    // MARK: - Executable & Base Discovery

    nonisolated private static func bridgeLog(_ msg: String) {
        let logURL = exeDirectory().appendingPathComponent("bridge.log")
        let line = Data("\(msg)\n".utf8)
        if FileManager.default.fileExists(atPath: logURL.path),
            let fh = try? FileHandle(forWritingTo: logURL)
        {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: line)
            try? fh.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    nonisolated fileprivate static func exeDirectory() -> URL {
        var buf = [WCHAR](repeating: 0, count: 1024)
        let len = GetModuleFileNameW(nil, &buf, DWORD(buf.count))
        if len > 0 {
            let path = String(decoding: buf[0..<Int(len)], as: UTF16.self)
            return URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    private static func resolveFirmwareKit() -> URL? {
        if let p = FirmwareJobs.preparer { return p }
        let fm = FileManager.default
        let exeDir = exeDirectory()
        let candidates: [URL] = [
            exeDir.appendingPathComponent("firmwarekit.exe"),
            URL(
                fileURLWithPath:
                    #"C:\Users\shg\Developer\LightTouchCross\Packages\FirmwareKit\.build\out\Products\Debug-windows-x86_64\firmwarekit.exe"#
            ),
            URL(
                fileURLWithPath:
                    #"C:\Users\shg\Developer\LightTouchCross\Packages\FirmwareKit\.build\x86_64-unknown-windows-msvc\debug\firmwarekit.exe"#
            ),
            URL(
                fileURLWithPath:
                    #"C:\Users\shg\Developer\LightTouchCross\Packages\FirmwareKit\.build\debug\firmwarekit.exe"#)
        ]
        for url in candidates where fm.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }

    private static func resolveHelperExecutable() -> URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["LTM_HELPER_PATH"], !env.isEmpty,
            fm.fileExists(atPath: env)
        {
            return URL(fileURLWithPath: env)
        }
        let exeDir = exeDirectory()
        let candidates: [URL] = [
            exeDir.appendingPathComponent("LightTouchDevice.exe"),
            URL(
                fileURLWithPath:
                    #"C:\Users\shg\Developer\LightTouchCross\Packages\DeviceRuntime\.build\debug\LightTouchDevice.exe"#)
        ]
        for url in candidates where fm.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }

    private static func resolveQemuDll() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["LTM_QEMU_DYLIB"], !env.isEmpty,
            fm.fileExists(atPath: env)
        {
            return env
        }
        let exeDir = exeDirectory()
        let candidates = [
            exeDir.appendingPathComponent("qemu-arm.dll").path,
            #"C:\Users\shg\Developer\qemu-ios\build-win-angle\qemu-arm.dll"#
        ]
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    func resolvePreparedBase(for entry: FirmwareCatalog.Entry) -> URL? {
        let fm = FileManager.default
        // 1. Check real prepared device in DeviceLibrary
        if let instance = library.instances(firmware: entry.id).first {
            let base = instance.paths(state: stateRootURL, logs: stateRootURL).base
            if fm.fileExists(atPath: base.path) {
                return base
            }
        }
        // 2. Check dev bases root (LTM_DEV_BASES_DIR or C:\Users\shg\Developer\<board>-<build>)
        let devRoot = ProcessInfo.processInfo.environment["LTM_DEV_BASES_DIR"] ?? #"C:\Users\shg\Developer"#
        let folderName = "\(entry.board)-\(entry.build)"
        let devBase = URL(fileURLWithPath: devRoot, isDirectory: true).appendingPathComponent(
            folderName, isDirectory: true)
        if fm.fileExists(atPath: devBase.path) {
            let contents = (try? fm.contentsOfDirectory(atPath: devBase.path)) ?? []
            if contents.contains(where: { $0.hasPrefix("bootrom") || $0 == "iBoot.bin" || $0 == "device.lock.json" }) {
                return devBase
            }
        }
        return nil
    }

    // MARK: - Devices & Catalog JSON

    func devicesJSON() -> String {
        let items: [DeviceDTO] = model.entries.map { entry in
            let lbl = model.label(for: entry)
            let hwModelName = SidebarList.label(for: entry, name: nil).title
            let baseURL = resolvePreparedBase(for: entry)
            let hasLocalBase = baseURL != nil
            let isLive = sessions[entry.id] != nil
            let isIPad = entry.board.hasPrefix("k48")
            let isIPhone =
                entry.board.hasPrefix("m68") || entry.board.hasPrefix("n88")
                || entry.board.hasPrefix("n90") || entry.board.hasPrefix("n42")
            let (w, h): (Int, Int) =
                isIPad
                ? (768, 1024)
                : (entry.board == "n42ap"
                    ? (640, 1136)
                    : (entry.board == "n90ap" || entry.board == "n81ap" ? (640, 960) : (320, 480)))

            var isPreparing = false
            var prepProgress = 0.0
            var prepPhase = ""
            if let job = jobs.jobs[entry.id] {
                switch job {
                case .downloading(let frac, let remaining, _, _, let speed):
                    isPreparing = true
                    prepProgress = max(0.0, min(1.0, frac))
                    if frac > 0.001 {
                        var parts = [String(format: "Downloading firmware… %d%%", Int((frac * 100.0).rounded()))]
                        if let spd = speed, spd > 0 {
                            parts.append(String(format: "%.1f MB/s", spd / (1024.0 * 1024.0)))
                        }
                        if let rem = remaining, rem >= 1 {
                            let secs = Int(rem.rounded())
                            if secs >= 60 {
                                parts.append("\(secs / 60)m \(secs % 60)s left")
                            } else {
                                parts.append("\(secs)s left")
                            }
                        }
                        prepPhase = parts.joined(separator: " · ")
                    } else {
                        prepPhase = "Connecting to firmware server…"
                    }
                case .preparing(let p):
                    isPreparing = true
                    prepProgress = p.bar ?? 0.5
                    prepPhase = p.detail ?? "Preparing device disk…"
                case .failed(let msg):
                    prepPhase = "Failed: \(msg)"
                }
            }

            let status: String
            if isLive {
                status = "Running"
            } else if isPreparing {
                status = "Preparing"
            } else if hasLocalBase {
                status = "Saved"
            } else {
                status = "Shut down"
            }

            return DeviceDTO(
                id: entry.id,
                displayName: lbl.title,
                modelName: hwModelName,
                osVersion: lbl.subtitle,
                board: entry.board,
                build: entry.build,
                status: status,
                isBootableLocally: hasLocalBase,
                isLiveQemuRunning: isLive,
                hasCellular: isIPhone,
                isIPad: isIPad,
                screenWidth: w,
                screenHeight: h,
                isPreparing: isPreparing,
                prepProgress: prepProgress,
                prepPhase: prepPhase
            )
        }
        let enc = JSONEncoder()
        if let data = try? enc.encode(items), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "[]"
    }

    func catalogJSON(showExperimental: Bool) -> String {
        let creator = DeviceCreationModel(
            catalog: catalog,
            added: Set(model.entries.map(\.id)),
            downloaded: [],
            showsExperimental: showExperimental
        )
        let addedSet = Set(model.entries.map(\.id))
        let groups: [CatalogGroupDTO] = creator.shownGroups.map { g in
            CatalogGroupDTO(
                id: g.id,
                name: g.name,
                productType: g.productType,
                entries: g.entries.map { e in
                    var caps: [String] = ["Wi-Fi", "Audio"]
                    if let b = Board(rawValue: e.board) {
                        if b.hasCellular { caps.append("Cellular & SMS") }
                        if b.hasCompass { caps.append("Compass") }
                        if b.isKBoot && e.version.compare("3.0", options: .numeric) != .orderedAscending {
                            caps.append("Accessibility")
                        }
                        if e.board == "n90ap" || e.board == "n81ap" || e.board == "n42ap" {
                            caps.append("Retina")
                        }
                        if e.version.compare("4.0", options: .numeric) != .orderedAscending && b.isKBoot {
                            caps.append("Multitasking")
                        }
                        if e.version.compare("2.0", options: .numeric) != .orderedAscending {
                            caps.append("Guest Tools")
                        }
                    }
                    return CatalogEntryDTO(
                        id: e.id,
                        board: e.board,
                        build: e.build,
                        version: e.version,
                        downloadBytes: DeviceCreationModel.downloadBytes(e),
                        isExperimental: !DeviceCreationModel.isStable(e),
                        isAdded: addedSet.contains(e.id),
                        statusText: DeviceCreationModel.statusText(e.status) ?? "",
                        featuresSummary: caps.joined(separator: " · ")
                    )
                }
            )
        }
        let enc = JSONEncoder()
        if let data = try? enc.encode(groups), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "[]"
    }

    // MARK: - Out-of-Process Multi-Device Boot via DeviceRuntime.DeviceLink

    func resolveOverlayDirectory(for entryID: String, board: String = "") -> URL {
        let fm = FileManager.default
        if let instance = library.instances(firmware: entryID).first {
            let paths = instance.paths(state: stateRootURL, logs: stateRootURL)
            if fm.fileExists(atPath: paths.base.path) {
                return paths.overlay
            }
        }
        let defaultOverlay =
            stateRootURL
            .appendingPathComponent("Overlays", isDirectory: true)
            .appendingPathComponent(entryID, isDirectory: true)
        let devOverlay = URL(
            fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross\State"#,
            isDirectory: true
        )
        .appendingPathComponent(board == "n72ap" ? "n72ap" : entryID, isDirectory: true)
        .appendingPathComponent("overlay", isDirectory: true)
        return fm.fileExists(atPath: devOverlay.appendingPathComponent("nand").path) ? devOverlay : defaultOverlay
    }

    func bootDevice(deviceID: String) -> Bool {
        if sessions[deviceID] != nil {
            return true
        }
        guard let entry = model.entries.first(where: { $0.id == deviceID }) else {
            lastError = "Device \(deviceID) not found in library."
            return false
        }
        guard let helperURL = Self.resolveHelperExecutable() else {
            lastError = "LightTouchDevice.exe not found."
            return false
        }
        guard let qemuDll = Self.resolveQemuDll() else {
            lastError = "qemu-arm.dll not found."
            return false
        }
        guard let baseURL = resolvePreparedBase(for: entry) else {
            lastError = "Prepared base for \(entry.id) not found. Prepare it first."
            return false
        }
        guard let board = Board(rawValue: entry.board) else {
            lastError = "Unsupported board \(entry.board)."
            return false
        }

        let fm = FileManager.default
        let overlayDir = resolveOverlayDirectory(for: entry.id, board: entry.board)
        try? fm.createDirectory(at: overlayDir, withIntermediateDirectories: true)
        let writableNOR = overlayDir.appendingPathComponent("nor.bin")
        let serialLogURL = overlayDir.appendingPathComponent("serial.log")
        let bootrom =
            (try? fm.contentsOfDirectory(atPath: baseURL.path))?
            .first(where: { $0.hasPrefix("bootrom") && !$0.hasPrefix("._") })
            .map { baseURL.appendingPathComponent($0).path } ?? ""

        // Build env ensuring qemu-arm.dll's directory and MSYS2 ucrt64\bin are on PATH
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? env["Path"] ?? ""
        let qemuDir = URL(fileURLWithPath: qemuDll).deletingLastPathComponent().path
        let msysBin = #"C:\msys64\ucrt64\bin"#
        var pathParts: [String] = []
        if !existingPath.lowercased().contains(qemuDir.lowercased()) { pathParts.append(qemuDir) }
        if !existingPath.lowercased().contains(msysBin.lowercased()) { pathParts.append(msysBin) }
        pathParts.append(existingPath)
        let newPath = pathParts.joined(separator: ";")
        env["PATH"] = newPath
        env["Path"] = newPath
        env["IT_TVOUT_READY"] = "1"
        Self.bridgeLog("bootDevice(\(deviceID)): helper=\(helperURL.path) dylib=\(qemuDll) base=\(baseURL.path)")

        var linkConfig = DeviceLink.Configuration(instance: UUID())
        linkConfig.helper = helperURL
        linkConfig.dylib = qemuDll
        linkConfig.board = entry.board
        linkConfig.environment = env

        let linkQueue = DispatchQueue(label: "LightTouchWin.link.\(entry.id)")
        let link = DeviceLink(configuration: linkConfig, queue: linkQueue)
        let session = ActiveSession(
            deviceID: deviceID,
            board: board,
            iosVersion: entry.version,
            build: entry.build,
            baseDirectoryURL: baseURL,
            overlayDirectoryURL: overlayDir,
            link: link,
            serialLogPath: serialLogURL.path
        )
        stateLock.withLock { sessions[deviceID] = session }

        let cb = self.callback
        let ud = self.userData
        let lock = self.stateLock

        link.onEvent = { event in
            switch event {
            case .guestPasteboard(let text):
                lock.withLock {
                    session.guestClipboard = text
                    session.guestClipboardSerial &+= 1
                }
                cb?(ud)
            case .agentReport(let text):
                if text.isEmpty { session.agentCache.reset() }
            default:
                break
            }
        }
        link.onTerminated = { [weak self] _ in
            guard let self else { return }
            let removed = lock.withLock { () -> Bool in
                if self.sessions[deviceID] === session {
                    self.sessions.removeValue(forKey: deviceID)
                    return true
                }
                return false
            }
            if removed { cb?(ud) }
        }
        link.onInvalidated = { [weak self] err in
            guard let self else { return }
            Self.bridgeLog("boot invalidated (\(deviceID)): \(err.description)")
            lock.withLock { self.lastError = err.description }
            cb?(ud)
        }

        link.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                Self.bridgeLog("link.start failed (\(deviceID)): \(err.description)")
                lock.withLock {
                    self.lastError = err.description
                    if self.sessions[deviceID] === session {
                        self.sessions.removeValue(forKey: deviceID)
                    }
                }
                cb?(ud)
            case .success(let info):
                Self.bridgeLog("link.start succeeded (\(deviceID)): pid=\(info.pid) dylib=\(info.dylibPath)")
                let hw = info.deviceInfo
                do {
                    let bootClock = lock.withLock { session.tweakSettings.clock(clockPinned: false) }
                    let boot = try PreparedDeviceBoot.prepare(
                        board: board,
                        base: baseURL,
                        overlay: overlayDir,
                        writableNOR: writableNOR,
                        storageKey: nil,
                        bootrom: bootrom,
                        clock: bootClock
                    )
                    let workDir = overlayDir.appendingPathComponent("work", isDirectory: true)
                    let guestOfferPath = GuestAppTools.composeGuestOffer(
                        board: board,
                        build: entry.build,
                        baseDirectoryURL: baseURL,
                        workDirectoryURL: workDir,
                        guestPackageSupported: link.status?.guestPackageSupported ?? true,
                        searchRoots: Self.toolSearchRoots()
                    )
                    lock.withLock { session.packaged = (guestOfferPath != nil) }

                    let prefs = CrossPlatformSettings.load(from: self.stateRootURL)
                    var bootArgs = "amfi_allow_any_signature=1 cs_enforcement_disable=1 serial=3"
                    if prefs.verboseBoot { bootArgs += " -v" }
                    _ = session.webProxy.start()
                    var config = try boot.configuration(
                        hardware: hw,
                        bootArgs: bootArgs,
                        usbAddress: nil,
                        wifi: true,
                        guestPackage: guestOfferPath,
                        serial: "file:\(serialLogURL.path)",
                        audio: ["-audio", "driver=sdl"],
                        netdev: BootRecipe.wifiNetdev(
                            guestForward: session.webProxy.guestForward,
                            restricted: prefs.internetAccessPolicy == "never",
                            localNetwork: false
                        ),
                        refreshHz: prefs.refresh120Hz ? 120 : 60,
                        angle: prefs.useANGLE
                    )
                    var argv = config.argv
                    if let mIdx = argv.firstIndex(of: "-M"), mIdx + 1 < argv.count,
                        !argv[mIdx + 1].contains("aes-uid=")
                    {
                        argv[mIdx + 1] += ",aes-uid=hardware"
                    }
                    if prefs.debugPortEnabled, prefs.debugPort > 0 {
                        argv.append(contentsOf: ["-gdb", "tcp:127.0.0.1:\(prefs.debugPort)"])
                    }
                    config = BootConfig(argv: argv, environment: config.environment, machine: config.machine)
                    link.request(.boot(config), timeout: 30) { [weak self] reply in
                        guard let self else { return }
                        switch reply {
                        case .success(.ok(true)):
                            Self.bridgeLog("boot ok (\(deviceID)) guestOffer=\(guestOfferPath ?? "nil")")
                            session.isBooted = true
                            self.scheduleSessionPostBoot(session)
                        case .success(.failure(let msg)):
                            Self.bridgeLog("boot reply failure (\(deviceID)): \(msg)")
                            lock.withLock { self.lastError = msg }
                            link.terminate()
                        case .failure(let err):
                            Self.bridgeLog("boot request error (\(deviceID)): \(err.description)")
                            lock.withLock { self.lastError = err.description }
                            link.terminate()
                        default:
                            break
                        }
                        cb?(ud)
                    }
                } catch {
                    Self.bridgeLog("boot prepare failed (\(deviceID)): \(error.localizedDescription)")
                    lock.withLock { self.lastError = "Boot prepare failed: \(error.localizedDescription)" }
                    link.terminate()
                    cb?(ud)
                }
            }
        }
        cb?(ud)
        return true
    }

    nonisolated private func scheduleSessionPostBoot(_ session: ActiveSession) {
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        let task = Task.detached { [weak self] in
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard await agent.waitAlive(seconds: 60), !Task.isCancelled else { return }
            let packaged = lock.withLock { session.packaged }
            let guest = GuestServices(agent: agent, packaged: packaged)
            if let caDER = session.webProxy.prepareRootCA() {
                let roots = Self.toolSearchRoots()
                let localLoader: (String) throws -> Data = { name in
                    guard
                        let d = GuestAppTools.resolveGuestToolData(
                            named: name,
                            board: session.board,
                            build: session.build,
                            searchRoots: roots
                        )
                    else {
                        throw GuestAppToolsError.missingGuestTool(name)
                    }
                    return d
                }
                try? await guest.routeThroughProxy(localTool: localLoader)
                try? await guest.trustCertificate(caDER, localTool: localLoader)
            }
            let tweaks = lock.withLock { session.tweakSettings }
            _ = try? await guest.applyTimeZone(
                TimeZone.current.identifier,
                keepClock: tweaks.isOn(.timeMachine)
            )
            if !tweaks.on.isEmpty || !tweaks.written.isEmpty {
                if let res = try? await GuestAppTools.applyTweakSettings(
                    tweaks,
                    version: session.iosVersion,
                    agent: agent,
                    packaged: packaged,
                    again: false
                ) {
                    lock.withLock { session.tweakSettings = res.settings }
                }
            }
            self?.listGuestApps(deviceID: session.deviceID)
            cb?(ud)
        }
        lock.withLock { session.postBootTask = task }
    }

    func stopDevice(deviceID: String) -> Bool {
        guard let session = sessions[deviceID] else { return false }
        session.link.send(.machine(.quit))
        session.link.terminate()
        sessions.removeValue(forKey: deviceID)
        callback?(userData)
        return true
    }

    func tailSerialLog(deviceID: String, maxBytes: Int = 16384) -> String {
        guard let session = sessions[deviceID] else { return "" }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: session.serialLogPath)) else {
            return ""
        }
        let slice = data.count > maxBytes ? data.suffix(maxBytes) : data
        return String(decoding: slice, as: UTF8.self)
    }

    // MARK: - Legacy Store

    nonisolated private static func runHiddenProcess(executable: String, arguments: [String]) -> (
        exitCode: UInt32, stdout: Data
    ) {
        var sa = SECURITY_ATTRIBUTES()
        sa.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
        sa.bInheritHandle = true
        sa.lpSecurityDescriptor = nil

        var readPipe: HANDLE?
        var writePipe: HANDLE?
        guard CreatePipe(&readPipe, &writePipe, &sa, 0), let rPipe = readPipe, let wPipe = writePipe else {
            return (1, Data())
        }
        SetHandleInformation(rPipe, DWORD(HANDLE_FLAG_INHERIT), 0)

        let quoteArg: (String) -> String = { arg in
            if arg.isEmpty || arg.contains(where: { $0 == " " || $0 == "\t" || $0 == "\"" }) {
                let escaped = arg.replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\""
            }
            return arg
        }
        let cmdLine = ([executable] + arguments).map(quoteArg).joined(separator: " ")
        var cmdWide = Array(cmdLine.utf16) + [0]
        var appWide = Array(executable.utf16) + [0]

        var si = STARTUPINFOW()
        si.cb = DWORD(MemoryLayout<STARTUPINFOW>.size)
        si.dwFlags = DWORD(STARTF_USESTDHANDLES) | DWORD(STARTF_USESHOWWINDOW)
        si.wShowWindow = WORD(SW_HIDE)
        si.hStdOutput = wPipe
        si.hStdError = wPipe
        si.hStdInput = nil

        var pi = PROCESS_INFORMATION()
        let created = appWide.withUnsafeBufferPointer { appPtr in
            cmdWide.withUnsafeMutableBufferPointer { cmdPtr in
                CreateProcessW(
                    appPtr.baseAddress,
                    cmdPtr.baseAddress,
                    nil,
                    nil,
                    true,
                    DWORD(CREATE_NO_WINDOW),
                    nil,
                    nil,
                    &si,
                    &pi
                )
            }
        }
        CloseHandle(wPipe)

        guard created else {
            CloseHandle(rPipe)
            return (1, Data())
        }

        var output = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        var bytesRead: DWORD = 0
        while ReadFile(rPipe, &buf, DWORD(buf.count), &bytesRead, nil), bytesRead > 0 {
            output.append(contentsOf: buf[0..<Int(bytesRead)])
        }
        CloseHandle(rPipe)

        WaitForSingleObject(pi.hProcess, INFINITE)
        var exitCode: DWORD = 1
        GetExitCodeProcess(pi.hProcess, &exitCode)
        CloseHandle(pi.hThread)
        CloseHandle(pi.hProcess)
        return (exitCode, output)
    }

    func searchStore(deviceID: String, query: String) {
        guard let entry = model.entries.first(where: { $0.id == deviceID }) else { return }
        let st = stateLock.withLock { () -> StoreSessionState in
            let existing = storeStates[deviceID] ?? StoreSessionState()
            storeStates[deviceID] = existing
            existing.task?.cancel()
            existing.query = query
            existing.isSearching = true
            existing.failed = false
            existing.statusText = query.isEmpty ? "Loading compatible apps…" : "Searching for \"\(query)\"…"
            return existing
        }
        let cb = self.callback
        let ud = self.userData
        let lock = self.stateLock
        cb?(ud)

        let productType = entry.productType
        let osVersion = entry.version
        let storeIconCacheDir = self.stateRootURL
            .appendingPathComponent("AppIcons", isDirectory: true)
            .appendingPathComponent("Store", isDirectory: true)
        Self.bridgeLog("searchStore(\(deviceID)): query='\(query)' device=\(productType) os=\(osVersion)")
        let task = Task.detached {
            do {
                let apps = try await CatalogClient.search(query, device: productType, os: osVersion)
                guard !Task.isCancelled else { return }
                Self.bridgeLog("searchStore(\(deviceID)): got \(apps.count) apps")
                lock.withLock {
                    st.apps = apps
                    st.isSearching = false
                    st.failed = false
                    st.statusText =
                        apps.isEmpty
                        ? "No matching apps found for iOS \(osVersion)."
                        : "\(apps.count) apps"
                    if let sess = self.sessions[deviceID] {
                        for idx in sess.apps.indices where sess.apps[idx].sizeBytes <= 0 {
                            let item = sess.apps[idx]
                            if let catSize = apps.first(where: {
                                ($0.bundleID != nil && $0.bundleID == item.bundleID)
                                    || $0.name.caseInsensitiveCompare(item.name) == .orderedSame
                            })?.size, catSize > 0 {
                                sess.apps[idx].sizeBytes = catSize
                                sess.apps[idx].subtitle = GuestAppTools.formatAppSubtitle(
                                    version: item.version,
                                    sizeBytes: catSize
                                )
                            }
                        }
                    }
                }
                cb?(ud)
                GuestAppTools.cacheStoreIcons(for: apps, cacheDir: storeIconCacheDir) {
                    cb?(ud)
                }
            } catch {
                guard !Task.isCancelled else { return }
                Self.bridgeLog("searchStore(\(deviceID)): error=\(error.localizedDescription)")
                lock.withLock {
                    st.isSearching = false
                    st.failed = true
                    st.statusText = "Store unavailable: \(error.localizedDescription)"
                }
                cb?(ud)
            }
        }
        stateLock.withLock { st.task = task }
    }

    func storeResultsJSON(deviceID: String) -> String {
        let storeIconCacheDir =
            stateRootURL
            .appendingPathComponent("AppIcons", isDirectory: true)
            .appendingPathComponent("Store", isDirectory: true)
        let dto = stateLock.withLock { () -> StoreStateDTO in
            let st = storeStates[deviceID] ?? StoreSessionState()
            return StoreStateDTO(
                query: st.query,
                isSearching: st.isSearching,
                failed: st.failed,
                statusText: st.statusText,
                apps: st.apps.map { app in
                    let isCompat = app.compat?.compatible ?? true
                    let reason = app.compat?.reasons.first ?? ""
                    let sub = GuestAppTools.formatAppSubtitle(
                        version: app.version,
                        sizeBytes: app.size,
                        incompatibility: isCompat ? nil : (reason.isEmpty ? "Incompatible" : reason)
                    )
                    return StoreAppDTO(
                        ipaID: app.ipaID,
                        bundleID: app.bundleID ?? "",
                        name: app.name,
                        developer: app.developer ?? "Unknown developer",
                        version: app.version ?? "",
                        minOS: app.minOS ?? "",
                        size: app.size ?? 0,
                        subtitle: sub,
                        compatible: isCompat,
                        reason: reason,
                        downloadURL: app.downloadURL.absoluteString,
                        iconURL: app.iconURL?.absoluteString ?? "",
                        iconPath: GuestAppTools.existingCachedStoreIconPath(
                            ipaID: app.ipaID, cacheDir: storeIconCacheDir)
                    )
                }
            )
        }
        let enc = JSONEncoder()
        if let data = try? enc.encode(dto), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    // MARK: - Storage Usage

    func refreshStorage() {
        storageUsage.reload()
        callback?(userData)
    }

    func storageJSON() -> String {
        let u = storageUsage.usage
        let devDTOs: [StorageDeviceDTO] = u.devices.map { d in
            let idStr = d.instance.firmware
            let name =
                model.entries.first(where: { $0.id == idStr }).map { model.label(for: $0).title }
                ?? d.instance.name ?? idStr
            return StorageDeviceDTO(
                id: idStr,
                name: name,
                baseBytes: d.base,
                dataBytes: d.data,
                snapshotBytes: d.snapshot
            )
        }
        let devTotal = devDTOs.reduce(Int64(0)) { $0 + $1.baseBytes + $1.dataBytes + $1.snapshotBytes }
        let ipswTotal = u.ipsws.reduce(Int64(0)) { $0 + $1.bytes }
        let appsTotal = u.apps.reduce(Int64(0)) { $0 + $1.size }
        let total = devTotal + ipswTotal + u.decrypted + u.logs + appsTotal
        let snap = StorageSnapshotDTO(
            measured: u.measured,
            totalBytes: total,
            devicesBytes: devTotal,
            ipswBytes: ipswTotal,
            decryptedBytes: u.decrypted,
            logsBytes: u.logs,
            appsBytes: appsTotal,
            devices: devDTOs
        )
        let enc = JSONEncoder()
        if let data = try? enc.encode(snap), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    // MARK: - Guest Services (Agent, Files, Apps, Modem, Network, Clipboard, Keyboard)

    func setNetRestrict(deviceID: String, offline: Bool) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.send(.netRestrict(offline))
    }

    func modemSet(deviceID: String, property: String, value: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.request(.modemSet(property: property, value: value), timeout: 5) { _ in }
    }

    func sendPaste(deviceID: String, text: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.send(.paste(text))
    }

    func sendKey(deviceID: String, macKeyCode: Int, down: Bool) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.send(.key(macKeyCode: macKeyCode, down: down))
    }

    func setScreenVisible(deviceID: String, visible: Bool) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.send(.screenVisible(visible))
    }

    func setBattery(deviceID: String, level: Int, charging: Bool) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.request(.battery(level: max(0, min(100, level)), charging: charging ? 1 : 0), timeout: 5) { _ in }
    }

    func setUSB(deviceID: String, connected: Bool) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        session.link.request(.usbConnection(connected), timeout: 5) { _ in }
    }

    func saveSnapshot(deviceID: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let snapPath = URL(fileURLWithPath: session.serialLogPath)
            .deletingLastPathComponent()
            .appendingPathComponent("snapshot.bin").path
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        lock.withLock { session.transferStatus = "Saving snapshot…" }
        cb?(ud)
        session.link.send(.snapshotSave(path: snapPath))
        Task.detached {
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(250))
                if let reply = try? await session.link.request(.snapshotStatus, timeout: 5),
                    case .snapshot(let status, let err) = reply
                {
                    if status == 0 { continue }
                    lock.withLock {
                        if let err, !err.isEmpty {
                            session.transferStatus = "Snapshot failed: \(err)"
                        } else {
                            session.transferStatus = "Saved snapshot"
                        }
                    }
                    cb?(ud)
                    return
                }
            }
            lock.withLock { session.transferStatus = "Snapshot timed out" }
            cb?(ud)
        }
    }

    func guestStateJSON(deviceID: String) -> String {
        let dto: GuestStateDTO = stateLock.withLock {
            guard let s = sessions[deviceID] else {
                return GuestStateDTO(
                    agentAlive: false,
                    agentStatus: 0,
                    locked: false,
                    frontmost: "",
                    filesPath: "/var/mobile/Media",
                    filesStatus: "Device is not running",
                    files: [],
                    fileContainers: [
                        GuestFileContainer(title: "Media", rootPath: "/var/mobile/Media"),
                        GuestFileContainer(title: "File System", rootPath: "/")
                    ],
                    freeSpaceBytes: 0,
                    showHiddenFiles: false,
                    appsStatus: "Device is not running",
                    apps: [],
                    transferStatus: ""
                )
            }
            let agent = GuestAgent(link: s.link, cache: s.agentCache)
            let rep = agent.report
            return GuestStateDTO(
                agentAlive: agent.isAlive,
                agentStatus: agent.status,
                locked: rep?.isLocked ?? false,
                frontmost: rep?.foreground?.name ?? "",
                filesPath: s.filesPath,
                filesStatus: s.filesStatus,
                files: s.files,
                fileContainers: s.fileContainers,
                freeSpaceBytes: s.freeSpaceBytes,
                showHiddenFiles: s.showHiddenFiles,
                appsStatus: s.appsStatus,
                apps: s.apps,
                transferStatus: s.transferStatus
            )
        }
        let enc = JSONEncoder()
        if let data = try? enc.encode(dto), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    func listGuestFiles(deviceID: String, path: String) {
        let cleanPath = path.isEmpty ? "/var/mobile/Media" : path
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        let showHidden = lock.withLock { () -> Bool in
            session.filesPath = cleanPath
            session.filesStatus = "Loading…"
            return session.showHiddenFiles
        }
        cb?(ud)
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard agent.isAlive else {
                lock.withLock {
                    session.files = []
                    session.filesStatus = "Waiting for guest agent"
                }
                cb?(ud)
                return
            }
            do {
                let items = try await GuestAppTools.listFiles(agent: agent, path: cleanPath, showHidden: showHidden)
                let containers = await GuestAppTools.listFileContainers(agent: agent)
                let freeB = await GuestAppTools.freeSpaceBytes(agent: agent, path: cleanPath) ?? 0
                let parsed = items.map {
                    GuestFileEntryDTO(name: $0.name, path: $0.path, isDir: $0.isDir, size: $0.size)
                }
                let freeStr =
                    freeB > 0 ? " · \(CrossPlatformStorageActions.formatBytes(freeB)) free" : ""
                lock.withLock {
                    session.filesPath = cleanPath
                    session.files = parsed
                    session.fileContainers = containers
                    session.freeSpaceBytes = freeB
                    session.filesStatus =
                        (parsed.isEmpty ? "Empty folder" : "\(parsed.count) items") + freeStr
                }
            } catch {
                lock.withLock {
                    session.files = []
                    session.filesStatus = error.localizedDescription
                }
            }
            cb?(ud)
        }
    }

    func pullGuestFile(deviceID: String, remotePath: String, localPath: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        lock.withLock { session.transferStatus = "Downloading \(URL(fileURLWithPath: remotePath).lastPathComponent)…" }
        cb?(ud)
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            do {
                guard let data = try await agent.get(remotePath, limit: 32 * 1024 * 1024) else {
                    lock.withLock { session.transferStatus = "File not found on device" }
                    cb?(ud)
                    return
                }
                try data.write(to: URL(fileURLWithPath: localPath), options: .atomic)
                lock.withLock { session.transferStatus = "Saved \(URL(fileURLWithPath: localPath).lastPathComponent)" }
            } catch {
                lock.withLock { session.transferStatus = "Download failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }

    func pushGuestFile(deviceID: String, localPath: String, remoteDir: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        let fileName = URL(fileURLWithPath: localPath).lastPathComponent
        let base = remoteDir.hasSuffix("/") ? String(remoteDir.dropLast()) : remoteDir
        let remotePath = "\(base)/\(fileName)"
        lock.withLock { session.transferStatus = "Uploading \(fileName)…" }
        cb?(ud)
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: localPath))
                try await agent.put(remotePath, mode: 0o644, data)
                if remotePath.hasPrefix("/var/mobile") {
                    try? await agent.chown(501, 501, remotePath)
                }
                let showHidden = lock.withLock { session.showHiddenFiles }
                let items =
                    (try? await GuestAppTools.listFiles(
                        agent: agent, path: remoteDir, showHidden: showHidden)) ?? []
                let parsed = items.map {
                    GuestFileEntryDTO(name: $0.name, path: $0.path, isDir: $0.isDir, size: $0.size)
                }
                lock.withLock {
                    session.transferStatus = "Uploaded \(fileName)"
                    session.files = parsed
                    session.filesStatus = "\(parsed.count) items"
                }
            } catch {
                lock.withLock { session.transferStatus = "Upload failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }

    nonisolated func listGuestApps(deviceID: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        lock.withLock { session.appsStatus = "Loading…" }
        cb?(ud)
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard agent.isAlive else {
                lock.withLock {
                    if agent.status == 2 {
                        session.appsStatus =
                            session.apps.isEmpty
                            ? "Device asleep"
                            : "\(session.apps.count) \(session.apps.count == 1 ? "app" : "apps")"
                    } else {
                        session.apps = []
                        session.appsStatus = "Waiting for guest agent"
                    }
                }
                cb?(ud)
                return
            }
            do {
                let iconCacheDir = self.stateRootURL
                    .appendingPathComponent("AppIcons", isDirectory: true)
                    .appendingPathComponent(deviceID, isDirectory: true)
                let cachedStoreApps = lock.withLock { self.storeStates[deviceID]?.apps ?? [] }
                let userApps = try await GuestAppTools.listUserApps(agent: agent, iconCacheDir: iconCacheDir).map {
                    var sz = $0.sizeBytes
                    var sub = $0.subtitle
                    if sz <= 0 {
                        let bid = $0.bundleID
                        let nm = $0.name
                        if let catSize = cachedStoreApps.first(where: {
                            ($0.bundleID != nil && $0.bundleID == bid)
                                || $0.name.caseInsensitiveCompare(nm) == .orderedSame
                        })?.size, catSize > 0 {
                            sz = catSize
                            sub = GuestAppTools.formatAppSubtitle(version: $0.version, sizeBytes: sz)
                        }
                    }
                    return GuestAppEntryDTO(
                        bundleID: $0.bundleID,
                        name: $0.name,
                        version: $0.version,
                        sizeBytes: sz,
                        subtitle: sub,
                        containerPath: $0.containerPath,
                        iconPath: $0.iconPath
                    )
                }
                lock.withLock {
                    session.apps = userApps
                    session.appsStatus =
                        userApps.isEmpty
                        ? "No installed apps"
                        : "\(userApps.count) \(userApps.count == 1 ? "app" : "apps")"
                }
            } catch {
                lock.withLock {
                    session.apps = []
                    session.appsStatus = error.localizedDescription
                }
            }
            cb?(ud)
        }
    }

    func launchGuestApp(deviceID: String, bundleID: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            do {
                try await GuestAppTools.launchApp(bundleID: bundleID, link: session.link, agent: agent)
                lock.withLock { session.transferStatus = "Launched \(bundleID)" }
            } catch {
                lock.withLock { session.transferStatus = "Launch failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }

    nonisolated private static func toolSearchRoots() -> [URL] {
        [
            exeDirectory(),
            URL(fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross"#)
        ]
    }

    nonisolated func uninstallGuestApp(deviceID: String, bundleID: String) {
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        Task.detached { [weak self] in
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            lock.withLock { session.transferStatus = "Removing \(bundleID)…" }
            cb?(ud)
            do {
                let out = try await GuestAppTools.uninstallApp(
                    bundleID: bundleID,
                    boardRaw: deviceID,
                    link: session.link,
                    agent: agent,
                    toolSearchRoots: Self.toolSearchRoots()
                )
                Self.bridgeLog("uninstall(\(deviceID)) \(bundleID): \(out)")
                lock.withLock { session.transferStatus = "Removed \(bundleID)" }
                cb?(ud)
                self?.listGuestApps(deviceID: deviceID)
            } catch {
                Self.bridgeLog("uninstall(\(deviceID)) failed: \(String(describing: error))")
                lock.withLock { session.transferStatus = "Uninstall failed: \(error.localizedDescription)" }
                cb?(ud)
            }
        }
    }

    nonisolated func installIPA(deviceID: String, ipaPath: String, appName: String) {
        let ipaURL = URL(fileURLWithPath: ipaPath)
        guard let session = stateLock.withLock({ sessions[deviceID] }) else { return }
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData

        Task.detached { [weak self] in
            Self.bridgeLog("installIPA(\(deviceID)): start \(ipaPath)")
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            do {
                let result = try await GuestAppTools.installIPA(
                    at: ipaURL,
                    appName: appName,
                    boardRaw: deviceID,
                    link: session.link,
                    agent: agent,
                    toolSearchRoots: Self.toolSearchRoots()
                ) { status in
                    lock.withLock { session.transferStatus = status }
                    cb?(ud)
                }
                Self.bridgeLog(
                    "installIPA(\(deviceID)): installed \(result.displayName) (\(result.bundleID)) -> \(result.output)")
                lock.withLock { session.transferStatus = "Installed \(result.displayName)" }
                cb?(ud)
                self?.listGuestApps(deviceID: deviceID)
            } catch {
                Self.bridgeLog("installIPA(\(deviceID)) failed: \(String(describing: error))")
                lock.withLock { session.transferStatus = "Install failed: \(error.localizedDescription)" }
                cb?(ud)
            }
        }
    }

    func downloadStoreApp(deviceID: String, appName: String, urlString: String) {
        let lock = self.stateLock
        let cb = self.callback
        let ud = self.userData
        let appsDir = stateRootURL.appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("Apps", isDirectory: true)
        try? FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        let safe = appName.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        let destURL = appsDir.appendingPathComponent("\(String(safe)).ipa")
        let session = lock.withLock { sessions[deviceID] }
        lock.withLock { session?.transferStatus = "Downloading \(appName)…" }
        cb?(ud)
        Task.detached { [weak self] in
            guard let downloadURL = URL(string: urlString) else {
                lock.withLock { session?.transferStatus = "Download failed: Invalid URL" }
                cb?(ud)
                return
            }
            do {
                var req = URLRequest(url: downloadURL)
                req.timeoutInterval = 120
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(
                        domain: "LegacyStore",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                    )
                }
                try data.write(to: destURL, options: .atomic)
                Self.bridgeLog("downloadStoreApp(\(deviceID)): saved \(destURL.path), starting guest install")
                self?.installIPA(deviceID: deviceID, ipaPath: destURL.path, appName: appName)
            } catch {
                lock.withLock { session?.transferStatus = "Download failed: \(error.localizedDescription)" }
                cb?(ud)
            }
        }
    }
}

private func dupCString(_ s: String) -> UnsafeMutablePointer<CChar>? {
    _strdup(s)
}

// MARK: - Exported C ABI

@_cdecl("lt_bridge_create")
public func ltBridgeCreate(
    _ stateRootPath: UnsafePointer<CChar>?,
    _ catalogPath: UnsafePointer<CChar>?,
    _ callback: LTStateCallback?,
    _ userData: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer? {
    guard let stateRootPath, let catalogPath else { return nil }
    let sr = String(cString: stateRootPath)
    let cp = String(cString: catalogPath)
    return MainActor.assumeIsolated {
        guard let ctx = try? BridgeContext(stateRootPath: sr, catalogPath: cp, callback: callback, userData: userData)
        else {
            return nil
        }
        return Unmanaged.passRetained(ctx).toOpaque()
    }
}

@_cdecl("lt_bridge_destroy")
public func ltBridgeDestroy(_ raw: UnsafeMutableRawPointer?) {
    guard let raw else { return }
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeRetainedValue()
        for (_, session) in ctx.sessions {
            session.link.terminate()
        }
        ctx.sessions.removeAll()
        ctx.model.invalidate()
    }
}

@_cdecl("lt_bridge_free_string")
public func ltBridgeFreeString(_ ptr: UnsafeMutablePointer<CChar>?) {
    if let ptr { free(ptr) }
}

@_cdecl("lt_bridge_get_devices_json")
public func ltBridgeGetDevicesJson(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("[]") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.devicesJSON())
    }
}

@_cdecl("lt_bridge_get_catalog_json")
public func ltBridgeGetCatalogJson(_ raw: UnsafeMutableRawPointer?, _ showExperimental: Int32)
    -> UnsafeMutablePointer<CChar>?
{
    guard let raw else { return dupCString("[]") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.catalogJSON(showExperimental: showExperimental != 0))
    }
}

@_cdecl("lt_bridge_add_device")
public func ltBridgeAddDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ catalogID: UnsafePointer<CChar>?,
    _ customName: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let catalogID else { return 0 }
    let cid = String(cString: catalogID)
    let cname = customName.map { String(cString: $0) } ?? ""
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.model.add([cid])
        if !cname.isEmpty, let entry = ctx.model.entries.first(where: { $0.id == cid }) {
            ctx.model.rename(entry, to: cname)
        }
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_rename_device")
public func ltBridgeRenameDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ newName: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID, let newName else { return 0 }
    let did = String(cString: deviceID)
    let name = String(cString: newName)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let entry = ctx.model.entries.first(where: { $0.id == did }) else { return 0 }
        ctx.model.rename(entry, to: name)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_remove_device")
public func ltBridgeRemoveDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        _ = ctx.stopDevice(deviceID: did)
        if let entry = ctx.catalog.entry(id: did) {
            ctx.jobs.cancel(entry)
        }
        guard let entry = ctx.model.entries.first(where: { $0.id == did }) else { return 0 }
        let overlay = ctx.stateRootURL.appendingPathComponent("Overlays/\(did)", isDirectory: true)
        try? FileManager.default.removeItem(at: overlay)
        for inst in ctx.library.instances(firmware: did) {
            let dir = inst.paths(state: ctx.stateRootURL, logs: ctx.stateRootURL).directory
            try? FileManager.default.removeItem(at: dir)
        }
        ctx.library.reload()
        ctx.model.removeFromList(entry)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_pump")
public func ltBridgePump(_ raw: UnsafeMutableRawPointer?) {
    guard raw != nil else { return }
    let deadline = ProcessInfo.processInfo.systemUptime + 0.003
    for _ in 0..<24 {
        _ = RunLoop.main.run(mode: .default, before: Date())
        if ProcessInfo.processInfo.systemUptime >= deadline { break }
    }
}

@_cdecl("lt_bridge_is_sleeping")
public func ltBridgeIsSleeping(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.sessions[did], let st = session.link.status else { return 0 }
        return st.displaySleeping ? 1 : 0
    }
}

@_cdecl("lt_bridge_boot_device")
public func ltBridgeBootDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return ctx.bootDevice(deviceID: did) ? 1 : 0
    }
}

@_cdecl("lt_bridge_stop_device")
public func ltBridgeStopDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return ctx.stopDevice(deviceID: did) ? 1 : 0
    }
}

@_cdecl("lt_bridge_poll_frame")
public func ltBridgePollFrame(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ outPixels: UnsafeMutablePointer<UnsafeRawPointer?>?,
    _ outW: UnsafeMutablePointer<Int32>?,
    _ outH: UnsafeMutablePointer<Int32>?,
    _ outSeq: UnsafeMutablePointer<UInt64>?
) -> Int32 {
    guard let raw, let deviceID, let outPixels, let outW, let outH, let outSeq else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.sessions[did], let frame = session.link.frontFrame() else { return 0 }
        outPixels.pointee = frame.pixels
        outW.pointee = Int32(frame.width)
        outH.pointee = Int32(frame.height)
        outSeq.pointee = frame.serial
        return 1
    }
}

@_cdecl("lt_bridge_touch")
public func ltBridgeTouch(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ fingerID: Int32,
    _ phase: Int32,
    _ nx: Double,
    _ ny: Double
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.touch(slot: Int(fingerID), phase: Int(phase), x: nx, y: ny))
    }
}

@_cdecl("lt_bridge_touch2")
public func ltBridgeTouch2(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ phase: Int32,
    _ nx: Double,
    _ ny: Double
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.touch2(phase: Int(phase), x: nx, y: ny))
    }
}

@_cdecl("lt_bridge_button")
public func ltBridgeButton(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ code: Int32,
    _ down: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.button(Int(code), down: down != 0))
    }
}

@_cdecl("lt_bridge_machine_op")
public func ltBridgeMachineOp(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ opName: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let opName else { return }
    let did = String(cString: deviceID)
    guard let op = MachineOp(rawValue: String(cString: opName)) else { return }
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.machine(op))
    }
}

@_cdecl("lt_bridge_rotate")
public func ltBridgeRotate(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ clockwise: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.rotate(clockwise: clockwise != 0))
    }
}

@_cdecl("lt_bridge_shake")
public func ltBridgeShake(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.shake)
    }
}

@_cdecl("lt_bridge_paste")
public func ltBridgePaste(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ text: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let text else { return }
    let did = String(cString: deviceID)
    let str = String(cString: text)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sessions[did]?.link.send(.paste(str))
    }
}

@_cdecl("lt_bridge_get_logs")
public func ltBridgeGetLogs(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw, let deviceID else { return dupCString("") }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.tailSerialLog(deviceID: did))
    }
}

@_cdecl("lt_bridge_can_prepare")
public func ltBridgeCanPrepare(_ raw: UnsafeMutableRawPointer?) -> Int32 {
    guard let raw else { return 0 }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return ctx.jobs.canDownload ? 1 : 0
    }
}

@_cdecl("lt_bridge_prepare_device")
public func ltBridgePrepareDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ catalogID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let catalogID else { return 0 }
    let cid = String(cString: catalogID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let entry = ctx.catalog.entry(id: cid) else { return 0 }
        ctx.jobs.downloadAndPrepare(entry)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_import_ipsw")
public func ltBridgeImportIpsw(
    _ raw: UnsafeMutableRawPointer?,
    _ ipswPath: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let ipswPath else { return 0 }
    let path = String(cString: ipswPath)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.jobs.importIPSW(URL(fileURLWithPath: path), for: nil)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_cancel_job")
public func ltBridgeCancelJob(
    _ raw: UnsafeMutableRawPointer?,
    _ catalogID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let catalogID else { return 0 }
    let cid = String(cString: catalogID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let entry = ctx.catalog.entry(id: cid) else { return 0 }
        ctx.jobs.cancel(entry)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_search_store")
public func ltBridgeSearchStore(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ query: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    let q = query.map { String(cString: $0) } ?? ""
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.searchStore(deviceID: did, query: q)
    }
}

@_cdecl("lt_bridge_get_store_results_json")
public func ltBridgeGetStoreResultsJson(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw, let deviceID else { return dupCString("{}") }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.storeResultsJSON(deviceID: did))
    }
}

@_cdecl("lt_bridge_refresh_storage")
public func ltBridgeRefreshStorage(_ raw: UnsafeMutableRawPointer?) {
    guard let raw else { return }
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.refreshStorage()
    }
}

@_cdecl("lt_bridge_get_storage_json")
public func ltBridgeGetStorageJson(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("{}") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.storageJSON())
    }
}

@_cdecl("lt_bridge_set_net_restrict")
public func ltBridgeSetNetRestrict(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ offline: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.setNetRestrict(deviceID: did, offline: offline != 0)
    }
}

@_cdecl("lt_bridge_modem_set")
public func ltBridgeModemSet(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ property: UnsafePointer<CChar>?,
    _ value: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let property, let value else { return }
    let did = String(cString: deviceID)
    let prop = String(cString: property)
    let val = String(cString: value)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.modemSet(deviceID: did, property: prop, value: val)
    }
}

@_cdecl("lt_bridge_key")
public func ltBridgeKey(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ macKeyCode: Int32,
    _ down: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.sendKey(deviceID: did, macKeyCode: Int(macKeyCode), down: down != 0)
    }
}

@_cdecl("lt_bridge_screen_visible")
public func ltBridgeScreenVisible(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ visible: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.setScreenVisible(deviceID: did, visible: visible != 0)
    }
}

@_cdecl("lt_bridge_guest_state_json")
public func ltBridgeGuestStateJson(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw, let deviceID else { return dupCString("{}") }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.guestStateJSON(deviceID: did))
    }
}

@_cdecl("lt_bridge_guest_list_files")
public func ltBridgeGuestListFiles(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ path: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    let p = path.map { String(cString: $0) } ?? "/var/mobile/Media"
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.listGuestFiles(deviceID: did, path: p)
    }
}

@_cdecl("lt_bridge_guest_pull_file")
public func ltBridgeGuestPullFile(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ remotePath: UnsafePointer<CChar>?,
    _ localPath: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let remotePath, let localPath else { return }
    let did = String(cString: deviceID)
    let rp = String(cString: remotePath)
    let lp = String(cString: localPath)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.pullGuestFile(deviceID: did, remotePath: rp, localPath: lp)
    }
}

@_cdecl("lt_bridge_guest_push_file")
public func ltBridgeGuestPushFile(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ localPath: UnsafePointer<CChar>?,
    _ remoteDir: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let localPath, let remoteDir else { return }
    let did = String(cString: deviceID)
    let lp = String(cString: localPath)
    let rd = String(cString: remoteDir)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.pushGuestFile(deviceID: did, localPath: lp, remoteDir: rd)
    }
}

@_cdecl("lt_bridge_guest_list_apps")
public func ltBridgeGuestListApps(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.listGuestApps(deviceID: did)
    }
}

@_cdecl("lt_bridge_guest_launch_app")
public func ltBridgeGuestLaunchApp(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ bundleID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let bundleID else { return }
    let did = String(cString: deviceID)
    let bid = String(cString: bundleID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.launchGuestApp(deviceID: did, bundleID: bid)
    }
}

@_cdecl("lt_bridge_install_ipa")
public func ltBridgeInstallIpa(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ ipaPath: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let ipaPath else { return }
    let did = String(cString: deviceID)
    let path = String(cString: ipaPath)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.installIPA(deviceID: did, ipaPath: path, appName: "")
    }
}

@_cdecl("lt_bridge_guest_uninstall_app")
public func ltBridgeGuestUninstallApp(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ bundleID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let bundleID else { return }
    let did = String(cString: deviceID)
    let bid = String(cString: bundleID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.uninstallGuestApp(deviceID: did, bundleID: bid)
    }
}

@_cdecl("lt_bridge_store_download_ipa")
public func ltBridgeStoreDownloadIpa(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ appName: UnsafePointer<CChar>?,
    _ url: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let appName, let url else { return }
    let did = String(cString: deviceID)
    let name = String(cString: appName)
    let u = String(cString: url)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.downloadStoreApp(deviceID: did, appName: name, urlString: u)
    }
}

@_cdecl("lt_bridge_set_battery")
public func ltBridgeSetBattery(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ level: Int32,
    _ charging: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.setBattery(deviceID: did, level: Int(level), charging: charging != 0)
    }
}

@_cdecl("lt_bridge_set_usb")
public func ltBridgeSetUsb(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ connected: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.setUSB(deviceID: did, connected: connected != 0)
    }
}

@_cdecl("lt_bridge_save_snapshot")
public func ltBridgeSaveSnapshot(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.saveSnapshot(deviceID: did)
    }
}

@_cdecl("lt_bridge_resume_snapshot")
public func ltBridgeResumeSnapshot(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        if let s = ctx.stateLock.withLock({ ctx.sessions[did] }) {
            s.link.send(.snapshotResume)
            ctx.stateLock.withLock { s.transferStatus = "Resumed snapshot" }
            ctx.callback?(ctx.userData)
        }
    }
}

@_cdecl("lt_bridge_set_attitude")
public func ltBridgeSetAttitude(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ pitch: Double,
    _ roll: Double,
    _ pose: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.stateLock.withLock({ ctx.sessions[did] })?.link.send(.attitude(pitch: pitch, roll: roll, pose: Int(pose)))
    }
}

@_cdecl("lt_bridge_set_compass")
public func ltBridgeSetCompass(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ heading: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        if let link = ctx.stateLock.withLock({ ctx.sessions[did]?.link }) {
            Task.detached { _ = try? await link.request(.compass(Int(heading)), timeout: 5) }
        }
    }
}

@_cdecl("lt_bridge_set_hardware_keyboard")
public func ltBridgeSetHardwareKeyboard(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ connected: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        if let link = ctx.stateLock.withLock({ ctx.sessions[did]?.link }) {
            Task.detached { _ = try? await link.request(.hardwareKeyboard(connected != 0), timeout: 5) }
        }
    }
}

@_cdecl("lt_bridge_set_local_network")
public func ltBridgeSetLocalNetwork(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ allow: Int32
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.stateLock.withLock({ ctx.sessions[did] })?.link.send(.netLocalNetwork(allow != 0))
    }
}

@_cdecl("lt_bridge_erase_device")
public func ltBridgeEraseDevice(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        _ = ctx.stopDevice(deviceID: did)
        let entry = ctx.model.entries.first { $0.id == did }
        let overlay = ctx.resolveOverlayDirectory(for: did, board: entry?.board ?? "")
        do {
            try GuestAppTools.eraseUserData(in: overlay)
            ctx.callback?(ctx.userData)
            return 1
        } catch {
            ctx.lastError = error.localizedDescription
            ctx.callback?(ctx.userData)
            return 0
        }
    }
}

@_cdecl("lt_bridge_bug_report_info")
public func ltBridgeBugReportInfo(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString(GuestAppTools.bugReportText()) }
    let did = deviceID.map { String(cString: $0) } ?? ""
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let entry = ctx.model.entries.first { $0.id == did }
        let baseURL = entry.flatMap { ctx.resolvePreparedBase(for: $0) }
        let session = ctx.stateLock.withLock { ctx.sessions[did] }
        let tweaks = ctx.stateLock.withLock {
            session.map { s in Tweak.allCases.filter { s.tweakSettings.isOn($0) }.map(\.title) } ?? []
        }
        let bridgeLogURL = BridgeContext.exeDirectory().appendingPathComponent("bridge.log")
        let text = GuestAppTools.bugReportText(
            deviceName: entry.map { ctx.model.displayName(for: $0) },
            board: entry?.board,
            iosVersion: entry?.version,
            build: entry?.build,
            entryID: entry?.id,
            state: session != nil ? "Running" : "Stopped",
            activeTweaks: tweaks,
            baseDirectoryURL: baseURL,
            appLogURL: bridgeLogURL
        )
        return dupCString(text)
    }
}

@_cdecl("lt_bridge_export_diagnostics")
public func ltBridgeExportDiagnostics(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ destPath: UnsafePointer<CChar>?
) {
    guard let raw, let destPath else { return }
    let did = deviceID.map { String(cString: $0) } ?? ""
    let dest = URL(fileURLWithPath: String(cString: destPath))
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let entry = ctx.model.entries.first { $0.id == did }
        let baseURL = entry.flatMap { ctx.resolvePreparedBase(for: $0) }
        let session = ctx.stateLock.withLock { ctx.sessions[did] }
        let bridgeLogURL = BridgeContext.exeDirectory().appendingPathComponent("bridge.log")
        let info = GuestAppTools.bugReportText(
            deviceName: entry.map { ctx.model.displayName(for: $0) },
            board: entry?.board,
            iosVersion: entry?.version,
            build: entry?.build,
            entryID: entry?.id,
            state: session != nil ? "Running" : "Stopped",
            baseDirectoryURL: baseURL,
            appLogURL: bridgeLogURL
        )
        let secrets = GuestAppTools.collectSecrets(baseDirectoryURL: baseURL)
        let deviceLogs: [URL] = session.map { [URL(fileURLWithPath: $0.serialLogPath)] } ?? []
        let lock = ctx.stateLock
        let cb = ctx.callback
        let ud = ctx.userData
        Task.detached {
            do {
                try await DiagnosticsExport.write(
                    to: dest,
                    logs: [bridgeLogURL],
                    deviceLogs: deviceLogs,
                    info: info,
                    secrets: secrets
                )
                lock.withLock { session?.transferStatus = "Saved diagnostics to \(dest.lastPathComponent)" }
            } catch {
                lock.withLock { session?.transferStatus = "Diagnostics export failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }
}

@_cdecl("lt_bridge_get_guest_clipboard")
public func ltBridgeGetGuestClipboard(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ outSerial: UnsafeMutablePointer<UInt64>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw, let deviceID else { return dupCString("") }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let (text, serial) = ctx.stateLock.withLock { () -> (String, UInt64) in
            guard let s = ctx.sessions[did] else { return ("", 0) }
            return (s.guestClipboard, s.guestClipboardSerial)
        }
        outSerial?.pointee = serial
        return dupCString(text)
    }
}

@_cdecl("lt_bridge_set_accessibility")
public func ltBridgeSetAccessibility(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ key: UnsafePointer<CChar>?,
    _ enabled: Int32
) {
    guard let raw, let deviceID, let key else { return }
    let did = String(cString: deviceID)
    let k = String(cString: key)
    let on = enabled != 0
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return }
        let lock = ctx.stateLock
        let cb = ctx.callback
        let ud = ctx.userData
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard await GuestAppTools.ensureAwake(link: session.link, agent: agent, seconds: 10) else { return }
            let feature: AccessibilityFeature =
                switch k {
                case "VoiceOverTouchEnabled", "voiceOver": .voiceOver
                case "ZoomTouchEnabled", "zoom": .zoom
                case "InvertColorsEnabled", "invertColors": .invertColors
                case "MonoAudioEnabled", "monoAudio": .monoAudio
                default: .speakAutoText
                }
            let packaged = lock.withLock { session.packaged }
            do {
                try await GuestAppTools.setAccessibility(feature, enabled: on, agent: agent, packaged: packaged)
                lock.withLock {
                    session.transferStatus = "\(feature.title(version: session.iosVersion)): \(on ? "On" : "Off")"
                }
            } catch {
                lock.withLock { session.transferStatus = "Accessibility failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }
}

@_cdecl("lt_bridge_apply_tweak")
public func ltBridgeApplyTweak(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ domain: UnsafePointer<CChar>?,
    _ key: UnsafePointer<CChar>?,
    _ value: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let domain, let key, let value else { return }
    let did = String(cString: deviceID)
    let dom = String(cString: domain)
    let k = String(cString: key)
    let v = String(cString: value)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return }
        let lock = ctx.stateLock
        let cb = ctx.callback
        let ud = ctx.userData

        // High-fidelity LightTouchCore TweakApplier path (`domain == "__tweak__"` / `"__ca_color__"` / `"__time_machine__"`)
        if dom.hasPrefix("__") {
            let nextSettings = lock.withLock { () -> TweakSettings in
                if dom == "__tweak__", let tw = Tweak(rawValue: k) {
                    if v == "true" || v == "1" {
                        session.tweakSettings.on.insert(tw)
                    } else {
                        session.tweakSettings.on.remove(tw)
                    }
                } else if dom == "__ca_color__", let rawVal = UInt32(v),
                    let col = CoreAnimationColor(rawValue: rawVal)
                {
                    session.tweakSettings.coreAnimationColor = col
                } else if dom == "__time_machine__" {
                    if v == "macworld" {
                        session.tweakSettings.clock = TweakSettings.macworld2007
                        session.tweakSettings.on.insert(.timeMachine)
                    } else if let epoch = Double(v) {
                        session.tweakSettings.clock = Date(timeIntervalSince1970: epoch)
                    }
                }
                return session.tweakSettings
            }
            let packaged = lock.withLock { session.packaged }
            Task.detached {
                let agent = GuestAgent(link: session.link, cache: session.agentCache)
                guard await GuestAppTools.ensureAwake(link: session.link, agent: agent, seconds: 12) else { return }
                do {
                    let res = try await GuestAppTools.applyTweakSettings(
                        nextSettings,
                        version: session.iosVersion,
                        agent: agent,
                        packaged: packaged,
                        again: true
                    )
                    lock.withLock {
                        session.tweakSettings = res.settings
                        session.transferStatus =
                            res.resprung ? "Applied tweak (SpringBoard restarted)" : "Applied tweak"
                    }
                } catch {
                    lock.withLock { session.transferStatus = "Tweak failed: \(error.localizedDescription)" }
                }
                cb?(ud)
            }
            return
        }

        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard await GuestAppTools.ensureAwake(link: session.link, agent: agent, seconds: 10) else { return }
            let path = "/var/mobile/Library/Preferences/\(dom).plist"
            var dict =
                (try? await agent.get(path, limit: 256 * 1024))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
                ?? [:]
            if v == "true" {
                dict[k] = true
            } else if v == "false" {
                dict.removeValue(forKey: k)
            } else if let n = Int(v) {
                dict[k] = n
            } else {
                dict[k] = v
            }
            if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) {
                try? await agent.put(path, mode: 0o600, data)
                try? await agent.chown(501, 501, path)
                let packaged = lock.withLock { session.packaged }
                if dom == "com.apple.springboard" || dom == "com.apple.UIKit" {
                    try? await GuestServices(agent: agent, packaged: packaged).respring()
                }
                lock.withLock { session.transferStatus = "Applied tweak \(k)" }
                cb?(ud)
            }
        }
    }
}

@_cdecl("lt_bridge_storage_report_json")
public func ltBridgeStorageReportJson(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("{}") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let report = CrossPlatformStorageActions.scan(stateRoot: ctx.stateRootURL)
        if let data = try? JSONEncoder().encode(report), let s = String(data: data, encoding: .utf8) {
            return dupCString(s)
        }
        return dupCString("{}")
    }
}

@_cdecl("lt_bridge_delete_storage_item")
public func ltBridgeDeleteStorageItem(
    _ raw: UnsafeMutableRawPointer?,
    _ path: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let path else { return 0 }
    let p = String(cString: path)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let ok = CrossPlatformStorageActions.deleteItem(at: p, within: ctx.stateRootURL)
        if ok { ctx.callback?(ctx.userData) }
        return ok ? 1 : 0
    }
}

@_cdecl("lt_bridge_remove_cached_apps")
public func ltBridgeRemoveCachedApps(_ raw: UnsafeMutableRawPointer?) -> Int32 {
    guard let raw else { return 0 }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let count = CrossPlatformStorageActions.removeCachedApps(in: ctx.stateRootURL)
        ctx.callback?(ctx.userData)
        return Int32(count)
    }
}

@_cdecl("lt_bridge_get_settings_json")
public func ltBridgeGetSettingsJson(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("{}") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let s = CrossPlatformSettings.load(from: ctx.stateRootURL)
        if let data = try? JSONEncoder().encode(s), let str = String(data: data, encoding: .utf8) {
            return dupCString(str)
        }
        return dupCString("{}")
    }
}

@_cdecl("lt_bridge_save_settings_json")
public func ltBridgeSaveSettingsJson(
    _ raw: UnsafeMutableRawPointer?,
    _ json: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let json else { return 0 }
    let str = String(cString: json)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let data = str.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(CrossPlatformSettings.self, from: data)
        else { return 0 }
        decoded.save(to: ctx.stateRootURL)
        return 1
    }
}

@_cdecl("lt_bridge_about_text")
public func ltBridgeAboutText() -> UnsafeMutablePointer<CChar>? {
    MainActor.assumeIsolated {
        let roots = [
            BridgeContext.exeDirectory(),
            URL(fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross"#)
        ]
        let full = CrossPlatformHelp.aboutCreditsText(searchRoots: roots)
        return dupCString(full.isEmpty ? CrossPlatformHelp.aboutText : full)
    }
}

@_cdecl("lt_bridge_force_stop")
public func ltBridgeForceStop(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        if let s = ctx.stateLock.withLock({ ctx.sessions.removeValue(forKey: did) }) {
            s.webProxy.stop()
            s.link.kill()
            ctx.callback?(ctx.userData)
        }
    }
}

@_cdecl("lt_bridge_set_wayback")
public func ltBridgeSetWayback(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ dateStr: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID else { return }
    let did = String(cString: deviceID)
    let date = dateStr.map { String(cString: $0) } ?? ""
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        if let s = ctx.stateLock.withLock({ ctx.sessions[did] }) {
            s.webProxy.mode = date.isEmpty ? .direct : .archive(date: date)
        }
    }
}

@_cdecl("lt_bridge_import_media")
public func ltBridgeImportMedia(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ localPath: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let localPath else { return }
    let did = String(cString: deviceID)
    let path = String(cString: localPath)
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return }
        let lock = ctx.stateLock
        let cb = ctx.callback
        let ud = ctx.userData
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        lock.withLock { session.transferStatus = "Importing \(name)…" }
        cb?(ud)
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            let packaged = lock.withLock { session.packaged }
            let roots = [
                BridgeContext.exeDirectory(),
                URL(fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross"#)
            ]
            do {
                let result = try await CrossPlatformMedia.importMedia(
                    at: url,
                    board: session.board,
                    build: session.build,
                    link: session.link,
                    agent: agent,
                    packaged: packaged,
                    toolSearchRoots: roots
                ) { status in
                    lock.withLock { session.transferStatus = status }
                    cb?(ud)
                }
                let dest: String =
                    switch result.kind {
                    case .photo: "Photos"
                    case .song: "Music"
                    case .video: "Videos"
                    }
                lock.withLock {
                    session.transferStatus =
                        result.committedToLibrary
                        ? "Imported \(result.title) into \(dest)"
                        : "Uploaded \(result.title)"
                }
            } catch {
                lock.withLock { session.transferStatus = "Import failed: \(error.localizedDescription)" }
            }
            cb?(ud)
        }
    }
}

@_cdecl("lt_bridge_help_topics_json")
public func ltBridgeHelpTopicsJson(
    _ deviceName: UnsafePointer<CChar>?,
    _ query: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    let dev = deviceName.map { String(cString: $0) } ?? "iPod touch"
    let q = query.map { String(cString: $0) } ?? ""
    return MainActor.assumeIsolated {
        let roots = [
            BridgeContext.exeDirectory(),
            URL(fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross"#)
        ]
        let items = CrossPlatformHelp.topics(deviceName: dev, query: q, searchRoots: roots)
        if let data = try? JSONEncoder().encode(items), let s = String(data: data, encoding: .utf8) {
            return dupCString(s)
        }
        return dupCString("[]")
    }
}

@_cdecl("lt_bridge_licenses_json")
public func ltBridgeLicensesJson() -> UnsafeMutablePointer<CChar>? {
    MainActor.assumeIsolated {
        let roots = [
            BridgeContext.exeDirectory(),
            URL(fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross"#)
        ]
        let items = CrossPlatformHelp.licenses(searchRoots: roots)
        if let data = try? JSONEncoder().encode(items), let s = String(data: data, encoding: .utf8) {
            return dupCString(s)
        }
        return dupCString("[]")
    }
}

@_cdecl("lt_bridge_hidden_apps_json")
public func ltBridgeHiddenAppsJson(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let raw, let deviceID else { return dupCString("[]") }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return dupCString("[]") }
        struct HiddenDTO: Codable {
            let name: String
            let bundleID: String
        }
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var list: [HiddenDTO] = [] }
        let box = Box()
        let packaged = ctx.stateLock.withLock { session.packaged }
        Task.detached {
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            if agent.isAlive, let apps = try? await GuestAppTools.listHiddenApps(agent: agent, packaged: packaged) {
                box.list = apps.map { HiddenDTO(name: $0.name, bundleID: $0.bundleID) }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 4)
        if let data = try? JSONEncoder().encode(box.list), let s = String(data: data, encoding: .utf8) {
            return dupCString(s)
        }
        return dupCString("[]")
    }
}

@_cdecl("lt_bridge_guest_file_op")
public func ltBridgeGuestFileOp(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ op: UnsafePointer<CChar>?,
    _ arg1: UnsafePointer<CChar>?,
    _ arg2: UnsafePointer<CChar>?
) {
    guard let raw, let deviceID, let op else { return }
    let did = String(cString: deviceID)
    let opStr = String(cString: op)
    let a1 = arg1.map { String(cString: $0) } ?? ""
    let a2 = arg2.map { String(cString: $0) } ?? ""
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return }
        if opStr == "show_hidden" {
            let curPath = ctx.stateLock.withLock { () -> String in
                session.showHiddenFiles = (a1 == "1" || a1 == "true")
                return session.filesPath
            }
            ctx.listGuestFiles(deviceID: did, path: curPath)
            return
        }
        let lock = ctx.stateLock
        let cb = ctx.callback
        let ud = ctx.userData
        let curDir = lock.withLock { session.filesPath }
        Task.detached { [weak ctx] in
            let agent = GuestAgent(link: session.link, cache: session.agentCache)
            guard await GuestAppTools.ensureAwake(link: session.link, agent: agent, seconds: 10) else { return }
            do {
                switch opStr {
                case "mkdir":
                    try await GuestAppTools.makeFolder(agent: agent, path: a1)
                    lock.withLock { session.transferStatus = "Created folder" }
                case "rename":
                    try await GuestAppTools.renameFile(agent: agent, from: a1, to: a2)
                    lock.withLock { session.transferStatus = "Renamed item" }
                case "delete":
                    try await GuestAppTools.deleteFile(agent: agent, path: a1)
                    lock.withLock { session.transferStatus = "Deleted item" }
                default:
                    break
                }
                let currentDir = curDir
                await MainActor.run {
                    ctx?.listGuestFiles(deviceID: did, path: currentDir)
                }
            } catch {
                lock.withLock { session.transferStatus = "File operation failed: \(error.localizedDescription)" }
                cb?(ud)
            }
        }
    }
}

@_cdecl("lt_bridge_console_log")
public func ltBridgeConsoleLog(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ sourceIndex: Int32,
    _ filter: UnsafePointer<CChar>?,
    _ clearFirst: Int32
) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("") }
    let did = deviceID.map { String(cString: $0) } ?? ""
    let f = filter.map { String(cString: $0) } ?? ""
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        let src = ConsoleLogSource(rawValue: Int(sourceIndex)) ?? .deviceConsole
        let entry = ctx.model.entries.first { $0.id == did }
        let overlay = did.isEmpty ? nil : ctx.resolveOverlayDirectory(for: did, board: entry?.board ?? "")
        let url: URL?
        if src == .lightTouch {
            let bridgeLog = BridgeContext.exeDirectory().appendingPathComponent("bridge.log")
            url =
                FileManager.default.fileExists(atPath: bridgeLog.path)
                ? bridgeLog
                : ctx.console.logURL(source: src, overlayDir: overlay, stateRoot: ctx.stateRootURL)
        } else {
            url = ctx.console.logURL(source: src, overlayDir: overlay, stateRoot: ctx.stateRootURL)
        }
        if clearFirst != 0 {
            ctx.console.clear(url: url)
            return dupCString("")
        }
        return dupCString(ctx.console.read(url: url, filter: f))
    }
}

@_cdecl("lt_bridge_toggle_gps_walk")
public func ltBridgeToggleGpsWalk(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?,
    _ lat: Double,
    _ lon: Double
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        guard let session = ctx.stateLock.withLock({ ctx.sessions[did] }) else { return 0 }
        let lock = ctx.stateLock
        let shouldWalk = lock.withLock { () -> Bool in
            if session.isWalkingGPS {
                session.walkTask?.cancel()
                session.walkTask = nil
                session.isWalkingGPS = false
                return false
            }
            let loc = GPSLocation(latitude: lat, longitude: lon)
            if loc.isValid { session.walkOrigin = loc }
            session.walkAngle = 0
            session.isWalkingGPS = true
            return true
        }
        if !shouldWalk {
            let origin = lock.withLock { session.walkOrigin }
            session.link.request(.modemSet(property: "gps-fix", value: origin.fix()), timeout: 5) { _ in }
            return 0
        }
        let walkSpeed = 1.4
        let walkRadius = 50.0
        let t = Task.detached {
            while !Task.isCancelled {
                let (origin, angle) = lock.withLock { () -> (GPSLocation, Double) in
                    session.walkAngle += walkSpeed / walkRadius
                    return (session.walkOrigin, session.walkAngle)
                }
                let pos = origin.moved(meters: walkRadius, course: 180).moved(
                    meters: walkRadius,
                    course: angle * 180 / .pi
                )
                let course = (angle * 180 / .pi + 90).truncatingRemainder(dividingBy: 360)
                _ = try? await session.link.request(
                    .modemSet(property: "gps-fix", value: pos.fix(speed: walkSpeed, course: course)),
                    timeout: 5
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        lock.withLock { session.walkTask = t }
        return 1
    }
}
