// Shared cross-platform live device session controller used by both LightTouchWin
// (via LightTouchSwiftBridge) and LightTouchGTK (Linux). Drives the out-of-process
// LightTouchDevice helper via DeviceLink + GuestAgent + GuestAppTools so Windows and
// Linux share identical emulator lifecycle, hardware controls, carrier/modem, tweaks,
// accessibility, clipboard, snapshots, and diagnostics logic.

import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchCore

public nonisolated struct CrossPlatformBootOptions: Sendable {
    public var helperURL: URL
    public var qemuLibraryURL: URL
    public var baseDirectoryURL: URL
    public var overlayDirectoryURL: URL
    public var board: Board
    public var bootromPath: String?
    public var verboseBoot: Bool
    public var debugPort: Int?
    public var netRestricted: Bool
    public var localNetwork: Bool
    public var angle: Bool
    public var toolSearchRoots: [URL]

    public init(
        helperURL: URL,
        qemuLibraryURL: URL,
        baseDirectoryURL: URL,
        overlayDirectoryURL: URL,
        board: Board,
        bootromPath: String? = nil,
        verboseBoot: Bool = false,
        debugPort: Int? = nil,
        netRestricted: Bool = false,
        localNetwork: Bool = false,
        angle: Bool = true,
        toolSearchRoots: [URL] = []
    ) {
        self.helperURL = helperURL
        self.qemuLibraryURL = qemuLibraryURL
        self.baseDirectoryURL = baseDirectoryURL
        self.overlayDirectoryURL = overlayDirectoryURL
        self.board = board
        self.bootromPath = bootromPath
        self.verboseBoot = verboseBoot
        self.debugPort = debugPort
        self.netRestricted = netRestricted
        self.localNetwork = localNetwork
        self.angle = angle
        self.toolSearchRoots = toolSearchRoots
    }
}

public nonisolated struct CrossPlatformSessionSnapshot: Sendable {
    public var isRunning: Bool
    public var displaySleeping: Bool
    public var agentAlive: Bool
    public var agentStatus: Int
    public var locked: Bool
    public var frontmostApp: String
    public var appsStatus: String
    public var apps: [GuestAppInfo]
    public var transferStatus: String
    public var guestClipboard: String?
    public var guestClipboardSerial: UInt64
    public var snapshots: [String]

    public init(
        isRunning: Bool = false,
        displaySleeping: Bool = false,
        agentAlive: Bool = false,
        agentStatus: Int = 0,
        locked: Bool = false,
        frontmostApp: String = "",
        appsStatus: String = "Waiting for guest agent",
        apps: [GuestAppInfo] = [],
        transferStatus: String = "",
        guestClipboard: String? = nil,
        guestClipboardSerial: UInt64 = 0,
        snapshots: [String] = []
    ) {
        self.isRunning = isRunning
        self.displaySleeping = displaySleeping
        self.agentAlive = agentAlive
        self.agentStatus = agentStatus
        self.locked = locked
        self.frontmostApp = frontmostApp
        self.appsStatus = appsStatus
        self.apps = apps
        self.transferStatus = transferStatus
        self.guestClipboard = guestClipboard
        self.guestClipboardSerial = guestClipboardSerial
        self.snapshots = snapshots
    }
}

public nonisolated final class CrossPlatformSession: @unchecked Sendable {
    public let deviceID: String
    public let board: Board
    public let overlayDirectoryURL: URL
    public let serialLogURL: URL
    public let toolSearchRoots: [URL]
    public let agentCache = GuestAgentCache()
    public let webProxy = CrossPlatformWebProxy()

    private let lock = NSLock()
    private var _link: DeviceLink?
    private var _isRunning = false
    private var _appsStatus = "Waiting for guest agent"
    private var _apps: [GuestAppInfo] = []
    private var _transferStatus = ""
    private var _guestClipboard: String?
    private var _guestClipboardSerial: UInt64 = 0
    private var _onStateChanged: (@Sendable () -> Void)?

    public init(
        deviceID: String,
        board: Board,
        overlayDirectoryURL: URL,
        toolSearchRoots: [URL] = [],
        onStateChanged: (@Sendable () -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.board = board
        self.overlayDirectoryURL = overlayDirectoryURL
        self.serialLogURL = overlayDirectoryURL.appendingPathComponent("serial.log")
        self.toolSearchRoots = toolSearchRoots
        self._onStateChanged = onStateChanged
    }

    public var link: DeviceLink? {
        lock.withLock { _link }
    }

    private func notify() {
        let cb = lock.withLock { _onStateChanged }
        cb?()
    }

    public var isRunning: Bool {
        lock.withLock { _isRunning }
    }

    public var displaySleeping: Bool {
        link?.status?.displaySleeping ?? false
    }

    public var snapshot: CrossPlatformSessionSnapshot {
        let currentLink = link
        let agent = GuestAgent(link: currentLink, cache: agentCache)
        let rep = agent.report
        let snaps = GuestAppTools.listSnapshots(in: overlayDirectoryURL)
        return lock.withLock {
            CrossPlatformSessionSnapshot(
                isRunning: _isRunning,
                displaySleeping: currentLink?.status?.displaySleeping ?? false,
                agentAlive: agent.isAlive,
                agentStatus: agent.status,
                locked: rep?.isLocked ?? false,
                frontmostApp: rep?.foreground?.name ?? "",
                appsStatus: _appsStatus,
                apps: _apps,
                transferStatus: _transferStatus,
                guestClipboard: _guestClipboard,
                guestClipboardSerial: _guestClipboardSerial,
                snapshots: snaps
            )
        }
    }

    /// Starts the helper process and boots QEMU using `PreparedDeviceBoot`.
    public func start(options: CrossPlatformBootOptions) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: options.overlayDirectoryURL, withIntermediateDirectories: true)

        var cfg = DeviceLink.Configuration(instance: UUID())
        cfg.helper = options.helperURL
        cfg.dylib = options.qemuLibraryURL.path
        cfg.board = options.board.rawValue
        let newLink = DeviceLink(configuration: cfg, queue: DispatchQueue.global(qos: .userInteractive))
        newLink.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .guestPasteboard(let text):
                self.lock.withLock {
                    self._guestClipboard = text
                    self._guestClipboardSerial &+= 1
                }
                self.notify()
            case .qemuExited:
                self.lock.withLock { self._isRunning = false }
                self.notify()
            default:
                break
            }
        }
        newLink.onTerminated = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self._isRunning = false }
            self.notify()
        }
        lock.withLock { _link = newLink }

        let info: HelperInfo = try await withCheckedThrowingContinuation { cont in
            newLink.start { result in
                cont.resume(with: result)
            }
        }

        let resolvedBootrom: String
        if let explicit = options.bootromPath, !explicit.isEmpty {
            resolvedBootrom = explicit
        } else {
            resolvedBootrom =
                (try? fm.contentsOfDirectory(atPath: options.baseDirectoryURL.path))?
                .first(where: { $0.hasPrefix("bootrom") && !$0.hasPrefix("._") })
                .map { options.baseDirectoryURL.appendingPathComponent($0).path } ?? ""
        }

        let writableNOR = options.overlayDirectoryURL.appendingPathComponent("nor.bin")
        let boot = try PreparedDeviceBoot.prepare(
            board: options.board,
            base: options.baseDirectoryURL,
            overlay: options.overlayDirectoryURL,
            writableNOR: writableNOR,
            storageKey: nil,
            bootrom: resolvedBootrom
        )

        var bootArgs = "amfi_allow_any_signature=1 cs_enforcement_disable=1 serial=3"
        if options.verboseBoot {
            bootArgs += " -v"
        }

        _ = webProxy.start()
        var config = try boot.configuration(
            hardware: info.deviceInfo,
            bootArgs: bootArgs,
            usbAddress: nil,
            wifi: true,
            guestPackage: nil,
            serial: "file:\(serialLogURL.path)",
            audio: ["-audio", "driver=none"],
            netdev: BootRecipe.wifiNetdev(
                guestForward: webProxy.guestForward,
                restricted: options.netRestricted,
                localNetwork: options.localNetwork
            ),
            angle: options.angle
        )

        var argv = config.argv
        if let mIdx = argv.firstIndex(of: "-M"), mIdx + 1 < argv.count,
            !argv[mIdx + 1].contains("aes-uid=")
        {
            argv[mIdx + 1] += ",aes-uid=hardware"
        }
        if let port = options.debugPort, port > 0 {
            argv.append(contentsOf: ["-gdb", "tcp:127.0.0.1:\(port)"])
        }
        config = BootConfig(argv: argv, environment: config.environment, machine: config.machine)

        let reply = try await newLink.request(.boot(config), timeout: 30)
        switch reply {
        case .ok(true):
            lock.withLock { _isRunning = true }
            notify()
        case .failure(let msg):
            throw NSError(
                domain: "LightTouch.Session", code: 1,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
        default:
            throw NSError(
                domain: "LightTouch.Session", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected boot reply from helper."]
            )
        }
    }

    public func stop() {
        let current = lock.withLock { () -> DeviceLink? in
            _isRunning = false
            return _link
        }
        current?.send(.machine(.quit))
        current?.terminate()
        notify()
    }

    public func forceStop() {
        let current = lock.withLock { () -> DeviceLink? in
            _isRunning = false
            return _link
        }
        current?.kill()
        notify()
    }

    public func pause() { link?.send(.machine(.pause)) }
    public func resume() { link?.send(.machine(.resume)) }
    public func reset() { link?.send(.machine(.reset)) }
    public func shutdown() { link?.send(.machine(.shutdown)) }

    // MARK: - Framebuffer

    /// Copies the latest BGRA frame from the helper's shared memory ring if a newer sequence arrived.
    public func copyLatestFrame() -> (data: Data, width: Int, height: Int, seq: UInt64)? {
        #if os(macOS)
            return nil
        #else
            guard let frame = link?.frontFrame(), frame.isNew, frame.width > 0, frame.height > 0 else {
                return nil
            }
            let byteCount = frame.width * frame.height * 4
            return (Data(bytes: frame.pixels, count: byteCount), frame.width, frame.height, frame.serial)
        #endif
    }

    // MARK: - Hardware Input & Controls

    public func sendTouch(slot: Int = 0, phase: Int, x: Double, y: Double) {
        link?.send(.touch(slot: slot, phase: phase, x: x, y: y))
    }

    public func sendTouch2(phase: Int, x: Double, y: Double) {
        link?.send(.touch2(phase: phase, x: x, y: y))
    }

    public func sendButton(_ code: Int, down: Bool) {
        link?.send(.button(code, down: down))
    }

    public func tapButton(_ code: Int) {
        link?.send(.button(code, down: true))
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.link?.send(.button(code, down: false))
        }
    }

    public func sendKey(macKeyCode: Int, down: Bool) {
        link?.send(.key(macKeyCode: macKeyCode, down: down))
    }

    public func setHardwareKeyboard(_ connected: Bool) {
        guard let link else { return }
        Task.detached { _ = try? await link.request(.hardwareKeyboard(connected), timeout: 5) }
    }

    public func rotate(clockwise: Bool) {
        link?.send(.rotate(clockwise: clockwise))
    }

    public func setOrientation(_ orientation: Int) {
        guard let link else { return }
        Task.detached { _ = try? await link.request(.orientation(orientation), timeout: 5) }
    }

    public func shake() {
        link?.send(.shake)
    }

    public func setAttitude(pitch: Double, roll: Double, pose: Int = 0) {
        link?.send(.attitude(pitch: pitch, roll: roll, pose: pose))
    }

    public func setCompass(_ heading: Int) {
        guard let link else { return }
        Task.detached { _ = try? await link.request(.compass(heading), timeout: 5) }
    }

    public func setBattery(level: Int, charging: Bool) {
        guard let link else { return }
        Task.detached {
            _ = try? await link.request(.battery(level: level, charging: charging ? 1 : 0), timeout: 5)
        }
    }

    public func setUSBConnected(_ connected: Bool) {
        guard let link else { return }
        Task.detached { _ = try? await link.request(.usbConnection(connected), timeout: 5) }
    }

    public func pasteText(_ text: String) {
        link?.send(.paste(text))
    }

    public func setNetRestricted(_ restricted: Bool) {
        if restricted {
            webProxy.mode = .offline
        } else if webProxy.mode == .offline {
            webProxy.mode = .direct
        }
        link?.send(.netRestrict(restricted))
    }

    public func setWaybackDate(_ date: String?) {
        if let date, !date.isEmpty {
            webProxy.mode = .archive(date: date)
        } else {
            webProxy.mode = .direct
        }
    }

    public func setLocalNetwork(_ allow: Bool) {
        link?.send(.netLocalNetwork(allow))
    }

    // MARK: - Carrier / Modem

    public func modemSet(property: String, value: String) async -> Bool {
        guard let link,
            case .ok(let ok) = (try? await link.request(.modemSet(property: property, value: value), timeout: 8))
        else { return false }
        return ok
    }

    public func modemStatus() async -> String? {
        guard let link, case .modemStatus(let text) = (try? await link.request(.modemStatus, timeout: 5)) else {
            return nil
        }
        return text
    }

    // MARK: - Snapshots

    public func saveSnapshot(named name: String) {
        let snapDir = overlayDirectoryURL.appendingPathComponent("snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        let safe = name.isEmpty ? "snapshot-\(Int(Date().timeIntervalSince1970))" : name
        let path = snapDir.appendingPathComponent("\(safe).snap").path
        link?.send(.snapshotSave(path: path))
        lock.withLock { _transferStatus = "Saved snapshot \(safe)" }
        notify()
    }

    public func resumeSnapshot() {
        link?.send(.snapshotResume)
        lock.withLock { _transferStatus = "Resumed snapshot" }
        notify()
    }

    // MARK: - Guest Apps & Tweaks

    public func refreshInstalledApps() {
        guard let link else { return }
        lock.withLock { _appsStatus = "Loading…" }
        notify()
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard agent.isAlive else {
                self.lock.withLock {
                    if agent.status == 2 {
                        self._appsStatus =
                            self._apps.isEmpty
                            ? "Device asleep"
                            : "\(self._apps.count) \(self._apps.count == 1 ? "app" : "apps")"
                    } else {
                        self._apps = []
                        self._appsStatus = "Waiting for guest agent"
                    }
                }
                self.notify()
                return
            }
            do {
                let iconCacheDir = self.overlayDirectoryURL.appendingPathComponent("AppIcons", isDirectory: true)
                let apps = try await GuestAppTools.listUserApps(agent: agent, iconCacheDir: iconCacheDir)
                self.lock.withLock {
                    self._apps = apps
                    self._appsStatus =
                        apps.isEmpty ? "No installed apps" : "\(apps.count) \(apps.count == 1 ? "app" : "apps")"
                }
            } catch {
                self.lock.withLock {
                    self._apps = []
                    self._appsStatus = error.localizedDescription
                }
            }
            self.notify()
        }
    }

    public func installIPA(at url: URL, appName: String = "") {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            do {
                let result = try await GuestAppTools.installIPA(
                    at: url,
                    appName: appName,
                    boardRaw: self.board.rawValue,
                    link: link,
                    agent: agent,
                    toolSearchRoots: self.toolSearchRoots
                ) { [weak self] status in
                    guard let self else { return }
                    self.lock.withLock { self._transferStatus = status }
                    self.notify()
                }
                self.lock.withLock { self._transferStatus = "Installed \(result.displayName)" }
                self.notify()
                self.refreshInstalledApps()
            } catch {
                self.lock.withLock { self._transferStatus = "Install failed: \(error.localizedDescription)" }
                self.notify()
            }
        }
    }

    public func uninstallApp(bundleID: String) {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            self.lock.withLock { self._transferStatus = "Removing \(bundleID)…" }
            self.notify()
            do {
                _ = try await GuestAppTools.uninstallApp(
                    bundleID: bundleID,
                    boardRaw: self.board.rawValue,
                    link: link,
                    agent: agent,
                    toolSearchRoots: self.toolSearchRoots
                )
                self.lock.withLock { self._transferStatus = "Removed \(bundleID)" }
                self.notify()
                self.refreshInstalledApps()
            } catch {
                self.lock.withLock { self._transferStatus = "Uninstall failed: \(error.localizedDescription)" }
                self.notify()
            }
        }
    }

    public func launchApp(bundleID: String) {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            do {
                try await GuestAppTools.launchApp(bundleID: bundleID, link: link, agent: agent)
                self.lock.withLock { self._transferStatus = "Launched \(bundleID)" }
            } catch {
                self.lock.withLock { self._transferStatus = "Launch failed: \(error.localizedDescription)" }
            }
            self.notify()
        }
    }

    public func importMedia(at localURL: URL) {
        guard let link else { return }
        let name = localURL.lastPathComponent
        lock.withLock { _transferStatus = "Importing \(name)…" }
        notify()
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard await GuestAppTools.ensureAwake(link: link, agent: agent) else {
                self.lock.withLock { self._transferStatus = "Import failed: Guest agent unavailable" }
                self.notify()
                return
            }
            do {
                let remote = try await GuestAppTools.importMediaFile(agent: agent, localURL: localURL)
                self.lock.withLock { self._transferStatus = "Uploaded \(name) to \(remote)" }
            } catch {
                self.lock.withLock { self._transferStatus = "Import failed: \(error.localizedDescription)" }
            }
            self.notify()
        }
    }

    public func applyTweak(_ tweak: Tweak, enabled: Bool, iosVersion: String) {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard await GuestAppTools.ensureAwake(link: link, agent: agent) else { return }
            do {
                try await GuestAppTools.applyTweak(agent: agent, tweak: tweak, enabled: enabled, iosVersion: iosVersion)
                self.lock.withLock {
                    self._transferStatus = "\(tweak.title) \(enabled ? "enabled" : "disabled")"
                }
            } catch {
                self.lock.withLock {
                    self._transferStatus = "Tweak failed: \(error.localizedDescription)"
                }
            }
            self.notify()
        }
    }

    public func setCarrier(name: String, signal: Int, dataType: String) {
        Task.detached { [weak self] in
            guard let self else { return }
            if !name.isEmpty { _ = await self.modemSet(property: "carrier", value: name) }
            _ = await self.modemSet(property: "signal", value: "\(max(0, min(5, signal)))")
            if !dataType.isEmpty { _ = await self.modemSet(property: "data", value: dataType) }
        }
    }

    public func simulateCall(action: String, number: String = "") {
        Task.detached { [weak self] in
            guard let self else { return }
            switch action {
            case "incoming":
                _ = await self.modemSet(property: "call", value: number.isEmpty ? "+1 (555) 019-2009" : number)
            case "answer":
                _ = await self.modemSet(property: "call", value: "answer")
            default:
                _ = await self.modemSet(property: "call", value: "hangup")
            }
        }
    }

    // MARK: - Diagnostics & Serial Log

    public func tailSerialLog(maxBytes: Int = 32_768) -> String {
        DiagnosticsExport.tail(of: serialLogURL, limit: maxBytes).text
    }

    public func exportDiagnostics(
        to destination: URL,
        appLogs: [URL] = [],
        deviceName: String,
        iosVersion: String,
        build: String
    ) async throws {
        let info = GuestAppTools.bugReportText(
            deviceName: deviceName,
            board: board.rawValue,
            iosVersion: iosVersion,
            build: build
        )
        try await DiagnosticsExport.write(
            to: destination,
            logs: appLogs,
            deviceLogs: [serialLogURL],
            info: info
        )
    }
}
