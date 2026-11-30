import CWinRT
import CWinUIHelper
import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchCore
import LightTouchPresentation
import Observation
import UWP
import WinAppSDK
import WinSDK
import WinUI
@_spi(WinRTImplements) import WindowsFoundation

// MARK: - Windows App SDK Bootstrapper (x64, unpackaged)

private typealias MddBootstrapInitialize2Fn =
    @convention(c) (
        UInt32, PCWSTR?, UInt64, UInt32
    ) -> HRESULT
private typealias MddBootstrapShutdownFn = @convention(c) () -> Void

private func initWindowsAppSDK() -> (HMODULE, MddBootstrapShutdownFn) {
    _ = RoInitialize(RO_INIT_SINGLETHREADED)
    let dllName = "Microsoft.WindowsAppRuntime.Bootstrap.dll"
    guard let mod = dllName.withCString(encodedAs: UTF16.self, LoadLibraryW) else {
        fatalError("Failed to load \(dllName) (GetLastError=\(GetLastError()))")
    }
    let initFn = unsafeBitCast(
        GetProcAddress(mod, "MddBootstrapInitialize2")!,
        to: MddBootstrapInitialize2Fn.self
    )
    let shutFn = unsafeBitCast(
        GetProcAddress(mod, "MddBootstrapShutdown")!,
        to: MddBootstrapShutdownFn.self
    )
    let hr = "".withCString(encodedAs: UTF16.self) { empty in
        initFn(0x0002_0007, empty, 0, 0)
    }
    if hr < 0 {
        fatalError("MddBootstrapInitialize2 failed: 0x\(String(UInt32(bitPattern: hr), radix: 16))")
    }
    return (mod, shutFn)
}

// MARK: - QEMU Embedded DLL Bridge (qemu-ios ABI 2.6)

private struct QemuDeviceInfoC {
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

private final class QemuLibrary: @unchecked Sendable {
    let module: HMODULE
    let main: QemuMainFn
    let deviceInfoAt: DeviceInfoAtFn
    let uiAttach: UIAttachFn
    let uiFrame: UIFrameFn
    let uiTouch: UITouchFn
    let uiButton: UIButtonFn

    init(dllPath: String, dllDir: String) throws {
        _ = dllDir.withCString(encodedAs: UTF16.self, SetDllDirectoryW)
        guard let h = dllPath.withCString(encodedAs: UTF16.self, LoadLibraryW) else {
            throw NSError(
                domain: "LightTouchWin", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "LoadLibraryW(\(dllPath)) failed (err=\(GetLastError()))"
                ])
        }
        self.module = h
        func load<T>(_ name: String, as type: T.Type) throws -> T {
            guard let ptr = GetProcAddress(h, name) else {
                throw NSError(
                    domain: "LightTouchWin", code: 2,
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

private final class QemuLaunchBox: @unchecked Sendable {
    let mainFn: QemuMainFn
    let argv: [String]
    init(mainFn: QemuMainFn, argv: [String]) {
        self.mainFn = mainFn
        self.argv = argv
    }
}

private let noopFrameReady: @convention(c) (UnsafeMutableRawPointer?) -> Void = { _ in }

private let qemuThreadProc: @convention(c) (LPVOID?) -> DWORD = { raw in
    guard let raw else { return 0 }
    let box = Unmanaged<QemuLaunchBox>.fromOpaque(raw).takeRetainedValue()
    var cStrings: [UnsafeMutablePointer<CChar>?] = []
    cStrings.reserveCapacity(box.argv.count + 1)
    for arg in box.argv { cStrings.append(_strdup(arg)) }
    cStrings.append(nil)
    defer { for p in cStrings { if let p { free(p) } } }
    let rc = cStrings.withUnsafeMutableBufferPointer { buf in
        box.mainFn(Int32(box.argv.count), buf.baseAddress!)
    }
    return DWORD(bitPattern: rc)
}

// MARK: - Live Boot Presentation State (paired with shared DeviceLibraryModel)

@MainActor @Observable
final class WinUISessionStatus {
    var statusText: String = "Ready — powered by LightTouchPresentation + LightTouchCore"
    var isBooting: Bool = false
    var frameCount: UInt64 = 0
    nonisolated init() {}
}

// MARK: - Native WinUI 3 Application Wired to Shared LightTouchPresentation

public final class LightTouchWinApp: Application {
    var libraryModel: DeviceLibraryModel?
    let sessionStatus = WinUISessionStatus()
    var observation: ObservationLoop?

    var mainWindow: Window?
    var titleBlock: TextBlock?
    var subtitleBlock: TextBlock?
    var statusBlock: TextBlock?
    var screenImage: Image?
    var bitmap: WriteableBitmap?
    var frameTimer: DispatcherTimer?

    fileprivate var qemu: QemuLibrary?
    var lastSeq: UInt64 = 0
    var frameWidth: Int32 = 320
    var frameHeight: Int32 = 480
    var pointerDown: Bool = false

    public override init() {
        super.init()
    }

    @MainActor
    func setupSharedModels(queue: WinAppSDK.DispatcherQueue?) {
        let stateRoot = URL(
            fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross\State\winui-library"#,
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        let catalogURL = URL(
            fileURLWithPath: #"C:\Users\shg\Developer\LightTouchCross\State\firmware-catalog.json"#
        )
        guard let catalog = try? FirmwareCatalog.load(from: catalogURL) else {
            sessionStatus.statusText = "Warning: firmware-catalog.json not found at \(catalogURL.path)"
            return
        }
        let library = DeviceLibrary(state: stateRoot)
        let host = DeviceSessionHost(library: library, catalog: catalog)
        let jobs = FirmwareJobs(
            catalog: catalog,
            library: library,
            presentError: { [weak self] msg in
                self?.sessionStatus.statusText = "Job error: \(msg)"
            }
        )
        let scheduler: ObservationLoop.Scheduler = { work in
            _ = try? queue?.tryEnqueue {
                MainActor.assumeIsolated { work() }
            }
        }
        let model = DeviceLibraryModel(
            host: host,
            jobs: jobs,
            defaults: .standard,
            schedule: scheduler
        )
        let creator = DeviceCreationModel(
            catalog: catalog,
            added: Set(model.entries.map(\.id)),
            downloaded: [],
            showsExperimental: false
        )
        var seedIDs: [String] = []
        if let n72 = catalog.entries.first(where: { $0.board == "n72ap" && $0.build == "7E18" }),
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
        self.sessionStatus.statusText =
            "Loaded \(catalog.entries.count) catalog firmwares · \(model.entries.count) sidebar devices"
    }

    @MainActor
    func bootLiveQemu() {
        guard !sessionStatus.isBooting else { return }
        let dllPath = #"C:\Users\shg\Developer\qemu-ios\build-win-angle\qemu-arm.dll"#
        let dllDir = #"C:\msys64\ucrt64\bin"#
        let basePath = #"C:\Users\shg\Developer\n72ap-7E18"#
        let overlayPath = #"C:\Users\shg\Developer\LightTouchCross\State\n72ap\overlay"#
        let norPath = overlayPath + #"\nor.bin"#
        let serialPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("LightTouchWin-serial-\(GetCurrentProcessId()).log").path
        do {
            let lib = try QemuLibrary(dllPath: dllPath, dllDir: dllDir)
            let bootrom = basePath + #"\bootrom_240_4"#
            let iBoot = basePath + #"\iBoot.bin"#
            let baseNor = basePath + #"\nor.bin"#
            let gidBlobs = basePath + #"\gid-blobs.bin"#
            let overlayNand = overlayPath + #"\nand"#
            let hw = lib.hardwareInfo(for: .n72)
            let machineName = hw?.machine ?? "iPod-Touch"
            _ = "IT_TVOUT_READY".withCString(encodedAs: UTF16.self) { k in
                "1".withCString(encodedAs: UTF16.self) { v in
                    SetEnvironmentVariableW(k, v)
                }
            }
            let machine =
                machineName
                + ",boot-args=amfi_allow_any_signature=1 cs_enforcement_disable=1 serial=3"
                + ",direct-iboot=\(iBoot),direct-llb="
                + ",bootrom=\(bootrom),nand=\(overlayNand),nor=\(baseNor)"
                + ",nor-rw=\(norPath)"
                + ",wifi=on,gid-blobs=\(gidBlobs),aes-uid=hardware"
            let netdev = BootRecipe.wifiNetdev(guestForward: "", restricted: false, localNetwork: false)
            print("LightTouchWin: starting qemu-arm.dll with machine=\(machine)")
            fflush(nil)
            let argv: [String] = [
                "LightTouchWin",
                "-M", machine,
                "-m", "128M",
                "-display", "none",
                "-no-shutdown",
                "-audio", "driver=sdl",
                "-serial", "file:\(serialPath)",
                "-netdev", netdev
            ]
            lib.uiAttach(noopFrameReady, nil)
            self.qemu = lib
            self.sessionStatus.isBooting = true
            self.sessionStatus.statusText =
                "Booting iPod touch 2G (iOS 3.1.3) live in WinUI 3…"

            let box = QemuLaunchBox(mainFn: lib.main, argv: argv)
            let raw = Unmanaged.passRetained(box).toOpaque()
            _ = CreateThread(nil, 16 * 1024 * 1024, qemuThreadProc, raw, 0, nil)

            let timer = DispatcherTimer()
            timer.interval = TimeSpan(duration: 160_000)  // 16 ms (~60 FPS)
            timer.tick.addHandler { [weak self] _, _ in
                MainActor.assumeIsolated { self?.pollFrame() }
            }
            try? timer.start()
            self.frameTimer = timer
        } catch {
            print("LightTouchWin: boot error \(error)")
            fflush(nil)
            sessionStatus.statusText = "Boot error: \(error.localizedDescription)"
        }
    }

    @MainActor
    func pollFrame() {
        guard let lib = qemu else { return }
        var pixels: UnsafeRawPointer? = nil
        var w: Int32 = 0
        var h: Int32 = 0
        var seq: UInt64 = 0
        guard lib.uiFrame(&pixels, &w, &h, &seq), let ptr = pixels, w > 0, h > 0, seq != lastSeq else {
            return
        }
        lastSeq = seq
        if bitmap == nil || w != frameWidth || h != frameHeight {
            frameWidth = w
            frameHeight = h
            let bmp = WriteableBitmap(w, h)
            self.bitmap = bmp
            self.screenImage?.source = bmp
        }
        if let bmp = bitmap, let buf = bmp.pixelBuffer, let dst = try? buf.buffer {
            let byteCount = Int(w * h * 4)
            _ = memcpy(dst, ptr, byteCount)
            var aIdx = 3
            while aIdx < byteCount {
                dst[aIdx] = 0xFF
                aIdx += 4
            }
            try? bmp.invalidate()
        }
        if sessionStatus.frameCount == 0 {
            sessionStatus.statusText =
                "Running iPod touch 2G (iOS 3.1.3) live — \(w)x\(h) BGRA · Shared LightTouchPresentation"
        }
        sessionStatus.frameCount += 1
    }

    func sendPointer(phase: Int32, args: PointerRoutedEventArgs?) {
        guard let lib = qemu, let img = screenImage, let args else { return }
        guard let pt = try? args.getCurrentPoint(img)?.position else { return }
        let w = img.actualWidth
        let h = img.actualHeight
        guard w > 0, h > 0 else { return }
        let nx = max(0.0, min(1.0, Double(pt.x) / w))
        let ny = max(0.0, min(1.0, Double(pt.y) / h))
        lib.uiTouch(0, phase, nx, ny)
    }

    @MainActor
    func tapButton(_ code: Int32, name: String) {
        guard let lib = qemu else {
            sessionStatus.statusText = "\(name) clicked (click Boot iOS 3.1.3 first)"
            return
        }
        lib.uiButton(code, true)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
            lib.uiButton(code, false)
        }
    }

    @_spi(WinRTImplements)
    public override func onLaunched(_ args: WinUI.LaunchActivatedEventArgs?) {
        MainActor.assumeIsolated {
            launchOnMainActor()
        }
    }

    @MainActor
    private func launchOnMainActor() {
        print("LightTouchWin: onLaunched start")
        fflush(nil)
        let window = Window()
        window.title = "Light Touch"
        self.mainWindow = window

        let queue = window.dispatcherQueue
        setupSharedModels(queue: queue)

        let root = StackPanel()
        root.orientation = .horizontal
        root.padding = Thickness(left: 16, top: 16, right: 16, bottom: 16)
        root.spacing = 16

        // Left sidebar powered by shared DeviceLibraryModel
        let sidebar = StackPanel()
        sidebar.width = 300
        sidebar.spacing = 8

        let title = TextBlock()
        title.fontSize = 18
        title.textWrapping = .wrap
        self.titleBlock = title
        sidebar.children.append(title)

        let subtitle = TextBlock()
        subtitle.fontSize = 12
        subtitle.textWrapping = .wrap
        self.subtitleBlock = subtitle
        sidebar.children.append(subtitle)

        let bootBtn = Button()
        bootBtn.content = "Boot iOS 3.1.3 (Live QEMU)"
        bootBtn.click.addHandler { [weak self] _, _ in
            MainActor.assumeIsolated { self?.bootLiveQemu() }
        }
        sidebar.children.append(bootBtn)

        let homeBtn = Button()
        homeBtn.content = "Home Button"
        homeBtn.click.addHandler { [weak self] _, _ in
            MainActor.assumeIsolated { self?.tapButton(0, name: "Home") }
        }
        sidebar.children.append(homeBtn)

        let powerBtn = Button()
        powerBtn.content = "Sleep / Wake"
        powerBtn.click.addHandler { [weak self] _, _ in
            MainActor.assumeIsolated { self?.tapButton(1, name: "Sleep/Wake") }
        }
        sidebar.children.append(powerBtn)

        if let libModel = libraryModel {
            for entry in libModel.entries {
                let lbl = libModel.label(for: entry)
                let btn = Button()
                btn.content = "\(lbl.title) · \(lbl.subtitle)"
                btn.click.addHandler { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        guard let self, let m = self.libraryModel else { return }
                        m.selectedEntryIDs = [entry.id]
                        if !self.sessionStatus.isBooting {
                            self.sessionStatus.statusText =
                                "Selected \(m.displayName(for: entry)) (\(entry.board))"
                        }
                    }
                }
                sidebar.children.append(btn)
            }
        }

        let status = TextBlock()
        status.fontSize = 12
        status.textWrapping = .wrap
        self.statusBlock = status
        sidebar.children.append(status)

        root.children.append(sidebar)

        // Right viewport: native WinUI 3 Image backed by WriteableBitmap
        let img = Image()
        img.width = 360
        img.height = 540
        img.stretch = .uniform
        let initialBmp = WriteableBitmap(320, 480)
        if let ibuf = initialBmp.pixelBuffer, let idst = try? ibuf.buffer {
            let count = 320 * 480
            for px in 0..<count {
                idst[px * 4 + 0] = 0x18
                idst[px * 4 + 1] = 0x18
                idst[px * 4 + 2] = 0x18
                idst[px * 4 + 3] = 0xFF
            }
            try? initialBmp.invalidate()
        }
        self.bitmap = initialBmp
        img.source = initialBmp
        img.pointerPressed.addHandler { [weak self] _, e in
            self?.pointerDown = true
            self?.sendPointer(phase: 0, args: e)
        }
        img.pointerMoved.addHandler { [weak self] _, e in
            guard self?.pointerDown == true else { return }
            self?.sendPointer(phase: 1, args: e)
        }
        img.pointerReleased.addHandler { [weak self] _, e in
            guard self?.pointerDown == true else { return }
            self?.pointerDown = false
            self?.sendPointer(phase: 2, args: e)
        }
        self.screenImage = img
        root.children.append(img)

        window.content = root

        // Wire shared LightTouchCore.ObservationLoop directly to WinAppSDK.DispatcherQueue!
        self.observation = ObservationLoop(
            schedule: { work in
                _ = try? queue?.tryEnqueue {
                    MainActor.assumeIsolated { work() }
                }
            },
            read: { [weak self] in
                guard let self else { return }
                let selected = self.libraryModel?.primarySelection
                _ = self.libraryModel?.stateRevision
                let titleText =
                    selected.map {
                        self.libraryModel?.label(for: $0).title ?? $0.board
                    } ?? "Light Touch"
                let subText =
                    self.sessionStatus.isBooting
                    ? "WinUI 3 · Shared LightTouchPresentation + LightTouchCore"
                    : (selected.map {
                        self.libraryModel?.label(for: $0).subtitle ?? ""
                    } ?? "WinUI 3 · Swift 6")
                self.titleBlock?.text = "Light Touch — \(titleText)"
                self.subtitleBlock?.text = subText
                self.statusBlock?.text = self.sessionStatus.statusText
            }
        )

        try! window.activate()
        print("LightTouchWin: activated with shared LightTouchPresentation, args=\(CommandLine.arguments)")
        fflush(nil)

        if CommandLine.arguments.contains("--boot") {
            bootLiveQemu()
        }
    }
}

@main
struct LightTouchWinEntry {
    static func main() {
        _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
        let (mod, shutdown) = initWindowsAppSDK()
        defer {
            shutdown()
            FreeLibrary(mod)
            RoUninitialize()
        }
        var app: LightTouchWinApp?
        try! Application.start { _ in
            app = LightTouchWinApp()
        }
        _ = app
    }
}
