#if os(Linux)
    import CAdwaita
    import CGtkShim
    import FirmwareSchema
    import Foundation
    import Glibc
    import HostRuntime
    import LegacyStore
    import LightTouchCore
    import LightTouchPresentation
    import Observation

    // MARK: - Shared-Memory Framebuffer Layout (out-of-process QEMU worker <-> GTK 4 UI)

    private let shmHeaderBytes = 64
    private let shmMaxPixelsBytes = 1024 * 1024 * 4
    private let shmTotalBytes = shmHeaderBytes + shmMaxPixelsBytes

    // MARK: - QEMU Embedded Library Bridge (exact qemu-ios ABI 2.6, runs ONLY in worker process)

    private nonisolated struct QemuDeviceInfoC {
        var machine: UnsafePointer<CChar>?
        var board: UnsafePointer<CChar>?
        var width: Int32
        var height: Int32
        var scale: Int32
        var orientation: Int32
        var hasCellular: Int32
        var hasUSBHost: Int32
        var hasCompass: Int32
        var hasUSBCharger: Int32
        var hasPanel: Int32
    }

    private typealias QemuMainFn = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    private typealias DeviceInfoAtFn = @convention(c) (Int32) -> UnsafeRawPointer?
    private typealias UIAttachFn =
        @convention(c) (
            (@convention(c) (UnsafeMutableRawPointer?) -> Void)?,
            UnsafeMutableRawPointer?
        ) -> Void
    private typealias UIFrameFn =
        @convention(c) (
            UnsafeMutablePointer<UnsafeRawPointer?>,
            UnsafeMutablePointer<Int32>,
            UnsafeMutablePointer<Int32>,
            UnsafeMutablePointer<UInt64>
        ) -> Bool
    private typealias UITouchFn = @convention(c) (Int32, Int32, Double, Double) -> Void
    private typealias UIButtonFn = @convention(c) (Int32, Bool) -> Void

    private nonisolated final class QemuLibrary: @unchecked Sendable {
        let handle: UnsafeMutableRawPointer
        let main: QemuMainFn
        let deviceInfoAt: DeviceInfoAtFn
        let uiAttach: UIAttachFn
        let uiFrame: UIFrameFn
        let uiTouch: UITouchFn
        let uiButton: UIButtonFn

        init(path: String) throws {
            guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                let err = dlerror().map { String(cString: $0) } ?? "unknown error"
                throw NSError(
                    domain: "LightTouchGTK", code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "dlopen(\(path)) failed: \(err)"
                    ])
            }
            self.handle = h
            func load<T>(_ name: String, as type: T.Type) throws -> T {
                guard let ptr = dlsym(h, name) else {
                    throw NSError(
                        domain: "LightTouchGTK", code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Missing symbol \(name)"
                        ])
                }
                return unsafeBitCast(ptr, to: type)
            }
            self.main = try load("qemu_ios_main", as: QemuMainFn.self)
            self.deviceInfoAt = try load("qemu_ios_device_info_at", as: DeviceInfoAtFn.self)
            self.uiAttach = try load("qemu_ios_ui_attach", as: UIAttachFn.self)
            self.uiFrame = try load("qemu_ios_ui_frame", as: UIFrameFn.self)
            self.uiTouch = try load("qemu_ios_ui_touch", as: UITouchFn.self)
            self.uiButton = try load("qemu_ios_ui_button", as: UIButtonFn.self)
        }

        func hardwareInfo(for board: Board) -> DeviceInfo? {
            var i: Int32 = 0
            while let raw = deviceInfoAt(i) {
                let info = raw.assumingMemoryBound(to: QemuDeviceInfoC.self).pointee
                let b = info.board.map { String(cString: $0) } ?? ""
                if b == board.rawValue {
                    return DeviceInfo(
                        machine: info.machine.map { String(cString: $0) } ?? "",
                        board: b,
                        screenWidth: Int(info.width),
                        screenHeight: Int(info.height),
                        screenScale: Int(info.scale),
                        defaultOrientation: Int(info.orientation),
                        hasCellular: info.hasCellular != 0,
                        hasUSBHost: info.hasUSBHost != 0,
                        hasCompass: info.hasCompass != 0,
                        panelMin: 0, panelMaxWidth: 0, panelMaxHeight: 0, panelWidthStep: 0, panelMaxPixels: 0
                    )
                }
                i += 1
            }
            return nil
        }
    }

    private nonisolated final class WorkerContext: @unchecked Sendable {
        let lib: QemuLibrary
        let shmBase: UnsafeMutableRawPointer
        var lastSeq: UInt64 = 0
        init(lib: QemuLibrary, shmBase: UnsafeMutableRawPointer) {
            self.lib = lib
            self.shmBase = shmBase
        }
    }

    private nonisolated(unsafe) let workerFrameReady: @convention(c) (UnsafeMutableRawPointer?) -> Void = { raw in
        guard let raw else { return }
        let ctx = Unmanaged<WorkerContext>.fromOpaque(raw).takeUnretainedValue()
        var pixels: UnsafeRawPointer? = nil
        var w: Int32 = 0
        var h: Int32 = 0
        var seq: UInt64 = 0
        guard ctx.lib.uiFrame(&pixels, &w, &h, &seq), let ptr = pixels, w > 0, h > 0, seq != ctx.lastSeq else {
            return
        }
        let byteCount = Int(w) * Int(h) * 4
        guard byteCount <= shmMaxPixelsBytes else { return }
        ctx.lastSeq = seq
        memcpy(ctx.shmBase.advanced(by: shmHeaderBytes), ptr, byteCount)
        ctx.shmBase.storeBytes(of: w, toByteOffset: 8, as: Int32.self)
        ctx.shmBase.storeBytes(of: h, toByteOffset: 12, as: Int32.self)
        ctx.shmBase.storeBytes(of: seq, toByteOffset: 0, as: UInt64.self)
    }

    private nonisolated func runQemuWorker(
        shmPath: String,
        boardRaw: String,
        basePath: String,
        overlayPath: String
    ) -> Never {
        let fd = open(shmPath, O_RDWR)
        guard fd >= 0 else {
            print("LightTouchGTK worker: failed to open \(shmPath)")
            exit(2)
        }
        guard let shmBase = mmap(nil, shmTotalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
            shmBase != MAP_FAILED
        else {
            print("LightTouchGTK worker: mmap failed")
            exit(3)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let soPath = "\(home)/build-linux-so/libqemu-arm.so"
        let board = Board(rawValue: boardRaw) ?? .n72
        do {
            let lib = try QemuLibrary(path: soPath)
            let fm = FileManager.default
            let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
            let overlayDir = URL(fileURLWithPath: overlayPath, isDirectory: true)
            try fm.createDirectory(at: overlayDir, withIntermediateDirectories: true)
            let resolvedBootrom =
                (try? fm.contentsOfDirectory(atPath: baseURL.path))?
                .first(where: { $0.hasPrefix("bootrom") && !$0.hasPrefix("._") })
                .map { baseURL.appendingPathComponent($0).path } ?? ""
            let writableNOR = overlayDir.appendingPathComponent("nor.bin")
            let serialLog = fm.temporaryDirectory.appendingPathComponent("LightTouchGTK-serial-\(getpid()).log")
            let boot = try PreparedDeviceBoot.prepare(
                board: board,
                base: baseURL,
                overlay: overlayDir,
                writableNOR: writableNOR,
                storageKey: nil,
                bootrom: resolvedBootrom
            )
            var config = try boot.configuration(
                hardware: lib.hardwareInfo(for: board),
                bootArgs: "amfi_allow_any_signature=1 cs_enforcement_disable=1 serial=3",
                usbAddress: nil,
                wifi: true,
                guestPackage: nil,
                serial: "file:\(serialLog.path)",
                audio: ["-audio", "driver=none"],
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
            for (k, v) in config.environment { setenv(k, v, 1) }

            let ctx = WorkerContext(lib: lib, shmBase: shmBase)
            let rawCtx = Unmanaged.passRetained(ctx).toOpaque()
            lib.uiAttach(workerFrameReady, rawCtx)

            DispatchQueue.global(qos: .userInteractive).async {
                while let line = readLine() {
                    let parts = line.split(separator: " ")
                    if parts.first == "T", parts.count == 4,
                        let phase = Int32(parts[1]),
                        let nx = Double(parts[2]),
                        let ny = Double(parts[3])
                    {
                        lib.uiTouch(0, phase, nx, ny)
                    } else if parts.first == "B", parts.count == 3,
                        let code = Int32(parts[1]),
                        let down = Int32(parts[2])
                    {
                        lib.uiButton(code, down != 0)
                    }
                }
            }

            var cStrings: [UnsafeMutablePointer<CChar>?] = []
            cStrings.reserveCapacity(config.argv.count + 1)
            for arg in config.argv { cStrings.append(strdup(arg)) }
            cStrings.append(nil)
            let rc = cStrings.withUnsafeMutableBufferPointer { buf in
                lib.main(Int32(config.argv.count), buf.baseAddress!)
            }
            for p in cStrings { if let p { free(p) } }
            exit(rc)
        } catch {
            print("LightTouchGTK worker boot error: \(error)")
            exit(4)
        }
    }

    // MARK: - Live Boot Presentation State (paired with shared Presentation models)

    @MainActor @Observable
    final class GTKSessionStatus {
        var statusText: String = "Ready — powered by LightTouchPresentation + LightTouchCore"
        var isBooting: Bool = false
        var activeEntryID: String? = nil
        var frameCount: UInt64 = 0
    }

    // MARK: - GMainContext <-> LightTouchCore.ObservationLoop Adapter

    private final class GTKObservationBox: @unchecked Sendable {
        let apply: @MainActor () -> Void
        nonisolated init(_ apply: @escaping @MainActor () -> Void) { self.apply = apply }
    }

    private nonisolated(unsafe) let gtkIdleThunk: @convention(c) (UnsafeMutableRawPointer?) -> Void = { raw in
        guard let raw else { return }
        let box = Unmanaged<GTKObservationBox>.fromOpaque(raw).takeRetainedValue()
        MainActor.assumeIsolated { box.apply() }
    }

    private nonisolated func gtkSchedule(_ work: @escaping @MainActor () -> Void) {
        let raw = Unmanaged.passRetained(GTKObservationBox(work)).toOpaque()
        ltg_schedule_idle(gtkIdleThunk, raw)
    }

    // MARK: - Native GTK 4 / libadwaita App Wired to Shared LightTouchPresentation

    private final class LightTouchGTKApp: @unchecked Sendable {
        static let shared = LightTouchGTKApp()

        var catalog: FirmwareCatalog?
        var firmwareJobs: FirmwareJobs?
        var libraryModel: DeviceLibraryModel?
        var creationModel: DeviceCreationModel?
        var storeModel: LegacyStoreModel?
        var storageUsage: StorageUsage?
        let sessionStatus = GTKSessionStatus()

        var windowWidget: UnsafeMutablePointer<GtkWidget>?
        var screenshotPath: String?
        var headerBar: OpaquePointer?
        var statusLabel: UnsafeMutablePointer<GtkWidget>?
        var picture: UnsafeMutablePointer<GtkWidget>?
        var sidebarListBox: UnsafeMutablePointer<GtkWidget>?
        var storeEntry: UnsafeMutablePointer<GtkWidget>?
        var storeResultsLabel: UnsafeMutablePointer<GtkWidget>?
        var storageSummaryLabel: UnsafeMutablePointer<GtkWidget>?
        var observation: ObservationLoop?

        var workerProcess: Process?
        var workerStdin: FileHandle?
        var shmPath: String?
        var shmBase: UnsafeRawPointer?
        var lastSeq: UInt64 = 0
        var frameWidth: Int32 = 320
        var frameHeight: Int32 = 480

        @MainActor
        func setupSharedModels() {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let stateRoot = URL(fileURLWithPath: "\(home)/LightTouchCross/State/gtk-library", isDirectory: true)
            try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            let catalogURL = URL(fileURLWithPath: "\(home)/LightTouchCross/State/firmware-catalog.json")
            guard let loadedCatalog = try? FirmwareCatalog.load(from: catalogURL) else {
                sessionStatus.statusText = "Warning: firmware-catalog.json not found at \(catalogURL.path)"
                return
            }
            self.catalog = loadedCatalog
            let library = DeviceLibrary(state: stateRoot)
            let host = DeviceSessionHost(library: library, catalog: loadedCatalog)
            let preparerURL: URL? = {
                if let p = FirmwareJobs.preparer { return p }
                let dev = URL(fileURLWithPath: "\(home)/LightTouchCross/Packages/FirmwareKit/.build/debug/firmwarekit")
                return FileManager.default.isExecutableFile(atPath: dev.path) ? dev : nil
            }()
            let jobs = FirmwareJobs(
                catalog: loadedCatalog,
                preparer: preparerURL,
                library: library,
                presentError: { [weak self] msg in
                    self?.sessionStatus.statusText = "Job error: \(msg)"
                }
            )
            self.firmwareJobs = jobs
            let model = DeviceLibraryModel(
                host: host,
                jobs: jobs,
                defaults: .standard,
                schedule: gtkSchedule
            )
            let creator = DeviceCreationModel(
                catalog: loadedCatalog,
                added: Set(model.entries.map(\.id)),
                downloaded: [],
                showsExperimental: false
            )
            self.creationModel = creator

            var seedIDs: [String] = []
            if let n72 = loadedCatalog.entries.first(where: { $0.board == "n72ap" && $0.build == "7E18" }),
                !model.entries.contains(where: { $0.id == n72.id })
            {
                seedIDs.append(n72.id)
            }
            if model.entries.count < 3 {
                for group in creator.shownGroups.prefix(6) {
                    if let first = group.entries.first,
                        !seedIDs.contains(first.id),
                        !model.entries.contains(where: { $0.id == first.id })
                    {
                        seedIDs.append(first.id)
                    }
                }
            }
            if !seedIDs.isEmpty {
                model.add(seedIDs)
            }
            if let n72 = model.entries.first(where: { $0.board == "n72ap" && $0.build == "7E18" }) {
                model.selectedEntryIDs = [n72.id]
            } else if model.primarySelection == nil, let first = model.entries.first {
                model.selectedEntryIDs = [first.id]
            }
            self.libraryModel = model

            // Shared LegacyStoreModel (targets selected device)
            self.storeModel = LegacyStoreModel(
                productType: "iPod2,1",
                iosVersion: "3.1.3",
                marketingName: "iPod touch (2nd generation)",
                isIPad: false
            )

            // Shared StorageUsage model
            let storage = StorageUsage(
                catalog: loadedCatalog,
                jobs: jobs,
                delete: { _ in },
                canDelete: { _ in true },
                onError: { [weak self] err in
                    self?.sessionStatus.statusText = "Storage error: \(err.localizedDescription)"
                }
            )
            self.storageUsage = storage
            storage.reload()

            self.sessionStatus.statusText =
                "Loaded \(loadedCatalog.entries.count) catalog firmwares · \(model.entries.count) library devices"
        }

        @MainActor
        func resolvePreparedBase(for entry: FirmwareCatalog.Entry) -> (board: Board, base: String, overlay: String)? {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let fm = FileManager.default
            if let instance = libraryModel?.host.instance(for: entry),
                let board = Board(rawValue: entry.board)
            {
                return (board, instance.paths.base.path, instance.paths.overlay.path)
            }
            if entry.board == "n72ap", fm.fileExists(atPath: "\(home)/n72ap-7E18/iBoot.bin") {
                return (.n72, "\(home)/n72ap-7E18", "\(home)/LightTouchCross/State/n72ap-gtk/overlay")
            }
            if entry.board == "k48ap", fm.fileExists(atPath: "/mnt/c/Users/shg/Developer/k48ap-7B500/iBoot.bin") {
                return (
                    .k48, "/mnt/c/Users/shg/Developer/k48ap-7B500", "\(home)/LightTouchCross/State/k48ap-gtk/overlay"
                )
            }
            // Fallback to local prepared n72ap base so Boot always works in dev environments
            if fm.fileExists(atPath: "\(home)/n72ap-7E18/iBoot.bin") {
                return (.n72, "\(home)/n72ap-7E18", "\(home)/LightTouchCross/State/n72ap-gtk/overlay")
            }
            return nil
        }

        @MainActor
        func renderGradientFrame(seedText: String) -> [UInt8] {
            let w = 320
            let h = 480
            var buf = [UInt8](repeating: 255, count: w * h * 4)
            let seed = UInt8(truncatingIfNeeded: seedText.utf8.reduce(0, &+))
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let gx = UInt8((x * 255) / w)
                    let gy = UInt8((y * 255) / h)
                    buf[i + 0] = gy &+ seed
                    buf[i + 1] = gx / 2 &+ 40
                    buf[i + 2] = (255 - gy) / 2
                    buf[i + 3] = 255
                }
            }
            return buf
        }

        @MainActor
        func stopWorker() {
            workerProcess?.terminate()
            workerProcess = nil
            workerStdin = nil
            if let path = shmPath {
                unlink(path)
                shmPath = nil
            }
            shmBase = nil
            lastSeq = 0
            if sessionStatus.isBooting {
                sessionStatus.isBooting = false
                sessionStatus.activeEntryID = nil
                sessionStatus.frameCount = 0
                sessionStatus.statusText = "Device stopped"
            }
        }

        @MainActor
        func restartWorker() {
            stopWorker()
            bootLiveQemu()
        }

        @MainActor
        func bootLiveQemu() {
            guard !sessionStatus.isBooting else { return }
            guard let selected = libraryModel?.primarySelection ?? libraryModel?.entries.first,
                let resolved = resolvePreparedBase(for: selected)
            else {
                sessionStatus.statusText = "No prepared firmware base found for selected device"
                return
            }

            let path = "/tmp/ltg-fb-\(getpid())-\(Int(Date().timeIntervalSince1970)).shm"
            let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0, ftruncate(fd, off_t(shmTotalBytes)) == 0 else {
                sessionStatus.statusText = "Failed to create shared framebuffer"
                return
            }
            guard let mapped = mmap(nil, shmTotalBytes, PROT_READ, MAP_SHARED, fd, 0),
                mapped != MAP_FAILED
            else {
                close(fd)
                sessionStatus.statusText = "Failed to mmap shared framebuffer"
                return
            }
            close(fd)
            self.shmPath = path
            self.shmBase = UnsafeRawPointer(mapped)

            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            proc.arguments = [
                "--qemu-worker", path,
                resolved.board.rawValue,
                resolved.base,
                resolved.overlay
            ]
            var env = ProcessInfo.processInfo.environment
            let angleDir = "\(home)/LightTouchCross/angle-linux-built"
            if FileManager.default.fileExists(atPath: "\(angleDir)/libGLESv2.so") {
                let existing = env["LD_LIBRARY_PATH"] ?? ""
                env["LD_LIBRARY_PATH"] = existing.isEmpty ? angleDir : "\(angleDir):\(existing)"
                env["IT_GLES_ANGLE_BACKEND"] = "swiftshader"
                let icd = "\(angleDir)/vk_swiftshader_icd.json"
                if FileManager.default.fileExists(atPath: icd) {
                    env["VK_ICD_FILENAMES"] = icd
                    env["VK_DRIVER_FILES"] = icd
                }
            }
            proc.environment = env
            let pipe = Pipe()
            proc.standardInput = pipe
            do {
                try proc.run()
                self.workerProcess = proc
                self.workerStdin = pipe.fileHandleForWriting
                self.sessionStatus.isBooting = true
                self.sessionStatus.activeEntryID = selected.id
                self.sessionStatus.statusText =
                    "Booting \(resolved.board.shortName) (\(selected.version)) in out-of-process QEMU worker…"

                _ = ltg_add_timer_ms(
                    16,
                    { _ in
                        MainActor.assumeIsolated {
                            LightTouchGTKApp.shared.pollFrame()
                            return LightTouchGTKApp.shared.workerProcess != nil ? 1 : 0
                        }
                    }, nil)
            } catch {
                sessionStatus.statusText = "Worker launch error: \(error.localizedDescription)"
            }
        }

        @MainActor
        func pollFrame() {
            guard let base = shmBase, let pic = picture else { return }
            let seq = base.load(fromByteOffset: 0, as: UInt64.self)
            guard seq != 0, seq != lastSeq else { return }
            let w = base.load(fromByteOffset: 8, as: Int32.self)
            let h = base.load(fromByteOffset: 12, as: Int32.self)
            guard w > 0, h > 0, Int(w) * Int(h) * 4 <= shmMaxPixelsBytes else { return }
            lastSeq = seq
            frameWidth = w
            frameHeight = h
            let pixels = base.advanced(by: shmHeaderBytes).assumingMemoryBound(to: UInt8.self)
            ltg_picture_set_bgra(pic, pixels, w, h)
            if sessionStatus.frameCount == 0 {
                sessionStatus.statusText =
                    "Running live — \(w)x\(h) BGRA · Shared LightTouchPresentation"
            }
            sessionStatus.frameCount += 1
        }

        @MainActor
        func sendWorkerCommand(_ cmd: String) {
            guard let fh = workerStdin, let data = (cmd + "\n").data(using: .utf8) else { return }
            try? fh.write(contentsOf: data)
        }

        @MainActor
        func handleTouch(phase: Int32, x: Double, y: Double, w: Double, h: Double) {
            guard workerProcess != nil, w > 0, h > 0 else { return }
            let aspect = Double(frameWidth) / Double(frameHeight)
            let widgetAspect = w / h
            let drawW: Double
            let drawH: Double
            if widgetAspect > aspect {
                drawH = h
                drawW = h * aspect
            } else {
                drawW = w
                drawH = w / aspect
            }
            let ox = (w - drawW) * 0.5
            let oy = (h - drawH) * 0.5
            let nx = max(0.0, min(1.0, (x - ox) / drawW))
            let ny = max(0.0, min(1.0, (y - oy) / drawH))
            sendWorkerCommand("T \(phase) \(nx) \(ny)")
        }

        @MainActor
        func tapButton(_ code: Int32, name: String) {
            guard workerProcess != nil else {
                sessionStatus.statusText = "\(name) clicked (boot a device first)"
                return
            }
            sendWorkerCommand("B \(code) 1")
            _ = ltg_add_timer_ms(
                120,
                { raw in
                    let c = Int32(Int(bitPattern: raw))
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.sendWorkerCommand("B \(c) 0") }
                    return 0
                }, UnsafeMutableRawPointer(bitPattern: Int(code)))
        }

        @MainActor
        func rebuildSidebarRows() {
            guard let boxWidget = sidebarListBox, let libModel = libraryModel else { return }
            let box = UnsafeMutableRawPointer(boxWidget).assumingMemoryBound(to: GtkBox.self)
            while let child = gtk_widget_get_first_child(boxWidget) {
                gtk_box_remove(box, child)
            }
            for (idx, entry) in libModel.entries.enumerated() {
                let lbl = libModel.label(for: entry)
                let btn = gtk_button_new_with_label("\(lbl.title) · \(lbl.subtitle)")!
                ltg_connect_clicked(
                    btn,
                    { raw in
                        let i = Int(bitPattern: raw)
                        MainActor.assumeIsolated {
                            guard let m = LightTouchGTKApp.shared.libraryModel, i < m.entries.count else { return }
                            let picked = m.entries[i]
                            m.selectedEntryIDs = [picked.id]
                            if !LightTouchGTKApp.shared.sessionStatus.isBooting {
                                LightTouchGTKApp.shared.sessionStatus.statusText =
                                    "Selected \(m.displayName(for: picked)) (\(picked.board))"
                            }
                        }
                    }, UnsafeMutableRawPointer(bitPattern: idx))
                gtk_box_append(box, btn)
            }
        }

        @MainActor
        func activate(app: UnsafeMutablePointer<GtkApplication>?) {
            setupSharedModels()

            let winWidget = adw_application_window_new(app)!
            self.windowWidget = winWidget
            let win = UnsafeMutableRawPointer(winWidget).assumingMemoryBound(to: AdwApplicationWindow.self)
            gtk_window_set_default_size(
                UnsafeMutableRawPointer(winWidget).assumingMemoryBound(to: GtkWindow.self),
                920,
                680
            )

            let toolbarView = adw_toolbar_view_new()!
            let headerWidget = adw_header_bar_new()!
            let header = OpaquePointer(headerWidget)
            self.headerBar = header

            let bootBtn = gtk_button_new_with_label("Boot")!
            ltg_add_css_class(bootBtn, "suggested-action")
            ltg_connect_clicked(
                bootBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.bootLiveQemu() }
                }, nil)
            adw_header_bar_pack_start(header, bootBtn)

            let stopBtn = gtk_button_new_with_label("Stop")!
            ltg_connect_clicked(
                stopBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.stopWorker() }
                }, nil)
            adw_header_bar_pack_start(header, stopBtn)

            let restartBtn = gtk_button_new_with_label("Restart")!
            ltg_connect_clicked(
                restartBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.restartWorker() }
                }, nil)
            adw_header_bar_pack_start(header, restartBtn)

            let homeBtn = gtk_button_new_with_label("Home")!
            ltg_connect_clicked(
                homeBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.tapButton(0, name: "Home") }
                }, nil)
            adw_header_bar_pack_end(header, homeBtn)

            let powerBtn = gtk_button_new_with_label("Sleep/Wake")!
            ltg_connect_clicked(
                powerBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.tapButton(1, name: "Sleep/Wake") }
                }, nil)
            adw_header_bar_pack_end(header, powerBtn)

            adw_toolbar_view_add_top_bar(OpaquePointer(toolbarView), headerWidget)

            // Root GtkNotebook with 4 tabs wired to shared LightTouchPresentation models
            let notebookWidget = gtk_notebook_new()!
            let notebook = OpaquePointer(notebookWidget)

            // --- Tab 1: Device (DeviceLibraryModel + live QEMU viewport) ---
            let hbox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12)!
            gtk_widget_set_margin_top(hbox, 12)
            gtk_widget_set_margin_bottom(hbox, 12)
            gtk_widget_set_margin_start(hbox, 12)
            gtk_widget_set_margin_end(hbox, 12)

            let sidebar = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            gtk_widget_set_size_request(sidebar, 260, -1)
            let sidebarBox = UnsafeMutableRawPointer(sidebar).assumingMemoryBound(to: GtkBox.self)

            let sidebarTitle = gtk_label_new("Library (DeviceLibraryModel)")!
            ltg_add_css_class(sidebarTitle, "heading")
            gtk_box_append(sidebarBox, sidebarTitle)

            let listBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            self.sidebarListBox = listBox
            gtk_box_append(sidebarBox, listBox)
            rebuildSidebarRows()

            let removeBtn = gtk_button_new_with_label("Remove Selected")!
            ltg_connect_clicked(
                removeBtn,
                { _ in
                    MainActor.assumeIsolated {
                        guard let m = LightTouchGTKApp.shared.libraryModel, let sel = m.primarySelection else { return }
                        m.removeFromList(sel)
                        LightTouchGTKApp.shared.rebuildSidebarRows()
                    }
                }, nil)
            gtk_box_append(sidebarBox, removeBtn)

            let content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10)!
            gtk_widget_set_hexpand(content, 1)
            gtk_widget_set_vexpand(content, 1)
            let contentBox = UnsafeMutableRawPointer(content).assumingMemoryBound(to: GtkBox.self)

            let initialPixels = renderGradientFrame(seedText: libraryModel?.primarySelection?.id ?? "n72ap")
            let pic = initialPixels.withUnsafeBufferPointer { buf in
                ltg_make_picture_from_bgra(buf.baseAddress, 320, 480)!
            }
            gtk_widget_set_hexpand(pic, 1)
            gtk_widget_set_vexpand(pic, 1)
            ltg_attach_touch(
                pic,
                { phase, x, y, w, h, _ in
                    MainActor.assumeIsolated {
                        LightTouchGTKApp.shared.handleTouch(phase: phase, x: x, y: y, w: w, h: h)
                    }
                }, nil)
            self.picture = pic
            gtk_box_append(contentBox, pic)

            let status = gtk_label_new("")!
            ltg_add_css_class(status, "caption")
            self.statusLabel = status
            gtk_box_append(contentBox, status)

            let hboxPtr = UnsafeMutableRawPointer(hbox).assumingMemoryBound(to: GtkBox.self)
            gtk_box_append(hboxPtr, sidebar)
            gtk_box_append(hboxPtr, content)
            _ = gtk_notebook_append_page(notebook, hbox, gtk_label_new("Device"))

            // --- Tab 2: Add Device (DeviceCreationModel) ---
            let addBoxWidget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_margin_top(addBoxWidget, 12)
            gtk_widget_set_margin_start(addBoxWidget, 12)
            gtk_widget_set_margin_end(addBoxWidget, 12)
            let addBox = UnsafeMutableRawPointer(addBoxWidget).assumingMemoryBound(to: GtkBox.self)
            let addHeading = gtk_label_new("Catalog Firmwares (DeviceCreationModel)")!
            ltg_add_css_class(addHeading, "heading")
            gtk_box_append(addBox, addHeading)
            let prepStatusText =
                if let prep = firmwareJobs?.preparer {
                    "Preparer (firmwarekit): ready (\(prep.lastPathComponent))"
                } else {
                    "Preparer (firmwarekit): not found (set LTM_FIRMWAREKIT or place firmwarekit beside LightTouchGTK)"
                }
            let prepLabel = gtk_label_new(prepStatusText)!
            gtk_box_append(addBox, prepLabel)
            if let creator = creationModel {
                let flatEntries = creator.shownGroups.flatMap(\.entries)
                for (idx, entry) in flatEntries.prefix(12).enumerated() {
                    let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
                    let rowBox = UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self)
                    let btn = gtk_button_new_with_label("Add: \(entry.board) · iOS \(entry.version) (\(entry.build))")!
                    gtk_widget_set_hexpand(btn, 1)
                    ltg_connect_clicked(
                        btn,
                        { raw in
                            let i = Int(bitPattern: raw)
                            MainActor.assumeIsolated {
                                guard let c = LightTouchGTKApp.shared.creationModel,
                                    let m = LightTouchGTKApp.shared.libraryModel
                                else { return }
                                let all = c.shownGroups.flatMap(\.entries)
                                guard i < all.count else { return }
                                let e = all[i]
                                m.add([e.id])
                                LightTouchGTKApp.shared.rebuildSidebarRows()
                                LightTouchGTKApp.shared.sessionStatus.statusText =
                                    "Added \(e.id) via DeviceCreationModel"
                            }
                        }, UnsafeMutableRawPointer(bitPattern: idx))
                    gtk_box_append(rowBox, btn)

                    let prepBtn = gtk_button_new_with_label("Prepare")!
                    gtk_widget_set_sensitive(prepBtn, firmwareJobs?.canDownload == true ? 1 : 0)
                    ltg_connect_clicked(
                        prepBtn,
                        { raw in
                            let i = Int(bitPattern: raw)
                            MainActor.assumeIsolated {
                                guard let c = LightTouchGTKApp.shared.creationModel,
                                    let jobs = LightTouchGTKApp.shared.firmwareJobs
                                else { return }
                                let all = c.shownGroups.flatMap(\.entries)
                                guard i < all.count else { return }
                                let e = all[i]
                                jobs.downloadAndPrepare(e)
                                LightTouchGTKApp.shared.sessionStatus.statusText =
                                    "Preparing \(e.id) via FirmwareJobs…"
                            }
                        }, UnsafeMutableRawPointer(bitPattern: idx))
                    gtk_box_append(rowBox, prepBtn)
                    gtk_box_append(addBox, row)
                }
            }
            _ = gtk_notebook_append_page(notebook, addBoxWidget, gtk_label_new("Add Device"))

            // --- Tab 3: Legacy Store (LegacyStoreModel) ---
            let storeBoxWidget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_margin_top(storeBoxWidget, 12)
            gtk_widget_set_margin_start(storeBoxWidget, 12)
            gtk_widget_set_margin_end(storeBoxWidget, 12)
            let storeBox = UnsafeMutableRawPointer(storeBoxWidget).assumingMemoryBound(to: GtkBox.self)
            let searchRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let searchRowBox = UnsafeMutableRawPointer(searchRow).assumingMemoryBound(to: GtkBox.self)
            let entryWidget = gtk_entry_new()!
            gtk_widget_set_hexpand(entryWidget, 1)
            self.storeEntry = entryWidget
            gtk_box_append(searchRowBox, entryWidget)
            let searchBtn = gtk_button_new_with_label("Search Legacy Store")!
            ltg_connect_clicked(
                searchBtn,
                { _ in
                    MainActor.assumeIsolated {
                        guard let sm = LightTouchGTKApp.shared.storeModel,
                            let e = LightTouchGTKApp.shared.storeEntry
                        else { return }
                        let ptr = gtk_editable_get_text(OpaquePointer(e))
                        sm.query = ptr.map { String(cString: $0) } ?? ""
                        sm.scheduleSearch(debounce: .zero)
                    }
                }, nil)
            gtk_box_append(searchRowBox, searchBtn)
            gtk_box_append(storeBox, searchRow)
            let storeResults = gtk_label_new("Enter a query and click Search Legacy Store.")!
            self.storeResultsLabel = storeResults
            gtk_box_append(storeBox, storeResults)
            _ = gtk_notebook_append_page(notebook, storeBoxWidget, gtk_label_new("Legacy Store"))

            // --- Tab 4: Storage (StorageUsage) ---
            let storageBoxWidget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_margin_top(storageBoxWidget, 12)
            gtk_widget_set_margin_start(storageBoxWidget, 12)
            gtk_widget_set_margin_end(storageBoxWidget, 12)
            let storageBox = UnsafeMutableRawPointer(storageBoxWidget).assumingMemoryBound(to: GtkBox.self)
            let refreshStorageBtn = gtk_button_new_with_label("Refresh Storage Usage")!
            ltg_connect_clicked(
                refreshStorageBtn,
                { _ in
                    MainActor.assumeIsolated { LightTouchGTKApp.shared.storageUsage?.reload() }
                }, nil)
            gtk_box_append(storageBox, refreshStorageBtn)
            let storageLbl = gtk_label_new("Measuring storage…")!
            self.storageSummaryLabel = storageLbl
            gtk_box_append(storageBox, storageLbl)
            _ = gtk_notebook_append_page(notebook, storageBoxWidget, gtk_label_new("Storage"))

            adw_toolbar_view_set_content(OpaquePointer(toolbarView), notebookWidget)
            ltg_window_set_content(win, toolbarView)

            observation = ObservationLoop(schedule: gtkSchedule) {
                let app = LightTouchGTKApp.shared
                let m = app.sessionStatus
                let selected = app.libraryModel?.primarySelection
                _ = app.libraryModel?.stateRevision
                let titleText = selected.map { app.libraryModel?.label(for: $0).title ?? $0.board } ?? "Light Touch"
                let subtitleText =
                    m.isBooting
                    ? "Live QEMU · GTK 4 + LightTouchPresentation"
                    : (selected.map { app.libraryModel?.label(for: $0).subtitle ?? "" } ?? "GTK 4 + libadwaita")
                if let hdr = app.headerBar {
                    "Light Touch — \(titleText)".withCString { t in
                        subtitleText.withCString { sub in
                            ltg_header_bar_set_title(hdr, t, sub)
                        }
                    }
                }
                if let lbl = app.statusLabel {
                    m.statusText.withCString { cstr in
                        gtk_label_set_text(OpaquePointer(lbl), cstr)
                    }
                }
                if let sm = app.storeModel, let sLbl = app.storeResultsLabel {
                    let text: String
                    if sm.isSearching {
                        text = "Searching Legacy Store…"
                    } else if sm.failed {
                        text = sm.placeholderText ?? "Search failed."
                    } else if !sm.results.isEmpty {
                        text = sm.results.prefix(10).map {
                            "\($0.name) (\($0.version ?? "?")) — \($0.developer ?? "")"
                        }.joined(separator: "\n")
                    } else {
                        text = sm.placeholderText ?? "Ready to search Legacy Store (iPod2,1 · iOS 3.1.3)."
                    }
                    text.withCString { gtk_label_set_text(OpaquePointer(sLbl), $0) }
                }
                if let su = app.storageUsage, let stLbl = app.storageSummaryLabel {
                    let u = su.usage
                    let summary =
                        u.measured
                        ? "Devices: \(u.devices.count) · IPSWs: \(u.ipsws.count) · Apps: \(u.apps.count) · Logs: \(u.logs) B"
                        : "Measuring storage…"
                    summary.withCString { gtk_label_set_text(OpaquePointer(stLbl), $0) }
                }
                if !m.isBooting, let pic = app.picture {
                    let pixels = app.renderGradientFrame(seedText: selected?.id ?? "n72ap")
                    pixels.withUnsafeBufferPointer { buf in
                        ltg_picture_set_bgra(pic, buf.baseAddress, 320, 480)
                    }
                }
            }

            gtk_window_present(UnsafeMutableRawPointer(winWidget).assumingMemoryBound(to: GtkWindow.self))

            if CommandLine.arguments.contains("--boot") {
                bootLiveQemu()
            }
            if let idx = CommandLine.arguments.firstIndex(of: "--screenshot"), idx + 1 < CommandLine.arguments.count {
                self.screenshotPath = CommandLine.arguments[idx + 1]
                _ = ltg_add_timer_ms(
                    250,
                    { _ in
                        MainActor.assumeIsolated {
                            let app = LightTouchGTKApp.shared
                            guard app.sessionStatus.frameCount >= 25 else { return 1 }
                            if let w = app.windowWidget, let outPath = app.screenshotPath {
                                let ok = outPath.withCString { ltg_save_widget_png(w, $0) }
                                if ok == 0 { return 1 }
                                print(
                                    "LightTouchGTK: saved screenshot to \(outPath) ok=\(ok) frames=\(app.sessionStatus.frameCount)"
                                )
                                fflush(nil)
                            }
                            app.stopWorker()
                            exit(0)
                        }
                    }, nil)
            }
        }
    }

    // Entry point: if spawned as --qemu-worker, run QEMU exclusively (no GTK / no GLib conflict).
    if let idx = CommandLine.arguments.firstIndex(of: "--qemu-worker"), idx + 4 < CommandLine.arguments.count {
        runQemuWorker(
            shmPath: CommandLine.arguments[idx + 1],
            boardRaw: CommandLine.arguments[idx + 2],
            basePath: CommandLine.arguments[idx + 3],
            overlayPath: CommandLine.arguments[idx + 4]
        )
    }

    let app = adw_application_new("com.lighttouch.gtk", GApplicationFlags(rawValue: 1 << 5))!
    let gtkApp = UnsafeMutableRawPointer(app).assumingMemoryBound(to: GtkApplication.self)
    ltg_connect_activate(
        gtkApp,
        { a, _ in
            print("LightTouchGTK: activate() fired")
            fflush(nil)
            MainActor.assumeIsolated { LightTouchGTKApp.shared.activate(app: a) }
        }, nil)
    let status = g_application_run(
        UnsafeMutableRawPointer(app).assumingMemoryBound(to: GApplication.self),
        0,
        nil
    )
    MainActor.assumeIsolated { LightTouchGTKApp.shared.stopWorker() }
    g_object_unref(app)
    exit(status)
#else
    print("LightTouchGTK is a Linux-only target.")
#endif
