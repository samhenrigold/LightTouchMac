#if os(Linux)
    import Adwaita
    import CGtkShim
    import DeviceRuntime
    import FirmwareSchema
    import Foundation
    import Glibc
    import HostRuntime
    import LegacyStore
    import LightTouchCore
    import LightTouchPresentation

    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    // MARK: - Closure Boxes for C Callbacks

    private nonisolated final class VoidBox: @unchecked Sendable {
        let fn: () -> Void
        init(_ fn: @escaping () -> Void) { self.fn = fn }
    }

    private final class TimerBox {
        let fn: () -> Bool
        init(_ fn: @escaping () -> Bool) { self.fn = fn }
    }

    private final class StageTouchBox {
        let fn: (Int32, Int32, Double, Double) -> Void
        init(_ fn: @escaping (Int32, Int32, Double, Double) -> Void) { self.fn = fn }
    }

    private final class FilePickBox {
        let fn: (String) -> Void
        init(_ fn: @escaping (String) -> Void) { self.fn = fn }
    }

    private final class KeyBox {
        let fn: (UInt32, UInt32, UInt32, Bool) -> Bool
        init(_ fn: @escaping (UInt32, UInt32, UInt32, Bool) -> Bool) { self.fn = fn }
    }

    nonisolated func scheduleOnMain(_ fn: @escaping @Sendable @MainActor () -> Void) {
        let raw = Unmanaged.passRetained(VoidBox { MainActor.assumeIsolated(fn) }).toOpaque()
        ltg_schedule_idle(
            { ptr in
                guard let ptr else { return }
                Unmanaged<VoidBox>.fromOpaque(ptr).takeRetainedValue().fn()
            }, raw)
    }

    // MARK: - Custom AdwaitaWidget for Live Device Stage (gradient.jpeg + bezel + QEMU screen)

    struct DeviceViewportWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureViewportWidget()) as Any
        }
    }

    // MARK: - Linux App Controller (Full Mac/Windows Parity via Shared CrossPlatformSession)

    @MainActor
    final class LinuxAppModel {
        static let shared = LinuxAppModel()

        let stateRootURL: URL
        let catalog: FirmwareCatalog
        let host: DeviceSessionHost
        let jobs: FirmwareJobs
        let libraryModel: DeviceLibraryModel
        let recorder = CrossPlatformScreenRecorder()

        var settings: CrossPlatformSettings
        var themeMode: Int32 = 0
        var selectedDeviceID: String = ""
        var rotationSteps: Int = 0
        var isPaused: Bool = false
        var isSleeping: Bool = false
        var isRecording: Bool = false

        // Guest & inspector state
        var installedApps: [GuestAppInfo] = []
        var guestFilesPath: String = "/var/mobile/Media"
        var guestFiles: [GuestFileInfo] = []
        var guestFilesStatus: String = "Waiting for guest agent"
        var storeApps: [CatalogApp] = []
        var storeStatus: String = "Search Legacy Store"
        var snapshots: [String] = []
        var sessionLog: [String] = []

        // Controls state
        var batteryPercent: Int = 100
        var isCharging: Bool = true
        var usbConnected: Bool = true
        var networkMode: Int = 0  // 0 = Direct, 1 = Wayback, 2 = Offline
        var waybackDate: String = "2009-06-29"
        var lanIsolated: Bool = false
        var gpsLat: Double = 37.3318
        var gpsLon: Double = -122.0312

        // Toast + UI refresh hooks
        var onToast: ((String) -> Void)?
        var onChange: (() -> Void)?

        private var sessions: [String: CrossPlatformSession] = [:]
        private var lastGuestClipboardSerial: UInt64 = 0
        private var lastAgentAlive: Bool = false
        private var lastTransferStatus: String = ""
        private var frameCounter: Int = 0

        // Live GTK viewport widgets
        private var stageWidget: UnsafeMutablePointer<GtkWidget>?
        private var timerStarted: Bool = false

        private init() {
            let envRoot = ProcessInfo.processInfo.environment["LIGHTTOUCH_STATE_ROOT"]
            let root: URL
            if let envRoot, !envRoot.isEmpty {
                root = URL(fileURLWithPath: envRoot, isDirectory: true)
            } else {
                let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
                let base =
                    (xdg != nil && !xdg!.isEmpty)
                    ? URL(fileURLWithPath: xdg!, isDirectory: true)
                    : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
                root = base.appendingPathComponent("LightTouch", isDirectory: true)
            }
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.stateRootURL = root
            let loadedCatalog = Self.loadCatalog()
            self.catalog = loadedCatalog
            self.host = DeviceSessionHost(catalog: loadedCatalog)
            self.jobs = FirmwareJobs(catalog: loadedCatalog, presentError: { _ in })
            self.libraryModel = DeviceLibraryModel(
                host: host,
                jobs: jobs,
                schedule: { work in scheduleOnMain { work() } }
            )
            self.settings = CrossPlatformSettings.load(from: root)

            ltg_apply_color_scheme(themeMode)
            bootstrapDefaultDevicesIfNeeded()

            if let bootable = libraryModel.entries.first(where: {
                FileManager.default.fileExists(atPath: baseDirectory(for: $0).path)
            }) {
                selectedDeviceID = bootable.id
            } else if let first = libraryModel.entries.first {
                selectedDeviceID = first.id
            }
            refreshSnapshots()
        }

        // MARK: - Discovery & Bootstrap

        var selectedEntry: FirmwareCatalog.Entry? {
            libraryModel.entries.first(where: { $0.id == selectedDeviceID }) ?? libraryModel.entries.first
        }

        var selectedSession: CrossPlatformSession? {
            guard let id = selectedEntry?.id else { return nil }
            return sessions[id]
        }

        var isRunning: Bool {
            selectedSession?.isRunning ?? false
        }

        var isAgentAlive: Bool {
            selectedSession?.snapshot.agentAlive ?? false
        }

        var activeProxyPort: UInt16 {
            selectedSession?.webProxy.port ?? 0
        }

        func displayName(for entry: FirmwareCatalog.Entry) -> String {
            libraryModel.displayName(for: entry)
        }

        private static func loadCatalog() -> FirmwareCatalog {
            let fm = FileManager.default
            let cwd = fm.currentDirectoryPath
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let home = fm.homeDirectoryForCurrentUser.path
            let candidates = [
                "\(exeDir)/firmware-catalog.json",
                "\(cwd)/LightTouchMac/Resources/firmware-catalog.json",
                "\(cwd)/../../LightTouchMac/Resources/firmware-catalog.json",
                "\(cwd)/LightTouchMac/firmware-catalog.json",
                "\(cwd)/../../LightTouchMac/firmware-catalog.json",
                "\(home)/LightTouchCross/LightTouchMac/Resources/firmware-catalog.json",
                "\(home)/LightTouchCross/LightTouchMac/firmware-catalog.json",
                "\(home)/LightTouchCross/Assets/firmware-catalog.json"
            ]
            for p in candidates where fm.fileExists(atPath: p) {
                if let cat = try? FirmwareCatalog.load(from: URL(fileURLWithPath: p)) {
                    return cat
                }
            }
            return try! JSONDecoder().decode(FirmwareCatalog.self, from: Data("{\"entries\":[]}".utf8))
        }

        private func bootstrapDefaultDevicesIfNeeded() {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let candidates: [(board: String, build: String, path: String)] = [
                ("n72ap", "7E18", "\(home)/n72ap-7E18"),
                ("k48ap", "7B500", "\(home)/k48ap-7B500")
            ]
            for c in candidates where FileManager.default.fileExists(atPath: c.path) {
                if let fw = catalog.entries.first(where: { $0.board == c.board && $0.build == c.build }),
                    !libraryModel.entries.contains(where: { $0.id == fw.id })
                {
                    libraryModel.add([fw.id])
                }
            }
        }

        private func baseDirectory(for entry: FirmwareCatalog.Entry) -> URL {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let direct = URL(fileURLWithPath: "\(home)/\(entry.board)-\(entry.build)")
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
            return stateRootURL.appendingPathComponent("Bases/\(entry.board)-\(entry.build)", isDirectory: true)
        }

        private func overlayDirectory(for entry: FirmwareCatalog.Entry) -> URL {
            let dir = stateRootURL.appendingPathComponent("Devices/\(entry.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func findAsset(named name: String) -> String? {
            let fm = FileManager.default
            let cwd = fm.currentDirectoryPath
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let home = fm.homeDirectoryForCurrentUser.path
            let candidates = [
                "\(cwd)/Assets/\(name)",
                "\(cwd)/../../Assets/\(name)",
                "\(exeDir)/Assets/\(name)",
                "\(exeDir)/../../../Assets/\(name)",
                "\(exeDir)/../../../../Assets/\(name)",
                "\(home)/LightTouchCross/Assets/\(name)",
                "\(home)/LightTouchLinux/Assets/\(name)"
            ]
            for p in candidates where fm.fileExists(atPath: p) {
                return p
            }
            return nil
        }

        private func toolSearchRoots() -> [URL] {
            let fm = FileManager.default
            let cwd = fm.currentDirectoryPath
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let home = fm.homeDirectoryForCurrentUser.path
            return [
                URL(fileURLWithPath: "\(cwd)/Assets/GuestTools"),
                URL(fileURLWithPath: "\(cwd)/../../Assets/GuestTools"),
                URL(fileURLWithPath: "\(exeDir)/Assets/GuestTools"),
                URL(fileURLWithPath: "\(home)/LightTouchCross/Assets/GuestTools")
            ]
        }

        private func findHelperBinary() -> URL {
            if let env = ProcessInfo.processInfo.environment["LIGHTTOUCH_DEVICE_HELPER"], !env.isEmpty {
                return URL(fileURLWithPath: env)
            }
            let fm = FileManager.default
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let home = fm.homeDirectoryForCurrentUser.path
            let candidates = [
                "\(exeDir)/LightTouchDevice",
                "\(home)/LightTouchCross/Packages/DeviceRuntime/.build/release/LightTouchDevice",
                "\(home)/LightTouchCross/Packages/DeviceRuntime/.build/debug/LightTouchDevice",
                "\(home)/LightTouchLinux/Packages/DeviceRuntime/.build/release/LightTouchDevice"
            ]
            for p in candidates where fm.isExecutableFile(atPath: p) {
                return URL(fileURLWithPath: p)
            }
            return URL(fileURLWithPath: "\(exeDir)/LightTouchDevice")
        }

        private func findQemuDylib() -> URL {
            if let env = ProcessInfo.processInfo.environment["LIGHTTOUCH_QEMU_DYLIB"], !env.isEmpty {
                return URL(fileURLWithPath: env)
            }
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser.path
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let candidates = [
                "\(home)/build-linux-so/libqemu-arm.so",
                "\(exeDir)/libqemu-arm.so",
                "/usr/local/lib/libqemu-arm.so"
            ]
            for p in candidates where fm.fileExists(atPath: p) {
                return URL(fileURLWithPath: p)
            }
            return URL(fileURLWithPath: "\(home)/build-linux-so/libqemu-arm.so")
        }

        // MARK: - Logging & Toasts

        func appendLog(_ line: String) {
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            sessionLog.append("[\(df.string(from: Date()))] \(line)")
            if sessionLog.count > 200 {
                sessionLog.removeFirst(sessionLog.count - 200)
            }
            notifyChanged()
        }

        func showToast(_ message: String) {
            appendLog(message)
            onToast?(message)
            notifyChanged()
        }

        func notifyChanged() {
            onChange?()
        }

        // MARK: - Device Lifecycle

        func selectDevice(_ id: String) {
            guard id != selectedDeviceID else { return }
            if isRecording { toggleRecording() }
            selectedDeviceID = id
            rotationSteps = 0
            isPaused = false
            isSleeping = false
            lastAgentAlive = false
            installedApps = []
            guestFiles = []
            refreshSnapshots()
            applyBezelForSelectedDevice()
            if let entry = selectedEntry, !isRunning {
                bootDevice(entry)
            }
            notifyChanged()
        }

        private func bezelSpec(for board: String) -> (
            file: String, w: Int32, h: Int32, cx: Int32, cy: Int32, cw: Int32, ch: Int32
        ) {
            switch board {
            case "n45ap": return ("Bezels/shell-1g.png", 734, 1311, 70, 211, 594, 891)
            case "m68ap", "n88ap": return ("Bezels/shell-iphone2g.png", 383, 729, 33, 130, 320, 480)
            case "k48ap": return ("Bezels/ipad-frame.png", 852, 1108, 42, 42, 768, 1024)
            case "n81ap": return ("Bezels/shell-4g.png", 696, 1310, 54, 213, 590, 886)
            case "n90ap": return ("Bezels/shell-iphone4.png", 730, 1426, 48, 236, 640, 960)
            case "n42ap": return ("Bezels/shell-iphone5.png", 762, 1599, 65, 236, 640, 1136)
            default: return ("Bezels/shell.png", 737, 1318, 74, 213, 594, 891)
            }
        }

        private func applyBezelForSelectedDevice() {
            guard let stage = stageWidget else { return }
            let board = selectedEntry?.board ?? "n72ap"
            let spec = bezelSpec(for: board)
            if let path = findAsset(named: spec.file) {
                ltg_stage_set_bezel(stage, path, spec.w, spec.h, spec.cx, spec.cy, spec.cw, spec.ch)
            }
        }

        func bootSelectedDevice() {
            guard let entry = selectedEntry else { return }
            bootDevice(entry)
        }

        func bootDevice(_ entry: FirmwareCatalog.Entry) {
            if let existing = sessions[entry.id], existing.isRunning {
                return
            }
            guard let board = Board(rawValue: entry.board) else {
                showToast("Unsupported board: \(entry.board)")
                return
            }
            let baseDir = baseDirectory(for: entry)
            let overlayDir = overlayDirectory(for: entry)
            let session = CrossPlatformSession(
                deviceID: entry.id,
                board: board,
                overlayDirectoryURL: overlayDir,
                toolSearchRoots: toolSearchRoots(),
                onStateChanged: { [weak self] in
                    scheduleOnMain {
                        self?.syncSessionSnapshot()
                    }
                }
            )
            sessions[entry.id] = session
            let opts = CrossPlatformBootOptions(
                helperURL: findHelperBinary(),
                qemuLibraryURL: findQemuDylib(),
                baseDirectoryURL: baseDir,
                overlayDirectoryURL: overlayDir,
                board: board,
                netRestricted: networkMode == 2,
                localNetwork: !lanIsolated,
                angle: false,
                toolSearchRoots: toolSearchRoots()
            )
            appendLog("Booting \(displayName(for: entry)) (\(entry.board)-\(entry.build))…")
            Task.detached { [weak self] in
                do {
                    try await session.start(options: opts)
                    scheduleOnMain {
                        self?.appendLog("Live QEMU active for \(entry.board)-\(entry.build)")
                        self?.notifyChanged()
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Boot failed: \(error.localizedDescription)")
                    }
                }
            }
            notifyChanged()
        }

        private func syncSessionSnapshot() {
            guard let session = selectedSession else { return }
            let snap = session.snapshot
            installedApps = snap.apps
            snapshots = snap.snapshots
            if !snap.transferStatus.isEmpty && snap.transferStatus != lastTransferStatus {
                lastTransferStatus = snap.transferStatus
                showToast(snap.transferStatus)
            }
            notifyChanged()
        }

        func stopSelectedDevice() {
            guard let id = selectedEntry?.id else { return }
            if isRecording { toggleRecording() }
            sessions[id]?.stop()
            sessions.removeValue(forKey: id)
            isPaused = false
            isSleeping = false
            lastAgentAlive = false
            installedApps = []
            guestFiles = []
            showToast("Device shut down")
        }

        func togglePause() {
            guard let session = selectedSession, session.isRunning else { return }
            isPaused.toggle()
            if isPaused { session.pause() } else { session.resume() }
            showToast(isPaused ? "Paused" : "Resumed")
        }

        func restartSelectedDevice() {
            guard let session = selectedSession, session.isRunning else { return }
            isPaused = false
            session.reset()
            showToast("Restarting device…")
        }

        func eraseSelectedDevice() {
            guard let entry = selectedEntry else { return }
            stopSelectedDevice()
            let overlayDir = overlayDirectory(for: entry)
            try? FileManager.default.removeItem(at: overlayDir)
            try? FileManager.default.createDirectory(at: overlayDir, withIntermediateDirectories: true)
            refreshSnapshots()
            showToast("Device erased")
        }

        // MARK: - Hardware Controls & Sensors

        func pressHome() { selectedSession?.tapButton(0) }
        func pressLock() { selectedSession?.tapButton(1) }
        func pressVolUp() { selectedSession?.tapButton(2) }
        func pressVolDown() { selectedSession?.tapButton(3) }
        func toggleMute() { selectedSession?.tapButton(4) }
        func shakeDevice() { selectedSession?.shake() }

        func rotate(delta: Int) {
            rotationSteps = ((rotationSteps + delta) % 4 + 4) % 4
            selectedSession?.setOrientation(rotationSteps)
            notifyChanged()
        }

        func setBattery(percent: Int, charging: Bool, usb: Bool) {
            batteryPercent = percent
            isCharging = charging
            usbConnected = usb
            selectedSession?.setBattery(level: percent, charging: charging)
            selectedSession?.setUSBConnected(usb)
            notifyChanged()
        }

        func setGPS(lat: Double, lon: Double) {
            gpsLat = lat
            gpsLon = lon
            if let session = selectedSession {
                Task.detached {
                    _ = await session.modemSet(property: "gps", value: String(format: "%.6f,%.6f", lat, lon))
                }
            }
            showToast(String(format: "Location set to %.4f, %.4f", lat, lon))
        }

        func walkGPS(dLat: Double, dLon: Double) {
            setGPS(lat: gpsLat + dLat, lon: gpsLon + dLon)
        }

        func sendSMS(sender: String, body: String) {
            guard !body.isEmpty, let session = selectedSession else { return }
            let from = sender.isEmpty ? "+1 (555) 014-2009" : sender
            Task.detached {
                _ = await session.modemSet(property: "sms", value: "\(from)|\(body)")
            }
            showToast("SMS delivered")
        }

        func setCarrier(name: String, signal: Int, dataType: String) {
            selectedSession?.setCarrier(name: name, signal: signal, dataType: dataType)
            showToast("Carrier updated")
        }

        func simulateCall(action: String, number: String = "") {
            selectedSession?.simulateCall(action: action, number: number)
            showToast(action == "incoming" ? "Incoming call simulated" : "Call \(action)")
        }

        func applyTweak(_ tweak: Tweak, enabled: Bool) {
            let ver = selectedEntry?.version ?? "3.1.3"
            selectedSession?.applyTweak(tweak, enabled: enabled, iosVersion: ver)
        }

        func handleDroppedOrPickedFile(_ path: String) {
            let lower = path.lowercased()
            if lower.hasSuffix(".ipa") {
                installLocalIPA(path: path)
            } else {
                selectedSession?.importMedia(at: URL(fileURLWithPath: path))
            }
        }

        func pickAndInstallIPA() {
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] path in
                    self?.installLocalIPA(path: path)
                }
            ).toOpaque()
            ltg_pick_file_open(
                stageWidget,
                "Choose .ipa Package",
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        func pickAndImportMedia() {
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] path in
                    self?.selectedSession?.importMedia(at: URL(fileURLWithPath: path))
                }
            ).toOpaque()
            ltg_pick_file_open(
                stageWidget,
                "Import Photo or Media",
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        func prepareFirmware(_ entry: FirmwareCatalog.Entry) {
            libraryModel.add([entry.id])
            selectDevice(entry.id)
            jobs.downloadAndPrepare(entry)
            showToast("Preparing \(displayName(for: entry))…")
        }

        func cancelPreparation(_ entry: FirmwareCatalog.Entry) {
            jobs.cancel(entry)
            showToast("Cancelled firmware preparation")
        }

        func applyNetworkMode(mode: Int, date: String, lanIsolated: Bool) {
            self.networkMode = mode
            self.waybackDate = date
            self.lanIsolated = lanIsolated
            guard let session = selectedSession else {
                showToast("Network mode saved")
                return
            }
            switch mode {
            case 1:
                session.setNetRestricted(false)
                session.setLocalNetwork(!lanIsolated)
                session.setWaybackDate(date)
                showToast("Wayback Machine (\(date)) active")
            case 2:
                session.setWaybackDate(nil)
                session.setNetRestricted(true)
                session.setLocalNetwork(false)
                showToast("Network set to Offline")
            default:
                session.setWaybackDate(nil)
                session.setNetRestricted(false)
                session.setLocalNetwork(!lanIsolated)
                showToast("Network set to Direct")
            }
        }

        // MARK: - Apps, Store, Files, Snapshots, Diagnostics

        func refreshGuestApps() {
            selectedSession?.refreshInstalledApps()
        }

        func launchGuestApp(_ bundleID: String) {
            selectedSession?.launchApp(bundleID: bundleID)
            showToast("Opening \(bundleID)")
        }

        func uninstallGuestApp(_ bundleID: String) {
            selectedSession?.uninstallApp(bundleID: bundleID)
            showToast("Removing \(bundleID)…")
        }

        func installLocalIPA(path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let session = selectedSession, FileManager.default.fileExists(atPath: trimmed) else {
                showToast("IPA file not found")
                return
            }
            let url = URL(fileURLWithPath: trimmed)
            session.installIPA(at: url, appName: url.deletingPathExtension().lastPathComponent)
        }

        func searchStore(query: String) {
            guard let entry = selectedEntry else { return }
            storeStatus = "Searching…"
            notifyChanged()
            let device = entry.productType
            let osVer = entry.version
            Task.detached { [weak self] in
                do {
                    let apps = try await CatalogClient.search(query, device: device, os: osVer)
                    scheduleOnMain {
                        self?.storeApps = apps
                        self?.storeStatus = apps.isEmpty ? "No matching apps" : "\(apps.count) apps"
                        self?.notifyChanged()
                    }
                } catch {
                    scheduleOnMain {
                        self?.storeStatus = "Search failed: \(error.localizedDescription)"
                        self?.notifyChanged()
                    }
                }
            }
        }

        func installStoreApp(_ app: CatalogApp) {
            guard let session = selectedSession, session.isRunning else {
                showToast("Boot the device first")
                return
            }
            let url = app.downloadURL
            showToast("Downloading \(app.name)…")
            Task.detached { [weak self] in
                do {
                    let (tmpURL, _) = try await URLSession.shared.download(from: url)
                    let dst = FileManager.default.temporaryDirectory
                        .appendingPathComponent("lt-\(UUID().uuidString).ipa")
                    try? FileManager.default.removeItem(at: dst)
                    try FileManager.default.moveItem(at: tmpURL, to: dst)
                    scheduleOnMain {
                        session.installIPA(at: dst, appName: app.name)
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Download failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        func listGuestFiles(path: String? = nil) {
            guard let session = selectedSession, let link = session.link, session.isRunning else { return }
            let target = path ?? guestFilesPath
            guestFilesPath = target
            guestFilesStatus = "Loading…"
            notifyChanged()
            let cache = session.agentCache
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    let out = try await agent.spawn(["/bin/ls", "-la", target])
                    let entries = Self.parseLsOutput(String(decoding: out, as: UTF8.self), dir: target)
                    scheduleOnMain {
                        self?.guestFiles = entries
                        self?.guestFilesStatus = entries.isEmpty ? "Empty folder" : "\(entries.count) items"
                        self?.notifyChanged()
                    }
                } catch {
                    scheduleOnMain {
                        self?.guestFilesStatus = "Failed: \(error.localizedDescription)"
                        self?.notifyChanged()
                    }
                }
            }
        }

        private nonisolated static func parseLsOutput(_ text: String, dir: String) -> [GuestFileInfo] {
            var out: [GuestFileInfo] = []
            let prefix = dir.hasSuffix("/") ? dir : (dir + "/")
            for line in text.split(separator: "\n") {
                let parts = line.split(
                    maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 9 else { continue }
                let perm = String(parts[0])
                let name = String(parts[8])
                if name == "." || name == ".." { continue }
                let isDir = perm.hasPrefix("d")
                let size = Int64(parts[4]) ?? 0
                out.append(GuestFileInfo(name: name, path: prefix + name, isDir: isDir, size: size))
            }
            return out.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
        }

        func navigateFilesUp() {
            let parent = URL(fileURLWithPath: guestFilesPath).deletingLastPathComponent().path
            listGuestFiles(path: parent.isEmpty ? "/" : parent)
        }

        func pullGuestFile(_ entry: GuestFileInfo) {
            guard let session = selectedSession, let link = session.link else { return }
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let dst = outDir.appendingPathComponent(entry.name)
            showToast("Saving \(entry.name)…")
            let cache = session.agentCache
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    if let data = try await agent.get(entry.path, limit: 64 * 1024 * 1024) {
                        try data.write(to: dst)
                        scheduleOnMain {
                            self?.showToast("Saved \(entry.name) to \(outDir.lastPathComponent)")
                        }
                    } else {
                        scheduleOnMain {
                            self?.showToast("File not found: \(entry.name)")
                        }
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Save failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        func refreshSnapshots() {
            if let session = selectedSession {
                snapshots = session.snapshot.snapshots
            } else {
                snapshots = []
            }
            notifyChanged()
        }

        func saveSnapshot(name: String) {
            guard let session = selectedSession, session.isRunning else {
                showToast("Boot the device to save a snapshot")
                return
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let snapName = trimmed.isEmpty ? "snap-\(Int(Date().timeIntervalSince1970))" : trimmed
            session.saveSnapshot(named: snapName)
            refreshSnapshots()
            showToast("Saved snapshot \"\(snapName)\"")
        }

        func loadSnapshot() {
            guard let session = selectedSession, session.isRunning else { return }
            session.resumeSnapshot()
            showToast("Restored latest snapshot")
        }

        func exportDiagnostics() {
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let zipURL = outDir.appendingPathComponent(
                "LightTouch-diagnostics-\(Int(Date().timeIntervalSince1970)).zip")
            guard let session = selectedSession, let entry = selectedEntry else {
                showToast("Boot a device to export diagnostics")
                return
            }
            let name = displayName(for: entry)
            let ver = entry.version
            let build = entry.build
            Task.detached { [weak self] in
                do {
                    try await session.exportDiagnostics(
                        to: zipURL,
                        deviceName: name,
                        iosVersion: ver,
                        build: build
                    )
                    scheduleOnMain {
                        self?.showToast("Exported \(zipURL.lastPathComponent)")
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Diagnostics export failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        // MARK: - Capture (Screenshot & Screen Recording)

        func takeScreenshot() {
            guard let session = selectedSession,
                let frame = session.copyLatestFrame(),
                !frame.data.isEmpty
            else {
                showToast("No active display frame")
                return
            }
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let safe = (selectedEntry.map { displayName(for: $0) } ?? "LightTouch").replacingOccurrences(
                of: "/", with: "_")
            let dst = outDir.appendingPathComponent("\(safe)-\(df.string(from: Date())).png")
            let ok = frame.data.withUnsafeBytes { ptr -> Int32 in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return ltg_save_bgra_png(base, Int32(frame.width), Int32(frame.height), Int32(rotationSteps), dst.path)
            }
            showToast(ok != 0 ? "Saved \(dst.lastPathComponent)" : "Screenshot failed")
        }

        func toggleRecording() {
            if isRecording {
                let saved = recorder.stop()
                isRecording = false
                if let saved {
                    showToast("Saved recording \(saved.lastPathComponent)")
                } else {
                    showToast("Recording stopped")
                }
                return
            }
            guard let session = selectedSession,
                let frame = session.copyLatestFrame(),
                frame.width > 0, frame.height > 0
            else {
                showToast("Boot the device before recording")
                return
            }
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let safe = (selectedEntry.map { displayName(for: $0) } ?? "LightTouch").replacingOccurrences(
                of: "/", with: "_")
            let dst = outDir.appendingPathComponent("\(safe)-\(df.string(from: Date())).mp4")
            if recorder.start(to: dst, width: frame.width, height: frame.height, fps: 30) != nil {
                isRecording = true
                showToast("Recording started")
            } else {
                showToast("Failed to start screen recorder")
            }
        }

        var resolvedScreenshotFolder: String {
            if !settings.screenshotFolder.isEmpty {
                return settings.screenshotFolder
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/LightTouch", isDirectory: true).path
        }

        // MARK: - Settings & Storage

        func saveSettings() {
            settings.save(to: stateRootURL)
            ltg_apply_color_scheme(themeMode)
            notifyChanged()
        }

        func storageReport() -> CrossPlatformStorageReport {
            CrossPlatformStorageActions.scan(stateRoot: stateRootURL)
        }

        func clearCache() {
            let report = storageReport()
            var freed: Int64 = 0
            for item in report.items where item.category == "ipsw" || item.category == "logs" {
                if CrossPlatformStorageActions.deleteItem(at: item.path, within: stateRootURL) {
                    freed += item.bytes
                }
            }
            showToast("Cleared \(CrossPlatformStorageActions.formatBytes(freed)) of cache")
        }

        // MARK: - Live GTK Viewport (gradient.jpeg + per-board bezel PNG + live QEMU screen + touch/pinch/drop)

        func ensureViewportWidget() -> UnsafeMutablePointer<GtkWidget> {
            if let existing = stageWidget {
                return existing
            }
            let stage = ltg_make_device_stage()!
            self.stageWidget = stage

            if let iconDir = findAsset(named: "AppIcon") {
                ltg_set_app_icon_theme_dir(iconDir, "dev.lighttouch.LightTouch")
            }
            if let gradPath = findAsset(named: "gradient.jpeg") {
                ltg_stage_set_gradient(stage, gradPath)
            }
            applyBezelForSelectedDevice()

            // Touch + Alt-drag multi-touch pinch
            let touchRaw = Unmanaged.passRetained(
                StageTouchBox { [weak self] phase, altPinch, nx, ny in
                    guard let self, let session = self.selectedSession else { return }
                    session.sendTouch(phase: Int(phase), x: nx, y: ny)
                    if altPinch != 0 {
                        session.sendTouch2(phase: Int(phase), x: 1.0 - nx, y: 1.0 - ny)
                    }
                }
            ).toOpaque()
            ltg_stage_attach_touch(
                stage,
                { phase, altPinch, nx, ny, ud in
                    guard let ud else { return }
                    Unmanaged<StageTouchBox>.fromOpaque(ud).takeUnretainedValue().fn(phase, altPinch, nx, ny)
                }, touchRaw)

            // Hardware keyboard forwarding
            let keyRaw = Unmanaged.passRetained(
                KeyBox { [weak self] keyval, _, _, down in
                    guard let self, let session = self.selectedSession, session.isRunning else { return false }
                    if down, keyval >= 0x20, keyval <= 0x7e, let scalar = UnicodeScalar(keyval) {
                        session.pasteText(String(scalar))
                        return true
                    }
                    return false
                }
            ).toOpaque()
            ltg_attach_key(
                stage,
                { kv, kc, st, down, ud in
                    guard let ud else { return 0 }
                    return Unmanaged<KeyBox>.fromOpaque(ud).takeUnretainedValue().fn(kv, kc, st, down != 0) ? 1 : 0
                }, keyRaw)

            // Drag-and-drop .ipa / photos / media onto the device viewport
            let dropRaw = Unmanaged.passRetained(
                FilePickBox { [weak self] path in
                    self?.handleDroppedOrPickedFile(path)
                }
            ).toOpaque()
            ltg_attach_file_drop(
                stage,
                { cstr, ud in
                    guard let ud, let cstr else { return }
                    Unmanaged<FilePickBox>.fromOpaque(ud).takeUnretainedValue().fn(String(cString: cstr))
                }, dropRaw)

            // Auto-boot first available device and start 30fps live timer
            if let entry = selectedEntry {
                bootDevice(entry)
            }
            startFrameTimerIfNeeded()
            return stage
        }

        private func startFrameTimerIfNeeded() {
            guard !timerStarted else { return }
            timerStarted = true
            let timerRaw = Unmanaged.passRetained(
                TimerBox { [weak self] in
                    self?.onFrameTick()
                    return true
                }
            ).toOpaque()
            _ = ltg_add_timer_ms(
                33,
                { ud in
                    guard let ud else { return 0 }
                    return Unmanaged<TimerBox>.fromOpaque(ud).takeUnretainedValue().fn() ? 1 : 0
                }, timerRaw)
        }

        private func onFrameTick() {
            frameCounter += 1
            if let session = selectedSession, session.isRunning {
                if let frame = session.copyLatestFrame(), !frame.data.isEmpty, let stage = stageWidget {
                    frame.data.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                            ltg_stage_set_frame(
                                stage, base, Int32(frame.width), Int32(frame.height), Int32(rotationSteps),
                                isSleeping ? 1 : 0
                            )
                        }
                    }
                    if isRecording {
                        recorder.writeFrameBGRA(frame.data, srcWidth: frame.width, srcHeight: frame.height)
                    }
                }
                if frameCounter % 15 == 0 {
                    let sleeping = session.displaySleeping
                    if sleeping != isSleeping {
                        isSleeping = sleeping
                        if let stage = stageWidget {
                            ltg_stage_set_frame(stage, nil, 0, 0, Int32(rotationSteps), sleeping ? 1 : 0)
                        }
                        notifyChanged()
                    }
                    let snap = session.snapshot
                    if snap.agentAlive && !lastAgentAlive {
                        lastAgentAlive = true
                        refreshGuestApps()
                        listGuestFiles()
                    } else if !snap.agentAlive && lastAgentAlive {
                        lastAgentAlive = false
                        notifyChanged()
                    }
                    if settings.clipboardSyncMode == "automatic",
                        let text = snap.guestClipboard,
                        snap.guestClipboardSerial != 0,
                        snap.guestClipboardSerial != lastGuestClipboardSerial,
                        !text.isEmpty,
                        let stage = stageWidget
                    {
                        lastGuestClipboardSerial = snap.guestClipboardSerial
                        ltg_clipboard_set_text(stage, text)
                    }
                }
            }
            // Optional headless screenshot hook for automated verification
            if frameCounter == 90,
                let shotPath = ProcessInfo.processInfo.environment["LTG_AUTO_SCREENSHOT"],
                !shotPath.isEmpty,
                let root = stageWidget
            {
                _ = ltg_save_widget_png(root, shotPath)
            }
        }
    }
#endif
