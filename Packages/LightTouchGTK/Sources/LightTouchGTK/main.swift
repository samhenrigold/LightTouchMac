#if os(Linux)
    import CAdwaita
    import CGtkShim
    import DeviceRuntime
    import FirmwareSchema
    import Foundation
    import Glibc
    import HostRuntime
    import LegacyStore
    import LightTouchCore
    import LightTouchPresentation
    import Observation

    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    // MARK: - Closure Box Helpers for C Callbacks

    private nonisolated final class VoidBox: @unchecked Sendable {
        let fn: () -> Void
        init(_ fn: @escaping () -> Void) { self.fn = fn }
    }

    private final class BoolBox {
        let fn: (Bool) -> Void
        init(_ fn: @escaping (Bool) -> Void) { self.fn = fn }
    }

    private final class DoubleBox {
        let fn: (Double) -> Void
        init(_ fn: @escaping (Double) -> Void) { self.fn = fn }
    }

    private final class StringBox {
        let fn: (String) -> Void
        init(_ fn: @escaping (String) -> Void) { self.fn = fn }
    }

    private final class TimerBox {
        let fn: () -> Bool
        init(_ fn: @escaping () -> Bool) { self.fn = fn }
    }

    private final class TouchBox {
        let fn: (Int32, Double, Double, Double, Double) -> Void
        init(_ fn: @escaping (Int32, Double, Double, Double, Double) -> Void) { self.fn = fn }
    }

    private final class KeyBox {
        let fn: (UInt32, UInt32, UInt32, Bool) -> Bool
        init(_ fn: @escaping (UInt32, UInt32, UInt32, Bool) -> Bool) { self.fn = fn }
    }

    @MainActor
    private func onClicked(_ w: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping () -> Void) {
        let raw = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        ltg_connect_clicked(
            w,
            { ptr in
                guard let ptr else { return }
                Unmanaged<VoidBox>.fromOpaque(ptr).takeUnretainedValue().fn()
            }, raw)
    }

    @MainActor
    private func onSwitch(_ w: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (Bool) -> Void) {
        let raw = Unmanaged.passRetained(BoolBox(fn)).toOpaque()
        ltg_connect_switch(
            w,
            { val, ptr in
                guard let ptr else { return }
                Unmanaged<BoolBox>.fromOpaque(ptr).takeUnretainedValue().fn(val != 0)
            }, raw)
    }

    @MainActor
    private func onCheck(_ w: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (Bool) -> Void) {
        let raw = Unmanaged.passRetained(BoolBox(fn)).toOpaque()
        ltg_connect_check(
            w,
            { val, ptr in
                guard let ptr else { return }
                Unmanaged<BoolBox>.fromOpaque(ptr).takeUnretainedValue().fn(val != 0)
            }, raw)
    }

    @MainActor
    private func onScale(_ w: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (Double) -> Void) {
        let raw = Unmanaged.passRetained(DoubleBox(fn)).toOpaque()
        ltg_connect_scale(
            w,
            { val, ptr in
                guard let ptr else { return }
                Unmanaged<DoubleBox>.fromOpaque(ptr).takeUnretainedValue().fn(val)
            }, raw)
    }

    @MainActor
    private func onEntryActivate(_ w: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (String) -> Void) {
        let raw = Unmanaged.passRetained(StringBox(fn)).toOpaque()
        ltg_connect_entry_activate(
            w,
            { cstr, ptr in
                guard let ptr else { return }
                let s = cstr.map { String(cString: $0) } ?? ""
                Unmanaged<StringBox>.fromOpaque(ptr).takeUnretainedValue().fn(s)
            }, raw)
    }

    private nonisolated func scheduleOnMain(_ fn: @escaping @Sendable @MainActor () -> Void) {
        let raw = Unmanaged.passRetained(VoidBox { MainActor.assumeIsolated(fn) }).toOpaque()
        ltg_schedule_idle(
            { ptr in
                guard let ptr else { return }
                Unmanaged<VoidBox>.fromOpaque(ptr).takeRetainedValue().fn()
            }, raw)
    }

    // MARK: - Shared App Controller (Linux GTK4 + libadwaita, full Mac/Win parity)

    @MainActor
    final class LightTouchGTKApp {
        let stateRoot: URL
        let catalog: FirmwareCatalog
        let library: DeviceLibrary
        let host: DeviceSessionHost
        let jobs: FirmwareJobs
        let libraryModel: DeviceLibraryModel
        let storageUsage: StorageUsage

        var sessions: [String: CrossPlatformSession] = [:]
        var selectedDeviceID: String?
        var activePage: String = "device"  // "device", "add", "storage", "settings"
        var showExperimental: Bool = false
        var rotationSteps: Int = 0
        var isPaused: Bool = false
        var showInspector: Bool = true
        var lastFrameData: Data?
        var lastFrameW: Int = 0
        var lastFrameH: Int = 0
        var lastGuestClipSerial: UInt64 = 0
        var settings: CrossPlatformSettings
        var storageItemsBox: UnsafeMutablePointer<GtkWidget>?
        var walkTimerActive: Bool = false
        var walkAngle: Double = 0.0
        var storeModel: LegacyStoreModel?
        var lastStoreDeviceID: String?

        // GTK widgets
        var window: UnsafeMutablePointer<GtkWidget>?
        var headerBar: UnsafeMutablePointer<GtkWidget>?
        var sidebarListBox: UnsafeMutablePointer<GtkWidget>?
        var centerStack: UnsafeMutablePointer<GtkWidget>?
        var inspectorBox: UnsafeMutablePointer<GtkWidget>?
        var screenPicture: UnsafeMutablePointer<GtkWidget>?
        var sleepOverlayBox: UnsafeMutablePointer<GtkWidget>?
        var statusBannerLabel: UnsafeMutablePointer<GtkWidget>?
        var installedAppsBox: UnsafeMutablePointer<GtkWidget>?
        var installedStatusLabel: UnsafeMutablePointer<GtkWidget>?
        var storeListBox: UnsafeMutablePointer<GtkWidget>?
        var storeStatusLabel: UnsafeMutablePointer<GtkWidget>?
        var advancedMetaLabel: UnsafeMutablePointer<GtkWidget>?
        var serialLogLabel: UnsafeMutablePointer<GtkWidget>?
        var addDeviceListBox: UnsafeMutablePointer<GtkWidget>?
        var storageSummaryLabel: UnsafeMutablePointer<GtkWidget>?

        let autoBootOnLaunch: Bool
        let autoScreenshotPath: String?

        init(autoBoot: Bool, autoScreenshotPath: String?) throws {
            self.autoBootOnLaunch = autoBoot
            self.autoScreenshotPath = autoScreenshotPath

            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            self.stateRoot = home.appendingPathComponent(".local/share/LightTouch", isDirectory: true)
            try fm.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            self.settings = CrossPlatformSettings.load(from: stateRoot)

            let catalogCandidates = [
                URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                    .appendingPathComponent("firmware-catalog.json"),
                home.appendingPathComponent("LightTouchCross/LightTouchMac/Resources/firmware-catalog.json"),
                home.appendingPathComponent("LightTouchCross/Configuration/firmware-catalog.json"),
                URL(fileURLWithPath: fm.currentDirectoryPath)
                    .appendingPathComponent("LightTouchMac/Resources/firmware-catalog.json"),
                URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                    .appendingPathComponent("catalog.json")
            ]
            guard let catURL = catalogCandidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
                throw NSError(
                    domain: "LightTouchGTK", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Could not locate catalog.json"]
                )
            }
            self.catalog = try FirmwareCatalog.load(from: catURL)
            self.library = DeviceLibrary(state: stateRoot)
            self.host = DeviceSessionHost(library: library, catalog: catalog)
            self.jobs = FirmwareJobs(
                catalog: catalog,
                preparer: nil,
                library: library,
                presentError: { _ in }
            )
            self.libraryModel = DeviceLibraryModel(
                host: host,
                jobs: jobs,
                defaults: .standard,
                schedule: { work in
                    scheduleOnMain { work() }
                }
            )
            self.storageUsage = StorageUsage(
                catalog: catalog,
                jobs: jobs,
                delete: { _ in },
                canDelete: { _ in true },
                onError: { _ in }
            )

            // Seed iPod touch 2G if library has no prepared device yet
            if let n72 = catalog.entries.first(where: { $0.board == "n72ap" && $0.build == "7E18" }),
                !libraryModel.entries.contains(where: { $0.id == n72.id })
            {
                libraryModel.add([n72.id])
            }
            self.selectedDeviceID =
                libraryModel.entries.first(where: { entry in
                    fm.fileExists(atPath: stateRoot.appendingPathComponent("Bases/\(entry.id)").path)
                        || fm.fileExists(atPath: home.appendingPathComponent(entry.id).path)
                })?.id ?? libraryModel.entries.first?.id
        }

        // MARK: - Path Resolution

        func resolveHelperURL() -> URL {
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            let candidates = [
                exeDir.appendingPathComponent("LightTouchDevice"),
                home.appendingPathComponent("LightTouchCross/Packages/DeviceRuntime/.build/debug/LightTouchDevice"),
                home.appendingPathComponent("LightTouchCross/Packages/DeviceRuntime/.build/release/LightTouchDevice")
            ]
            return candidates.first { fm.isExecutableFile(atPath: $0.path) } ?? candidates[0]
        }

        func resolveQemuLibraryURL() -> URL {
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            let candidates = [
                exeDir.appendingPathComponent("libqemu-arm.so"),
                home.appendingPathComponent("build-linux-so/libqemu-arm.so"),
                URL(fileURLWithPath: "/usr/local/lib/libqemu-arm.so")
            ]
            return candidates.first { fm.fileExists(atPath: $0.path) } ?? candidates[1]
        }

        func resolveBaseDirectory(for entry: FirmwareCatalog.Entry) -> URL {
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            let candidates = [
                stateRoot.appendingPathComponent("Bases/\(entry.id)", isDirectory: true),
                home.appendingPathComponent(entry.id, isDirectory: true),
                home.appendingPathComponent("LightTouchCross/Bases/\(entry.id)", isDirectory: true)
            ]
            return candidates.first { fm.fileExists(atPath: $0.path) } ?? candidates[0]
        }

        func toolSearchRoots() -> [URL] {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return [
                URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent(),
                home.appendingPathComponent("LightTouchCross"),
                stateRoot
            ]
        }

        var selectedEntry: FirmwareCatalog.Entry? {
            guard let id = selectedDeviceID else { return libraryModel.entries.first }
            return libraryModel.entries.first { $0.id == id } ?? libraryModel.entries.first
        }

        var activeSession: CrossPlatformSession? {
            guard let id = selectedDeviceID else { return nil }
            return sessions[id]
        }

        // MARK: - Device Lifecycle

        func bootSelectedDevice() {
            guard let entry = selectedEntry else { return }
            if let existing = sessions[entry.id], existing.isRunning { return }
            guard let board = Board(rawValue: entry.board) else {
                setStatus("Unsupported board: \(entry.board)")
                return
            }
            let overlay = stateRoot.appendingPathComponent("Devices/\(entry.id)", isDirectory: true)
            let session = CrossPlatformSession(
                deviceID: entry.id,
                board: board,
                overlayDirectoryURL: overlay,
                toolSearchRoots: toolSearchRoots()
            ) { [weak self] in
                scheduleOnMain { self?.refreshAllUI() }
            }
            sessions[entry.id] = session
            let options = CrossPlatformBootOptions(
                helperURL: resolveHelperURL(),
                qemuLibraryURL: resolveQemuLibraryURL(),
                baseDirectoryURL: resolveBaseDirectory(for: entry),
                overlayDirectoryURL: overlay,
                board: board,
                verboseBoot: settings.verboseBoot,
                debugPort: settings.debugPortEnabled ? settings.debugPort : nil,
                netRestricted: settings.internetAccessPolicy == "never",
                angle: settings.useANGLE,
                toolSearchRoots: toolSearchRoots()
            )
            setStatus("Booting \(libraryModel.displayName(for: entry))…")
            let dispName = libraryModel.displayName(for: entry)
            let eid = entry.id
            refreshSidebar()
            Task.detached { [weak self] in
                do {
                    try await session.start(options: options)
                    scheduleOnMain {
                        self?.setStatus("Running \(dispName)")
                        self?.refreshAllUI()
                    }
                } catch {
                    let msg = error.localizedDescription
                    scheduleOnMain {
                        self?.setStatus("Boot failed: \(msg)")
                        self?.sessions.removeValue(forKey: eid)
                        self?.refreshSidebar()
                    }
                }
            }
        }

        func stopSelectedDevice() {
            guard let id = selectedDeviceID, let s = sessions[id] else { return }
            s.stop()
            sessions.removeValue(forKey: id)
            isPaused = false
            setStatus("Stopped")
            refreshAllUI()
        }

        func setStatus(_ msg: String) {
            if let lbl = statusBannerLabel {
                ltg_label_set_text(lbl, msg)
            }
        }

        // MARK: - Window Construction (libadwaita Single-Window Shell)

        func buildWindow(app: UnsafeMutablePointer<GtkApplication>) {
            ltg_load_css(
                """
                .lt-bezel {
                    background: #141416;
                    border-radius: 32px;
                    padding: 26px 18px 46px 18px;
                    border: 2px solid #2e2e34;
                }
                .lt-sleep-overlay {
                    background: rgba(0, 0, 0, 0.55);
                    border-radius: 12px;
                    padding: 24px;
                }
                .lt-zzz {
                    font-size: 32px;
                    font-weight: 700;
                    color: rgba(255, 255, 255, 0.85);
                }
                .lt-dot-running {
                    color: #34c759;
                    font-size: 12px;
                }
                .lt-mono {
                    font-family: monospace;
                    font-size: 11px;
                }
                """
            )

            let win = adw_application_window_new(app)!
            self.window = win
            gtk_window_set_default_size(UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self), 1240, 820)
            gtk_window_set_title(UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self), "Light Touch")

            // Keyboard passthrough on window
            let keyBox = KeyBox { [weak self] keyval, _, _, down in
                guard let self, let s = self.activeSession, s.isRunning else { return false }
                if let macCode = self.gdkKeyvalToMacKeycode(keyval) {
                    s.sendKey(macKeyCode: macCode, down: down)
                    return true
                }
                return false
            }
            ltg_attach_key(
                win,
                { kv, kc, st, down, ptr in
                    guard let ptr else { return 0 }
                    return Unmanaged<KeyBox>.fromOpaque(ptr).takeUnretainedValue().fn(kv, kc, st, down != 0) ? 1 : 0
                }, Unmanaged.passRetained(keyBox).toOpaque())

            // Root vertical layout: AdwHeaderBar + main horizontal 3-pane body
            let rootVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
            let hbRaw = adw_header_bar_new()!
            self.headerBar = hbRaw
            ltg_header_bar_set_title(hbRaw, "Light Touch", "iOS Emulator")

            // HeaderBar Toolbar Actions (Mac/Windows parity)
            let bootBtn = gtk_button_new_with_label("Boot")!
            ltg_add_css_class(bootBtn, "suggested-action")
            onClicked(bootBtn) { [weak self] in self?.bootSelectedDevice() }
            ltg_header_bar_pack_start(hbRaw, bootBtn)

            let stopBtn = gtk_button_new_with_label("Stop")!
            onClicked(stopBtn) { [weak self] in self?.stopSelectedDevice() }
            ltg_header_bar_pack_start(hbRaw, stopBtn)

            let homeBtn = gtk_button_new_with_label("Home")!
            onClicked(homeBtn) { [weak self] in self?.activeSession?.tapButton(0) }
            ltg_header_bar_pack_start(hbRaw, homeBtn)

            let rotLeftBtn = gtk_button_new_with_label("Rotate")!
            onClicked(rotLeftBtn) { [weak self] in
                guard let self else { return }
                self.rotationSteps = (self.rotationSteps + 3) % 4
                self.activeSession?.rotate(clockwise: false)
                self.redrawCachedFrame()
            }
            ltg_header_bar_pack_start(hbRaw, rotLeftBtn)

            let shotBtn = gtk_button_new_with_label("Screenshot")!
            onClicked(shotBtn) { [weak self] in self?.saveScreenshot() }
            ltg_header_bar_pack_end(hbRaw, shotBtn)

            let toolsToggle = gtk_button_new_with_label("Tools")!
            onClicked(toolsToggle) { [weak self] in
                guard let self, let insp = self.inspectorBox else { return }
                self.showInspector.toggle()
                gtk_widget_set_visible(insp, self.showInspector ? 1 : 0)
            }
            ltg_header_bar_pack_end(hbRaw, toolsToggle)

            gtk_box_append(UnsafeMutableRawPointer(rootVBox).assumingMemoryBound(to: GtkBox.self), hbRaw)

            // Main horizontal 3-pane shell: Sidebar | Center Stack | Right Inspector
            let bodyHBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
            gtk_widget_set_vexpand(bodyHBox, 1)
            gtk_widget_set_hexpand(bodyHBox, 1)

            // 1. Left Sidebar (240px)
            let sidebarVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            gtk_widget_set_size_request(sidebarVBox, 240, -1)
            gtk_widget_set_margin_top(sidebarVBox, 8)
            gtk_widget_set_margin_bottom(sidebarVBox, 8)
            gtk_widget_set_margin_start(sidebarVBox, 8)
            gtk_widget_set_margin_end(sidebarVBox, 8)

            let devScroll = gtk_scrolled_window_new()!
            gtk_widget_set_vexpand(devScroll, 1)
            let devList = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4)!
            self.sidebarListBox = devList
            ltg_scrolled_set_child(devScroll, devList)
            gtk_box_append(UnsafeMutableRawPointer(sidebarVBox).assumingMemoryBound(to: GtkBox.self), devScroll)

            let sep = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
            gtk_box_append(UnsafeMutableRawPointer(sidebarVBox).assumingMemoryBound(to: GtkBox.self), sep)

            let addNavBtn = gtk_button_new_with_label("+ Add device…")!
            onClicked(addNavBtn) { [weak self] in self?.switchPage("add") }
            gtk_box_append(UnsafeMutableRawPointer(sidebarVBox).assumingMemoryBound(to: GtkBox.self), addNavBtn)

            let storageNavBtn = gtk_button_new_with_label("Storage")!
            onClicked(storageNavBtn) { [weak self] in
                self?.refreshStorage()
                self?.switchPage("storage")
            }
            gtk_box_append(UnsafeMutableRawPointer(sidebarVBox).assumingMemoryBound(to: GtkBox.self), storageNavBtn)

            let settingsNavBtn = gtk_button_new_with_label("Settings")!
            onClicked(settingsNavBtn) { [weak self] in self?.switchPage("settings") }
            gtk_box_append(UnsafeMutableRawPointer(sidebarVBox).assumingMemoryBound(to: GtkBox.self), settingsNavBtn)

            gtk_box_append(UnsafeMutableRawPointer(bodyHBox).assumingMemoryBound(to: GtkBox.self), sidebarVBox)
            gtk_box_append(
                UnsafeMutableRawPointer(bodyHBox).assumingMemoryBound(to: GtkBox.self),
                gtk_separator_new(GTK_ORIENTATION_VERTICAL)!)

            // 2. Center Stack (Device Canvas / Add Device / Storage / Settings)
            let stack = gtk_stack_new()!
            self.centerStack = stack
            gtk_widget_set_hexpand(stack, 1)
            gtk_widget_set_vexpand(stack, 1)
            ltg_stack_add_named(stack, buildDeviceCanvasPane(), "device")
            ltg_stack_add_named(stack, buildAddDevicePage(), "add")
            ltg_stack_add_named(stack, buildStoragePage(), "storage")
            ltg_stack_add_named(stack, buildSettingsPage(), "settings")
            gtk_box_append(UnsafeMutableRawPointer(bodyHBox).assumingMemoryBound(to: GtkBox.self), stack)

            // 3. Right Inspector (350px)
            let insp = buildInspectorPane()
            self.inspectorBox = insp
            gtk_box_append(
                UnsafeMutableRawPointer(bodyHBox).assumingMemoryBound(to: GtkBox.self),
                gtk_separator_new(GTK_ORIENTATION_VERTICAL)!)
            gtk_box_append(UnsafeMutableRawPointer(bodyHBox).assumingMemoryBound(to: GtkBox.self), insp)

            gtk_box_append(UnsafeMutableRawPointer(rootVBox).assumingMemoryBound(to: GtkBox.self), bodyHBox)
            ltg_window_set_content(win, rootVBox)

            refreshAllUI()
            startFrameTimer()

            gtk_window_present(UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self))

            if autoBootOnLaunch {
                scheduleOnMain { [weak self] in self?.bootSelectedDevice() }
            }
            if let shotPath = autoScreenshotPath {
                let shotTimer = TimerBox { [weak self] in
                    if let w = self?.window {
                        let ok = ltg_save_widget_png(w, shotPath)
                        print("LightTouchGTK: screenshot \(shotPath) ok=\(ok)")
                        fflush(nil)
                    }
                    return false
                }
                _ = ltg_add_timer_ms(
                    10000,
                    { ptr in
                        guard let ptr else { return 0 }
                        return Unmanaged<TimerBox>.fromOpaque(ptr).takeRetainedValue().fn() ? 1 : 0
                    }, Unmanaged.passRetained(shotTimer).toOpaque())
            }
        }

        func switchPage(_ name: String) {
            activePage = name
            if let stack = centerStack {
                ltg_stack_set_visible(stack, name)
            }
        }

        // MARK: - Center Device Canvas (Bezel + Live Frame + Sleep Overlay + Touch)

        func buildDeviceCanvasPane() -> UnsafeMutablePointer<GtkWidget> {
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_hexpand(vbox, 1)
            gtk_widget_set_vexpand(vbox, 1)
            gtk_widget_set_margin_top(vbox, 12)
            gtk_widget_set_margin_bottom(vbox, 12)
            gtk_widget_set_margin_start(vbox, 16)
            gtk_widget_set_margin_end(vbox, 16)

            let statusLbl = gtk_label_new("Ready")!
            self.statusBannerLabel = statusLbl
            gtk_box_append(UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self), statusLbl)

            let overlay = gtk_overlay_new()!
            gtk_widget_set_vexpand(overlay, 1)
            gtk_widget_set_hexpand(overlay, 1)
            gtk_widget_set_halign(overlay, GTK_ALIGN_CENTER)
            gtk_widget_set_valign(overlay, GTK_ALIGN_CENTER)

            let bezelBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            ltg_add_css_class(bezelBox, "lt-bezel")

            let blank = [UInt8](repeating: 0x10, count: 320 * 480 * 4)
            let pic = blank.withUnsafeBufferPointer { buf in
                ltg_make_picture_from_bgra(buf.baseAddress, 320, 480)!
            }
            self.screenPicture = pic
            gtk_widget_set_size_request(pic, 320, 480)

            // Attach multi-phase touch with rotation inverse mapping
            let touchBox = TouchBox { [weak self] phase, x, y, w, h in
                guard let self, let s = self.activeSession, s.isRunning, w > 1, h > 1 else { return }
                let ux = min(max(x / w, 0.0), 1.0)
                let uy = min(max(y / h, 0.0), 1.0)
                let (nx, ny): (Double, Double)
                switch self.rotationSteps % 4 {
                case 1: (nx, ny) = (uy, 1.0 - ux)
                case 2: (nx, ny) = (1.0 - ux, 1.0 - uy)
                case 3: (nx, ny) = (1.0 - uy, ux)
                default: (nx, ny) = (ux, uy)
                }
                s.sendTouch(slot: 0, phase: Int(phase), x: nx, y: ny)
            }
            ltg_attach_touch(
                pic,
                { phase, x, y, w, h, ptr in
                    guard let ptr else { return }
                    Unmanaged<TouchBox>.fromOpaque(ptr).takeUnretainedValue().fn(phase, x, y, w, h)
                }, Unmanaged.passRetained(touchBox).toOpaque())

            gtk_box_append(UnsafeMutableRawPointer(bezelBox).assumingMemoryBound(to: GtkBox.self), pic)
            ltg_overlay_set_child(overlay, bezelBox)

            // Sleep overlay ("Z z z" + Wake button)
            let sleepBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12)!
            self.sleepOverlayBox = sleepBox
            ltg_add_css_class(sleepBox, "lt-sleep-overlay")
            gtk_widget_set_halign(sleepBox, GTK_ALIGN_CENTER)
            gtk_widget_set_valign(sleepBox, GTK_ALIGN_CENTER)
            let zzz = gtk_label_new("z  Z  Z")!
            ltg_add_css_class(zzz, "lt-zzz")
            gtk_box_append(UnsafeMutableRawPointer(sleepBox).assumingMemoryBound(to: GtkBox.self), zzz)
            let wakeBtn = gtk_button_new_with_label("Wake")!
            onClicked(wakeBtn) { [weak self] in self?.activeSession?.tapButton(0) }
            gtk_box_append(UnsafeMutableRawPointer(sleepBox).assumingMemoryBound(to: GtkBox.self), wakeBtn)
            gtk_widget_set_visible(sleepBox, 0)
            ltg_overlay_add_overlay(overlay, sleepBox)

            gtk_box_append(UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self), overlay)
            return vbox
        }

        // MARK: - Right Inspector (Apps / Controls / Network / Advanced)

        func buildInspectorPane() -> UnsafeMutablePointer<GtkWidget> {
            let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
            gtk_widget_set_size_request(box, 350, -1)
            let nb = gtk_notebook_new()!
            gtk_widget_set_vexpand(nb, 1)

            ltg_notebook_append(nb, buildAppsTab(), gtk_label_new("Apps"))
            ltg_notebook_append(nb, buildControlsTab(), gtk_label_new("Controls"))
            ltg_notebook_append(nb, buildNetworkTab(), gtk_label_new("Network"))
            ltg_notebook_append(nb, buildAdvancedTab(), gtk_label_new("Advanced"))

            gtk_box_append(UnsafeMutableRawPointer(box).assumingMemoryBound(to: GtkBox.self), nb)
            return box
        }

        func buildAppsTab() -> UnsafeMutablePointer<GtkWidget> {
            let subNb = gtk_notebook_new()!

            // Sub-tab 1: Installed (FIRST — matching Mac & Windows!)
            let instVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_margin_top(instVBox, 8)
            gtk_widget_set_margin_bottom(instVBox, 8)
            gtk_widget_set_margin_start(instVBox, 8)
            gtk_widget_set_margin_end(instVBox, 8)

            let hdr = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let refBtn = gtk_button_new_with_label("Refresh")!
            onClicked(refBtn) { [weak self] in self?.activeSession?.refreshInstalledApps() }
            gtk_box_append(UnsafeMutableRawPointer(hdr).assumingMemoryBound(to: GtkBox.self), refBtn)
            let stLbl = gtk_label_new("No installed apps")!
            self.installedStatusLabel = stLbl
            gtk_box_append(UnsafeMutableRawPointer(hdr).assumingMemoryBound(to: GtkBox.self), stLbl)
            gtk_box_append(UnsafeMutableRawPointer(instVBox).assumingMemoryBound(to: GtkBox.self), hdr)

            let instScroll = gtk_scrolled_window_new()!
            gtk_widget_set_vexpand(instScroll, 1)
            let instList = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            self.installedAppsBox = instList
            ltg_scrolled_set_child(instScroll, instList)
            gtk_box_append(UnsafeMutableRawPointer(instVBox).assumingMemoryBound(to: GtkBox.self), instScroll)

            // Sub-tab 2: Legacy Store (bound to selected device's productType & iOS version!)
            let storeVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)!
            gtk_widget_set_margin_top(storeVBox, 8)
            gtk_widget_set_margin_bottom(storeVBox, 8)
            gtk_widget_set_margin_start(storeVBox, 8)
            gtk_widget_set_margin_end(storeVBox, 8)

            let searchEntry = gtk_entry_new()!
            ltg_entry_set_placeholder(
                searchEntry, "Search compatible apps…"
            )
            onEntryActivate(searchEntry) { [weak self] q in self?.searchLegacyStore(query: q) }
            gtk_box_append(UnsafeMutableRawPointer(storeVBox).assumingMemoryBound(to: GtkBox.self), searchEntry)

            let storeSt = gtk_label_new("Press Enter to search")!
            self.storeStatusLabel = storeSt
            gtk_box_append(UnsafeMutableRawPointer(storeVBox).assumingMemoryBound(to: GtkBox.self), storeSt)

            let storeScroll = gtk_scrolled_window_new()!
            gtk_widget_set_vexpand(storeScroll, 1)
            let storeList = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            self.storeListBox = storeList
            ltg_scrolled_set_child(storeScroll, storeList)
            gtk_box_append(UnsafeMutableRawPointer(storeVBox).assumingMemoryBound(to: GtkBox.self), storeScroll)

            ltg_notebook_append(subNb, instVBox, gtk_label_new("Installed"))
            ltg_notebook_append(subNb, storeVBox, gtk_label_new("Legacy Store"))
            return subNb
        }

        func buildControlsTab() -> UnsafeMutablePointer<GtkWidget> {
            let scroll = gtk_scrolled_window_new()!
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10)!
            gtk_widget_set_margin_top(vbox, 10)
            gtk_widget_set_margin_bottom(vbox, 10)
            gtk_widget_set_margin_start(vbox, 10)
            gtk_widget_set_margin_end(vbox, 10)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            func addSection(_ title: String) {
                let lbl = gtk_label_new(title)!
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                ltg_add_css_class(lbl, "heading")
                gtk_box_append(vb, lbl)
            }

            addSection("Hardware & Motion")
            let hwRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            for (lbl, fn): (String, () -> Void) in [
                ("Lock", { [weak self] in self?.activeSession?.tapButton(1) }),
                ("Vol +", { [weak self] in self?.activeSession?.tapButton(2) }),
                ("Vol -", { [weak self] in self?.activeSession?.tapButton(3) }),
                ("Shake", { [weak self] in self?.activeSession?.shake() })
            ] {
                let b = gtk_button_new_with_label(lbl)!
                onClicked(b, fn)
                gtk_box_append(UnsafeMutableRawPointer(hwRow).assumingMemoryBound(to: GtkBox.self), b)
            }
            gtk_box_append(vb, hwRow)

            let tiltRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            for (lbl, pitch, roll): (String, Double, Double) in [
                ("Left", 0, -0.78), ("Center", 0, 0), ("Right", 0, 0.78), ("Flat", 1.57, 0)
            ] {
                let b = gtk_button_new_with_label(lbl)!
                onClicked(b) { [weak self] in self?.activeSession?.setAttitude(pitch: pitch, roll: roll, pose: 0) }
                gtk_box_append(UnsafeMutableRawPointer(tiltRow).assumingMemoryBound(to: GtkBox.self), b)
            }
            gtk_box_append(vb, tiltRow)

            let compassRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            for (lbl, deg): (String, Int) in [("N", 0), ("E", 90), ("S", 180), ("W", 270)] {
                let b = gtk_button_new_with_label(lbl)!
                onClicked(b) { [weak self] in self?.activeSession?.setCompass(deg) }
                gtk_box_append(UnsafeMutableRawPointer(compassRow).assumingMemoryBound(to: GtkBox.self), b)
            }
            gtk_box_append(vb, compassRow)

            addSection("Power & USB")
            let batScale = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, 0, 100, 1)!
            ltg_range_set_value(batScale, 100)
            onScale(batScale) { [weak self] v in
                self?.activeSession?.setBattery(level: Int(v.rounded()), charging: true)
            }
            gtk_box_append(vb, batScale)

            let usbRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            gtk_box_append(
                UnsafeMutableRawPointer(usbRow).assumingMemoryBound(to: GtkBox.self), gtk_label_new("USB connected")!)
            let usbSw = gtk_switch_new()!
            ltg_switch_set_active(usbSw, 1)
            onSwitch(usbSw) { [weak self] on in self?.activeSession?.setUSBConnected(on) }
            gtk_box_append(UnsafeMutableRawPointer(usbRow).assumingMemoryBound(to: GtkBox.self), usbSw)
            gtk_box_append(vb, usbRow)

            addSection("Carrier & GPS")
            let carrierEntry = gtk_entry_new()!
            ltg_entry_set_placeholder(carrierEntry, "Carrier name (Enter)")
            onEntryActivate(carrierEntry) { [weak self] txt in
                guard let s = self?.activeSession else { return }
                Task.detached { _ = await s.modemSet(property: "carrier", value: txt) }
            }
            gtk_box_append(vb, carrierEntry)

            let callRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            for (lbl, prop, val): (String, String, String) in [
                ("Call", "incoming-call", "+15555550100"),
                ("Answer", "answer", "1"),
                ("Hang Up", "hangup", "1"),
                ("SMS", "incoming-sms", "+15555550100:Hello from Light Touch!")
            ] {
                let b = gtk_button_new_with_label(lbl)!
                onClicked(b) { [weak self] in
                    guard let s = self?.activeSession else { return }
                    Task.detached { _ = await s.modemSet(property: prop, value: val) }
                }
                gtk_box_append(UnsafeMutableRawPointer(callRow).assumingMemoryBound(to: GtkBox.self), b)
            }
            gtk_box_append(vb, callRow)

            let gpsRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            let gpsBtn = gtk_button_new_with_label("GPS: Apple Park")!
            onClicked(gpsBtn) { [weak self] in
                guard let s = self?.activeSession else { return }
                Task.detached {
                    _ = await s.modemSet(property: "gps-fix", value: "37.334900,-122.009020,0,0.00,-1.0,5")
                }
                self?.setStatus("GPS set to Apple Park")
            }
            let walkBtn = gtk_button_new_with_label("Walk Circle")!
            onClicked(walkBtn) { [weak self] in self?.toggleWalkCircle() }
            gtk_box_append(UnsafeMutableRawPointer(gpsRow).assumingMemoryBound(to: GtkBox.self), gpsBtn)
            gtk_box_append(UnsafeMutableRawPointer(gpsRow).assumingMemoryBound(to: GtkBox.self), walkBtn)
            gtk_box_append(vb, gpsRow)

            addSection("Tweaks & Accessibility")
            for (lbl, dom, key): (String, String, String) in [
                ("Clean status bar (9:41)", "com.apple.springboard", "SBFakeTime"),
                ("Battery percentage", "com.apple.springboard", "SBShowBatteryLevel"),
                ("VoiceOver", "com.apple.Accessibility", "VoiceOverTouchEnabled"),
                ("White on Black", "com.apple.Accessibility", "InvertColorsEnabled")
            ] {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
                let tlbl = gtk_label_new(lbl)!
                gtk_widget_set_hexpand(tlbl, 1)
                gtk_widget_set_halign(tlbl, GTK_ALIGN_START)
                let sw = gtk_switch_new()!
                onSwitch(sw) { [weak self] on in
                    self?.applyGuestPlistBool(domain: dom, key: key, value: on)
                }
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), tlbl)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), sw)
                gtk_box_append(vb, row)
            }

            ltg_scrolled_set_child(scroll, vbox)
            return scroll
        }

        func buildNetworkTab() -> UnsafeMutablePointer<GtkWidget> {
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10)!
            gtk_widget_set_margin_top(vbox, 10)
            gtk_widget_set_margin_bottom(vbox, 10)
            gtk_widget_set_margin_start(vbox, 10)
            gtk_widget_set_margin_end(vbox, 10)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            let offRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let offLbl = gtk_label_new("Offline mode (restrict internet)")!
            gtk_widget_set_hexpand(offLbl, 1)
            gtk_widget_set_halign(offLbl, GTK_ALIGN_START)
            let offSw = gtk_switch_new()!
            onSwitch(offSw) { [weak self] on in self?.activeSession?.setNetRestricted(on) }
            gtk_box_append(UnsafeMutableRawPointer(offRow).assumingMemoryBound(to: GtkBox.self), offLbl)
            gtk_box_append(UnsafeMutableRawPointer(offRow).assumingMemoryBound(to: GtkBox.self), offSw)
            gtk_box_append(vb, offRow)

            let lanRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let lanLbl = gtk_label_new("Attach to local network")!
            gtk_widget_set_hexpand(lanLbl, 1)
            gtk_widget_set_halign(lanLbl, GTK_ALIGN_START)
            let lanSw = gtk_switch_new()!
            onSwitch(lanSw) { [weak self] on in self?.activeSession?.setLocalNetwork(on) }
            gtk_box_append(UnsafeMutableRawPointer(lanRow).assumingMemoryBound(to: GtkBox.self), lanLbl)
            gtk_box_append(UnsafeMutableRawPointer(lanRow).assumingMemoryBound(to: GtkBox.self), lanSw)
            gtk_box_append(vb, lanRow)

            return vbox
        }

        func buildAdvancedTab() -> UnsafeMutablePointer<GtkWidget> {
            let scroll = gtk_scrolled_window_new()!
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10)!
            gtk_widget_set_margin_top(vbox, 10)
            gtk_widget_set_margin_bottom(vbox, 10)
            gtk_widget_set_margin_start(vbox, 10)
            gtk_widget_set_margin_end(vbox, 10)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            let meta = gtk_label_new("No device selected")!
            self.advancedMetaLabel = meta
            gtk_widget_set_halign(meta, GTK_ALIGN_START)
            gtk_box_append(vb, meta)

            let snapRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            let saveSnap = gtk_button_new_with_label("Save Snapshot")!
            onClicked(saveSnap) { [weak self] in self?.activeSession?.saveSnapshot(named: "quick") }
            let resSnap = gtk_button_new_with_label("Resume Snapshot")!
            onClicked(resSnap) { [weak self] in self?.activeSession?.resumeSnapshot() }
            gtk_box_append(UnsafeMutableRawPointer(snapRow).assumingMemoryBound(to: GtkBox.self), saveSnap)
            gtk_box_append(UnsafeMutableRawPointer(snapRow).assumingMemoryBound(to: GtkBox.self), resSnap)
            gtk_box_append(vb, snapRow)

            let ctrlRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            let pauseBtn = gtk_button_new_with_label("Pause / Resume")!
            onClicked(pauseBtn) { [weak self] in
                guard let self, let s = self.activeSession else { return }
                self.isPaused.toggle()
                if self.isPaused { s.pause() } else { s.resume() }
            }
            let resetBtn = gtk_button_new_with_label("Reset")!
            onClicked(resetBtn) { [weak self] in self?.activeSession?.reset() }
            let forceBtn = gtk_button_new_with_label("Force Stop")!
            onClicked(forceBtn) { [weak self] in
                guard let self, let id = self.selectedDeviceID, let s = self.sessions.removeValue(forKey: id) else {
                    return
                }
                s.forceStop()
                self.setStatus("Force-stopped")
                self.refreshAllUI()
            }
            gtk_box_append(UnsafeMutableRawPointer(ctrlRow).assumingMemoryBound(to: GtkBox.self), pauseBtn)
            gtk_box_append(UnsafeMutableRawPointer(ctrlRow).assumingMemoryBound(to: GtkBox.self), resetBtn)
            gtk_box_append(UnsafeMutableRawPointer(ctrlRow).assumingMemoryBound(to: GtkBox.self), forceBtn)
            gtk_box_append(vb, ctrlRow)

            let lifeRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            let eraseBtn = gtk_button_new_with_label("Erase Device")!
            onClicked(eraseBtn) { [weak self] in self?.eraseSelectedDevice() }
            let lldbBtn = gtk_button_new_with_label("Copy LLDB")!
            onClicked(lldbBtn) { [weak self] in
                guard let self, let win = self.window else { return }
                ltg_clipboard_set_text(win, self.settings.lldbCommand)
                self.setStatus("Copied \(self.settings.lldbCommand)")
            }
            let removeBtn = gtk_button_new_with_label("Remove Device")!
            onClicked(removeBtn) { [weak self] in
                guard let self, let entry = self.selectedEntry else { return }
                self.stopSelectedDevice()
                self.libraryModel.removeFromList(entry)
                self.selectedDeviceID = self.libraryModel.entries.first?.id
                self.refreshAllUI()
            }
            gtk_box_append(UnsafeMutableRawPointer(lifeRow).assumingMemoryBound(to: GtkBox.self), eraseBtn)
            gtk_box_append(UnsafeMutableRawPointer(lifeRow).assumingMemoryBound(to: GtkBox.self), lldbBtn)
            gtk_box_append(UnsafeMutableRawPointer(lifeRow).assumingMemoryBound(to: GtkBox.self), removeBtn)
            gtk_box_append(vb, lifeRow)

            let diagRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
            let bugBtn = gtk_button_new_with_label("Copy Bug Report")!
            onClicked(bugBtn) { [weak self] in self?.copyBugReport() }
            let exportBtn = gtk_button_new_with_label("Export Diagnostics")!
            onClicked(exportBtn) { [weak self] in self?.exportDiagnostics() }
            let refLog = gtk_button_new_with_label("Refresh Log")!
            onClicked(refLog) { [weak self] in self?.refreshSerialLog() }
            gtk_box_append(UnsafeMutableRawPointer(diagRow).assumingMemoryBound(to: GtkBox.self), bugBtn)
            gtk_box_append(UnsafeMutableRawPointer(diagRow).assumingMemoryBound(to: GtkBox.self), exportBtn)
            gtk_box_append(UnsafeMutableRawPointer(diagRow).assumingMemoryBound(to: GtkBox.self), refLog)
            gtk_box_append(vb, diagRow)

            let logLbl = gtk_label_new("")!
            self.serialLogLabel = logLbl
            ltg_add_css_class(logLbl, "lt-mono")
            gtk_widget_set_halign(logLbl, GTK_ALIGN_START)
            ltg_label_set_wrap(logLbl, 1)
            gtk_box_append(vb, logLbl)

            ltg_scrolled_set_child(scroll, vbox)
            return scroll
        }

        // MARK: - Add Device / Storage / Settings Pages

        func buildAddDevicePage() -> UnsafeMutablePointer<GtkWidget> {
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10)!
            gtk_widget_set_margin_top(vbox, 16)
            gtk_widget_set_margin_bottom(vbox, 16)
            gtk_widget_set_margin_start(vbox, 20)
            gtk_widget_set_margin_end(vbox, 20)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            let hdr = gtk_label_new("Add Virtual Device")!
            ltg_add_css_class(hdr, "title-2")
            gtk_widget_set_halign(hdr, GTK_ALIGN_START)
            gtk_box_append(vb, hdr)

            let expChk = gtk_check_button_new_with_label("Show experimental devices")!
            onCheck(expChk) { [weak self] on in
                self?.showExperimental = on
                self?.refreshAddDeviceList()
            }
            gtk_box_append(vb, expChk)

            let scroll = gtk_scrolled_window_new()!
            gtk_widget_set_vexpand(scroll, 1)
            let list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            self.addDeviceListBox = list
            ltg_scrolled_set_child(scroll, list)
            gtk_box_append(vb, scroll)

            refreshAddDeviceList()
            return vbox
        }

        func buildStoragePage() -> UnsafeMutablePointer<GtkWidget> {
            let scroll = gtk_scrolled_window_new()!
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12)!
            gtk_widget_set_margin_top(vbox, 16)
            gtk_widget_set_margin_bottom(vbox, 16)
            gtk_widget_set_margin_start(vbox, 20)
            gtk_widget_set_margin_end(vbox, 20)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            let hdr = gtk_label_new("Storage")!
            ltg_add_css_class(hdr, "title-2")
            gtk_widget_set_halign(hdr, GTK_ALIGN_START)
            gtk_box_append(vb, hdr)

            let summary = gtk_label_new("Calculating…")!
            self.storageSummaryLabel = summary
            gtk_widget_set_halign(summary, GTK_ALIGN_START)
            gtk_box_append(vb, summary)

            let actRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
            let refBtn = gtk_button_new_with_label("Refresh")!
            onClicked(refBtn) { [weak self] in self?.refreshStorage() }
            let cleanApps = gtk_button_new_with_label("Remove Cached Apps")!
            onClicked(cleanApps) { [weak self] in
                guard let self else { return }
                let n = CrossPlatformStorageActions.removeCachedApps(in: self.stateRoot)
                self.setStatus("Removed \(n) cached .ipa file(s)")
                self.refreshStorage()
            }
            gtk_box_append(UnsafeMutableRawPointer(actRow).assumingMemoryBound(to: GtkBox.self), refBtn)
            gtk_box_append(UnsafeMutableRawPointer(actRow).assumingMemoryBound(to: GtkBox.self), cleanApps)
            gtk_box_append(vb, actRow)

            let itemsBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6)!
            self.storageItemsBox = itemsBox
            gtk_box_append(vb, itemsBox)

            ltg_scrolled_set_child(scroll, vbox)
            return scroll
        }

        func buildSettingsPage() -> UnsafeMutablePointer<GtkWidget> {
            let scroll = gtk_scrolled_window_new()!
            let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12)!
            gtk_widget_set_margin_top(vbox, 16)
            gtk_widget_set_margin_bottom(vbox, 16)
            gtk_widget_set_margin_start(vbox, 20)
            gtk_widget_set_margin_end(vbox, 20)
            let vb = UnsafeMutableRawPointer(vbox).assumingMemoryBound(to: GtkBox.self)

            let hdr = gtk_label_new("Settings")!
            ltg_add_css_class(hdr, "title-2")
            gtk_widget_set_halign(hdr, GTK_ALIGN_START)
            gtk_box_append(vb, hdr)

            func addToggle(_ title: String, initial: Bool, onChange: @escaping (Bool) -> Void) {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10)!
                let lbl = gtk_label_new(title)!
                gtk_widget_set_hexpand(lbl, 1)
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                let sw = gtk_switch_new()!
                ltg_switch_set_active(sw, initial ? 1 : 0)
                onSwitch(sw, onChange)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), lbl)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), sw)
                gtk_box_append(vb, row)
            }

            addToggle("Automatic clipboard sync", initial: settings.clipboardSyncMode == "automatic") {
                [weak self] on in
                guard let self else { return }
                self.settings.clipboardSyncMode = on ? "automatic" : "onPaste"
                self.settings.save(to: self.stateRoot)
            }
            addToggle("Hardware keyboard", initial: settings.hardwareKeyboard) { [weak self] on in
                guard let self else { return }
                self.settings.hardwareKeyboard = on
                self.settings.save(to: self.stateRoot)
                self.activeSession?.setHardwareKeyboard(on)
            }
            addToggle("Use ANGLE renderer", initial: settings.useANGLE) { [weak self] on in
                guard let self else { return }
                self.settings.useANGLE = on
                self.settings.save(to: self.stateRoot)
            }
            addToggle("Verbose boot (-v)", initial: settings.verboseBoot) { [weak self] on in
                guard let self else { return }
                self.settings.verboseBoot = on
                self.settings.save(to: self.stateRoot)
            }
            addToggle("Enable GDB debug port (1234)", initial: settings.debugPortEnabled) { [weak self] on in
                guard let self else { return }
                self.settings.debugPortEnabled = on
                self.settings.save(to: self.stateRoot)
            }

            let restoreBtn = gtk_button_new_with_label("Restore Defaults")!
            gtk_widget_set_halign(restoreBtn, GTK_ALIGN_START)
            onClicked(restoreBtn) { [weak self] in
                guard let self else { return }
                self.settings = .defaults
                self.settings.save(to: self.stateRoot)
                self.setStatus("Restored default settings")
            }
            gtk_box_append(vb, restoreBtn)

            let helpHdr = gtk_label_new("Help & Shortcuts")!
            ltg_add_css_class(helpHdr, "heading")
            gtk_widget_set_halign(helpHdr, GTK_ALIGN_START)
            gtk_box_append(vb, helpHdr)
            for sec in CrossPlatformHelp.sections {
                let lbl = gtk_label_new("\(sec.title)\n\(sec.body)")!
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                ltg_label_set_wrap(lbl, 1)
                gtk_box_append(vb, lbl)
            }

            let aboutHdr = gtk_label_new("About Light Touch")!
            ltg_add_css_class(aboutHdr, "heading")
            gtk_widget_set_halign(aboutHdr, GTK_ALIGN_START)
            gtk_box_append(vb, aboutHdr)
            let about = gtk_label_new(CrossPlatformHelp.aboutText)!
            gtk_widget_set_halign(about, GTK_ALIGN_START)
            ltg_label_set_wrap(about, 1)
            gtk_box_append(vb, about)

            ltg_scrolled_set_child(scroll, vbox)
            return scroll
        }

        // MARK: - Reactive UI Refresh

        func refreshAllUI() {
            refreshSidebar()
            refreshHeader()
            refreshInstalledAppsUI()
            refreshAdvancedUI()
            if let entry = selectedEntry, lastStoreDeviceID != entry.id {
                lastStoreDeviceID = entry.id
                let isIPad = entry.productType.lowercased().contains("ipad")
                storeModel = LegacyStoreModel(
                    productType: entry.productType,
                    iosVersion: entry.version,
                    marketingName: libraryModel.displayName(for: entry),
                    isIPad: isIPad
                )
                searchLegacyStore(query: "")
            }
        }

        func refreshHeader() {
            guard let hb = headerBar else { return }
            if let entry = selectedEntry {
                let name = libraryModel.displayName(for: entry)
                let sub = "iOS \(entry.version) (\(entry.build))"
                ltg_header_bar_set_title(hb, name, sub)
            } else {
                ltg_header_bar_set_title(hb, "Light Touch", "iOS Emulator")
            }
        }

        func refreshSidebar() {
            guard let list = sidebarListBox else { return }
            ltg_clear_box(list)
            let listPtr = UnsafeMutableRawPointer(list).assumingMemoryBound(to: GtkBox.self)
            for entry in libraryModel.entries {
                let running = sessions[entry.id]?.isRunning ?? false
                let rawName = libraryModel.displayName(for: entry)
                let shortName = rawName.count > 22 ? String(rawName.prefix(21)) + "…" : rawName
                let label = running ? "● \(shortName)" : shortName
                let btn = gtk_button_new_with_label(label)!
                if entry.id == selectedDeviceID {
                    ltg_add_css_class(btn, "suggested-action")
                }
                let eid = entry.id
                onClicked(btn) { [weak self] in
                    self?.selectedDeviceID = eid
                    self?.switchPage("device")
                    self?.refreshAllUI()
                }
                gtk_box_append(listPtr, btn)
            }
        }

        func refreshAddDeviceList() {
            guard let list = addDeviceListBox else { return }
            ltg_clear_box(list)
            let listPtr = UnsafeMutableRawPointer(list).assumingMemoryBound(to: GtkBox.self)
            let entries = catalog.entries.filter { showExperimental || DeviceCreationModel.isStable($0) }
            for entry in entries.prefix(24) {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
                let lbl = gtk_label_new("\(entry.productType) — iOS \(entry.version) (\(entry.build))")!
                gtk_widget_set_hexpand(lbl, 1)
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                let addBtn = gtk_button_new_with_label("Add")!
                let eid = entry.id
                onClicked(addBtn) { [weak self] in
                    guard let self else { return }
                    self.libraryModel.add([eid])
                    self.selectedDeviceID = eid
                    self.switchPage("device")
                    self.refreshAllUI()
                }
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), lbl)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), addBtn)
                gtk_box_append(listPtr, row)
            }
        }

        func refreshInstalledAppsUI() {
            guard let box = installedAppsBox, let stLbl = installedStatusLabel else { return }
            ltg_clear_box(box)
            guard let s = activeSession else {
                ltg_label_set_text(stLbl, "Device stopped")
                return
            }
            let snap = s.snapshot
            ltg_label_set_text(
                stLbl, snap.appsStatus.isEmpty ? "No installed apps" : snap.appsStatus
            )
            if !snap.transferStatus.isEmpty {
                setStatus(snap.transferStatus)
            }
            if settings.clipboardSyncMode == "automatic", snap.guestClipboardSerial != 0,
                snap.guestClipboardSerial != lastGuestClipSerial,
                let clip = snap.guestClipboard, !clip.isEmpty, let win = window
            {
                lastGuestClipSerial = snap.guestClipboardSerial
                ltg_clipboard_set_text(win, clip)
            }
            let boxPtr = UnsafeMutableRawPointer(box).assumingMemoryBound(to: GtkBox.self)
            for app in snap.apps {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
                let lbl = gtk_label_new(app.name)!
                gtk_widget_set_hexpand(lbl, 1)
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                let openBtn = gtk_button_new_with_label("Open")!
                let bid = app.bundleID
                onClicked(openBtn) { [weak self] in self?.activeSession?.launchApp(bundleID: bid) }
                let rmBtn = gtk_button_new_with_label("Remove")!
                onClicked(rmBtn) { [weak self] in self?.activeSession?.uninstallApp(bundleID: bid) }
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), lbl)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), openBtn)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), rmBtn)
                gtk_box_append(boxPtr, row)
            }
        }

        func searchLegacyStore(query: String) {
            guard let model = storeModel else { return }
            model.query = query
            let prod = model.productType
            let osVer = model.iosVersion
            if let st = storeStatusLabel {
                ltg_label_set_text(st, "Searching…")
            }
            Task.detached { [weak self] in
                do {
                    let apps = try await CatalogClient.search(query, device: prod, os: osVer)
                    scheduleOnMain { self?.renderStoreResults(apps) }
                } catch {
                    let msg = error.localizedDescription
                    scheduleOnMain {
                        if let st = self?.storeStatusLabel {
                            ltg_label_set_text(st, "Store error: \(msg)")
                        }
                    }
                }
            }
        }

        func renderStoreResults(_ apps: [CatalogApp]) {
            guard let box = storeListBox, let st = storeStatusLabel else { return }
            ltg_clear_box(box)
            ltg_label_set_text(
                st, "\(apps.count) compatible apps"
            )
            let boxPtr = UnsafeMutableRawPointer(box).assumingMemoryBound(to: GtkBox.self)
            for app in apps.prefix(25) {
                let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
                let lbl = gtk_label_new(app.name)!
                gtk_widget_set_hexpand(lbl, 1)
                gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                let getBtn = gtk_button_new_with_label("Get")!
                let urlStr = app.downloadURL.absoluteString
                let appName = app.name
                onClicked(getBtn) { [weak self] in
                    self?.downloadAndInstallStoreApp(name: appName, urlString: urlStr)
                }
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), lbl)
                gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), getBtn)
                gtk_box_append(boxPtr, row)
            }
        }

        func downloadAndInstallStoreApp(name: String, urlString: String) {
            guard let session = activeSession, session.isRunning, let url = URL(string: urlString) else {
                setStatus("Boot a device before installing \(name)")
                return
            }
            setStatus("Downloading \(name)…")
            let appsDir = stateRoot.appendingPathComponent("Downloads/Apps", isDirectory: true)
            try? FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
            let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
            let dest = appsDir.appendingPathComponent("\(safe).ipa")
            Task.detached { [weak self] in
                do {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    try data.write(to: dest)
                    scheduleOnMain { self?.setStatus("Installing \(name)…") }
                    session.installIPA(at: dest, appName: name)
                } catch {
                    let msg = error.localizedDescription
                    scheduleOnMain { self?.setStatus("Download failed: \(msg)") }
                }
            }
        }

        func refreshAdvancedUI() {
            guard let lbl = advancedMetaLabel else { return }
            guard let entry = selectedEntry else {
                ltg_label_set_text(lbl, "No device selected")
                return
            }
            let snap = activeSession?.snapshot
            let agentStr =
                (snap?.agentAlive ?? false) ? "Connected" : ((snap?.isRunning ?? false) ? "Waiting" : "Offline")
            let txt = """
                Device: \(libraryModel.displayName(for: entry))
                Board: \(entry.board) (\(entry.build))
                Guest agent: \(agentStr)
                Frontmost: \(snap?.frontmostApp ?? "—")
                """
            ltg_label_set_text(lbl, txt)
        }

        func refreshSerialLog() {
            guard let lbl = serialLogLabel, let s = activeSession else { return }
            let text = s.tailSerialLog(maxBytes: 8192)
            ltg_label_set_text(
                lbl, text.isEmpty ? "(No serial output yet)" : text
            )
        }

        func toggleWalkCircle() {
            walkTimerActive.toggle()
            setStatus(walkTimerActive ? "Walking circle around Apple Park…" : "Walk circle stopped")
            if walkTimerActive {
                let box = TimerBox { [weak self] in
                    guard let self, self.walkTimerActive, let s = self.activeSession else { return false }
                    self.walkAngle += 0.2
                    let pt = CrossPlatformHelp.walkStep(
                        centerLat: 37.3349, centerLon: -122.0090, angleRadians: self.walkAngle)
                    let fix = String(format: "%.6f,%.6f,0,1.40,0.0,5", pt.lat, pt.lon)
                    Task.detached { _ = await s.modemSet(property: "gps-fix", value: fix) }
                    return true
                }
                _ = ltg_add_timer_ms(
                    1000,
                    { ptr in
                        guard let ptr else { return 0 }
                        return Unmanaged<TimerBox>.fromOpaque(ptr).takeUnretainedValue().fn() ? 1 : 0
                    }, Unmanaged.passRetained(box).toOpaque())
            }
        }

        func refreshStorage() {
            let report = CrossPlatformStorageActions.scan(stateRoot: stateRoot)
            if let lbl = storageSummaryLabel {
                let text = """
                    Total: \(CrossPlatformStorageActions.formatBytes(report.totalBytes))
                    Devices: \(CrossPlatformStorageActions.formatBytes(report.devicesBytes))  •  IPSWs: \(CrossPlatformStorageActions.formatBytes(report.ipswsBytes))  •  Cached Apps: \(CrossPlatformStorageActions.formatBytes(report.appsBytes))
                    State folder: \(stateRoot.path)
                    """
                ltg_label_set_text(lbl, text)
            }
            if let box = storageItemsBox {
                ltg_clear_box(box)
                let boxPtr = UnsafeMutableRawPointer(box).assumingMemoryBound(to: GtkBox.self)
                for item in report.items {
                    let row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8)!
                    let lbl = gtk_label_new("\(item.name) (\(item.formattedSize))")!
                    gtk_widget_set_hexpand(lbl, 1)
                    gtk_widget_set_halign(lbl, GTK_ALIGN_START)
                    let del = gtk_button_new_with_label("Delete")!
                    let p = item.path
                    onClicked(del) { [weak self] in
                        guard let self else { return }
                        if CrossPlatformStorageActions.deleteItem(at: p, within: self.stateRoot) {
                            self.refreshStorage()
                        }
                    }
                    gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), lbl)
                    gtk_box_append(UnsafeMutableRawPointer(row).assumingMemoryBound(to: GtkBox.self), del)
                    gtk_box_append(boxPtr, row)
                }
            }
        }

        // MARK: - Actions

        func saveScreenshot() {
            guard let data = lastFrameData, lastFrameW > 0, lastFrameH > 0 else {
                setStatus("No live frame to capture")
                return
            }
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Pictures", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let path = dir.appendingPathComponent("LightTouch-\(Int(Date().timeIntervalSince1970)).png").path
            let ok = data.withUnsafeBytes { buf -> Int32 in
                guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return ltg_save_bgra_png(base, Int32(lastFrameW), Int32(lastFrameH), Int32(rotationSteps), path)
            }
            setStatus(ok != 0 ? "Saved screenshot: \(path)" : "Screenshot failed")
        }

        func copyBugReport() {
            guard let win = window else { return }
            let e = selectedEntry
            let report = GuestAppTools.bugReportText(
                deviceName: e.map { libraryModel.displayName(for: $0) },
                board: e?.board,
                iosVersion: e?.version,
                build: e?.build
            )
            ltg_clipboard_set_text(win, report)
            setStatus("Copied bug report info to clipboard")
        }

        func exportDiagnostics() {
            guard let s = activeSession, let e = selectedEntry else {
                setStatus("Boot a device to export diagnostics")
                return
            }
            let dest = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("LightTouch-diagnostics-\(Int(Date().timeIntervalSince1970)).zip")
            setStatus("Exporting diagnostics…")
            let dispName = libraryModel.displayName(for: e)
            let osVer = e.version
            let bld = e.build
            Task.detached { [weak self] in
                do {
                    try await s.exportDiagnostics(
                        to: dest,
                        deviceName: dispName,
                        iosVersion: osVer,
                        build: bld
                    )
                    scheduleOnMain { self?.setStatus("Exported diagnostics: \(dest.path)") }
                } catch {
                    let msg = error.localizedDescription
                    scheduleOnMain { self?.setStatus("Export failed: \(msg)") }
                }
            }
        }

        func eraseSelectedDevice() {
            guard let id = selectedDeviceID else { return }
            stopSelectedDevice()
            let overlay = stateRoot.appendingPathComponent("Devices/\(id)", isDirectory: true)
            do {
                try GuestAppTools.eraseUserData(in: overlay)
                setStatus("Erased all content and settings")
            } catch {
                setStatus("Erase failed: \(error.localizedDescription)")
            }
        }

        func applyGuestPlistBool(domain: String, key: String, value: Bool) {
            guard let s = activeSession, let link = s.link else { return }
            Task.detached {
                let agent = GuestAgent(link: link, cache: s.agentCache)
                guard await GuestAppTools.ensureAwake(link: link, agent: agent, seconds: 10) else { return }
                let path = "/var/mobile/Library/Preferences/\(domain).plist"
                var dict =
                    (try? await agent.get(path, limit: 256 * 1024))
                    .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
                    ?? [:]
                dict[key] = value
                if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) {
                    try? await agent.put(path, mode: 0o644, data)
                    try? await agent.chown(501, 501, path)
                }
            }
        }

        // MARK: - Frame Pump & Rotation

        func redrawCachedFrame() {
            guard let pic = screenPicture, let data = lastFrameData, lastFrameW > 0, lastFrameH > 0 else { return }
            data.withUnsafeBytes { buf in
                guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                ltg_picture_set_bgra_rotated(pic, base, Int32(lastFrameW), Int32(lastFrameH), Int32(rotationSteps))
            }
        }

        func startFrameTimer() {
            let box = TimerBox { [weak self] in
                guard let self else { return false }
                if let s = self.activeSession, s.isRunning {
                    if let frame = s.copyLatestFrame() {
                        self.lastFrameData = frame.data
                        self.lastFrameW = frame.width
                        self.lastFrameH = frame.height
                        self.redrawCachedFrame()
                    }
                    if let sleepBox = self.sleepOverlayBox {
                        gtk_widget_set_visible(sleepBox, s.displaySleeping ? 1 : 0)
                    }
                } else if let sleepBox = self.sleepOverlayBox {
                    gtk_widget_set_visible(sleepBox, 0)
                }
                return true
            }
            _ = ltg_add_timer_ms(
                33,
                { ptr in
                    guard let ptr else { return 0 }
                    return Unmanaged<TimerBox>.fromOpaque(ptr).takeUnretainedValue().fn() ? 1 : 0
                }, Unmanaged.passRetained(box).toOpaque())
        }

        func gdkKeyvalToMacKeycode(_ keyval: UInt32) -> Int? {
            switch keyval {
            case 0xff0d: return 36  // Return
            case 0xff08: return 51  // BackSpace
            case 0xff1b: return 53  // Escape
            case 0xff09: return 48  // Tab
            case 0x0020: return 49  // Space
            case 0xff51: return 123  // Left
            case 0xff53: return 124  // Right
            case 0xff54: return 125  // Down
            case 0xff52: return 126  // Up
            default: return nil
            }
        }
    }

    // MARK: - Entry Point

    let args = CommandLine.arguments
    let autoBoot = args.contains("--auto-boot")
    var autoShot: String? = nil
    if let idx = args.firstIndex(of: "--screenshot"), idx + 1 < args.count {
        autoShot = args[idx + 1]
    }

    do {
        let controller = try LightTouchGTKApp(autoBoot: autoBoot, autoScreenshotPath: autoShot)
        // G_APPLICATION_NON_UNIQUE (32) works cleanly with or without a D-Bus session bus
        let app = adw_application_new("dev.lighttouch.LightTouchGTK", GApplicationFlags(rawValue: 32))!
        let rawCtrl = Unmanaged.passRetained(controller).toOpaque()
        ltg_connect_activate(
            UnsafeMutableRawPointer(app).assumingMemoryBound(to: GtkApplication.self),
            { gtkApp, ptr in
                guard let gtkApp, let ptr else { return }
                MainActor.assumeIsolated {
                    Unmanaged<LightTouchGTKApp>.fromOpaque(ptr).takeUnretainedValue().buildWindow(app: gtkApp)
                }
            }, rawCtrl)
        let rc = g_application_run(
            UnsafeMutableRawPointer(app).assumingMemoryBound(to: GApplication.self), 0, nil)
        exit(rc)
    } catch {
        print("LightTouchGTK fatal: \(error)")
        exit(1)
    }
#endif
