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

    struct SidebarDevicesWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureSidebarDevicesWidget()) as Any
        }
    }

    struct SidebarFooterWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureSidebarFooterWidget()) as Any
        }
    }

    struct InstalledAppsWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureInstalledAppsWidget()) as Any
        }
    }

    struct StoreSearchWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureStoreSearchWidget()) as Any
        }
    }

    struct StoreAppsWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensureStoreAppsWidget()) as Any
        }
    }

    struct PrepStatusWidget: AdwaitaWidget {
        let controller: LinuxAppModel

        func initializeWidget() -> Any {
            OpaquePointer(controller.ensurePrepStatusWidget()) as Any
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
        let console = CrossPlatformConsole()

        var settings: CrossPlatformSettings
        var themeMode: Int32 = 0
        var selectedDeviceID: String = ""
        var rotationSteps: Int = 0
        var isPaused: Bool = false
        var isSleeping: Bool = false
        var isRecording: Bool = false

        // Viewport & input options
        var showBezel: Bool = true
        var zoomMode: Int = 0  // 0 = Fit, 1 = 1:1, 2 = 2x
        var showFingerDots: Bool = false
        var showGradientBackdrop: Bool = false
        var hardwareKeyboard: Bool = true
        var audioMuted: Bool = false

        // Guest & inspector state
        var installedApps: [GuestAppInfo] = []
        var selectedInstalledBundleID: String = ""
        var appsStatus: String = "Waiting for guest agent"
        var hiddenApps: [HiddenApp] = []
        var activeAccessibility: Set<AccessibilityFeature> = []
        var tweakSettings = TweakSettings()
        var modemStatus: ModemStatus?
        var sentSMS: [CrossPlatformSentSMS] = []
        var isWalkingGPS: Bool = false

        var fileContainers: [GuestFileContainer] = [
            GuestFileContainer(title: "Media", rootPath: "/var/mobile/Media"),
            GuestFileContainer(title: "File System", rootPath: "/")
        ]
        var selectedContainerIndex: Int = 0
        var showHiddenFiles: Bool = false
        var guestFreeSpaceBytes: Int64?
        var guestFilesPath: String = "/var/mobile/Media"
        var guestFiles: [GuestFileInfo] = []
        var guestFilesStatus: String = "Waiting for guest agent"

        var storeApps: [CatalogApp] = []
        var storeQueryText: String = ""
        var storeCompatibleOnly: Bool = false
        var storeStatus: String = "Search Legacy Store"
        var activeNavTarget: String = "device"
        var snapshots: [String] = []
        var sessionLog: [String] = []

        // Console state
        var consoleSource: ConsoleLogSource = .deviceConsole
        var consoleFilter: String = ""

        // Controls state
        var batteryPercent: Int = 100
        var isCharging: Bool = true
        var usbConnected: Bool = true
        var networkMode: Int = 0  // 0 = Direct, 1 = Wayback, 2 = Offline
        var waybackDate: String = "2009-06-29"
        var lanIsolated: Bool = false
        var gpsLat: Double = 37.3318
        var gpsLon: Double = -122.0312
        var verboseBoot: Bool = false
        var debugPortText: String = ""

        // Toast + UI refresh + navigation hooks
        var onToast: ((String) -> Void)?
        var onChange: (() -> Void)?
        var onOpenHelp: (() -> Void)?
        var onSelectNavTarget: ((String) -> Void)?

        private var sessions: [String: CrossPlatformSession] = [:]
        private var heldKeys = HeldKeys()
        private var lastGuestClipboardSerial: UInt64 = 0
        private var lastVibrationSerial: UInt64 = 0
        private var lastAgentAlive: Bool = false
        private var lastTransferStatus: String = ""
        private var frameCounter: Int = 0

        // Live GTK viewport & custom GNOME HIG widgets
        private var stageWidget: UnsafeMutablePointer<GtkWidget>?
        private var sidebarDevicesBox: UnsafeMutablePointer<GtkWidget>?
        private var sidebarFooterBox: UnsafeMutablePointer<GtkWidget>?
        private var installedAppsBox: UnsafeMutablePointer<GtkWidget>?
        private var storeSearchEntry: UnsafeMutablePointer<GtkWidget>?
        private var storeAppsBox: UnsafeMutablePointer<GtkWidget>?
        private var prepStatusBox: UnsafeMutablePointer<GtkWidget>?
        private var prepCancelBox: VoidBox?
        private var notificationObservers: [NSObjectProtocol] = []
        private var lastSidebarSignature: String = ""
        private var lastFooterSignature: String = ""
        private var lastInstalledSignature: String = ""
        private var lastStoreSignature: String = ""
        private var cssLoaded: Bool = false
        private var timerStarted: Bool = false
        private var closeHooked: Bool = false

        private init() {
            let envRoot = ProcessInfo.processInfo.environment["LIGHTTOUCH_STATE_ROOT"]
            let root: URL
            if let envRoot, !envRoot.isEmpty {
                root = URL(fileURLWithPath: envRoot, isDirectory: true)
            } else {
                let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
                let base =
                    (xdg != nil && !(xdg?.isEmpty ?? true))
                    ? URL(fileURLWithPath: xdg ?? "", isDirectory: true)
                    : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
                root = base.appendingPathComponent("LightTouch", isDirectory: true)
            }
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.stateRootURL = root
            let loadedCatalog = Self.loadCatalog()
            self.catalog = loadedCatalog
            let createdLibrary = DeviceLibrary(state: root)
            self.host = DeviceSessionHost(library: createdLibrary, catalog: loadedCatalog)
            let store = IPSWStore(
                downloads: root.appendingPathComponent("Caches/IPSW", isDirectory: true),
                imports: root.appendingPathComponent("IPSW", isDirectory: true)
            )
            let preparerURL = Self.resolveFirmwareKit()
            var jobsHolder: FirmwareJobs?
            let createdJobs = FirmwareJobs(
                catalog: loadedCatalog,
                store: store,
                state: root,
                logs: root.appendingPathComponent("Logs", isDirectory: true),
                caches: root.appendingPathComponent("Caches", isDirectory: true),
                preparer: preparerURL,
                library: createdLibrary,
                sweep: true,
                presentError: { err in
                    _ = jobsHolder
                    scheduleOnMain {
                        LinuxAppModel.shared.showToast(err.localizedDescription)
                    }
                }
            )
            jobsHolder = createdJobs
            self.jobs = createdJobs
            self.libraryModel = DeviceLibraryModel(
                host: host,
                jobs: createdJobs,
                schedule: { work in scheduleOnMain { work() } }
            )
            self.settings = CrossPlatformSettings.load(from: root)
            if let envTheme = ProcessInfo.processInfo.environment["LTG_THEME"]?.lowercased() {
                if envTheme == "light" { themeMode = 1 } else if envTheme == "dark" { themeMode = 2 }
            }

            ltg_apply_color_scheme(themeMode)
            bootstrapDefaultDevicesIfNeeded()

            if let bootable = libraryModel.entries.first(where: { isBasePrepared(for: $0) }) {
                selectedDeviceID = bootable.id
            } else if let first = libraryModel.entries.first {
                selectedDeviceID = first.id
            }
            refreshSnapshots()
            if ProcessInfo.processInfo.environment["LTG_STORE_TAB"] == "1" {
                scheduleOnMain { [weak self] in
                    self?.searchStore(query: "")
                }
            }

            notificationObservers = [
                FirmwareJobs.didChangeNotification,
                FirmwareJobs.didPublishNotification,
                DeviceLibrary.didChangeNotification,
                IPSWStore.didChangeNotification
            ].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    scheduleOnMain { [weak self] in
                        guard let self else { return }
                        self.libraryModel.adoptOwned()
                        self.notifyChanged()
                    }
                }
            }
            startFrameTimerIfNeeded()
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

        var recordingElapsedText: String {
            let secs = max(0, Int(recorder.elapsedSeconds.rounded(.down)))
            return String(format: "%d:%02d", secs / 60, secs % 60)
        }

        func displayName(for entry: FirmwareCatalog.Entry) -> String {
            let raw = libraryModel.displayName(for: entry)
            let suffix = " iOS \(entry.version)"
            if raw.hasSuffix(suffix) {
                return String(raw.dropLast(suffix.count))
            }
            return raw
        }

        func isBasePrepared(for entry: FirmwareCatalog.Entry) -> Bool {
            FileManager.default.fileExists(atPath: baseDirectory(for: entry).path)
        }

        func activeJobDescription(for entry: FirmwareCatalog.Entry) -> String? {
            guard let job = jobs.jobs[entry.id] else { return nil }
            return "\(job)"
        }

        func hasActiveJob(for entry: FirmwareCatalog.Entry) -> Bool {
            guard let job = jobs.jobs[entry.id] else { return false }
            if case .failed = job { return false }
            return true
        }

        func prepPhaseAndFraction(for entry: FirmwareCatalog.Entry) -> (
            phase: String, fraction: Double, indeterminate: Bool
        ) {
            guard let job = jobs.jobs[entry.id] else {
                return ("Preparing…", 0.0, true)
            }
            switch job {
            case .downloading(let frac, let remaining, _, _, let speed):
                let clamped = max(0.0, min(1.0, frac))
                if clamped > 0.001 {
                    var parts = [String(format: "Downloading firmware… %d%%", Int((clamped * 100.0).rounded()))]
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
                    return (parts.joined(separator: " · "), clamped, false)
                }
                return ("Connecting to firmware server…", 0.0, true)
            case .preparing(let p):
                let bar = p.bar ?? -1.0
                return (p.detail ?? "Preparing device disk…", max(0.0, min(1.0, bar)), bar < 0.0)
            case .failed(let msg):
                return ("Failed: \(msg)", 0.0, false)
            }
        }

        private static func resolveFirmwareKit() -> URL? {
            if let p = FirmwareJobs.preparer { return p }
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser.path
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let candidates = [
                "\(exeDir)/firmwarekit",
                "\(home)/LightTouchCross/Packages/FirmwareKit/.build/out/Products/Debug-linux-x86_64/firmwarekit",
                "\(home)/LightTouchCross/Packages/FirmwareKit/.build/x86_64-unknown-linux-gnu/debug/firmwarekit",
                "\(home)/LightTouchCross/Packages/FirmwareKit/.build/debug/firmwarekit"
            ]
            for path in candidates where fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            return nil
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
            if let empty = try? JSONDecoder().decode(
                FirmwareCatalog.self,
                from: Data("{\"format\":1,\"entries\":[]}".utf8)
            ) {
                return empty
            }
            fatalError("Unable to decode empty FirmwareCatalog")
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

        func baseDirectory(for entry: FirmwareCatalog.Entry) -> URL {
            if let inst = host.instance(for: entry),
                FileManager.default.fileExists(atPath: inst.paths.base.path)
            {
                return inst.paths.base
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let direct = URL(fileURLWithPath: "\(home)/\(entry.board)-\(entry.build)")
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
            return stateRootURL.appendingPathComponent("Bases/\(entry.board)-\(entry.build)", isDirectory: true)
        }

        func overlayDirectory(for entry: FirmwareCatalog.Entry) -> URL {
            if let inst = host.instance(for: entry) {
                try? FileManager.default.createDirectory(at: inst.paths.overlay, withIntermediateDirectories: true)
                return inst.paths.overlay
            }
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

        func assetSearchRoots() -> [URL] {
            let fm = FileManager.default
            let cwd = fm.currentDirectoryPath
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
            let home = fm.homeDirectoryForCurrentUser.path
            return [
                URL(fileURLWithPath: "\(cwd)/Assets/GuestTools"),
                URL(fileURLWithPath: "\(cwd)/Assets"),
                URL(fileURLWithPath: cwd),
                URL(fileURLWithPath: "\(cwd)/../../Assets/GuestTools"),
                URL(fileURLWithPath: "\(cwd)/../../Assets"),
                URL(fileURLWithPath: "\(cwd)/../.."),
                URL(fileURLWithPath: "\(exeDir)/Assets/GuestTools"),
                URL(fileURLWithPath: "\(exeDir)/Assets"),
                URL(fileURLWithPath: exeDir),
                URL(fileURLWithPath: "\(exeDir)/../../../../Assets/GuestTools"),
                URL(fileURLWithPath: "\(exeDir)/../../../../Assets"),
                URL(fileURLWithPath: "\(home)/LightTouchCross/Assets/GuestTools"),
                URL(fileURLWithPath: "\(home)/LightTouchCross/Assets"),
                URL(fileURLWithPath: "\(home)/LightTouchCross"),
                URL(fileURLWithPath: "\(home)/LightTouchLinux/Assets")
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
            let formatted = "[\(df.string(from: Date()))] \(line)"
            sessionLog.append(formatted)
            if sessionLog.count > 200 {
                sessionLog.removeFirst(sessionLog.count - 200)
            }
            let appLogURL = stateRootURL.appendingPathComponent("app.log")
            if let data = (formatted + "\n").data(using: .utf8) {
                if FileManager.default.fileExists(atPath: appLogURL.path),
                    let fh = try? FileHandle(forWritingTo: appLogURL)
                {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                    try? fh.close()
                } else {
                    try? data.write(to: appLogURL)
                }
            }
            notifyChanged()
        }

        func showToast(_ message: String) {
            appendLog(message)
            onToast?(message)
            notifyChanged()
        }

        func notifyChanged() {
            refreshNativeListWidgets()
            onChange?()
        }

        // MARK: - Device Lifecycle & Library Management

        func selectDevice(_ id: String, autoBoot: Bool = false) {
            guard id != selectedDeviceID else { return }
            if isRecording { toggleRecording() }
            releaseHeldKeys()
            selectedDeviceID = id
            rotationSteps = 0
            isPaused = false
            isSleeping = selectedSession?.displaySleeping ?? false
            lastAgentAlive = selectedSession?.snapshot.agentAlive ?? false
            syncSessionSnapshot()
            applyBezelForSelectedDevice()
            if autoBoot, let entry = selectedEntry, !isRunning, isBasePrepared(for: entry) {
                bootDevice(entry)
            }
            notifyChanged()
        }

        func renameSelectedDevice(to name: String) {
            guard let entry = selectedEntry else { return }
            libraryModel.rename(entry, to: name)
            showToast("Renamed device")
        }

        func removeSelectedDevice() {
            guard let entry = selectedEntry else { return }
            if sessions[entry.id]?.isRunning == true {
                stopSelectedDevice()
            }
            if jobs.jobs[entry.id] != nil {
                jobs.cancel(entry)
            }
            let overlayDir = overlayDirectory(for: entry)
            try? FileManager.default.removeItem(at: overlayDir)
            if let inst = host.instance(for: entry) {
                try? host.library.remove(id: inst.id)
            }
            libraryModel.removeFromList(entry)
            if let first = libraryModel.entries.first {
                selectedDeviceID = first.id
            } else {
                selectedDeviceID = ""
            }
            applyBezelForSelectedDevice()
            showToast("Removed \(displayName(for: entry))")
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
            syncStageOptions()
        }

        func syncStageOptions() {
            guard let stage = stageWidget else { return }
            ltg_stage_set_options(
                stage,
                showBezel ? 1 : 0,
                Int32(zoomMode),
                showFingerDots ? 1 : 0,
                showGradientBackdrop ? 1 : 0
            )
        }

        func bootSelectedDevice() {
            guard let entry = selectedEntry else { return }
            bootDevice(entry)
        }

        func bootDevice(_ entry: FirmwareCatalog.Entry) {
            if let existing = sessions[entry.id], existing.isRunning {
                return
            }
            guard isBasePrepared(for: entry) else {
                showToast("Prepare or import firmware before starting")
                return
            }
            guard let board = Board(rawValue: entry.board) else {
                showToast("Unsupported board: \(entry.board)")
                return
            }
            let baseDir = baseDirectory(for: entry)
            let overlayDir = overlayDirectory(for: entry)
            let roots = assetSearchRoots()
            let session = CrossPlatformSession(
                deviceID: entry.id,
                board: board,
                overlayDirectoryURL: overlayDir,
                toolSearchRoots: roots,
                onStateChanged: { [weak self] in
                    scheduleOnMain {
                        self?.syncSessionSnapshot()
                    }
                }
            )
            session.setMuted(audioMuted)
            sessions[entry.id] = session
            if storeApps.isEmpty && storeStatus != "Searching…" {
                searchStore(query: storeQueryText)
            }
            let dbgPort = Int(debugPortText.trimmingCharacters(in: .whitespacesAndNewlines))
            let opts = CrossPlatformBootOptions(
                helperURL: findHelperBinary(),
                qemuLibraryURL: findQemuDylib(),
                baseDirectoryURL: baseDir,
                overlayDirectoryURL: overlayDir,
                board: board,
                iosVersion: entry.version,
                build: entry.build,
                verboseBoot: verboseBoot,
                debugPort: dbgPort,
                netRestricted: networkMode == 2,
                localNetwork: !lanIsolated,
                angle: false,
                tweakSettings: tweakSettings,
                toolSearchRoots: roots
            )
            appendLog("Booting \(displayName(for: entry)) (\(entry.board)-\(entry.build))…")
            Task.detached { [weak self] in
                do {
                    try await session.start(options: opts)
                    scheduleOnMain {
                        self?.appendLog("Live QEMU active for \(entry.board)-\(entry.build)")
                        if let self, !self.hardwareKeyboard {
                            session.setHardwareKeyboard(false)
                        }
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
            guard let session = selectedSession else {
                installedApps = []
                appsStatus = "Device shut down"
                hiddenApps = []
                snapshots = []
                modemStatus = nil
                sentSMS = []
                isWalkingGPS = false
                return
            }
            let snap = session.snapshot
            installedApps = snap.apps
            appsStatus = snap.appsStatus
            hiddenApps = snap.hiddenApps
            activeAccessibility = snap.activeAccessibility
            tweakSettings = snap.tweakSettings
            modemStatus = snap.modemStatus
            sentSMS = snap.sentSMS
            isWalkingGPS = snap.isWalkingGPS
            audioMuted = snap.isMuted
            snapshots = snap.snapshots
            if snap.vibrationSerial != 0 && snap.vibrationSerial != lastVibrationSerial {
                lastVibrationSerial = snap.vibrationSerial
            }
            if !snap.transferStatus.isEmpty && snap.transferStatus != lastTransferStatus {
                lastTransferStatus = snap.transferStatus
                showToast(snap.transferStatus)
            }
            notifyChanged()
        }

        func stopSelectedDevice() {
            guard let id = selectedEntry?.id else { return }
            if isRecording { toggleRecording() }
            releaseHeldKeys()
            sessions[id]?.stop()
            sessions.removeValue(forKey: id)
            isPaused = false
            isSleeping = false
            lastAgentAlive = false
            installedApps = []
            hiddenApps = []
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

        // MARK: - Hardware Controls, Keyboard, Audio, Sensors, Carrier & Accessibility

        func pressHome() { selectedSession?.tapButton(0) }
        func pressLock() { selectedSession?.tapButton(1) }
        func pressVolUp() { selectedSession?.tapButton(2) }
        func pressVolDown() { selectedSession?.tapButton(3) }
        func toggleRingerSwitch() { selectedSession?.tapButton(4) }
        func shakeDevice() { selectedSession?.shake() }

        func setAudioMuted(_ muted: Bool) {
            audioMuted = muted
            selectedSession?.setMuted(muted)
            notifyChanged()
        }

        func setHardwareKeyboardConnected(_ connected: Bool) {
            hardwareKeyboard = connected
            if !connected { releaseHeldKeys() }
            selectedSession?.setHardwareKeyboard(connected)
            notifyChanged()
        }

        private func releaseHeldKeys() {
            guard let session = selectedSession else {
                _ = heldKeys.releaseAll()
                return
            }
            for code in heldKeys.releaseAll() {
                session.sendKey(macKeyCode: Int(code), down: false)
            }
        }

        func rotate(delta: Int) {
            rotationSteps = ((rotationSteps + delta) % 4 + 4) % 4
            selectedSession?.setOrientation(rotationSteps)
            if let stage = stageWidget {
                ltg_stage_set_frame(stage, nil, 0, 0, Int32(rotationSteps), isSleeping ? 1 : 0)
            }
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
            selectedSession?.setGPSLocation(latitude: lat, longitude: lon)
            showToast(String(format: "Location set to %.4f, %.4f", lat, lon))
        }

        func walkGPS(dLat: Double, dLon: Double) {
            setGPS(lat: gpsLat + dLat, lon: gpsLon + dLon)
        }

        func toggleGPSWalk() {
            guard let session = selectedSession, session.isRunning else {
                showToast("Boot the device first")
                return
            }
            session.toggleGPSWalk(latitude: gpsLat, longitude: gpsLon)
            isWalkingGPS = session.snapshot.isWalkingGPS
            showToast(isWalkingGPS ? "Walking GPS circle" : "Stopped GPS walk")
        }

        func sendSMS(sender: String, body: String) {
            guard !body.isEmpty, let session = selectedSession else { return }
            let from = sender.isEmpty ? "+15555550100" : sender
            session.sendIncomingSMS(sender: from, text: body)
            showToast("SMS delivered")
        }

        func applyCarrierNetwork(
            name: String,
            mccMNC: String,
            signal: Int,
            registered: Bool,
            simPresent: Bool
        ) {
            selectedSession?.applyCarrierNetwork(
                carrier: name,
                mccMNC: mccMNC,
                registered: registered,
                simPresent: simPresent,
                bars: signal
            )
            showToast("Carrier updated")
        }

        func simulateCall(action: String, number: String = "") {
            selectedSession?.simulateCall(action: action, number: number)
            showToast(action == "incoming" ? "Incoming call simulated" : "Call \(action)")
        }

        // MARK: - Tweaks, Time Machine, Hidden Apps & Accessibility

        func setTweak(_ tweak: Tweak, enabled: Bool) {
            let ver = selectedEntry?.version ?? "3.1.3"
            if let session = selectedSession {
                session.applyTweak(tweak, enabled: enabled, iosVersion: ver)
            } else {
                if enabled { tweakSettings.on.insert(tweak) } else { tweakSettings.on.remove(tweak) }
                notifyChanged()
            }
        }

        func setCoreAnimationColor(_ color: CoreAnimationColor?) {
            let ver = selectedEntry?.version ?? "3.1.3"
            if let session = selectedSession {
                session.updateTweakSettings(
                    { s in
                        if let color {
                            s.on.insert(.coreAnimationColors)
                            s.coreAnimationColor = color
                        } else {
                            s.on.remove(.coreAnimationColors)
                        }
                    },
                    iosVersion: ver,
                    statusLabel: color.map { "Core Animation: \($0.title)" } ?? "Core Animation Colors off"
                )
            } else {
                if let color {
                    tweakSettings.on.insert(.coreAnimationColors)
                    tweakSettings.coreAnimationColor = color
                } else {
                    tweakSettings.on.remove(.coreAnimationColors)
                }
                notifyChanged()
            }
        }

        func setTimeMachineMacworld(_ enabled: Bool) {
            if enabled {
                tweakSettings.on.insert(.timeMachine)
                tweakSettings.clock = TweakSettings.macworld2007
            } else {
                tweakSettings.on.remove(.timeMachine)
            }
            if let session = selectedSession {
                session.updateTweakSettings(
                    { s in
                        if enabled {
                            s.on.insert(.timeMachine)
                            s.clock = TweakSettings.macworld2007
                        } else {
                            s.on.remove(.timeMachine)
                        }
                    },
                    iosVersion: selectedEntry?.version,
                    statusLabel: enabled ? "Time Machine set for next boot" : "Time Machine disabled"
                )
            } else {
                showToast(enabled ? "Time Machine (Jan 9, 2007) set for next boot" : "Time Machine off")
            }
        }

        func refreshHiddenApps() {
            selectedSession?.refreshHiddenApps()
        }

        func openHiddenApp(_ app: HiddenApp) {
            selectedSession?.openHiddenApp(app)
        }

        func setAccessibility(_ feature: AccessibilityFeature, enabled: Bool) {
            let ver = selectedEntry?.version ?? "3.1.3"
            selectedSession?.setAccessibility(feature, enabled: enabled, iosVersion: ver)
        }

        // MARK: - Drag-and-Drop, IPSW Import & Firmware Preparation

        func handleDroppedOrPickedFile(_ path: String) {
            let lower = path.lowercased()
            if lower.hasSuffix(".ipa") {
                installLocalIPA(path: path)
            } else if lower.hasSuffix(".ipsw") {
                jobs.importIPSW(URL(fileURLWithPath: path), for: selectedEntry)
                showToast("Importing \(URL(fileURLWithPath: path).lastPathComponent)…")
            } else {
                selectedSession?.importMedia(at: URL(fileURLWithPath: path))
            }
        }

        func pickAndImportIPSW(for entry: FirmwareCatalog.Entry? = nil) {
            let target = entry ?? selectedEntry
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] path in
                    guard let self else { return }
                    if let target {
                        self.libraryModel.add([target.id])
                        self.selectDevice(target.id)
                    }
                    self.jobs.importIPSW(URL(fileURLWithPath: path), for: target)
                    self.showToast("Importing \(URL(fileURLWithPath: path).lastPathComponent)…")
                }
            ).toOpaque()
            ltg_pick_file_open(
                stageWidget,
                "Import Apple Firmware (.ipsw)",
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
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
                "Import Photo, Song, or Video",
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

        // MARK: - Apps & Store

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

        func isAppInstalled(bundleID: String?, name: String) -> GuestAppInfo? {
            if let bid = bundleID, !bid.isEmpty,
                let exact = installedApps.first(where: { $0.bundleID.caseInsensitiveCompare(bid) == .orderedSame })
            {
                return exact
            }
            return installedApps.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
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
            storeQueryText = query
            storeStatus = "Searching…"
            lastStoreSignature = ""
            notifyChanged()
            let device = entry.productType
            let osVer = entry.version
            let storeIconCacheDir =
                stateRootURL
                .appendingPathComponent("AppIcons", isDirectory: true)
                .appendingPathComponent("Store", isDirectory: true)
            Task.detached { [weak self] in
                do {
                    let apps = try await GuestAppTools.searchLegacyStore(query: query, device: device, os: osVer)
                    scheduleOnMain {
                        self?.storeApps = apps
                        self?.storeStatus = apps.isEmpty ? "No matching apps" : "\(apps.count) apps"
                        self?.lastStoreSignature = ""
                        self?.notifyChanged()
                    }
                    GuestAppTools.cacheStoreIcons(for: apps, cacheDir: storeIconCacheDir) {
                        scheduleOnMain {
                            self?.lastStoreSignature = ""
                            self?.notifyChanged()
                        }
                    }
                } catch {
                    scheduleOnMain {
                        self?.storeStatus = "Search failed: \(error.localizedDescription)"
                        self?.lastStoreSignature = ""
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
            let cacheDir = stateRootURL.appendingPathComponent("Apps", isDirectory: true)
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            showToast("Downloading \(app.name)…")
            Task.detached { [weak self] in
                do {
                    let (tmpURL, _) = try await URLSession.shared.download(from: url)
                    let safeName = app.name.replacingOccurrences(of: "/", with: "_")
                    let dst = cacheDir.appendingPathComponent("\(safeName)-\(app.version ?? "1.0").ipa")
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

        // MARK: - Full Guest File Browser (Containers, Free Space, Upload, Save As, Mkdir, Rename, Delete)

        func selectFileContainer(_ index: Int) {
            guard index >= 0, index < fileContainers.count else { return }
            selectedContainerIndex = index
            listGuestFiles(path: fileContainers[index].rootPath)
        }

        func setShowHiddenFiles(_ show: Bool) {
            showHiddenFiles = show
            listGuestFiles(path: guestFilesPath)
        }

        func listGuestFiles(path: String? = nil) {
            guard let session = selectedSession, let link = session.link, session.isRunning else {
                guestFilesStatus = "Boot the device to browse files"
                notifyChanged()
                return
            }
            let target = path ?? guestFilesPath
            guestFilesPath = target
            guestFilesStatus = "Loading…"
            notifyChanged()
            let cache = session.agentCache
            let showHidden = showHiddenFiles
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    let containers = await GuestAppTools.listFileContainers(agent: agent)
                    let entries = try await GuestAppTools.listFiles(
                        agent: agent,
                        path: target,
                        showHidden: showHidden
                    )
                    let freeBytes = await GuestAppTools.freeSpaceBytes(agent: agent, path: target)
                    scheduleOnMain {
                        guard let self else { return }
                        self.fileContainers = containers
                        if self.selectedContainerIndex >= containers.count {
                            self.selectedContainerIndex = 0
                        }
                        self.guestFiles = entries
                        self.guestFreeSpaceBytes = freeBytes
                        let freeText =
                            freeBytes.map { " · \(CrossPlatformStorageActions.formatBytes($0)) free" } ?? ""
                        self.guestFilesStatus =
                            (entries.isEmpty ? "Empty folder" : "\(entries.count) items") + freeText
                        self.notifyChanged()
                    }
                } catch {
                    scheduleOnMain {
                        self?.guestFilesStatus = "Failed: \(error.localizedDescription)"
                        self?.notifyChanged()
                    }
                }
            }
        }

        func navigateFilesUp() {
            let root =
                (selectedContainerIndex < fileContainers.count)
                ? fileContainers[selectedContainerIndex].rootPath : "/"
            if guestFilesPath == root || guestFilesPath == "/" {
                listGuestFiles(path: root)
                return
            }
            let parent = URL(fileURLWithPath: guestFilesPath).deletingLastPathComponent().path
            let clamped = parent.count < root.count ? root : parent
            listGuestFiles(path: clamped.isEmpty ? "/" : clamped)
        }

        func uploadFileToCurrentGuestFolder() {
            guard let session = selectedSession, let link = session.link, session.isRunning else {
                showToast("Boot the device first")
                return
            }
            let targetDir = guestFilesPath
            let cache = session.agentCache
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] localPath in
                    let srcURL = URL(fileURLWithPath: localPath)
                    guard let data = try? Data(contentsOf: srcURL) else {
                        self?.showToast("Couldn’t read \(srcURL.lastPathComponent)")
                        return
                    }
                    let dstPath =
                        targetDir == "/"
                        ? "/\(srcURL.lastPathComponent)"
                        : "\(targetDir)/\(srcURL.lastPathComponent)"
                    self?.showToast("Uploading \(srcURL.lastPathComponent)…")
                    Task.detached { [weak self] in
                        do {
                            let agent = GuestAgent(link: link, cache: cache)
                            try await agent.put(dstPath, mode: 0o644, data)
                            if dstPath.hasPrefix("/var/mobile") {
                                try? await agent.chown(501, 501, dstPath)
                            }
                            scheduleOnMain {
                                self?.showToast("Uploaded \(srcURL.lastPathComponent)")
                                self?.listGuestFiles(path: targetDir)
                            }
                        } catch {
                            scheduleOnMain {
                                self?.showToast("Upload failed: \(error.localizedDescription)")
                            }
                        }
                    }
                }
            ).toOpaque()
            ltg_pick_file_open(
                stageWidget,
                "Upload File to Device",
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        func pullGuestFile(_ entry: GuestFileInfo) {
            guard let session = selectedSession, let link = session.link else { return }
            let cache = session.agentCache
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] dstPath in
                    let dst = URL(fileURLWithPath: dstPath)
                    self?.showToast("Saving \(entry.name)…")
                    Task.detached { [weak self] in
                        do {
                            let agent = GuestAgent(link: link, cache: cache)
                            if let data = try await agent.get(entry.path, limit: 128 * 1024 * 1024) {
                                try data.write(to: dst)
                                scheduleOnMain {
                                    self?.showToast("Saved \(dst.lastPathComponent)")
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
            ).toOpaque()
            ltg_pick_file_save(
                stageWidget,
                "Save File From Device",
                entry.name,
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        func makeGuestFolder(named name: String) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let session = selectedSession, let link = session.link else { return }
            let dir = guestFilesPath
            let full = dir == "/" ? "/\(trimmed)" : "\(dir)/\(trimmed)"
            let cache = session.agentCache
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    try await GuestAppTools.makeFolder(agent: agent, path: full)
                    scheduleOnMain {
                        self?.showToast("Created folder \(trimmed)")
                        self?.listGuestFiles(path: dir)
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("New folder failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        func renameGuestFile(_ entry: GuestFileInfo, to newName: String) {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let session = selectedSession, let link = session.link else { return }
            let parent = URL(fileURLWithPath: entry.path).deletingLastPathComponent().path
            let dst = parent == "/" ? "/\(trimmed)" : "\(parent)/\(trimmed)"
            let dir = guestFilesPath
            let cache = session.agentCache
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    try await GuestAppTools.renameFile(agent: agent, from: entry.path, to: dst)
                    scheduleOnMain {
                        self?.showToast("Renamed to \(trimmed)")
                        self?.listGuestFiles(path: dir)
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Rename failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        func deleteGuestFile(_ entry: GuestFileInfo) {
            guard let session = selectedSession, let link = session.link else { return }
            let dir = guestFilesPath
            let cache = session.agentCache
            Task.detached { [weak self] in
                do {
                    let agent = GuestAgent(link: link, cache: cache)
                    try await GuestAppTools.deleteFile(agent: agent, path: entry.path)
                    scheduleOnMain {
                        self?.showToast("Deleted \(entry.name)")
                        self?.listGuestFiles(path: dir)
                    }
                } catch {
                    scheduleOnMain {
                        self?.showToast("Delete failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        // MARK: - Snapshots, Console, Bug Report & Diagnostics

        func refreshSnapshots() {
            if let session = selectedSession {
                snapshots = session.snapshot.snapshots
            } else if let entry = selectedEntry {
                let snapDir = overlayDirectory(for: entry).appendingPathComponent("snapshots", isDirectory: true)
                let names =
                    (try? FileManager.default.contentsOfDirectory(atPath: snapDir.path))?
                    .filter { $0.hasSuffix(".snap") }
                    .map { String($0.dropLast(5)) }
                    .sorted() ?? []
                snapshots = names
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

        func currentConsoleText() -> String {
            let entry = selectedEntry
            let overlay = entry.map { overlayDirectory(for: $0) }
            let instLogs = entry.flatMap { host.instance(for: $0)?.paths.logs }
            let url = console.logURL(
                source: consoleSource,
                overlayDir: overlay,
                instanceLogsDir: instLogs,
                stateRoot: stateRootURL
            )
            let text = console.read(url: url, filter: consoleFilter)
            if !text.isEmpty { return text }
            if consoleSource == .lightTouch && consoleFilter.isEmpty && !sessionLog.isEmpty {
                return sessionLog.suffix(40).joined(separator: "\n")
            }
            return "No log entries."
        }

        func clearCurrentConsole() {
            let entry = selectedEntry
            let overlay = entry.map { overlayDirectory(for: $0) }
            let instLogs = entry.flatMap { host.instance(for: $0)?.paths.logs }
            let url = console.logURL(
                source: consoleSource,
                overlayDir: overlay,
                instanceLogsDir: instLogs,
                stateRoot: stateRootURL
            )
            console.clear(url: url)
            if consoleSource == .lightTouch {
                sessionLog.removeAll()
            }
            notifyChanged()
        }

        func copyBugReportInfo() {
            guard let entry = selectedEntry else { return }
            let tweaks = Tweak.allCases.filter { tweakSettings.isOn($0) }.map(\.title)
            let ax = AccessibilityFeature.allCases
                .filter { activeAccessibility.contains($0) }
                .map { $0.title(version: entry.version) }
            let proxyDesc: String? =
                switch networkMode {
                case 1: "archive (\(waybackDate))"
                case 2: "off"
                default: nil
                }
            let text = GuestAppTools.bugReportText(
                deviceName: displayName(for: entry),
                board: entry.board,
                iosVersion: entry.version,
                build: entry.build,
                state: isRunning ? "Running" : "Stopped",
                webProxyMode: proxyDesc,
                activeTweaks: tweaks,
                activeAccessibility: ax,
                baseDirectoryURL: baseDirectory(for: entry),
                appLogURL: stateRootURL.appendingPathComponent("app.log")
            )
            if let stage = stageWidget {
                ltg_clipboard_set_text(stage, text)
            }
            showToast("Copied bug report info")
        }

        func exportDiagnostics() {
            guard let session = selectedSession, let entry = selectedEntry else {
                showToast("Boot a device to export diagnostics")
                return
            }
            let defaultName = "LightTouch-diagnostics-\(Int(Date().timeIntervalSince1970)).zip"
            let name = displayName(for: entry)
            let ver = entry.version
            let build = entry.build
            let appLog = stateRootURL.appendingPathComponent("app.log")
            let appLogs = FileManager.default.fileExists(atPath: appLog.path) ? [appLog] : []
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] dstPath in
                    let zipURL = URL(fileURLWithPath: dstPath)
                    Task.detached { [weak self] in
                        do {
                            try await session.exportDiagnostics(
                                to: zipURL,
                                appLogs: appLogs,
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
            ).toOpaque()
            ltg_pick_file_save(
                stageWidget,
                "Export Diagnostics Archive",
                defaultName,
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        // MARK: - Capture (Screenshot, Save As, Copy to Clipboard & Screen Recording)

        private func captureCurrentBGRA(includeBezel: Bool) -> (data: Data, width: Int, height: Int)? {
            if let stage = stageWidget {
                var rawPtr: UnsafeMutablePointer<UInt8>?
                var w: Int32 = 0
                var h: Int32 = 0
                if ltg_stage_capture_bgra(stage, includeBezel ? 1 : 0, &rawPtr, &w, &h) != 0,
                    let ptr = rawPtr, w > 0, h > 0
                {
                    let data = Data(bytes: ptr, count: Int(w) * Int(h) * 4)
                    ltg_free_buffer(ptr)
                    return (data, Int(w), Int(h))
                }
            }
            if let session = selectedSession, let frame = session.copyLatestFrame(), !frame.data.isEmpty {
                let rotated = CaptureTransform.rotateBGRA(
                    frame.data,
                    width: frame.width,
                    height: frame.height,
                    clockwiseQuarterTurns: rotationSteps
                )
                return (rotated.data, rotated.width, rotated.height)
            }
            return nil
        }

        private func defaultCaptureBaseName() -> String {
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let safe = (selectedEntry.map { displayName(for: $0) } ?? "Light Touch")
                .replacingOccurrences(of: "/", with: "_")
            return "\(safe)-\(df.string(from: Date()))"
        }

        func takeScreenshot() {
            guard let cap = captureCurrentBGRA(includeBezel: settings.includeBezelInCapture) else {
                showToast("No active display frame")
                return
            }
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let dst = outDir.appendingPathComponent("\(defaultCaptureBaseName()).png")
            let ok = cap.data.withUnsafeBytes { ptr -> Int32 in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return ltg_save_bgra_png(base, Int32(cap.width), Int32(cap.height), 0, dst.path)
            }
            showToast(ok != 0 ? "Saved \(dst.lastPathComponent)" : "Screenshot failed")
        }

        func saveScreenshotAs() {
            guard let cap = captureCurrentBGRA(includeBezel: settings.includeBezelInCapture) else {
                showToast("No active display frame")
                return
            }
            let initial = "\(defaultCaptureBaseName()).png"
            let box = Unmanaged.passRetained(
                FilePickBox { [weak self] path in
                    let ok = cap.data.withUnsafeBytes { ptr -> Int32 in
                        guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                        return ltg_save_bgra_png(base, Int32(cap.width), Int32(cap.height), 0, path)
                    }
                    self?.showToast(
                        ok != 0
                            ? "Saved \(URL(fileURLWithPath: path).lastPathComponent)"
                            : "Screenshot failed"
                    )
                }
            ).toOpaque()
            ltg_pick_file_save(
                stageWidget,
                "Save Screenshot As",
                initial,
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        func copyScreenshot() {
            guard let stage = stageWidget,
                let cap = captureCurrentBGRA(includeBezel: settings.includeBezelInCapture)
            else {
                showToast("No active display frame")
                return
            }
            cap.data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    ltg_clipboard_set_bgra(stage, base, Int32(cap.width), Int32(cap.height))
                }
            }
            showToast("Copied screenshot to clipboard")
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
            guard let cap = captureCurrentBGRA(includeBezel: settings.includeBezelInCapture),
                cap.width > 0, cap.height > 0
            else {
                showToast("Boot the device before recording")
                return
            }
            let outDir = URL(fileURLWithPath: resolvedScreenshotFolder)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let dst = outDir.appendingPathComponent("\(defaultCaptureBaseName()).mp4")
            if recorder.start(to: dst, width: cap.width, height: cap.height, fps: 30) != nil {
                isRecording = true
                recorder.writeFrameBGRA(cap.data, srcWidth: cap.width, srcHeight: cap.height)
                showToast("Recording started")
            } else {
                showToast("Failed to start screen recorder")
            }
        }

        func discardRecording() {
            guard isRecording else { return }
            recorder.discard()
            isRecording = false
            showToast("Recording discarded")
        }

        var resolvedScreenshotFolder: String {
            if !settings.screenshotFolder.isEmpty {
                return settings.screenshotFolder
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/LightTouch", isDirectory: true).path
        }

        // MARK: - Settings, Storage, Help & Licenses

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

        func clearCachedApps() {
            let report = storageReport()
            var freed: Int64 = 0
            for item in report.items where item.category == "app" {
                if CrossPlatformStorageActions.deleteItem(at: item.path, within: stateRootURL) {
                    freed += item.bytes
                }
            }
            showToast("Removed \(CrossPlatformStorageActions.formatBytes(freed)) of cached apps")
        }

        func deleteStorageItem(_ item: CrossPlatformStorageItem) {
            if CrossPlatformStorageActions.deleteItem(at: item.path, within: stateRootURL) {
                showToast("Removed \(item.name)")
            }
        }

        func helpTopics(query: String) -> [CrossPlatformHelpItem] {
            let devName = selectedEntry.map { displayName(for: $0) } ?? "device"
            return CrossPlatformHelp.topics(
                deviceName: devName,
                query: query,
                searchRoots: assetSearchRoots()
            )
        }

        func aboutCreditsText() -> String {
            let rich = CrossPlatformHelp.aboutCreditsText(searchRoots: assetSearchRoots())
            return rich.isEmpty ? CrossPlatformHelp.aboutText : rich
        }

        func licenses() -> [CrossPlatformLicenseItem] {
            CrossPlatformHelp.licenses(searchRoots: assetSearchRoots())
        }

        // MARK: - Keyboard Event Handling (Shortcuts + Apple HID Key Mapping + Clipboard Paste)

        private func handleStageKey(keyval: UInt32, state: UInt32, down: Bool) -> Bool {
            let ctrl = (state & (1 << 2)) != 0
            let shift = (state & (1 << 0)) != 0

            if down {
                if keyval == 0xffbe {  // F1 -> Help
                    onOpenHelp?()
                    return true
                }
                if keyval == 0xff1b && isRecording {  // Escape -> Discard recording
                    discardRecording()
                    return true
                }
                if ctrl {
                    switch keyval {
                    case 0x76, 0x56:  // Ctrl+V -> Paste host clipboard into guest
                        pasteHostClipboardToGuest()
                        return true
                    case 0x73, 0x53:  // Ctrl+S -> Screenshot (Shift -> Save As)
                        if shift { saveScreenshotAs() } else { takeScreenshot() }
                        return true
                    case 0x63, 0x43:  // Ctrl+Shift+C -> Copy screenshot
                        if shift {
                            copyScreenshot()
                            return true
                        }
                    case 0x72, 0x52:  // Ctrl+R -> Record
                        toggleRecording()
                        return true
                    case 0x68, 0x48:  // Ctrl+H -> Home
                        pressHome()
                        return true
                    case 0x6c, 0x4c:  // Ctrl+L -> Lock
                        pressLock()
                        return true
                    case 0xff51:  // Ctrl+Left -> Rotate Left
                        rotate(delta: -1)
                        return true
                    case 0xff53:  // Ctrl+Right -> Rotate Right
                        rotate(delta: 1)
                        return true
                    default:
                        break
                    }
                }
            }

            guard hardwareKeyboard, let session = selectedSession, session.isRunning else { return false }

            if down && isSleeping && keyval == 0x20 {
                pressLock()
                return true
            }

            if let special = Self.macHIDCodeForSpecialKeyval(keyval) {
                if down {
                    heldKeys.press(special)
                    session.sendKey(macKeyCode: Int(special), down: true)
                } else if heldKeys.release(special) {
                    session.sendKey(macKeyCode: Int(special), down: false)
                }
                return true
            }

            if keyval >= 0x20, keyval <= 0x7e, let scalar = UnicodeScalar(keyval) {
                let ch = Character(scalar)
                if let mapped = GuestKeyboard.key(for: ch) {
                    if down {
                        if mapped.shift {
                            heldKeys.press(56)
                            session.sendKey(macKeyCode: 56, down: true)
                        }
                        heldKeys.press(mapped.code)
                        session.sendKey(macKeyCode: Int(mapped.code), down: true)
                    } else {
                        if heldKeys.release(mapped.code) {
                            session.sendKey(macKeyCode: Int(mapped.code), down: false)
                        }
                        if heldKeys.release(56) {
                            session.sendKey(macKeyCode: 56, down: false)
                        }
                    }
                    return true
                }
                if down {
                    session.pasteText(String(ch))
                    return true
                }
            }
            return false
        }

        private static func macHIDCodeForSpecialKeyval(_ keyval: UInt32) -> UInt16? {
            switch keyval {
            case 0xff08: 51  // BackSpace
            case 0xff09, 0xfe20: 48  // Tab
            case 0xff0d, 0xff8d: 36  // Return / KP_Enter
            case 0xff1b: 53  // Escape
            case 0xff51: 123  // Left
            case 0xff53: 124  // Right
            case 0xff54: 125  // Down
            case 0xff52: 126  // Up
            case 0xffff: 117  // Forward Delete
            case 0xff50: 115  // Home
            case 0xff57: 119  // End
            case 0xff55: 116  // Page Up
            case 0xff56: 121  // Page Down
            case 0xffe1, 0xffe2: 56  // Shift
            default: nil
            }
        }

        func pasteHostClipboardToGuest() {
            guard settings.clipboardSyncMode != "off",
                let stage = stageWidget,
                let session = selectedSession,
                session.isRunning
            else { return }
            let box = Unmanaged.passRetained(
                FilePickBox { text in
                    if !text.isEmpty {
                        session.pasteText(text)
                    }
                }
            ).toOpaque()
            ltg_clipboard_read_text(
                stage,
                { cstr, ud in
                    guard let ud else { return }
                    let b = Unmanaged<FilePickBox>.fromOpaque(ud).takeRetainedValue()
                    if let cstr { b.fn(String(cString: cstr)) }
                }, box)
        }

        // MARK: - Live GTK Viewport (gradient.jpeg + per-board bezel PNG + live QEMU screen + touch/pinch/drop)

        func ensureViewportWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = stageWidget {
                ltg_detach_from_parent(existing)
                return existing
            }
            let stage = ltg_make_device_stage()!
            _ = g_object_ref_sink(stage)
            self.stageWidget = stage

            if let iconDir = findAsset(named: "AppIcon") {
                ltg_set_app_icon_theme_dir(iconDir, "dev.lighttouch.LightTouch")
            }
            if let gradPath = findAsset(named: "gradient.jpeg") {
                ltg_stage_set_gradient(stage, gradPath)
            }
            applyBezelForSelectedDevice()

            if !closeHooked {
                closeHooked = true
                let closeRaw = Unmanaged.passRetained(
                    VoidBox { [weak self] in
                        guard let self else { return }
                        if self.isRecording {
                            _ = self.recorder.stop()
                            self.isRecording = false
                        }
                        for (_, sess) in self.sessions where sess.isRunning {
                            sess.stop()
                        }
                    }
                ).toOpaque()
                ltg_connect_root_close(
                    stage,
                    { ud in
                        guard let ud else { return }
                        Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                    }, closeRaw)
            }

            // Touch + Alt-drag multi-touch pinch + Bezel Home button click (phase == 99)
            let touchRaw = Unmanaged.passRetained(
                StageTouchBox { [weak self] phase, altPinch, nx, ny in
                    guard let self else { return }
                    if phase == 99 {
                        self.pressHome()
                        return
                    }
                    guard let session = self.selectedSession else { return }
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

            // Hardware keyboard forwarding + shortcuts
            let keyRaw = Unmanaged.passRetained(
                KeyBox { [weak self] keyval, _, state, down in
                    guard let self else { return false }
                    return self.handleStageKey(keyval: keyval, state: state, down: down)
                }
            ).toOpaque()
            ltg_attach_key(
                stage,
                { kv, kc, st, down, ud in
                    guard let ud else { return 0 }
                    return Unmanaged<KeyBox>.fromOpaque(ud).takeUnretainedValue().fn(kv, kc, st, down != 0) ? 1 : 0
                }, keyRaw)

            // Drag-and-drop .ipa / .ipsw / photos / songs / videos onto the device viewport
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

            let env = ProcessInfo.processInfo.environment
            let autoBoot = env["LTG_AUTO_BOOT"] == "1" || env["LTG_AUTO_SCREENSHOT"] != nil
            if autoBoot, let entry = selectedEntry, isBasePrepared(for: entry) {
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
                16,
                { ud in
                    guard let ud else { return 0 }
                    return Unmanaged<TimerBox>.fromOpaque(ud).takeUnretainedValue().fn() ? 1 : 0
                }, timerRaw)
        }

        private func onFrameTick() {
            frameCounter += 1
            let pumpDeadline = ProcessInfo.processInfo.systemUptime + 0.002
            for _ in 0..<24 {
                _ = RunLoop.main.run(mode: .default, before: Date())
                if ProcessInfo.processInfo.systemUptime >= pumpDeadline { break }
            }
            if let entry = selectedEntry, hasActiveJob(for: entry) {
                updatePrepStatusWidget(pulseNow: frameCounter % 5 == 0)
            }
            if frameCounter == 5,
                let prepID = ProcessInfo.processInfo.environment["LTG_AUTO_PREPARE"],
                !prepID.isEmpty,
                let entry = catalog.entry(id: prepID)
            {
                prepareFirmware(entry)
            }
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
                        if let cap = captureCurrentBGRA(includeBezel: settings.includeBezelInCapture) {
                            recorder.writeFrameBGRA(cap.data, srcWidth: cap.width, srcHeight: cap.height)
                        } else {
                            recorder.writeFrameBGRA(frame.data, srcWidth: frame.width, srcHeight: frame.height)
                        }
                    }
                }
                if isRecording && frameCounter % 15 == 0 {
                    notifyChanged()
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
                        refreshHiddenApps()
                        listGuestFiles()
                        if ProcessInfo.processInfo.environment["LTG_AUTO_INSTALL_FIRST"] == "1",
                            installedApps.isEmpty,
                            let first = storeApps.first(where: { $0.compat?.compatible ?? true })
                        {
                            installStoreApp(first)
                        }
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
            let targetFrame =
                ProcessInfo.processInfo.environment["LTG_SCREENSHOT_FRAMES"].flatMap(Int.init) ?? 90
            if frameCounter == targetFrame - 35,
                ProcessInfo.processInfo.environment["LTG_AUTO_SCREENSHOT"] != nil,
                isSleeping
            {
                pressLock()
            }
            if frameCounter == targetFrame,
                let shotPath = ProcessInfo.processInfo.environment["LTG_AUTO_SCREENSHOT"],
                !shotPath.isEmpty,
                let root = stageWidget
            {
                _ = ltg_save_widget_png(root, shotPath)
            }
        }

        // MARK: - Native GNOME HIG Sidebar & App Row Widgets

        private var sidebarRowBoxes: [VoidBox] = []
        private var footerRowBoxes: [VoidBox] = []
        private var installedRowBoxes: [VoidBox] = []
        private var storeRowBoxes: [VoidBox] = []
        private var searchEntryBoxes: [FilePickBox] = []

        func installCustomCSSIfNeeded() {
            guard !cssLoaded else { return }
            cssLoaded = true
            let css = """
                .ltg-nav-row {
                    border-radius: 8px;
                    padding: 2px 6px;
                    min-height: 36px;
                }
                .ltg-nav-selected {
                    background-color: alpha(currentColor, 0.10);
                    font-weight: 600;
                }
                .ltg-running-dot {
                    border-radius: 99px;
                    background-color: #2ec27e;
                    min-width: 7px;
                    min-height: 7px;
                }
                .ltg-app-row {
                    border-radius: 8px;
                    padding: 6px 8px;
                    min-height: 46px;
                }
                .ltg-app-row:hover {
                    background-color: alpha(currentColor, 0.05);
                }
                .ltg-app-selected, .ltg-app-selected:hover {
                    background-color: alpha(currentColor, 0.11);
                }
                .ltg-app-icon-well {
                    border-radius: 8px;
                    background-color: alpha(currentColor, 0.06);
                    border: 1px solid alpha(currentColor, 0.08);
                }
                .ltg-store-btn {
                    min-width: 60px;
                    min-height: 26px;
                    padding: 2px 10px;
                    font-size: 0.92em;
                }
                .ltg-seg-box {
                    background-color: alpha(currentColor, 0.08);
                    border-radius: 8px;
                    padding: 2px;
                }
                .ltg-seg-active {
                    background-color: @card_bg_color;
                    border-radius: 6px;
                    box-shadow: 0 1px 2px rgba(0, 0, 0, 0.14);
                    font-weight: 600;
                    min-height: 24px;
                    padding: 1px 10px;
                }
                .ltg-seg-inactive {
                    background: transparent;
                    border-radius: 6px;
                    min-height: 24px;
                    padding: 1px 10px;
                    opacity: 0.75;
                }
                .ltg-rail-active {
                    background-color: alpha(currentColor, 0.13);
                    color: inherit;
                    border-radius: 6px;
                }
                """
            ltg_load_css(css)
        }

        func ensureSidebarDevicesWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = sidebarDevicesBox {
                ltg_detach_from_parent(existing)
                rebuildSidebarDevicesBox()
                return existing
            }
            let box = ltg_make_vbox(2, 8, 6)!
            _ = g_object_ref_sink(box)
            sidebarDevicesBox = box
            lastSidebarSignature = ""
            rebuildSidebarDevicesBox()
            return box
        }

        func ensureSidebarFooterWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = sidebarFooterBox {
                ltg_detach_from_parent(existing)
                rebuildSidebarFooterBox()
                return existing
            }
            let box = ltg_make_vbox(2, 8, 8)!
            _ = g_object_ref_sink(box)
            sidebarFooterBox = box
            rebuildSidebarFooterBox()
            return box
        }

        func ensureInstalledAppsWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = installedAppsBox {
                ltg_detach_from_parent(existing)
                lastInstalledSignature = ""
                rebuildInstalledAppsBox()
                return existing
            }
            let box = ltg_make_vbox(2, 0, 2)!
            _ = g_object_ref_sink(box)
            installedAppsBox = box
            lastInstalledSignature = ""
            rebuildInstalledAppsBox()
            return box
        }

        func ensureStoreSearchWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = storeSearchEntry {
                ltg_detach_from_parent(existing)
                return existing
            }
            searchEntryBoxes.removeAll()
            let changedBox = FilePickBox { [weak self] txt in
                guard let self else { return }
                let wasNonEmpty = !self.storeQueryText.isEmpty
                self.storeQueryText = txt
                if wasNonEmpty && txt.isEmpty {
                    self.searchStore(query: "")
                }
            }
            let activateBox = FilePickBox { [weak self] txt in
                self?.searchStore(query: txt)
            }
            searchEntryBoxes.append(contentsOf: [changedBox, activateBox])
            let entry = ltg_make_search_entry(
                "Search",
                storeQueryText,
                { cstr, ud in
                    guard let ud, let cstr else { return }
                    Unmanaged<FilePickBox>.fromOpaque(ud).takeUnretainedValue().fn(String(cString: cstr))
                },
                Unmanaged.passUnretained(changedBox).toOpaque(),
                { cstr, ud in
                    guard let ud, let cstr else { return }
                    Unmanaged<FilePickBox>.fromOpaque(ud).takeUnretainedValue().fn(String(cString: cstr))
                },
                Unmanaged.passUnretained(activateBox).toOpaque()
            )!
            _ = g_object_ref_sink(entry)
            storeSearchEntry = entry
            return entry
        }

        func ensureStoreAppsWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if storeApps.isEmpty && storeStatus != "Searching…" {
                searchStore(query: storeQueryText)
            }
            if let existing = storeAppsBox {
                ltg_detach_from_parent(existing)
                lastStoreSignature = ""
                rebuildStoreAppsBox()
                return existing
            }
            let box = ltg_make_vbox(2, 0, 2)!
            _ = g_object_ref_sink(box)
            storeAppsBox = box
            lastStoreSignature = ""
            rebuildStoreAppsBox()
            return box
        }

        func ensurePrepStatusWidget() -> UnsafeMutablePointer<GtkWidget> {
            installCustomCSSIfNeeded()
            if let existing = prepStatusBox {
                ltg_detach_from_parent(existing)
                updatePrepStatusWidget(pulseNow: false)
                return existing
            }
            let cancelBox = VoidBox { [weak self] in
                guard let self, let entry = self.selectedEntry else { return }
                self.cancelPreparation(entry)
            }
            prepCancelBox = cancelBox
            let box = ltg_make_prep_bar(
                { ud in
                    guard let ud else { return }
                    Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                },
                Unmanaged.passUnretained(cancelBox).toOpaque()
            )!
            _ = g_object_ref_sink(box)
            prepStatusBox = box
            updatePrepStatusWidget(pulseNow: true)
            return box
        }

        private func updatePrepStatusWidget(pulseNow: Bool) {
            guard let box = prepStatusBox, let entry = selectedEntry else { return }
            let st = prepPhaseAndFraction(for: entry)
            ltg_update_prep_bar(box, st.phase, st.fraction, st.indeterminate ? 1 : 0, pulseNow ? 1 : 0)
        }

        func refreshNativeListWidgets() {
            rebuildSidebarDevicesBox()
            rebuildSidebarFooterBox()
            rebuildInstalledAppsBox()
            rebuildStoreAppsBox()
            updatePrepStatusWidget(pulseNow: false)
        }

        private func rebuildSidebarDevicesBox() {
            guard let box = sidebarDevicesBox else { return }
            let entries = libraryModel.entries
            var sig = "\(activeNavTarget)|\(selectedDeviceID)|"
            for e in entries {
                let run = sessions[e.id]?.isRunning == true
                sig += "\(e.id):\(displayName(for: e)):\(run ? "1" : "0");"
            }
            guard sig != lastSidebarSignature else { return }
            lastSidebarSignature = sig

            ltg_clear_box(box)
            sidebarRowBoxes.removeAll()
            for entry in entries {
                let isSelected = (activeNavTarget == "device" && entry.id == selectedDeviceID)
                let isDevRunning = (sessions[entry.id]?.isRunning == true)
                let iconPath = findAsset(named: "DeviceIcons/\(entry.board).png") ?? ""
                let sym = entry.board.hasPrefix("k48") ? "computer-symbolic" : "phone-symbolic"
                let title = displayName(for: entry)
                let tip = "\(title) — iOS \(entry.version)"
                let cbBox = VoidBox { [weak self] in
                    guard let self else { return }
                    self.activeNavTarget = "device"
                    self.lastSidebarSignature = ""
                    self.selectDevice(entry.id, autoBoot: false)
                    self.onSelectNavTarget?("device")
                    self.refreshNativeListWidgets()
                }
                sidebarRowBoxes.append(cbBox)
                let row = ltg_make_sidebar_row(
                    iconPath,
                    sym,
                    title,
                    tip,
                    isSelected ? 1 : 0,
                    isDevRunning ? 1 : 0,
                    { ud in
                        guard let ud else { return }
                        Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                    },
                    Unmanaged.passUnretained(cbBox).toOpaque()
                )!
                ltg_box_append(box, row)
            }
        }

        private func rebuildSidebarFooterBox() {
            guard let box = sidebarFooterBox else { return }
            guard activeNavTarget != lastFooterSignature else { return }
            lastFooterSignature = activeNavTarget
            ltg_clear_box(box)
            footerRowBoxes.removeAll()

            let addBox = VoidBox { [weak self] in
                guard let self else { return }
                self.activeNavTarget = "addDevice"
                self.lastSidebarSignature = ""
                self.onSelectNavTarget?("addDevice")
                self.refreshNativeListWidgets()
            }
            let setBox = VoidBox { [weak self] in
                guard let self else { return }
                let next = (self.activeNavTarget == "settings") ? "device" : "settings"
                self.activeNavTarget = next
                self.lastSidebarSignature = ""
                self.onSelectNavTarget?(next)
                self.refreshNativeListWidgets()
            }
            footerRowBoxes.append(contentsOf: [addBox, setBox])

            let addRow = ltg_make_sidebar_row(
                "",
                "list-add-symbolic",
                "Add Device…",
                "Add a new emulated iOS device",
                activeNavTarget == "addDevice" ? 1 : 0,
                0,
                { ud in
                    guard let ud else { return }
                    Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                },
                Unmanaged.passUnretained(addBox).toOpaque()
            )!
            let setRow = ltg_make_sidebar_row(
                "",
                "emblem-system-symbolic",
                "Settings",
                "Preferences, Storage & About",
                activeNavTarget == "settings" ? 1 : 0,
                0,
                { ud in
                    guard let ud else { return }
                    Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                },
                Unmanaged.passUnretained(setBox).toOpaque()
            )!
            ltg_box_append(box, addRow)
            ltg_box_append(box, setRow)
        }

        private func rebuildInstalledAppsBox() {
            guard let box = installedAppsBox else { return }
            if !selectedInstalledBundleID.isEmpty,
                !installedApps.contains(where: { $0.bundleID == selectedInstalledBundleID })
            {
                selectedInstalledBundleID = ""
            }
            var sig = "\(selectedDeviceID)|\(selectedInstalledBundleID)|\(installedApps.count)|\(storeApps.count)|"
            for app in installedApps {
                sig += "\(app.bundleID):\(app.subtitle):\(app.iconPath ?? "");"
            }
            guard sig != lastInstalledSignature else { return }
            lastInstalledSignature = sig

            ltg_clear_box(box)
            installedRowBoxes.removeAll()
            for app in installedApps {
                let isSel = (app.bundleID == selectedInstalledBundleID)
                var resolvedSub = app.subtitle
                if app.sizeBytes <= 0,
                    let catSize = storeApps.first(where: {
                        ($0.bundleID != nil && $0.bundleID == app.bundleID)
                            || $0.name.caseInsensitiveCompare(app.name) == .orderedSame
                    })?.size, catSize > 0
                {
                    resolvedSub = GuestAppTools.formatAppSubtitle(version: app.version, sizeBytes: catSize)
                }
                let sub = resolvedSub.isEmpty ? (app.version.isEmpty ? app.bundleID : app.version) : resolvedSub
                let selBox = VoidBox { [weak self] in
                    guard let self else { return }
                    self.selectedInstalledBundleID = app.bundleID
                    self.lastInstalledSignature = ""
                    self.rebuildInstalledAppsBox()
                    self.onChange?()
                }
                let actBox = VoidBox { [weak self] in
                    self?.launchGuestApp(app.bundleID)
                }
                installedRowBoxes.append(contentsOf: [selBox, actBox])
                let row = ltg_make_app_row(
                    app.iconPath ?? "",
                    app.name,
                    sub,
                    isSel ? 1 : 0,
                    0,
                    "",
                    0,
                    { ud in
                        guard let ud else { return }
                        Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                    },
                    Unmanaged.passUnretained(selBox).toOpaque(),
                    { ud in
                        guard let ud else { return }
                        Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                    },
                    Unmanaged.passUnretained(actBox).toOpaque(),
                    nil,
                    nil
                )!
                ltg_box_append(box, row)
            }
        }

        private func rebuildStoreAppsBox() {
            guard let box = storeAppsBox else { return }
            let storeIconCacheDir =
                stateRootURL
                .appendingPathComponent("AppIcons", isDirectory: true)
                .appendingPathComponent("Store", isDirectory: true)
            let filtered = storeApps.filter { !storeCompatibleOnly || ($0.compat?.compatible ?? true) }
            var cachedCount = 0
            for app in filtered
            where GuestAppTools.existingCachedStoreIconPath(ipaID: app.ipaID, cacheDir: storeIconCacheDir) != nil {
                cachedCount += 1
            }
            let sig =
                "\(selectedDeviceID)|\(storeCompatibleOnly)|\(installedApps.count)|\(filtered.count)|\(cachedCount)|\(filtered.first?.name ?? "")"
            guard sig != lastStoreSignature else { return }
            lastStoreSignature = sig

            ltg_clear_box(box)
            storeRowBoxes.removeAll()
            for app in filtered {
                let existing = isAppInstalled(bundleID: app.bundleID, name: app.name)
                let isCompat = app.compat?.compatible ?? true
                let reason = app.compat?.reasons.first ?? ""
                let sub = GuestAppTools.formatAppSubtitle(
                    version: app.version,
                    sizeBytes: app.size,
                    incompatibility: isCompat ? nil : (reason.isEmpty ? "Incompatible" : reason)
                )
                let iconPath =
                    GuestAppTools.existingCachedStoreIconPath(ipaID: app.ipaID, cacheDir: storeIconCacheDir) ?? ""
                let btnLabel = (existing != nil) ? "Open" : "Install"
                let btnEnabled = (existing != nil) || isCompat
                let actionBox = VoidBox { [weak self] in
                    guard let self else { return }
                    if let existing {
                        self.launchGuestApp(existing.bundleID)
                    } else {
                        self.installStoreApp(app)
                    }
                }
                storeRowBoxes.append(actionBox)
                let row = ltg_make_app_row(
                    iconPath,
                    app.name,
                    sub.isEmpty ? (app.developer ?? "") : sub,
                    0,
                    isCompat ? 0 : 1,
                    btnLabel,
                    btnEnabled ? 1 : 0,
                    nil,
                    nil,
                    nil,
                    nil,
                    { ud in
                        guard let ud else { return }
                        Unmanaged<VoidBox>.fromOpaque(ud).takeUnretainedValue().fn()
                    },
                    Unmanaged.passUnretained(actionBox).toOpaque()
                )!
                ltg_box_append(box, row)
            }
        }
    }
#endif
