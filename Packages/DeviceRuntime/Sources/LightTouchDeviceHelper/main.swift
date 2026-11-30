#if os(macOS)
    import Foundation
    print(
        "LightTouchDeviceHelper is only used on non-macOS platforms; macOS uses the signed LightTouchDevice bundle helper."
    )
    exit(0)
#else
    import DeviceRuntime
    import Dispatch
    import Foundation
    import HostRuntime
    import LTMLinkC

    // MARK: - QEMU C ABI (2.6)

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
    private typealias UITouch2Fn = @convention(c) (Int32, Double, Double) -> Void
    private typealias UIButtonFn = @convention(c) (Int32, Bool) -> Void
    private typealias UIKeyMacFn = @convention(c) (Int32, Bool) -> Void
    private typealias UIRotateFn = @convention(c) (Bool) -> Void
    private typealias UIAttitudeFn = @convention(c) (Double, Double, Int32) -> Void
    private typealias UIPasteFn = @convention(c) (UnsafePointer<CChar>) -> Void
    private typealias UIBatteryFn = @convention(c) (Int32, Int32) -> Bool
    private typealias UIUsbFn = @convention(c) (Bool) -> Bool
    private typealias UIIntFn = @convention(c) () -> Int32
    private typealias UIVoidFn = @convention(c) () -> Void

    private final class QemuLibrary: @unchecked Sendable {
        let path: String
        let handle: UnsafeMutableRawPointer
        let main: QemuMainFn
        let deviceInfoAt: DeviceInfoAtFn
        let uiAttach: UIAttachFn
        let uiFrame: UIFrameFn
        let uiTouch: UITouchFn
        let uiTouch2: UITouch2Fn?
        let uiButton: UIButtonFn
        let uiKeyMac: UIKeyMacFn?
        let uiRotate: UIRotateFn?
        let uiShake: UIVoidFn?
        let uiAttitude: UIAttitudeFn?
        let uiPaste: UIPasteFn?
        let uiBattery: UIBatteryFn?
        let uiUsbConnection: UIUsbFn?
        let uiSnapshotSave2: UIPasteFn?
        let uiSnapshotResume: UIVoidFn?
        let uiBacklightLevel: UIIntFn?
        let uiQuit: UIVoidFn?
        let uiPowerdown: UIVoidFn?
        let uiShutdown: UIVoidFn?
        let uiReset: UIVoidFn?
        let uiPause: UIVoidFn?
        let uiResume: UIVoidFn?

        init(path: String) throws {
            guard let h = ltm_dlopen(path) else {
                let err = String(cString: ltm_dlerror())
                throw NSError(
                    domain: "LightTouchDevice",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "dlopen(\(path)) failed: \(err)"]
                )
            }
            self.path = path
            self.handle = h
            func req<T>(_ name: String, as type: T.Type) throws -> T {
                guard let ptr = ltm_dlsym(h, name) else {
                    throw NSError(
                        domain: "LightTouchDevice",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Missing symbol \(name)"]
                    )
                }
                return unsafeBitCast(ptr, to: type)
            }
            func opt<T>(_ name: String, as type: T.Type) -> T? {
                guard let ptr = ltm_dlsym(h, name) else { return nil }
                return unsafeBitCast(ptr, to: type)
            }
            self.main = try req("qemu_ios_main", as: QemuMainFn.self)
            self.deviceInfoAt = try req("qemu_ios_device_info_at", as: DeviceInfoAtFn.self)
            self.uiAttach = try req("qemu_ios_ui_attach", as: UIAttachFn.self)
            self.uiFrame = try req("qemu_ios_ui_frame", as: UIFrameFn.self)
            self.uiTouch = try req("qemu_ios_ui_touch", as: UITouchFn.self)
            self.uiTouch2 = opt("qemu_ios_ui_touch2", as: UITouch2Fn.self)
            self.uiButton = try req("qemu_ios_ui_button", as: UIButtonFn.self)
            self.uiKeyMac = opt("qemu_ios_ui_key_mac", as: UIKeyMacFn.self)
            self.uiRotate = opt("qemu_ios_ui_rotate", as: UIRotateFn.self)
            self.uiShake = opt("qemu_ios_ui_shake", as: UIVoidFn.self)
            self.uiAttitude = opt("qemu_ios_ui_attitude", as: UIAttitudeFn.self)
            self.uiPaste = opt("qemu_ios_ui_paste", as: UIPasteFn.self)
            self.uiBattery = opt("qemu_ios_ui_battery", as: UIBatteryFn.self)
            self.uiUsbConnection = opt("qemu_ios_ui_usb_connection", as: UIUsbFn.self)
            self.uiSnapshotSave2 = opt("qemu_ios_snapshot_save2", as: UIPasteFn.self)
            self.uiSnapshotResume = opt("qemu_ios_snapshot_resume", as: UIVoidFn.self)
            self.uiBacklightLevel = opt("qemu_ios_ui_backlight_level", as: UIIntFn.self)
            self.uiQuit = opt("qemu_ios_ui_quit", as: UIVoidFn.self)
            self.uiPowerdown = opt("qemu_ios_ui_powerdown", as: UIVoidFn.self)
            self.uiShutdown = opt("qemu_ios_ui_shutdown", as: UIVoidFn.self)
            self.uiReset = opt("qemu_ios_ui_reset", as: UIVoidFn.self)
            self.uiPause = opt("qemu_ios_ui_pause", as: UIVoidFn.self)
            self.uiResume = opt("qemu_ios_ui_resume", as: UIVoidFn.self)
        }

        func hardwareInfo(for board: String?) -> DeviceInfo? {
            guard let board else { return nil }
            var i: Int32 = 0
            while let raw = deviceInfoAt(i) {
                let info = raw.assumingMemoryBound(to: QemuDeviceInfoC.self).pointee
                let b = info.board.map { String(cString: $0) } ?? ""
                if b == board {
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
                        panelMin: 0,
                        panelMaxWidth: 0,
                        panelMaxHeight: 0,
                        panelWidthStep: 0,
                        panelMaxPixels: 0
                    )
                }
                i += 1
            }
            return nil
        }
    }

    private final class HelperState: @unchecked Sendable {
        let shmPath: String
        let status: StatusBlock
        let writer: SharedFrameRingWriter
        let testEcho: Bool
        var qemu: QemuLibrary?
        var channel: LinkChannel<AppMessage, HelperMessage>?
        var lastSeq: UInt64 = 0
        var booted = false

        init(shmPath: String, status: StatusBlock, testEcho: Bool) {
            self.shmPath = shmPath
            self.status = status
            self.writer = SharedFrameRingWriter(status: status)
            self.testEcho = testEcho
        }

        func finishAndExit(_ code: Int32) -> Never {
            status[.exitCode] = UInt64(bitPattern: Int64(code))
            status[.qemuState] = QemuState.exited.rawValue
            channel?.send(.event(.qemuExited(code)))
            channel?.drain(timeout: 1)
            exit(code)
        }
    }

    private nonisolated(unsafe) let helperFrameReady: @convention(c) (UnsafeMutableRawPointer?) -> Void = { raw in
        guard let raw else { return }
        let state = Unmanaged<HelperState>.fromOpaque(raw).takeUnretainedValue()
        guard let qemu = state.qemu else { return }
        var pixels: UnsafeRawPointer? = nil
        var w: Int32 = 0
        var h: Int32 = 0
        var seq: UInt64 = 0
        guard qemu.uiFrame(&pixels, &w, &h, &seq), let ptr = pixels, w > 0, h > 0, seq != state.lastSeq else {
            return
        }
        state.lastSeq = seq
        _ = state.writer.publish(pixels: ptr, width: Int(w), height: Int(h), opaque: false)
        state.status[.uiReady] = 1
        state.status[.backlightLevel] = UInt64(bitPattern: Int64(qemu.uiBacklightLevel?() ?? -1))
        state.status.bumpHeartbeat()
    }

    // MARK: - Argument Parsing

    private func parseArgs() -> (stdioLink: Bool, shmPath: String?, board: String?, testEcho: Bool) {
        var stdioLink = false
        var shmPath: String?
        var board: String?
        var testEcho = ProcessInfo.processInfo.environment["LTM_HELPER_TEST_ECHO"] == "1"
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--stdio-link":
                stdioLink = true
            case "--shm":
                if i + 1 < args.count {
                    shmPath = args[i + 1]
                    i += 1
                }
            case "--board":
                if i + 1 < args.count {
                    board = args[i + 1]
                    i += 1
                }
            case "--test-echo":
                testEcho = true
            default:
                break
            }
            i += 1
        }
        return (stdioLink, shmPath, board, testEcho)
    }

    private func resolveQemuPath() -> String {
        if let env = ProcessInfo.processInfo.environment["LTM_QEMU_DYLIB"], !env.isEmpty {
            return env
        }
        #if os(Windows)
            let name = "qemu-arm.dll"
        #else
            let name = "libqemu-arm.so"
        #endif
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
        return exeDir.appendingPathComponent(name).path
    }

    // MARK: - Main

    ltm_set_stdio_binary()
    let parsed = parseArgs()
    guard parsed.stdioLink, let shmPath = parsed.shmPath else {
        FileHandle.standardError.write(
            Data("Usage: LightTouchDevice --stdio-link --shm <path> [--board <board>]\n".utf8))
        exit(2)
    }

    guard let region = SharedMemoryRegion(path: shmPath, create: false) else {
        FileHandle.standardError.write(Data("LightTouchDevice: failed to map shared memory \(shmPath)\n".utf8))
        exit(3)
    }
    let status = StatusBlock.initialize(in: region)
    private let state = HelperState(shmPath: shmPath, status: status, testEcho: parsed.testEcho)
    let queue = DispatchQueue(label: "LightTouchDevice.main")
    let done = DispatchSemaphore(value: 0)

    let linkOutFD = ltm_detach_link_stdout()
    let linkOutHandle =
        linkOutFD >= 0
        ? FileHandle(fileDescriptor: linkOutFD, closeOnDealloc: true)
        : FileHandle.standardOutput

    // Preload QEMU on the permanent main thread so its DLL/RCU constructor registers this thread
    // (never a transient libdispatch worker thread whose TLS destruction crashes util/rcu.c wait_for_readers).
    let preloadedQemuPath = resolveQemuPath()
    let preloadedQemuError: String?
    if !state.testEcho {
        do {
            state.qemu = try QemuLibrary(path: preloadedQemuPath)
            preloadedQemuError = nil
        } catch {
            preloadedQemuError = error.localizedDescription
        }
    } else {
        preloadedQemuError = nil
    }

    let bootLock = NSLock()
    nonisolated(unsafe) var pendingBootConfig: BootConfig? = nil

    let channel = LinkChannel<AppMessage, HelperMessage>(
        readHandle: FileHandle.standardInput,
        writeHandle: linkOutHandle,
        queue: queue,
        onMessage: { message in
            switch message {
            case .request(let id, let req):
                switch req {
                case .hello(let protoVersion, let board):
                    guard protoVersion == DeviceLinkWire.protocolVersion else {
                        state.channel?.send(.reply(id: id, .failure("protocol mismatch")))
                        return
                    }
                    if state.testEcho {
                        let info = HelperInfo(
                            protocolVersion: DeviceLinkWire.protocolVersion,
                            pid: ltm_current_pid(),
                            dylibPath: "test-echo",
                            dylibModified: 0,
                            buildID: "test-echo",
                            deviceInfo: nil,
                            storageProofValidation: true
                        )
                        state.status.bumpHeartbeat()
                        state.channel?.send(.reply(id: id, .hello(info)))
                        return
                    }
                    if let lib = state.qemu {
                        let attrs = try? FileManager.default.attributesOfItem(atPath: preloadedQemuPath)
                        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                        let info = HelperInfo(
                            protocolVersion: DeviceLinkWire.protocolVersion,
                            pid: ltm_current_pid(),
                            dylibPath: preloadedQemuPath,
                            dylibModified: mtime,
                            buildID: nil,
                            deviceInfo: lib.hardwareInfo(for: board ?? parsed.board),
                            storageProofValidation: true
                        )
                        state.status.bumpHeartbeat()
                        state.channel?.send(.reply(id: id, .hello(info)))
                    } else {
                        state.channel?.send(
                            .reply(id: id, .failure(preloadedQemuError ?? "QEMU library failed to load")))
                    }

                case .boot(let config):
                    guard !state.booted else {
                        state.channel?.send(.reply(id: id, .failure("already booted")))
                        return
                    }
                    state.booted = true
                    if state.testEcho {
                        // Publish one synthetic 4x4 BGRA test frame so tests can verify the ring end-to-end.
                        let pixels = [UInt32](repeating: 0xFF11_2233, count: 16)
                        pixels.withUnsafeBytes { buf in
                            if let base = buf.baseAddress {
                                _ = state.writer.publish(pixels: base, width: 4, height: 4, opaque: true)
                            }
                        }
                        state.status[.uiReady] = 1
                        state.status[.qemuState] = QemuState.running.rawValue
                        state.status.bumpHeartbeat()
                        state.channel?.send(.reply(id: id, .ok(true)))
                        return
                    }
                    guard state.qemu != nil else {
                        state.channel?.send(.reply(id: id, .failure("QEMU library not loaded")))
                        return
                    }
                    bootLock.withLock { pendingBootConfig = config }
                    state.channel?.send(.reply(id: id, .ok(true)))
                    done.signal()

                case .battery(let percent, let charging):
                    let ok = state.qemu?.uiBattery?(Int32(percent), Int32(charging)) ?? false
                    state.channel?.send(.reply(id: id, .ok(ok)))

                case .usbConnection(let connected):
                    let ok = state.qemu?.uiUsbConnection?(connected) ?? false
                    state.channel?.send(.reply(id: id, .ok(ok)))

                default:
                    state.channel?.send(.reply(id: id, .ok(false)))
                }

            case .command(let cmd):
                switch cmd {
                case .touch(let slot, let phase, let x, let y):
                    if slot == 1, let t2 = state.qemu?.uiTouch2 {
                        t2(Int32(phase), x, y)
                    } else {
                        state.qemu?.uiTouch(Int32(slot), Int32(phase), x, y)
                    }
                case .touch2(let phase, let x, let y):
                    if let t2 = state.qemu?.uiTouch2 {
                        t2(Int32(phase), x, y)
                    } else {
                        state.qemu?.uiTouch(1, Int32(phase), x, y)
                    }
                case .button(let button, let down):
                    state.qemu?.uiButton(Int32(button), down)
                case .key(let macKeyCode, let down):
                    state.qemu?.uiKeyMac?(Int32(macKeyCode), down)
                case .rotate(let clockwise):
                    state.qemu?.uiRotate?(clockwise)
                case .shake:
                    state.qemu?.uiShake?()
                case .attitude(let pitch, let roll, let pose):
                    state.qemu?.uiAttitude?(pitch, roll, Int32(pose))
                case .paste(let text):
                    text.withCString { state.qemu?.uiPaste?($0) }
                case .snapshotSave(let path):
                    path.withCString { state.qemu?.uiSnapshotSave2?($0) }
                case .snapshotResume:
                    state.qemu?.uiSnapshotResume?()
                case .machine(let op):
                    switch op {
                    case .quit:
                        if state.testEcho {
                            state.finishAndExit(0)
                        } else if let q = state.qemu?.uiQuit {
                            q()
                        } else {
                            state.finishAndExit(0)
                        }
                    case .powerdown:
                        state.qemu?.uiPowerdown?()
                    case .shutdown:
                        (state.qemu?.uiShutdown ?? state.qemu?.uiPowerdown)?()
                    case .reset:
                        state.qemu?.uiReset?()
                    case .pause:
                        state.qemu?.uiPause?()
                    case .resume:
                        state.qemu?.uiResume?()
                    }
                default:
                    break
                }
            }
        },
        onClose: { _ in
            if state.booted, let q = state.qemu?.uiQuit {
                q()
            }
            done.signal()
        }
    )
    state.channel = channel
    done.wait()
    if let config = bootLock.withLock({ pendingBootConfig }), let lib = state.qemu {
        for (k, v) in config.environment {
            ltm_set_env(k, v)
        }
        state.status[.qemuState] = QemuState.running.rawValue
        let opaque = Unmanaged.passUnretained(state).toOpaque()
        lib.uiAttach(helperFrameReady, opaque)
        // Poll backlight level every 200ms so display sleep is detected even after LCD stops producing frames
        Thread.detachNewThread {
            while state.booted {
                state.status[.backlightLevel] = UInt64(bitPattern: Int64(lib.uiBacklightLevel?() ?? -1))
                state.status.bumpHeartbeat()
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        let argv = config.argv
        var cStrings: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cStrings.append(nil)
        let rc = cStrings.withUnsafeMutableBufferPointer { buf in
            lib.main(Int32(argv.count), buf.baseAddress!)
        }
        for p in cStrings { free(p) }
        state.finishAndExit(rc)
    }
    exit(0)
#endif
