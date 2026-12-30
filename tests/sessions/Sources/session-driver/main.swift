import ArgumentParser
import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import IOSurface
import LightTouchCore
import SessionKit

@testable import LightTouchCore

// Stands in for the app in `sessions` (Sources/sessions): devices booted in their own LightTouchDevice helpers through
// the app's own DeviceSessionProcess and BootRecipe, each with its own usbmuxd (USBMux's flags), every
// libimobiledevice call through the app's DeviceServices and its one DeviceGate. JSON lines on stdout; `sessions`
// judges them.
//
//   session-driver CONFIG.json
//
// config: {helper, requirement, usbmuxd, ipa, bundleID, work, files, ipodBase, ipadBase, ipadItpack?, single?, proxy?, …}
// Without a mode: two devices at once (`sessions pair`); with `single`, one prepared device (single.swift); with
// `proxy`, the web proxy (proxy.swift). `ipadItpack` boots the iPad with the app's composed offer.

nonisolated struct Config: Decodable {
    var helper: String, usbmuxd: String, ipa: String, bundleID: String
    var requirement: String?
    /// Same stopped-storage worker used by the GUI before helper lease acquisition.
    var firmwarekit: String?
    var work: String, files: String, ipodBase: String, ipadBase: String
    /// The app's armv7.itpack: the iPad boots with the offer EmulatorController composes from it.
    var ipadItpack: String?
    var single: SingleConfig?
    /// The web proxy's certificate trusted through the guest agent, no profile screen (proxy.swift).
    var proxy: ProxyConfig?
    /// Every feature the app offers, on the app's own controller (features.swift).
    var features: FeaturesConfig?
    /// The driver's own deadline in seconds (default 560; 6.x/7.x and --reboot need more).
    var timeout: Double?
    /// Hello/lease followed by a preparation error; never sends a boot request.
    var preparationFailure: Bool?
    /// Actual helper lease admission/refusal at hello; never sends a boot request.
    var leaseAdmission: Bool?
    /// Actual spawned helper killed before hello/configure; never boots a guest.
    var killBeforeBoot: Bool?
}

TextReader.serveChild()  // a screen read's child process (TextReader): reads, prints and exits
let t0 = Date()
nonisolated func emit(_ event: String, _ fields: [String: Any] = [:]) {
    var object = fields
    object["event"] = event
    object["t"] = (Date().timeIntervalSince(t0) * 10).rounded() / 10
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}
nonisolated func logEvent(_ message: String, _ arguments: CVarArg...) { emit("log", ["message": message]) }
/// Devices whose serial log must reach disk before a failing exit (the capture flushes on finish).
@MainActor var liveDevices: [Device] = []
func fail(_ why: String) -> Never {
    emit("fail", ["why": why])
    MainActor.assumeIsolated {
        for d in liveDevices {
            d.process?.kill()
            d.serial?.finish()
        }
    }
    exit(1)
}

/// Whether `pid` runs under a sandbox (libsystem_sandbox's sandbox_check with no operation).
func sandboxCheck(_ pid: pid_t) -> Bool {
    typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check") else { return false }
    return unsafeBitCast(symbol, to: Check.self)(pid, nil, 0) != 0
}

struct Options: ParsableArguments {
    @Argument(help: "The run's configuration, as JSON (sessions writes it).") var config: String
}
let config = try! JSONDecoder().decode(
    Config.self,
    from: Data(contentsOf: URL(fileURLWithPath: Options.parseOrExit().config))
)
// The app's own Bundled answers from these: state, logs and work under the run's directory, the SecureROMs from `files`.
setenv("LTM_STATE_DIR", config.work, 1)
setenv("LTM_FILES", config.files, 1)
let work = URL(fileURLWithPath: config.work)
// The helper's signature decides the rendezvous name and where the sockets go (HelperSandbox), as in the app.
HelperSandbox.use(helper: URL(fileURLWithPath: config.helper))
// `sessions` looks for this line in the real app.log afterwards: it must land in the run's own Logs.
logEvent("session-driver: \(config.work)")

// MARK: - usbmuxd, as USBMux starts it

final class Mux {
    let clientSocket: String, guestAddress: String
    let process = Process()
    /// Whether the daemon runs in the services worker's sandbox (USBMux.command).
    let sandboxed: Bool
    init(name: String) throws {
        // As USBMux.start: both ends Unix sockets in the per-user temporary directory, or with the services worker
        // under the App Sandbox in its group's container, and the daemon in the worker's sandbox.
        let worker = HostServiceResources.executable
        let session = USBMux.Session.make(sandboxed: worker.map(ServicesSandbox.isSandboxed) ?? false).session
        clientSocket = session.clientSocket
        guestAddress = session.guestAddress
        let conf = work.appendingPathComponent("\(name)/usbmuxd-conf")
        try FileManager.default.createDirectory(at: conf, withIntermediateDirectories: true)
        let command = USBMux.command(
            binary: config.usbmuxd,
            worker: worker,
            clientSocket: String(clientSocket.dropFirst("UNIX:".count)),
            conf: conf.path
        )
        sandboxed = command.grants != nil
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = ProcessInfo.processInfo.environment.merging([
            "USBMUXD_QEMU_ADDR": guestAddress, "USBMUXD_QEMU_DELAY": "0"
        ]) { $1 }
        let log =
            FileHandle(forWritingAtPath: work.appendingPathComponent("\(name)/usbmuxd.log").path)
            ?? {
                FileManager.default.createFile(
                    atPath: work.appendingPathComponent("\(name)/usbmuxd.log").path,
                    contents: nil
                )
                return FileHandle(forWritingAtPath: work.appendingPathComponent("\(name)/usbmuxd.log").path)!
            }()
        log.seekToEndOfFile()
        process.standardOutput = log
        process.standardError = log
        let grants = Pipe()
        process.standardInput = grants
        try process.run()
        if let wanted = command.grants {
            let (data, refused) = SandboxExtension.standardInput(wanted, for: process.processIdentifier)
            if !refused.isEmpty { emit("usbmuxd-grants-refused", ["device": name, "paths": refused]) }
            grants.fileHandleForWriting.write(data)
        }
        try grants.fileHandleForWriting.close()
        try "\(process.processIdentifier)\n".appendLine(to: work.appendingPathComponent("pids"))
        emit(
            "usbmuxd",
            ["device": name, "pid": process.processIdentifier, "client": clientSocket, "guest": guestAddress]
        )
    }
    func stop() {
        process.terminate()
        process.waitUntilExit()
        for path in [String(clientSocket.dropFirst("UNIX:".count)), guestAddress] { unlink(path) }
        // the services container's pid folder (ServicesSandbox.socketFolder), once it is empty
        if sandboxed { rmdir((guestAddress as NSString).deletingLastPathComponent) }
    }
}

extension String {
    func appendLine(to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile()
        h.write(Data(utf8))
        try h.close()
    }
}

// MARK: - One device

@MainActor final class Device {
    let name: String
    let profile: Board
    var process: DeviceSessionProcess!
    private var processLog: ProcessLogCapture?
    var mux: Mux!
    private var serviceSession = UUID()
    var serial: SerialLogCapture?
    /// The app's serial watch (EmulatorController.openSerialLog): phrases and what to do on the first sight.
    var serialWatch: (phrases: [String], onMatch: @Sendable (String) -> Void)?
    var deaths: [String] = []
    private(set) var preparationError: String?
    private(set) var bootError: String?
    private(set) var helloPID: pid_t?
    /// When this boot's admission ended (it may migrate the storage for minutes); the lit timer starts here.
    private(set) var admitted: Date?
    /// The prepared base (firmwarekit create output) this device boots; read only.
    let base: URL
    /// DeviceWebProxy.forward's guestfwd, appended to the wifi netdev, and the proxy the helper serves (proxy.swift).
    var netdevExtra: String?
    var webProxy: WebProxyEndpoint?
    /// The device's Attach to Local Network, off as the app's default (BootRecipe.wifiNetdev's lan=off).
    var localNetwork = false
    /// wifi0 under slirp's restrict from boot (5.x Setup offline): only the guestfwd answers.
    var restricted = false
    /// The device record's free-form `panel` ("WxH" as it scans), as EmulatorController boots with it.
    var panel: String?
    /// Settings ▸ General's experimental ANGLE renderer (PreparedDeviceBoot's angle).
    var angle = false
    init(name: String, profile: Board, base: URL) {
        self.name = name
        self.profile = profile
        self.base = base
    }
    var dir: URL { work.appendingPathComponent(name) }
    /// The app's own controller, where it runs the device (`features`): this driver's gestures and shots on its helper.
    private(set) var controller: EmulatorController?
    init(controller: EmulatorController) {
        name = controller.profile.rawValue
        profile = controller.profile
        base = controller.instance.paths.base
        self.controller = controller
        process = controller.process?.process
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    /// An app device (`sessions single --managed`: State/Devices/<uuid> under the run's state, LTM_STATE_DIR): each
    /// boot is admitted, built and offered from its record as a Start is (EmulatorController: FirmwareTool.admitStart,
    /// DeviceInstance.preparedBoot, the record's `guest`). nil: the base booted directly on `dir`'s overlay.
    var instance: DeviceInstance?
    /// The managed admission's storage proof, which the helper checks before it boots.
    private var proof: StorageBootProof?

    /// The same runtime boot preparation as the GUI, with explicit test paths and no audio.
    func boot(generation: Int, guestPackage: String? = nil) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        serviceSession = UUID()
        preparationError = nil
        bootError = nil
        helloPID = nil
        admitted = nil
        mux = try Mux(name: name)
        serial = try SerialLogCapture(
            url: dir.appendingPathComponent("serial.log"),
            temporaryRoot: work,
            watch: serialWatch?.phrases ?? [],
            onMatch: serialWatch?.onMatch ?? { @Sendable _ in }
        )
        // Preparation runs after hello, when the helper owns the storage lease.
        func configuration(_ hardware: DeviceInfo?) throws -> BootConfig {
            var offer = guestPackage
            let bootrom = BootRecipe.bootrom(profile.bootrom, filesRoot: Self.files)
            let prepared: PreparedDeviceBoot
            if var instance {
                // the admitted record (a stopped edit publishes a generation whose storage is under generations/<id>)
                if let panel { instance.panel = panel }
                prepared = try instance.preparedBoot(board: profile, bootrom: bootrom)
            } else {
                let nor =
                    !profile.isKBoot
                        || FileManager.default.fileExists(atPath: base.appendingPathComponent("nor.bin").path)
                    ? dir.appendingPathComponent("nor.bin") : nil
                prepared = try PreparedDeviceBoot.prepare(
                    board: profile,
                    base: base,
                    overlay: dir.appendingPathComponent("overlay"),
                    writableNOR: nor,
                    storageKey: nil,
                    bootrom: bootrom,
                    panel: panel
                )
            }
            if profile.isKBoot { offer = try iPadOffer(base: base) }
            let netdev =
                profile.isKBoot
                ? netdevExtra.map {
                    BootRecipe.wifiNetdev(guestForward: $0, restricted: restricted, localNetwork: localNetwork)
                }
                : BootRecipe.wifiNetdev(
                    guestForward: netdevExtra ?? "",
                    restricted: restricted,
                    localNetwork: localNetwork
                )
            var boot = try prepared.configuration(
                hardware: hardware,
                bootArgs: "amfi_allow_any_signature=1 cs_enforcement_disable=1",
                usbAddress: mux.guestAddress,
                wifi: true,
                guestPackage: offer,
                serial: serial!.argument,
                audio: ["-audio", config.single?.audioWAV.map { "driver=wav,path=\($0)" } ?? "driver=none"],
                netdev: netdev,
                webProxy: webProxy,
                angle: angle
            )
            boot.storageProof = proof
            return boot
        }
        try instance?.checkBootPaths()
        processLog = try ProcessLogCapture(url: dir.appendingPathComponent("native.log"))
        let process = makeProcess(
            profile: profile,
            log: processLog!,
            lease: instance?.paths.lease ?? dir.appendingPathComponent("work/lease"),
            helper: URL(fileURLWithPath: Self.helper),
            requirement: Self.requirement
        )
        self.process = process
        process.onDeath = { [weak self] reason in
            let text = self?.process.deathReason ?? "unknown"
            self?.processLog?.flush()
            self?.deaths.append(text)
            emit("death", ["device": self?.name ?? "?", "reason": text, "generation": generation])
        }
        if !liveDevices.contains(where: { $0 === self }) { liveDevices.append(self) }
        let started = Date()
        process.start(
            { info in
                self.helloPID = info.pid
                // The helper runs sandboxed exactly when its signature says so (the release boot checks rely on it).
                let sandboxed = sandboxCheck(info.pid)
                emit("sandbox", ["device": self.name, "sandboxed": sandboxed])
                if sandboxed != HelperSandbox.enabled {
                    fail("the helper is \(sandboxed ? "" : "not ")sandboxed but its signature says otherwise")
                }
                // usbmuxd too, in the services worker's sandbox exactly when the worker's signature asks for one
                if let mux = self.mux {
                    // a first reading may come before the worker's exec into usbmuxd has its sandbox (SandboxReading)
                    let muxed = SandboxReading.settled(expected: mux.sandboxed) {
                        sandboxCheck(mux.process.processIdentifier)
                    }
                    emit("usbmuxd-sandbox", ["device": self.name, "sandboxed": muxed])
                    if muxed != mux.sandboxed {
                        fail("usbmuxd is \(muxed ? "" : "not ")sandboxed but the services worker's says otherwise")
                    }
                }
                emit(
                    "hello",
                    [
                        "device": self.name, "pid": info.pid, "dylib": info.dylibPath, "build": info.buildID ?? "",
                        "width": info.deviceInfo?.screenWidth ?? 0, "height": info.deviceInfo?.screenHeight ?? 0
                    ]
                )
                do { return try configuration(info.deviceInfo) } catch {
                    self.preparationError = "\(error)"
                    emit("configurationFailed", ["device": self.name, "error": self.preparationError!])
                    return nil
                }
            },
            preparation: {
                // This explicit fixture tests a missing boot configuration after
                // real hello/lease, independently of stopped-format admission.
                if config.preparationFailure == true {
                    self.admitted = Date()
                    return
                }
                let executable = URL(fileURLWithPath: config.firmwarekit ?? Self.helper)
                let worker =
                    config.firmwarekit == nil
                    ? executable.deletingLastPathComponent().appendingPathComponent("firmwarekit") : executable
                guard FileManager.default.isExecutableFile(atPath: worker.path) else {
                    throw DeviceError.preflight("firmwarekit boot admission worker missing: \(worker.path)")
                }
                let report: FirmwareWire.BootAdmission
                if let instance = self.instance {
                    let admitted = try await FirmwareTool.admitStart(
                        instance,
                        executable: worker,
                        log: self.dir.appendingPathComponent("firmwarekit.log")
                    )
                    (self.instance, report, self.proof) = admitted
                } else {
                    report = try await FirmwareTool.admitBoot(device: self.dir, managed: false, executable: worker)
                }
                self.admitted = Date()
                emit(
                    "bootAdmission",
                    [
                        "device": self.name, "changed": report.changed, "generation": generation,
                        "notice": report.notice ?? ""
                    ]
                )
            },
            completion: { result in
                switch result {
                case .success:
                    emit(
                        "booted",
                        [
                            "device": self.name, "pid": process.link.pid, "seconds": Date().timeIntervalSince(started),
                            "generation": generation
                        ]
                    )
                case .failure(let error):
                    self.bootError = self.preparationError ?? "\(error)"
                    emit("bootFailed", ["device": self.name, "error": self.bootError!])
                }
            }
        )
    }
    /// GuestPackageWatch.compose for a prepared iPad: the bundled itpack, the base's lock record.
    func iPadOffer(base: URL) throws -> String? {
        guard let itpack = config.ipadItpack else { return nil }
        return try offer(base: base, board: profile.rawValue, itpack: itpack)
    }

    /// GuestPackageWatch.compose for any prepared base: the itpack, the base's lock record, and the
    /// device's verdicts (guestRecord), as the app offers device.plist `guest`. Without them it_boot reverts a
    /// package it was never told is good after MAX_TRIES boots.
    func offer(base: URL, board: String, itpack: String) throws -> String? {
        let lock = try DeviceLock.read(base: base)
        let dir = dir.appendingPathComponent("work/guest-offer")
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        var record = guestRecord
        if record.seed == nil { record.seed = GuestPackage.lockRecord(lock)?.seed }
        let offer = try GuestPackage.compose(
            itpack: URL(fileURLWithPath: itpack),
            board: board,
            build: lock?.build ?? "",
            lock: GuestPackage.lockRecord(lock),
            guest: record,
            into: dir
        )
        emit(
            "offer",
            [
                "device": name, "serial": offer?.serial ?? -1, "seed": GuestPackage.lockRecord(lock)?.seed ?? -1,
                "lastGood": record.lastGood ?? -1
            ]
        )
        return offer == nil ? nil : dir.path
    }

    /// The device.plist `guest`: a managed device's own record's, read fresh and written back as GuestPackageWatch
    /// does; else kept beside the overlay, so a device's later driver runs offer its verdicts.
    var guestRecord: DeviceInstance.Guest {
        get {
            if let instance { return (try? DeviceInstance.read(instance.paths.directory))?.guest ?? .init() }
            return (try? Data(contentsOf: dir.appendingPathComponent("guest-record.json"))).flatMap {
                try? JSONDecoder().decode(DeviceInstance.Guest.self, from: $0)
            } ?? .init()
        }
        set {
            if let instance, var record = try? DeviceInstance.read(instance.paths.directory) {
                record.guest = newValue
                try? record.write(state: Bundled.stateDirectory)
                return
            }
            try? JSONEncoder().encode(newValue).write(to: dir.appendingPathComponent("guest-record.json"))
        }
    }

    static var helper: String { config.helper }
    static var requirement: String? { config.requirement }
    static var files: String { config.files }

    /// By the UDID the app opens the device with: one the guest doesn't report fails here as it does there.
    var services: DeviceServices {
        if let controller, let services = try? controller.services { return services }
        return DeviceServices(
            clientSocket: mux?.clientSocket ?? "", udid: profile.guestUDID(base: base), session: serviceSession)
    }

    func brightness() -> Double? { process.link.frontSurface().map { FrameTools.brightness($0.surface) } }
    /// A gesture made on the guest's clock, so a busy Mac neither stretches nor squeezes it, and waited for until
    /// the emulator made all of it and the guest's digitizer driver read the touch (HostInputAutomation.perform).
    /// One the emulator refused or the guest didn't read is in the events, as `gesture` with its error: the
    /// caller's own evidence then fails with the reason beside it. False when the guest's digitizer driver didn't read
    /// it.
    @discardableResult
    func gesture(_ events: [VirtualInputEvent], _ what: String) async -> Bool {
        do {
            try await HostInputAutomation.perform(events) { try await self.process.link.request($0, timeout: 5) }
        } catch {
            emit("gesture", ["device": name, "what": what, "error": "\(error)"])
            return (error as? HostInputAutomation.Failure) != .unread
        }
        return true
    }
    /// Home, pressed and released: wakes a display that slept.
    func home() async { await gesture(HostInputAutomation.press(0), "home") }
    /// iOS 10's lock screen opens with Home, where a slide shows the widgets; the earlier ones slide.
    private(set) lazy var homeOpensLock = isAtLeast("10.0")
    func isAtLeast(_ version: String) -> Bool {
        (((try? DeviceLock.read(base: base)) ?? nil)?.productVersion ?? "")
            .compare(version, options: .numeric) != .orderedAscending
    }
    /// One Home press wakes the panel, then the lock screen is opened: a second Home while it is lit ("Press home to
    /// open"), or a slide.
    func wakeAndUnlock() async {
        await home()
        try? await Task.sleep(for: .seconds(1.5))
        if homeOpensLock { await home() } else { await drag(0.18, 0.9, 0.92, 0.9) }
    }
    /// iOS 7 and later pair with a computer only once the device's "Trust This Computer?" is answered, which it asks
    /// while unlocked; the iPhone 5 asks on a new device's first connection. Answered as a user does: lockdown
    /// says the device is locked (-17), so it is opened; the answer is pending (-19), so Trust is tapped (the left
    /// button of the centered alert). Returns once lockdown answers, or after `seconds`.
    func trustThisComputer(_ generation: Int, _ seconds: Double) async {
        let start = Date()
        var taps = 0
        while Date().timeIntervalSince(start) < seconds {
            do {
                _ = try await services.lockdownValue("ProductType")
                break
            } catch DeviceError.lockdown(-17) {
                await wakeAndUnlock()
            } catch DeviceError.lockdown(-19) {
                // the alert waits on an unlocked screen; a panel that slept has locked again
                if (brightness() ?? 0) < 0.03 {
                    await wakeAndUnlock()
                    try? await Task.sleep(for: .seconds(2))
                }
                _ = screenshot("trust\(generation)-\(taps)")
                await (profile.isPhone ? tap(0.29, 0.6) : tap(0.41, 0.557))
                taps += 1
            } catch {}
            try? await Task.sleep(for: .seconds(3))
        }
        emit(
            "trust",
            ["device": name, "generation": generation, "taps": taps, "seconds": Date().timeIntervalSince(start)]
        )
    }
    /// An iPad's lock screen turns its panel off about 7 s after it appears (iPhone OS 3.2, untouched): Home wakes it,
    /// up to three times while the frame stays dark.
    func wakeIPad() async {
        for _ in 0..<3 where (brightness() ?? 1) < 0.05 {
            await home()
            try? await Task.sleep(for: .seconds(2))
        }
    }
    /// A screenshot as DisplayView takes one: the newest ring surface under a use count.
    @discardableResult
    func screenshot(_ label: String) -> String? {
        guard let frame = process.link.frontSurface() else { return nil }
        let url = dir.appendingPathComponent("\(label).png")
        guard FrameTools.writePNG(frame.surface, to: url) else { return nil }
        emit(
            "screenshot",
            [
                "device": name, "path": url.path, "serial": frame.serial,
                "width": frame.surface.width, "height": frame.surface.height,
                "brightness": FrameTools.brightness(frame.surface), "asleep": displaySleeping.map { $0 ? 1 : 0 } ?? -1
            ]
        )
        return url.path
    }

    /// Whether the emulator says the guest turned its panel off (SharedStatus.displaySleeping); nil before the helper
    /// publishes a status.
    var displaySleeping: Bool? { process.status?.displaySleeping }

    /// Wake the panel, then capture. The display sleeps ~12 s after `lit`, so an unqualified
    /// screenshot lands on a black panel (audit finding 3). Press Home while the emulator says the panel
    /// is off or the frame is dark (a panel that slept keeps its last frame), and capture only once it is
    /// lit -- or capture the frame after the last try, so the matrix fails the row honestly rather than
    /// passing a slept panel.
    @discardableResult
    func wakeForShot(_ label: String, floor: Double = 0.05, tries: Int = 5) async -> String? {
        for _ in 0..<tries {
            if displaySleeping != true, (brightness() ?? 0) >= floor { break }
            process.link.send(.button(0, down: true))
            try? await Task.sleep(for: .milliseconds(150))
            process.link.send(.button(0, down: false))
            try? await Task.sleep(for: .seconds(2))
        }
        return screenshot(label)
    }

    /// Slide to unlock, again while the guest agent (where the boot has one) says it is still locked 20 s on: a slide
    /// can miss (4.2.1's iPod, rejudge 09-29; 4.2.1's iPad first boot under host load, smoke #66), and the lock screen
    /// sleeps a few seconds after a miss, so each retry wakes the panel first (`unlockN-M.png`). A lock screen left
    /// alone turns its panel off, and the digitizer with it (about 10 s after a respring brings it up): Home first
    /// while the emulator says the panel is off, or when the guest's digitizer driver didn't read the last slide (it
    /// slept as the slide began). Emits `unlock`.
    func slideToUnlock(_ generation: Int, agent: GuestAgent?) async {
        var attempts = 0
        var locked: Bool?
        var read = true
        for attempt in 0..<3 {
            if !read || displaySleeping == true {
                await home()
                try? await Task.sleep(for: .seconds(2))
            }
            if attempt > 0 { await wakeForShot("unlock\(generation)-\(attempt)") }
            if profile.isPPN, attempt == 0, (try? await agent?.isLocked()) == false {
                break  // trustThisComputer opened it
            }
            if homeOpensLock {
                await home()  // a panel that slept was woken above
            } else {
                // The iPad's slider is shorter and lower than a phone's: iOS 5's takes no drag that starts beside it.
                // From 7 there is no slider: the screen is a page to turn, more than halfway.
                read =
                    profile == .k48
                    ? await drag(0.9365, 0.621, 0.9365, 0.0612)
                    : profile.isPPN && !profile.isPhone && !isAtLeast("7.0")
                        ? await drag(0.36, 0.935, 0.8, 0.935) : await drag(0.18, 0.9, 0.92, 0.9)
            }
            attempts += 1
            try? await Task.sleep(for: .seconds(5))
            locked = try? await agent?.isLocked()
            // A guest slowed by host load can still say locked 5 s after a slide that landed, and a slide then lands on
            // what the unlock brings up (n90 11D257: Setup's language list, whose row at y 0.9, 繁體中文, the slide
            // chose): the guest has 15 s more to say so before the next slide.
            for _ in 0..<15 where locked == true {
                try? await Task.sleep(for: .seconds(1))
                locked = try? await agent?.isLocked()
            }
            guard locked == true else { break }
        }
        emit(
            "unlock",
            ["device": name, "generation": generation, "attempts": attempts, "locked": locked.map { $0 ? 1 : 0 } ?? -1]
        )
    }

    /// Waits (at most `timeout` s) until the screen's rows from `top` to `bottom` (fractions of its height) hold still
    /// for half a second: a sheet still sliding in under a tap would take it somewhere else.
    func settled(top: Double, bottom: Double, timeout: Double = 10) async {
        func band() -> Data? {
            guard let s = process.link.frontSurface()?.surface else { return nil }
            s.lock(options: .readOnly, seed: nil)
            defer { s.unlock(options: .readOnly, seed: nil) }
            let rows = Int(Double(s.height) * top)..<Int(Double(s.height) * bottom)
            return Data(bytes: s.baseAddress + rows.lowerBound * s.bytesPerRow, count: rows.count * s.bytesPerRow)
        }
        var last = band()
        let t0 = Date()
        while Date().timeIntervalSince(t0) < timeout {
            try? await Task.sleep(for: .milliseconds(500))
            let now = band()
            if now != nil, now == last { return }
            last = now
        }
    }

    /// A point of the upright screen, where the panel scans it: the Retina iPads' lies on its side, its top at x 0.
    /// (The original iPad's callers give the panel's own points.)
    private func panel(_ x: Double, _ y: Double) -> (Double, Double) {
        profile.isPPN && !profile.isPhone ? (y, 1 - x) : (x, y)
    }

    @discardableResult
    func drag(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) async -> Bool {
        await gesture(HostInputAutomation.drag(from: panel(x0, y0), to: panel(x1, y1)), "drag")
    }

    /// A short tap (a drag holds long enough to start SpringBoard's icon editing).
    func tap(_ x: Double, _ y: Double) async {
        let at = panel(x, y)
        await gesture(HostInputAutomation.tap(at.0, at.1), "tap")
    }

    /// lockdown's ProductType through this device's socket, under the gate.
    func productType() async -> String? { await lockdownValue("ProductType") }

    /// One lockdown value (a string) through this device's socket, under the gate.
    func lockdownValue(_ key: String) async -> String? {
        try? await services.lockdownValue(key)
    }
}

/// Waits for the panel to light, `seconds` counted from the end of boot admission, as the app's boot budget is. A
/// panel the guest turned off on the way (auto-lock, on a boot slower than its idle timer) is woken with Home
/// (PanelWake), as a person would, and emits `wake`.
@MainActor func waitLit(_ d: Device, _ threshold: Double, _ seconds: Double) async {
    var wake = PanelWake()
    while true {
        if d.process.isDead { fail("\(d.name) died before it lit: \(d.deaths)") }
        if let error = d.bootError { fail("\(d.name) did not boot: \(error)") }
        if let b = d.brightness(), b >= threshold {
            emit("lit", ["device": d.name, "seconds": litSeconds(admitted: d.admitted), "brightness": b])
            return
        }
        if litSeconds(admitted: d.admitted) > seconds {
            d.screenshot("never-lit")
            fail("\(d.name) never lit")
        }
        if wake.pressesHome(sleeping: d.displaySleeping) {
            emit("wake", ["device": d.name, "seconds": litSeconds(admitted: d.admitted)])
            await d.home()
        }
        try? await Task.sleep(for: .milliseconds(250))
    }
}

@MainActor func waitUSB(_ d: Device, expecting product: String, _ seconds: Double) async {
    let start = Date()
    while Date().timeIntervalSince(start) < seconds {
        if let type = await d.productType() {
            emit("usb", ["device": d.name, "productType": type, "seconds": Date().timeIntervalSince(start)])
            if type != product { fail("\(d.name)'s usbmuxd answered as \(type), expected \(product): cross-device") }
            return
        }
        try? await Task.sleep(for: .seconds(2))
    }
    fail("\(d.name): lockdown never answered over its usbmuxd")
}

@MainActor func install(_ d: Device) async {
    let start = Date()
    var lastError = ""
    for attempt in 1...6 {
        do {
            let staged = try await d.services.stage(URL(fileURLWithPath: config.ipa)) { _ in }
            try await d.services.install(URL(fileURLWithPath: config.ipa), staged: staged, bundleID: config.bundleID) {
                _,
                _ in
            }
            let apps = try await d.services.installedApps()
            emit(
                "installed",
                [
                    "device": d.name, "attempt": attempt, "seconds": Date().timeIntervalSince(start),
                    "apps": apps.map(\.id), "has": apps.contains { $0.id == config.bundleID }
                ]
            )
            return
        } catch {
            lastError = error.localizedDescription
            emit("installRetry", ["device": d.name, "attempt": attempt, "error": lastError])
            try? await Task.sleep(for: .seconds(10))
        }
    }
    fail("\(d.name): install failed: \(lastError)")
}

/// The installed app, opened from the Home screen: moved into page 1's first slot through SpringBoardServices (the
/// Apps inspector's reorder), then tapped there (iPhone OS 2.x/3.x 320x480 grid: slot 0 centered at 47,62). With
/// `point` (2.x: no springboardservices) the icon is tapped where the caller says it is. The first install's
/// "Edit Home Screen" tip is dismissed first (its button sits in a gap between icons when there is no tip).
@MainActor func launch(_ d: Device, at point: [Double]? = nil, tap: [Double]? = nil) async {
    var event: [String: Any] = ["device": d.name, "bundleID": config.bundleID]
    // Where it_agent answers, launch as the app does (GuestAgent.launch) and ask it what is frontmost: the
    // tap below assumes the iPhone 320x480 grid, which misses on the iPad's home screen.
    let agent = GuestAgent(link: d.process.link, cache: GuestAgentCache())
    if await agent.waitAlive(seconds: 20) {
        event["via"] = "agent"
        do { try await agent.launch(config.bundleID) } catch { event["launchError"] = "\(error)" }
        for (i, wait) in [8, 12, 20].enumerated() {
            try? await Task.sleep(for: .seconds(wait))
            if let path = d.screenshot("launched\(i + 1)") { event["shot\(i + 1)"] = path }
            if let f = try? await agent.frontmost() { event["frontmost\(i + 1)"] = f.bundleID }
        }
        if let tap, tap.count >= 2 {  // a row of the launched app (Harness: "GL: rotating triangle"), two frames apart
            await d.tap(tap[0], tap[1])
            try? await Task.sleep(for: .seconds(8))
            if let path = d.screenshot("gl1") { event["gl1"] = path }
            try? await Task.sleep(for: .seconds(5))
            if let path = d.screenshot("gl2") { event["gl2"] = path }
        }
        emit("launched", event)
        return
    }
    var target = (47.0 / 320, 62.0 / 480)
    try? await Task.sleep(for: .seconds(3))
    d.screenshot("tip")
    await d.tap(0.5, 330.0 / 480)
    try? await Task.sleep(for: .seconds(2))
    if let point, point.count >= 2 {  // [x, y, page]: page 1+ is a swipe left per page
        target = (point[0], point[1])
        event["at"] = point
        for _ in 0..<Int(point.count > 2 ? point[2] : 0) {
            await d.drag(0.85, 0.45, 0.15, 0.45)
            try? await Task.sleep(for: .seconds(2))
        }
    } else {
        do {
            let order = try await d.services.homeScreenOrder()
            event["slot"] = order.firstIndex(of: config.bundleID) ?? -1
            if let first = order.first, first != config.bundleID {
                let moved = try await d.services.moveOnHomeScreen(config.bundleID, before: first, profile: d.profile)
                event["movedTo"] = moved.firstIndex(of: config.bundleID) ?? -1
            }
        } catch { event["reorderError"] = "\(error)" }
    }
    try? await Task.sleep(for: .seconds(3))
    d.screenshot("prelaunch")
    await d.tap(target.0, target.1)
    for (i, wait) in [8, 12, 20].enumerated() {
        try? await Task.sleep(for: .seconds(wait))
        if let path = d.screenshot("launched\(i + 1)") { event["shot\(i + 1)"] = path }
    }
    if let tap, tap.count >= 2 {  // single.swift tapAfterLaunch (normalized portrait on the iPod)
        await d.tap(tap[0], tap[1])
        for i in 1...2 {
            try? await Task.sleep(for: .seconds(3))
            if let path = d.screenshot("tapped\(i)") { event["tapped\(i)"] = path }
        }
    }
    emit("launched", event)
    d.process.link.send(.button(0, down: true))
    try? await Task.sleep(for: .milliseconds(150))
    d.process.link.send(.button(0, down: false))
    try? await Task.sleep(for: .seconds(3))
    d.screenshot("afterlaunch")
}

/// With an offer: the loader's report, then the agent through the app's GuestServices (the window
/// title's foreground app, the sidebar's launch) and the lock state.
@MainActor func iPadGuest(_ d: Device) async {
    let start = Date()
    while d.process.status?.guestPackage == nil, Date().timeIntervalSince(start) < 60 {
        try? await Task.sleep(for: .seconds(1))
    }
    let report = d.process.status?.guestPackage
    emit("ipadReport", ["serial": report?.serial ?? -1, "result": report?.result ?? -99])
    let agent = GuestAgent(link: d.process.link, cache: GuestAgentCache())
    let alive = await agent.waitAlive(seconds: 60)
    let guest = GuestServices(agent: agent, packaged: report != nil)
    let home = try? await guest.foregroundAppName()
    let locked = try? await agent.isLocked()
    var launched: String?
    do { try await guest.launch("com.apple.mobilesafari") } catch { emit("ipadLaunchError", ["error": "\(error)"]) }
    for _ in 0..<20 where launched != "Safari" {
        try? await Task.sleep(for: .seconds(1))
        launched = try? await guest.foregroundAppName()
    }
    d.screenshot("ipad-launched")
    emit(
        "ipadAgent",
        ["alive": alive, "home": home ?? "", "locked": locked.map { $0 ? 1 : 0 } ?? -1, "launched": launched ?? ""]
    )
    // The app's key path (EmulatorController.sendKey -> .key -> the helper's usb-kbd): tap Safari's address
    // field (panel frame: portrait top is x≈0, portrait left is y≈1) and type "hello"; ipad-typed.png shows it.
    if launched == "Safari" {
        await d.drag(0.065, 0.55, 0.065, 0.55)
        try? await Task.sleep(for: .seconds(2))
        for code in [4, 14, 37, 37, 31] {  // h e l l o (macOS virtual key codes)
            d.process.link.send(.key(macKeyCode: code, down: true))
            try? await Task.sleep(for: .milliseconds(80))
            d.process.link.send(.key(macKeyCode: code, down: false))
            try? await Task.sleep(for: .milliseconds(120))
        }
        try? await Task.sleep(for: .seconds(2))
        d.screenshot("ipad-typed")
    }
}

// MARK: - Prepared first-boot files, on a fake base

func checkPreparedFiles() throws {
    let fm = FileManager.default
    let base = work.appendingPathComponent("fake-base")
    let state = work.appendingPathComponent("fake-state")
    try fm.createDirectory(at: base.appendingPathComponent("nand"), withIntermediateDirectories: true)
    try Data("kboot".utf8).write(to: base.appendingPathComponent("kboot.bin"))
    let nor = Data((0..<1_048_576).map { UInt8($0 % 251) })
    try nor.write(to: base.appendingPathComponent("nor.bin"))
    for path in ["kboot.bin", "nor.bin", "nand", ""] {
        try fm.setAttributes(
            [.posixPermissions: path == "nand" || path == "" ? 0o555 : 0o444],
            ofItemAtPath: base.appendingPathComponent(path).path
        )
    }
    let listing = { try fm.subpathsOfDirectory(atPath: base.path).sorted() }
    let before = try listing()
    let overlay = state.appendingPathComponent("overlay")
    let clone = state.appendingPathComponent("nor.bin")
    let files = try BootRecipe.preparedFiles(base: base, overlay: overlay, writableNOR: clone)
    let cloneMatches = try Data(contentsOf: clone) == nor
    let mode = (try fm.attributesOfItem(atPath: clone.path)[.posixPermissions] as! NSNumber).intValue
    let stamp = try fm.attributesOfItem(atPath: clone.path)[.modificationDate] as! Date
    try Data("guest write".utf8).write(to: clone, options: [])  // owner-writable, as QEMU needs
    _ = try BootRecipe.preparedFiles(base: base, overlay: overlay, writableNOR: clone)
    let kept = try Data(contentsOf: clone) == Data("guest write".utf8)
    var missingThrows = false
    do { _ = try BootRecipe.preparedFiles(base: state, overlay: overlay, writableNOR: nil) } catch {
        missingThrows = true
    }
    emit(
        "preparedFiles",
        [
            "kboot": files.boot.path == base.appendingPathComponent("kboot.bin").path,
            "nand": files.nand.path == base.appendingPathComponent("nand").path,
            "overlay": fm.fileExists(atPath: overlay.path), "cloneMode": mode, "cloneMatches": cloneMatches,
            "secondBootKeeps": kept, "stamp": stamp.timeIntervalSince1970, "missingThrows": missingThrows,
            "baseUntouched": try listing() == before
                && (try Data(contentsOf: base.appendingPathComponent("nor.bin"))) == nor
        ]
    )
}

// MARK: - Scenario

@MainActor func run() async {
    do { try checkPreparedFiles() } catch { fail("prepared files: \(error)") }
    let ipod = Device(name: "ipod", profile: .n72, base: URL(fileURLWithPath: config.ipodBase))
    let ipad = Device(name: "ipad", profile: .k48, base: URL(fileURLWithPath: config.ipadBase))
    do {
        try ipod.boot(generation: 1)
        try ipad.boot(generation: 1)
    } catch { fail("boot: \(error)") }
    async let a: Void = waitLit(ipod, 0.03, 240)
    async let b: Void = waitLit(ipad, 0.2, 240)
    _ = await (a, b)
    // Both helpers are live at once, and distinct.
    emit(
        "concurrent",
        [
            "ipodPID": ipod.process.link.pid, "ipadPID": ipad.process.link.pid,
            "ipodHeartbeat": ipod.process.status?.heartbeat ?? 0, "ipadHeartbeat": ipad.process.status?.heartbeat ?? 0
        ]
    )
    // USB first: lockdown answering means SpringBoard is up (a lit boot logo doesn't).
    // Each socket must reach its own device.
    async let s1: Void = waitUSB(ipod, expecting: "iPod2,1", 240)
    async let s2: Void = waitUSB(ipad, expecting: "iPad1,1", 240)
    _ = await (s1, s2)
    // Wake the iPod (its display may have slept while it booted) and the iPad (its lock screen sleeps on its own a few
    // seconds after it appears, so a lockdown slower to answer than that left it dark), then input to each: the lock
    // screen sliders.
    await ipod.home()
    try? await Task.sleep(for: .seconds(3))
    await ipad.wakeIPad()
    ipod.screenshot("ipod-lock")
    ipad.screenshot("ipad-lock")
    async let u1 = ipod.drag(0.18, 0.9, 0.92, 0.9)
    async let u2 = ipad.drag(0.9365, 0.621, 0.9365, 0.0612)
    _ = await (u1, u2)
    try? await Task.sleep(for: .seconds(5))
    ipod.screenshot("ipod-home")
    ipad.screenshot("ipad-home")

    // One IPA into each at once: the gate serializes them and points each at its own daemon.
    async let i1: Void = install(ipod)
    async let i2: Void = install(ipad)
    _ = await (i1, i2)
    ipod.screenshot("ipod-installed")
    ipad.screenshot("ipad-installed")
    if config.ipadItpack != nil { await iPadGuest(ipad) }

    // kill -9 the iPad's helper: it dies, the iPod doesn't notice.
    let killedPID = ipad.process.link.pid
    let beat0 = ipod.process.status?.heartbeat ?? 0
    let frames0 = ipod.process.status?.frameSerial ?? 0
    kill(killedPID, SIGKILL)
    let killed = Date()
    while !ipad.process.isDead, Date().timeIntervalSince(killed) < 5 { try? await Task.sleep(for: .milliseconds(10)) }
    emit(
        "killed",
        [
            "device": "ipad", "pid": killedPID, "noticed": ipad.process.isDead,
            "seconds": Date().timeIntervalSince(killed), "reason": ipad.process.deathReason ?? ""
        ]
    )
    ipod.process.link.send(.button(0, down: true))
    try? await Task.sleep(for: .milliseconds(150))
    ipod.process.link.send(.button(0, down: false))
    try? await Task.sleep(for: .seconds(3))
    let ipodType = await ipod.productType()
    emit(
        "survivor",
        [
            "device": "ipod", "dead": ipod.process.isDead,
            "heartbeat": (ipod.process.status?.heartbeat ?? 0) - beat0,
            "frames": (ipod.process.status?.frameSerial ?? 0) - frames0, "productType": ipodType ?? ""
        ]
    )
    ipod.screenshot("ipod-after-kill")

    // Restart: as DeviceSessionHost.restart, a fresh helper (and usbmuxd) on the same overlay.
    ipad.mux.stop()
    ipad.serial?.removeEndpoints()
    do { try ipad.boot(generation: 2) } catch { fail("restart: \(error)") }
    await waitLit(ipad, 0.2, 240)
    try? await Task.sleep(for: .seconds(3))
    ipad.screenshot("ipad-restarted")
    await waitUSB(ipad, expecting: "iPad1,1", 240)
    let apps = (try? await ipad.services.installedApps())?.map(\.id) ?? []
    emit("restartedApps", ["device": "ipad", "has": apps.contains(config.bundleID)])

    // Stop both through SIGTERM and the bounded helper halt, as GUI Stop does.
    // Semantic guest shutdown (system_powerdown) is a separate regression contract.
    let quit = Date()
    ipod.process.terminate()
    ipad.process.terminate()
    let exited0 = await ipod.process.waitForExit(timeout: 10)
    let exited1 = await ipad.process.waitForExit(timeout: 10)
    emit(
        "quit",
        [
            "ipodExited": exited0, "ipadExited": exited1, "seconds": Date().timeIntervalSince(quit),
            "ipodReason": ipod.process.deathReason ?? "", "ipadReason": ipad.process.deathReason ?? ""
        ]
    )
    ipod.mux.stop()
    ipad.mux.stop()
    ipod.serial?.finish()
    ipad.serial?.finish()
    emit("done")
    exit(0)
}

/// Exercise the actual helper hello and owned-process reaping without booting QEMU.
@MainActor func runPreparationFailure() async {
    let missing = work.appendingPathComponent("missing-base")
    let d = Device(name: "preparation-failure", profile: .n72, base: missing)
    do { try d.boot(generation: 1) } catch { fail("preparation scenario could not start: \(error)") }
    let exited = await d.process.waitForExit(timeout: 20)
    if !exited {
        d.process.kill()
        _ = await d.process.waitForExit(timeout: 5)
    }
    d.mux.stop()
    d.serial?.finish()
    guard exited, let pid = d.helloPID else { fail("helper did not reach hello and reap after preparation failure") }
    var status: Int32 = 0
    errno = 0
    guard waitpid(pid, &status, WNOHANG) == -1, errno == ECHILD else { fail("owned helper was not reaped") }
    guard let original = d.preparationError, d.bootError == original,
        !original.isEmpty, original != "not booted"
    else { fail("original preparation diagnostic lost") }
    guard d.deaths.count == 1, d.process.link.pid == 0, !d.mux.process.isRunning else {
        fail("owned process cleanup incomplete")
    }
    let lease = d.dir.appendingPathComponent("work/lease")
    let fd = open(lease.path, O_RDWR)
    guard fd >= 0 else { fail("helper lease missing") }
    let acquired = flock(fd, LOCK_EX | LOCK_NB) == 0
    close(fd)
    guard acquired else { fail("reaped helper still owns storage lease") }
    let overlay = d.dir.appendingPathComponent("overlay")
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: overlay.path)) ?? []
    guard entries.isEmpty, !FileManager.default.fileExists(atPath: missing.path) else {
        fail("preparation failure published storage files")
    }
    emit(
        "preparationFailureVerified",
        ["pid": pid, "error": original, "reaped": true, "leaseReleased": true, "guestStarted": false]
    )
    exit(0)
}

/// Explicit lease directories remain caller policy; only a symlink at the file is refused.
@MainActor func runLeaseAdmission() async {
    let fm = FileManager.default
    let external = work.deletingLastPathComponent().appendingPathComponent("external-lease")
    let target = external.appendingPathComponent("target")
    try! fm.createDirectory(at: external, withIntermediateDirectories: true)
    let sentinel = Data("lease-target-must-stay-unchanged".utf8)
    try! sentinel.write(to: target)
    let alias = work.appendingPathComponent("alias/lease")
    try! fm.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! fm.createSymbolicLink(at: alias, withDestinationURL: target)
    let cases: [(String, URL, Bool)] = [
        ("ordinary", work.appendingPathComponent("Devices/\(UUID().uuidString)/work/lease"), true),
        ("external", external.appendingPathComponent("lease"), true),
        ("busy", external.appendingPathComponent("lease"), false),
        ("pending", external.appendingPathComponent("lease"), false),
        ("symlink", alias, false)
    ]
    for (name, lease, admitted) in cases {
        let held = name == "busy" ? try! StorageLease(lease) : nil
        let intent = lease.deletingLastPathComponent().appendingPathComponent("edit.json")
        if name == "pending" { try! Data("unfinished-edit".utf8).write(to: intent) }
        let capture = try! ProcessLogCapture(url: work.appendingPathComponent("\(name).log"))
        let process = makeProcess(
            profile: .n72,
            log: capture,
            lease: lease,
            helper: URL(fileURLWithPath: config.helper),
            requirement: config.requirement
        )
        var hello = false
        var completionError: DeviceLinkError?
        var deaths = 0
        process.onDeath = { _ in deaths += 1 }
        process.start(
            { _ in
                hello = true
                return nil
            },
            completion: { result in
                if case .failure(let error) = result {
                    completionError = error
                } else {
                    fail("lease test unexpectedly booted")
                }
            }
        )
        let pid = process.link.pid
        let exited = await process.waitForExit(timeout: 20)
        if !exited {
            process.kill()
            _ = await process.waitForExit(timeout: 5)
        }
        var status: Int32 = 0
        errno = 0
        let reaped = pid > 0 && waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD
        // Only a lease another helper holds is refused as a device in use; the rest say why (HeldLease.failure).
        let refusal =
            switch name {
            case "pending": "unfinished storage edit \(intent.path); resolve it before booting"
            case "symlink": "lease \(lease.path): \(String(cString: strerror(ELOOP)))"
            default: DeviceLinkWire.leaseRefusal
            }
        let expected: DeviceLinkError = .helperFailure(admitted ? "not booted" : refusal)
        guard exited, reaped, deaths == 1, process.link.pid == 0,
            hello == admitted, completionError == expected
        else {
            fail(
                "\(name) lease: expected admission \(admitted), hello \(hello), error \(String(describing: completionError)), reaped \(reaped)"
            )
        }
        if name == "busy" || name == "pending" {
            let diagnostic =
                (try? String(contentsOf: work.appendingPathComponent("\(name).log"), encoding: .utf8)) ?? ""
            let reason = name == "busy" ? "is held" : "unfinished storage edit"
            guard diagnostic.contains(reason) else {
                fail("\(name) lease missed actual helper diagnostic: \(diagnostic)")
            }
        }
        if admitted {
            let fd = open(lease.path, O_RDWR | O_NOFOLLOW)
            guard fd >= 0 else { fail("admitted lease missing") }
            let released = flock(fd, LOCK_EX | LOCK_NB) == 0
            close(fd)
            guard released else { fail("admitted lease still locked") }
        }
        guard (try? Data(contentsOf: target)) == sentinel else { fail("lease symlink target mutated") }
        if name == "pending" {
            guard (try? Data(contentsOf: intent)) == Data("unfinished-edit".utf8) else {
                fail("helper mutated pending intent")
            }
            try! fm.removeItem(at: intent)
        }
        withExtendedLifetime((held, capture)) {}
        emit(
            "leaseAdmissionVerified",
            [
                "case": name, "admitted": admitted, "hello": hello,
                "reaped": reaped, "targetUnchanged": true, "guestStarted": false
            ]
        )
    }
    exit(0)
}

@MainActor func runKillBeforeBoot() async {
    let capture = try! ProcessLogCapture(url: work.appendingPathComponent("kill-before-boot.log"))
    let lease = work.appendingPathComponent("device/work/lease")
    let process = makeProcess(
        profile: .n72,
        log: capture,
        lease: lease,
        helper: URL(fileURLWithPath: config.helper),
        requirement: config.requirement
    )
    var configured = false
    var completions = 0
    var deaths = 0
    process.onDeath = { death in
        guard death == .stopped else { fail("kill before boot classified as \(death)") }
        deaths += 1
    }
    process.start(
        { _ in
            configured = true
            return nil
        },
        completion: { result in
            completions += 1
            guard case .failure(.closed) = result else { fail("kill before boot completion: \(result)") }
        }
    )
    let pid = process.link.pid
    guard pid > 0 else { fail("kill-before-boot did not spawn the actual helper") }
    // Same actor turn: the hello callback has not run, although spawn has.
    process.kill()
    let exited = await process.waitForExit(timeout: 20)
    var status: Int32 = 0
    errno = 0
    let reaped = waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD
    guard exited, reaped, completions == 1, deaths == 1, !configured, process.link.pid == 0 else {
        fail(
            "kill-before-boot: exit \(exited), reap \(reaped), completions \(completions), deaths \(deaths), configure \(configured)"
        )
    }
    let next = try! StorageLease(lease)
    next.close()
    emit(
        "killBeforeBootVerified",
        [
            "pid": pid, "configured": configured, "completions": completions,
            "deaths": deaths, "reaped": reaped, "guestStarted": false
        ]
    )
    exit(0)
}

Task { @MainActor in
    if config.killBeforeBoot == true {
        await runKillBeforeBoot()
    } else if config.leaseAdmission == true {
        await runLeaseAdmission()
    } else if config.preparationFailure == true {
        await runPreparationFailure()
    } else if let single = config.single {
        await runSingle(single)
    } else if let proxy = config.proxy {
        await runProxy(proxy)
    } else if let features = config.features {
        await FeatureRun(features).run()
    } else {
        await run()
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + (config.timeout ?? 560)) { fail("driver timed out") }
CFRunLoopRun()

@MainActor private func makeProcess(
    profile: Board,
    log: ProcessLogCapture,
    lease: URL,
    helper: URL,
    requirement: String?
) -> DeviceSessionProcess {
    var configuration = DeviceLink.Configuration(instance: UUID(), outputDescriptor: log.writeDescriptor)
    configuration.board = profile.rawValue
    configuration.helper = helper
    configuration.requirement = requirement
    configuration.lease = lease
    // The socket shim's log (sessions local-network), which a sandboxed helper writes too.
    if let log = ProcessInfo.processInfo.environment["LTM_SOCKET_LOG"] {
        configuration.grants = [.init(URL(fileURLWithPath: log).deletingLastPathComponent(), .readWrite)]
    }
    let process = DeviceSessionProcess(configuration: configuration)
    process.onTermination = { pid, termination, code in
        logEvent("device helper \(pid): \(termination), QEMU exit \(code.map(String.init) ?? "none")")
    }
    return process
}

@MainActor extension DeviceSessionProcess {
    var deathReason: String? {
        guard let death else { return nil }
        let name = link.configuration.board.flatMap(Board.init(rawValue:))?.shortName ?? "iPod"
        switch death {
        case .startFailed(.helperFailure(DeviceLinkWire.leaseRefusal)): return DeviceLinkWire.leaseRefusal
        case .startFailed: return "The \(name) didn’t start."
        case .stopped: return "The \(name) stopped."
        case .unexpected: return "The \(name) stopped unexpectedly."
        }
    }
}
