import DeviceRuntime
import Dispatch
import FirmwareSchema
import Foundation
import HostRuntime
import LegacyStore
import LightTouchCore
import LightTouchPresentation
import WinSDK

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
}

private struct CatalogGroupDTO: Codable {
    let id: String
    let name: String
    let productType: String
    let entries: [CatalogEntryDTO]
}

private struct StoreAppDTO: Codable {
    let ipaID: Int
    let name: String
    let developer: String
    let version: String
    let minOS: String
    let size: Int64
    let compatible: Bool
    let reason: String
    let downloadURL: String
    let iconURL: String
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

// MARK: - Active Out-of-Process Device Session (DeviceRuntime.DeviceLink)

private final class ActiveSession: @unchecked Sendable {
    let deviceID: String
    let link: DeviceLink
    let serialLogPath: String
    var isBooted = false

    init(deviceID: String, link: DeviceLink, serialLogPath: String) {
        self.deviceID = deviceID
        self.link = link
        self.serialLogPath = serialLogPath
    }
}

private final class StoreSessionState {
    var query: String = ""
    var isSearching: Bool = false
    var failed: Bool = false
    var statusText: String = "Search Legacy Store for compatible apps"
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

    var sessions: [String: ActiveSession] = [:]
    var storeStates: [String: StoreSessionState] = [:]
    var lastError: String = ""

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
        var errorSink: ((String) -> Void)?
        self.jobs = FirmwareJobs(
            catalog: catalog,
            preparer: preparerURL,
            library: library,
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

    private static func exeDirectory() -> URL {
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

    private func resolvePreparedBase(for entry: FirmwareCatalog.Entry) -> URL? {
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
                case .downloading(let frac, _, _, _, _):
                    isPreparing = true
                    prepProgress = frac / 2.0
                    prepPhase = "Downloading firmware…"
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
                    CatalogEntryDTO(
                        id: e.id,
                        board: e.board,
                        build: e.build,
                        version: e.version,
                        downloadBytes: DeviceCreationModel.downloadBytes(e),
                        isExperimental: !DeviceCreationModel.isStable(e),
                        isAdded: addedSet.contains(e.id),
                        statusText: DeviceCreationModel.statusText(e.status) ?? ""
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
        let overlayDir =
            stateRootURL
            .appendingPathComponent("Overlays", isDirectory: true)
            .appendingPathComponent(entry.id, isDirectory: true)
        try? fm.createDirectory(at: overlayDir, withIntermediateDirectories: true)
        let writableNOR = overlayDir.appendingPathComponent("nor.bin")
        let serialLogURL = overlayDir.appendingPathComponent("serial.log")
        let bootrom =
            (try? fm.contentsOfDirectory(atPath: baseURL.path))?
            .first(where: { $0.hasPrefix("bootrom") && !$0.hasPrefix("._") })
            .map { baseURL.appendingPathComponent($0).path } ?? ""

        // Build env ensuring MSYS2 ucrt64\bin is on PATH for qemu-arm.dll's dependencies
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? env["Path"] ?? ""
        let msysBin = #"C:\msys64\ucrt64\bin"#
        if !existingPath.lowercased().contains(msysBin.lowercased()) {
            env["PATH"] = "\(msysBin);\(existingPath)"
        }
        env["IT_TVOUT_READY"] = "1"

        var linkConfig = DeviceLink.Configuration(instance: UUID())
        linkConfig.helper = helperURL
        linkConfig.dylib = qemuDll
        linkConfig.board = entry.board
        linkConfig.environment = env

        let linkQueue = DispatchQueue(label: "LightTouchWin.link.\(entry.id)")
        let link = DeviceLink(configuration: linkConfig, queue: linkQueue)
        let session = ActiveSession(deviceID: deviceID, link: link, serialLogPath: serialLogURL.path)
        sessions[deviceID] = session

        link.onTerminated = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.sessions[deviceID] === session {
                    self.sessions.removeValue(forKey: deviceID)
                    self.callback?(self.userData)
                }
            }
        }
        link.onInvalidated = { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastError = err.description
                self.callback?(self.userData)
            }
        }

        link.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                DispatchQueue.main.async {
                    self.lastError = err.description
                    if self.sessions[deviceID] === session {
                        self.sessions.removeValue(forKey: deviceID)
                    }
                    self.callback?(self.userData)
                }
            case .success(let info):
                let hw = info.deviceInfo
                do {
                    let boot = try PreparedDeviceBoot.prepare(
                        board: board,
                        base: baseURL,
                        overlay: overlayDir,
                        writableNOR: writableNOR,
                        storageKey: nil,
                        bootrom: bootrom
                    )
                    var config = try boot.configuration(
                        hardware: hw,
                        bootArgs: "amfi_allow_any_signature=1 cs_enforcement_disable=1 serial=3",
                        usbAddress: nil,
                        wifi: true,
                        guestPackage: nil,
                        serial: "file:\(serialLogURL.path)",
                        audio: ["-audio", "driver=sdl"],
                        netdev: BootRecipe.wifiNetdev(guestForward: "", restricted: false, localNetwork: false),
                        angle: true
                    )
                    if let mIdx = config.argv.firstIndex(of: "-M"), mIdx + 1 < config.argv.count,
                        !config.argv[mIdx + 1].contains("aes-uid=")
                    {
                        var argv = config.argv
                        argv[mIdx + 1] += ",aes-uid=hardware"
                        config = BootConfig(argv: argv, environment: config.environment, machine: config.machine)
                    }
                    link.request(.boot(config), timeout: 30) { [weak self] reply in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            switch reply {
                            case .success(.ok(true)):
                                session.isBooted = true
                            case .success(.failure(let msg)):
                                self.lastError = msg
                                link.terminate()
                            case .failure(let err):
                                self.lastError = err.description
                                link.terminate()
                            default:
                                break
                            }
                            self.callback?(self.userData)
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.lastError = "Boot prepare failed: \(error.localizedDescription)"
                        link.terminate()
                        self.callback?(self.userData)
                    }
                }
            }
        }
        callback?(userData)
        return true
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

    func searchStore(deviceID: String, query: String) {
        guard let entry = model.entries.first(where: { $0.id == deviceID }) else { return }
        let st = storeStates[deviceID] ?? StoreSessionState()
        storeStates[deviceID] = st
        st.task?.cancel()
        st.query = query
        st.isSearching = true
        st.failed = false
        st.statusText = query.isEmpty ? "Loading compatible apps…" : "Searching for \"\(query)\"…"
        callback?(userData)

        let productType = entry.productType ?? entry.board
        let osVersion = entry.version
        st.task = Task { [weak self] in
            do {
                let apps = try await CatalogClient.search(query, device: productType, os: osVersion)
                await MainActor.run {
                    guard let self, !Task.isCancelled else { return }
                    st.apps = apps
                    st.isSearching = false
                    st.failed = false
                    st.statusText =
                        apps.isEmpty
                        ? "No matching apps found for iOS \(osVersion)."
                        : "\(apps.count) compatible apps"
                    self.callback?(self.userData)
                }
            } catch {
                await MainActor.run {
                    guard let self, !Task.isCancelled else { return }
                    st.isSearching = false
                    st.failed = true
                    st.statusText = "Store unavailable: \(error.localizedDescription)"
                    self.callback?(self.userData)
                }
            }
        }
    }

    func storeResultsJSON(deviceID: String) -> String {
        let st = storeStates[deviceID] ?? StoreSessionState()
        let dto = StoreStateDTO(
            query: st.query,
            isSearching: st.isSearching,
            failed: st.failed,
            statusText: st.statusText,
            apps: st.apps.map { app in
                StoreAppDTO(
                    ipaID: app.ipaID,
                    name: app.name,
                    developer: app.developer ?? "Unknown developer",
                    version: app.version ?? "",
                    minOS: app.minOS ?? "",
                    size: app.size ?? 0,
                    compatible: app.compat?.compatible ?? true,
                    reason: app.compat?.reasons.first ?? "",
                    downloadURL: app.downloadURL.absoluteString,
                    iconURL: app.iconURL?.absoluteString ?? ""
                )
            }
        )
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
}

private func dupCString(_ s: String) -> UnsafeMutablePointer<CChar>? {
    _strdup(s)
}

// MARK: - Exported C ABI

@_cdecl("lt_bridge_create")
public func lt_bridge_create(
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
public func lt_bridge_destroy(_ raw: UnsafeMutableRawPointer?) {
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
public func lt_bridge_free_string(_ ptr: UnsafeMutablePointer<CChar>?) {
    if let ptr { free(ptr) }
}

@_cdecl("lt_bridge_get_devices_json")
public func lt_bridge_get_devices_json(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("[]") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.devicesJSON())
    }
}

@_cdecl("lt_bridge_get_catalog_json")
public func lt_bridge_get_catalog_json(_ raw: UnsafeMutableRawPointer?, _ showExperimental: Int32)
    -> UnsafeMutablePointer<CChar>?
{
    guard let raw else { return dupCString("[]") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.catalogJSON(showExperimental: showExperimental != 0))
    }
}

@_cdecl("lt_bridge_add_device")
public func lt_bridge_add_device(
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
public func lt_bridge_rename_device(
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
public func lt_bridge_remove_device(
    _ raw: UnsafeMutableRawPointer?,
    _ deviceID: UnsafePointer<CChar>?
) -> Int32 {
    guard let raw, let deviceID else { return 0 }
    let did = String(cString: deviceID)
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        _ = ctx.stopDevice(deviceID: did)
        guard let entry = ctx.model.entries.first(where: { $0.id == did }) else { return 0 }
        ctx.model.removeFromList(entry)
        ctx.callback?(ctx.userData)
        return 1
    }
}

@_cdecl("lt_bridge_boot_device")
public func lt_bridge_boot_device(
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
public func lt_bridge_stop_device(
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
public func lt_bridge_poll_frame(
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
public func lt_bridge_touch(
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

@_cdecl("lt_bridge_button")
public func lt_bridge_button(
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
public func lt_bridge_machine_op(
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
public func lt_bridge_rotate(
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
public func lt_bridge_shake(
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
public func lt_bridge_paste(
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
public func lt_bridge_get_logs(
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
public func lt_bridge_can_prepare(_ raw: UnsafeMutableRawPointer?) -> Int32 {
    guard let raw else { return 0 }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return ctx.jobs.canDownload ? 1 : 0
    }
}

@_cdecl("lt_bridge_prepare_device")
public func lt_bridge_prepare_device(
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
public func lt_bridge_import_ipsw(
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
public func lt_bridge_cancel_job(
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
public func lt_bridge_search_store(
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
public func lt_bridge_get_store_results_json(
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
public func lt_bridge_refresh_storage(_ raw: UnsafeMutableRawPointer?) {
    guard let raw else { return }
    MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.refreshStorage()
    }
}

@_cdecl("lt_bridge_get_storage_json")
public func lt_bridge_get_storage_json(_ raw: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let raw else { return dupCString("{}") }
    return MainActor.assumeIsolated {
        let ctx = Unmanaged<BridgeContext>.fromOpaque(raw).takeUnretainedValue()
        return dupCString(ctx.storageJSON())
    }
}
