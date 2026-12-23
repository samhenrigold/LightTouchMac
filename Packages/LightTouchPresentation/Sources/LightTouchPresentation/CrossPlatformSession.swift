// Shared cross-platform live device session controller used by both LightTouchWin
// (via LightTouchSwiftBridge) and LightTouchGTK (Linux). Drives the out-of-process
// LightTouchDevice helper via DeviceLink + GuestAgent + GuestAppTools + LightTouchCore
// so Windows and Linux share identical emulator lifecycle, guest-package composition,
// TLS 1.0 MITM proxy trust, hardware controls, carrier/modem/GPS walk, tweaks,
// hidden apps, accessibility, media library import, clipboard, snapshots, and diagnostics.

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
    public var iosVersion: String
    public var build: String
    public var bootromPath: String?
    public var verboseBoot: Bool
    public var debugPort: Int?
    public var netRestricted: Bool
    public var localNetwork: Bool
    public var angle: Bool
    public var refreshHz: Int
    public var tweakSettings: TweakSettings
    public var carrierSettings: CarrierSettings?
    public var toolSearchRoots: [URL]

    public init(
        helperURL: URL,
        qemuLibraryURL: URL,
        baseDirectoryURL: URL,
        overlayDirectoryURL: URL,
        board: Board,
        iosVersion: String = "3.1.3",
        build: String = "",
        bootromPath: String? = nil,
        verboseBoot: Bool = false,
        debugPort: Int? = nil,
        netRestricted: Bool = false,
        localNetwork: Bool = false,
        angle: Bool = true,
        refreshHz: Int = 60,
        tweakSettings: TweakSettings = TweakSettings(),
        carrierSettings: CarrierSettings? = nil,
        toolSearchRoots: [URL] = []
    ) {
        self.helperURL = helperURL
        self.qemuLibraryURL = qemuLibraryURL
        self.baseDirectoryURL = baseDirectoryURL
        self.overlayDirectoryURL = overlayDirectoryURL
        self.board = board
        self.iosVersion = iosVersion
        self.build = build
        self.bootromPath = bootromPath
        self.verboseBoot = verboseBoot
        self.debugPort = debugPort
        self.netRestricted = netRestricted
        self.localNetwork = localNetwork
        self.angle = angle
        self.refreshHz = refreshHz
        self.tweakSettings = tweakSettings
        self.carrierSettings = carrierSettings
        self.toolSearchRoots = toolSearchRoots
    }
}

public nonisolated struct CrossPlatformSentSMS: Sendable, Codable, Equatable, Identifiable {
    public var id: Int
    public var number: String
    public var text: String

    public init(id: Int, number: String, text: String) {
        self.id = id
        self.number = number
        self.text = text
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
    public var hiddenApps: [HiddenApp]
    public var activeAccessibility: Set<AccessibilityFeature>
    public var tweakSettings: TweakSettings
    public var modemStatus: ModemStatus?
    public var sentSMS: [CrossPlatformSentSMS]
    public var isWalkingGPS: Bool
    public var isMuted: Bool
    public var vibrationSerial: UInt64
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
        hiddenApps: [HiddenApp] = [],
        activeAccessibility: Set<AccessibilityFeature> = [],
        tweakSettings: TweakSettings = TweakSettings(),
        modemStatus: ModemStatus? = nil,
        sentSMS: [CrossPlatformSentSMS] = [],
        isWalkingGPS: Bool = false,
        isMuted: Bool = false,
        vibrationSerial: UInt64 = 0,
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
        self.hiddenApps = hiddenApps
        self.activeAccessibility = activeAccessibility
        self.tweakSettings = tweakSettings
        self.modemStatus = modemStatus
        self.sentSMS = sentSMS
        self.isWalkingGPS = isWalkingGPS
        self.isMuted = isMuted
        self.vibrationSerial = vibrationSerial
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
    public let webProxy: CrossPlatformWebProxy

    private let lock = NSLock()
    private var _link: DeviceLink?
    private var _baseDirectoryURL: URL?
    private var _iosVersion = "3.1.3"
    private var _build = ""
    private var _packaged = false
    private var _isRunning = false
    private var _appsStatus = "Waiting for guest agent"
    private var _apps: [GuestAppInfo] = []
    private var _hiddenApps: [HiddenApp] = []
    private var _activeAccessibility: Set<AccessibilityFeature> = []
    private var _tweakSettings = TweakSettings()
    private var _modemStatus: ModemStatus?
    private var _lastMOSMSCount: Int?
    private var _sentSMS: [CrossPlatformSentSMS] = []
    private var _walkTask: Task<Void, Never>?
    private var _walkOrigin = GPSLocation(latitude: 37.33182, longitude: -122.03118)
    private var _walkAngle = 0.0
    private var _isWalkingGPS = false
    private var _postBootTask: Task<Void, Never>?
    private var _isMuted = false
    private var _audioGen: UInt64 = 0
    private var _audioPlayerProc: Process?
    private var _audioPlayerStdin: FileHandle?
    private var _nativeLogHandle: FileHandle?
    private var _vibrationSerial: UInt64 = 0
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
        self.webProxy = CrossPlatformWebProxy(
            caDirectory: overlayDirectoryURL.appendingPathComponent("web-proxy", isDirectory: true)
        )
        self._onStateChanged = onStateChanged
    }

    deinit {
        _walkTask?.cancel()
        _postBootTask?.cancel()
        stopLinuxAudioSink()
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
                hiddenApps: _hiddenApps,
                activeAccessibility: _activeAccessibility,
                tweakSettings: _tweakSettings,
                modemStatus: _modemStatus,
                sentSMS: _sentSMS,
                isWalkingGPS: _isWalkingGPS,
                isMuted: _isMuted,
                vibrationSerial: _vibrationSerial,
                transferStatus: _transferStatus,
                guestClipboard: _guestClipboard,
                guestClipboardSerial: _guestClipboardSerial,
                snapshots: snaps
            )
        }
    }

    /// Starts the helper process, composes the `.itpack` guest offer, boots QEMU via
    /// `PreparedDeviceBoot`, and launches background guest CA trust + timezone + tweak setup.
    public func start(options: CrossPlatformBootOptions) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: options.overlayDirectoryURL, withIntermediateDirectories: true)

        lock.withLock {
            _baseDirectoryURL = options.baseDirectoryURL
            _iosVersion = options.iosVersion
            _build = options.build
            _tweakSettings = options.tweakSettings
        }

        #if os(Windows)
            let logDesc: Int32 = -1
        #else
            let nativeLogURL = options.overlayDirectoryURL.appendingPathComponent("native.log")
            if !fm.fileExists(atPath: nativeLogURL.path) {
                _ = fm.createFile(atPath: nativeLogURL.path, contents: nil)
            }
            let logHandle = try? FileHandle(forWritingTo: nativeLogURL)
            _ = try? logHandle?.seekToEnd()
            lock.withLock { _nativeLogHandle = logHandle }
            let logDesc: Int32 = logHandle?.fileDescriptor ?? -1
        #endif

        var cfg = DeviceLink.Configuration(
            instance: UUID(),
            outputDescriptor: logDesc
        )
        cfg.helper = options.helperURL
        cfg.dylib = options.qemuLibraryURL.path
        cfg.board = options.board.rawValue
        #if os(Linux)
            if ProcessInfo.processInfo.environment["DISPLAY"] == nil {
                cfg.environment["DISPLAY"] = ":0"
            }
        #endif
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
            case .agentReport(let text):
                if text.isEmpty { self.agentCache.reset() }
            case .audio(_, _, let pcm):
                if !pcm.isEmpty {
                    let fh = self.lock.withLock { self._isMuted ? nil : self._audioPlayerStdin }
                    if let fh { try? fh.write(contentsOf: pcm) }
                }
            case .qemuExited:
                self.lock.withLock { self._isRunning = false }
                self.stopLinuxAudioSink()
                self.notify()
            default:
                break
            }
        }
        newLink.onTerminated = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self._isRunning = false }
            self.stopLinuxAudioSink()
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
        let bootClock = options.tweakSettings.clock(clockPinned: false)
        let boot = try PreparedDeviceBoot.prepare(
            board: options.board,
            base: options.baseDirectoryURL,
            overlay: options.overlayDirectoryURL,
            writableNOR: writableNOR,
            storageKey: nil,
            bootrom: resolvedBootrom,
            clock: bootClock
        )

        let workDir = options.overlayDirectoryURL.appendingPathComponent("work", isDirectory: true)
        let guestOfferPath = GuestAppTools.composeGuestOffer(
            board: options.board,
            build: options.build,
            baseDirectoryURL: options.baseDirectoryURL,
            workDirectoryURL: workDir,
            guestPackageSupported: newLink.status?.guestPackageSupported ?? true,
            searchRoots: options.toolSearchRoots.isEmpty ? self.toolSearchRoots : options.toolSearchRoots
        )
        lock.withLock { _packaged = (guestOfferPath != nil) }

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
            guestPackage: guestOfferPath,
            serial: "file:\(serialLogURL.path)",
            audio: ["-audio", "driver=none"],
            netdev: BootRecipe.wifiNetdev(
                guestForward: webProxy.guestForward,
                restricted: options.netRestricted,
                localNetwork: options.localNetwork
            ),
            carrier: options.board.hasCellular ? options.carrierSettings : nil,
            refreshHz: options.refreshHz,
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
            newLink.send(.screenVisible(true))
            startLinuxAudioSinkIfAvailable()
            schedulePostBootSetup(link: newLink)
            notify()
        case .failure(let msg):
            throw NSError(
                domain: "LightTouch.Session",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
        default:
            throw NSError(
                domain: "LightTouch.Session",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected boot reply from helper."]
            )
        }
    }

    /// Runs once per boot after `agent.waitAlive` to configure guest Wi-Fi proxy routing,
    /// trust the TLS 1.0 MITM Root CA, synchronize the host time zone, and apply saved tweaks.
    private func schedulePostBootSetup(link: DeviceLink) {
        lock.withLock {
            _postBootTask?.cancel()
            _postBootTask = Task.detached { [weak self] in
                guard let self else { return }
                let agent = GuestAgent(link: link, cache: self.agentCache)
                guard await agent.waitAlive(seconds: 60), !Task.isCancelled else { return }
                let (packaged, build, version, tweaks) = self.lock.withLock {
                    (self._packaged, self._build, self._iosVersion, self._tweakSettings)
                }
                let guest = GuestServices(agent: agent, packaged: packaged)

                // 1. Auto-route HTTP/HTTPS through proxy and install Root CA into guest keychain
                if let caDER = self.webProxy.prepareRootCA() {
                    let roots = self.toolSearchRoots
                    let b = self.board
                    let localLoader: (String) throws -> Data = { name in
                        guard
                            let d = GuestAppTools.resolveGuestToolData(
                                named: name,
                                board: b,
                                build: build,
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

                // 2. Sync host time zone (preserving clock if Time Machine is on)
                _ = try? await guest.applyTimeZone(
                    TimeZone.current.identifier,
                    keepClock: tweaks.isOn(.timeMachine)
                )

                // 3. Re-apply saved tweaks & read initial Accessibility + Installed Apps
                if !tweaks.on.isEmpty || !tweaks.written.isEmpty {
                    if let res = try? await GuestAppTools.applyTweakSettings(
                        tweaks,
                        version: version,
                        agent: agent,
                        packaged: packaged,
                        again: false
                    ) {
                        self.lock.withLock { self._tweakSettings = res.settings }
                    }
                }
                if let ax = try? await GuestAppTools.readAccessibility(agent: agent) {
                    self.lock.withLock { self._activeAccessibility = ax }
                }
                self.refreshInstalledApps()
                self.notify()
            }
        }
    }

    public func stop() {
        let current = lock.withLock { () -> DeviceLink? in
            _isRunning = false
            _walkTask?.cancel()
            _walkTask = nil
            _isWalkingGPS = false
            _postBootTask?.cancel()
            _postBootTask = nil
            return _link
        }
        stopLinuxAudioSink()
        current?.send(.machine(.quit))
        current?.terminate()
        notify()
    }

    public func forceStop() {
        let current = lock.withLock { () -> DeviceLink? in
            _isRunning = false
            _walkTask?.cancel()
            _walkTask = nil
            _isWalkingGPS = false
            _postBootTask?.cancel()
            _postBootTask = nil
            return _link
        }
        stopLinuxAudioSink()
        current?.kill()
        notify()
    }

    public func pause() { link?.send(.machine(.pause)) }
    public func resume() { link?.send(.machine(.resume)) }
    public func reset() { link?.send(.machine(.reset)) }
    public func shutdown() { link?.send(.machine(.shutdown)) }

    // MARK: - Live Audio Streaming & Mute

    public var isMuted: Bool {
        lock.withLock { _isMuted }
    }

    public func setMuted(_ muted: Bool) {
        lock.withLock { _isMuted = muted }
        if muted {
            stopLinuxAudioSink()
        } else if isRunning {
            startLinuxAudioSinkIfAvailable()
        }
        notify()
    }

    private func startLinuxAudioSinkIfAvailable() {
        #if os(Linux)
            let env = ProcessInfo.processInfo.environment
            if env["LTG_AUTO_SCREENSHOT"] != nil { return }
            let muted = lock.withLock { _isMuted || _audioPlayerProc != nil }
            if muted { return }
            guard let link else { return }
            let playerCandidates = ["/usr/bin/paplay", "/bin/paplay"]
            guard let exe = playerCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: exe)
            proc.arguments = [
                "--raw", "--rate=44100", "--channels=2", "--format=s16le", "--latency-msec=80"
            ]
            let pipe = Pipe()
            proc.standardInput = pipe
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            guard (try? proc.run()) != nil else { return }
            lock.withLock {
                _audioPlayerProc = proc
                _audioPlayerStdin = pipe.fileHandleForWriting
            }
            Task.detached { [weak self] in
                guard let self else { return }
                if case .audio(let gen) = try? await link.request(.audioStart, timeout: 5) {
                    self.lock.withLock { self._audioGen = gen }
                }
            }
        #endif
    }

    private func stopLinuxAudioSink() {
        let (gen, proc, stdin, currentLink) = lock.withLock {
            () -> (UInt64, Process?, FileHandle?, DeviceLink?) in
            let g = _audioGen
            let p = _audioPlayerProc
            let s = _audioPlayerStdin
            _audioGen = 0
            _audioPlayerProc = nil
            _audioPlayerStdin = nil
            return (g, p, s, _link)
        }
        if gen > 0 { currentLink?.send(.audioStop(generation: gen)) }
        if let stdin { try? stdin.close() }
        if let proc, proc.isRunning { proc.terminate() }
    }

    // MARK: - Framebuffer

    public func setScreenVisible(_ visible: Bool) {
        link?.send(.screenVisible(visible))
    }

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

    // MARK: - Carrier / Modem / GPS / Continuous Walk (Exact QEMU `ios-baseband` Wire Protocol)

    public func modemSet(property: String, value: String) async -> Bool {
        guard let link,
            case .ok(let ok) = (try? await link.request(.modemSet(property: property, value: value), timeout: 8))
        else { return false }
        return ok
    }

    public func pollModemStatus() async -> ModemStatus? {
        guard let link,
            case .modemStatus(let json?) = (try? await link.request(.modemStatus, timeout: 5)),
            let decoded = ModemStatus(json: json)
        else {
            return nil
        }
        lock.withLock {
            _modemStatus = decoded
            if let prev = _lastMOSMSCount, decoded.moSMSCount > prev, let mo = decoded.lastMOSMS {
                _sentSMS.insert(
                    CrossPlatformSentSMS(id: decoded.moSMSCount, number: mo.number, text: mo.text),
                    at: 0
                )
                if _sentSMS.count > 20 { _sentSMS = Array(_sentSMS.prefix(20)) }
            }
            _lastMOSMSCount = decoded.moSMSCount
        }
        notify()
        return decoded
    }

    public func applyCarrierNetwork(
        carrier: String,
        mccMNC: String = "310260",
        registered: Bool = true,
        simPresent: Bool = true,
        bars: Int = 5
    ) {
        Task.detached { [weak self] in
            guard let self else { return }
            if !carrier.isEmpty { _ = await self.modemSet(property: "carrier", value: carrier) }
            if !mccMNC.isEmpty { _ = await self.modemSet(property: "plmn", value: mccMNC) }
            _ = await self.modemSet(property: "registered", value: registered ? "1" : "0")
            _ = await self.modemSet(property: "sim-present", value: simPresent ? "1" : "0")
            _ = await self.modemSet(property: "bars", value: "\(max(0, min(5, bars)))")
            _ = await self.pollModemStatus()
        }
    }

    /// Backwards-compatible convenience wrapper delegating to `applyCarrierNetwork`.
    public func setCarrier(name: String, signal: Int, dataType: String = "") {
        applyCarrierNetwork(carrier: name, bars: signal)
    }

    public func simulateCall(action: String, number: String = "") {
        Task.detached { [weak self] in
            guard let self else { return }
            switch action {
            case "incoming", "ring":
                let clean = number.isEmpty ? "+15555550100" : number
                _ = await self.modemSet(property: "incoming-call", value: clean)
            case "answer":
                _ = await self.modemSet(property: "remote-answer", value: "1")
            default:
                _ = await self.modemSet(property: "remote-hangup", value: "1")
            }
            _ = await self.pollModemStatus()
        }
    }

    public func sendIncomingSMS(sender: String, text: String) {
        guard !text.isEmpty else { return }
        let cleanSender = sender.isEmpty ? "+15555550100" : sender
        Task.detached { [weak self] in
            guard let self else { return }
            _ = await self.modemSet(property: "incoming-sms", value: "\(cleanSender)|\(text)")
            _ = await self.pollModemStatus()
        }
    }

    public func setGPSLocation(latitude: Double, longitude: Double) {
        let loc = GPSLocation(latitude: latitude, longitude: longitude)
        guard loc.isValid else { return }
        lock.withLock {
            _walkTask?.cancel()
            _walkTask = nil
            _isWalkingGPS = false
            _walkOrigin = loc
        }
        Task.detached { [weak self] in
            guard let self else { return }
            _ = await self.modemSet(property: "gps-fix", value: loc.fix())
            _ = await self.pollModemStatus()
        }
        notify()
    }

    /// Starts or stops continuous 1 Hz GPS walking around `origin`, matching `CarrierPanelModel`.
    public func toggleGPSWalk(latitude: Double, longitude: Double) {
        let shouldStart = lock.withLock { () -> Bool in
            if _isWalkingGPS {
                _walkTask?.cancel()
                _walkTask = nil
                _isWalkingGPS = false
                return false
            }
            let loc = GPSLocation(latitude: latitude, longitude: longitude)
            if loc.isValid { _walkOrigin = loc }
            _walkAngle = 0
            _isWalkingGPS = true
            return true
        }
        if !shouldStart {
            let stopLoc = lock.withLock { _walkOrigin }
            Task.detached { [weak self] in
                _ = await self?.modemSet(property: "gps-fix", value: stopLoc.fix())
            }
            notify()
            return
        }
        let walkSpeed = 1.4
        let walkRadius = 50.0
        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let (origin, angle) = self.lock.withLock { () -> (GPSLocation, Double) in
                    self._walkAngle += walkSpeed / walkRadius
                    return (self._walkOrigin, self._walkAngle)
                }
                let pos = origin.moved(meters: walkRadius, course: 180).moved(
                    meters: walkRadius,
                    course: angle * 180 / .pi
                )
                let course = (angle * 180 / .pi + 90).truncatingRemainder(dividingBy: 360)
                _ = await self.modemSet(
                    property: "gps-fix",
                    value: pos.fix(speed: walkSpeed, course: course)
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        lock.withLock { _walkTask = task }
        notify()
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

    // MARK: - Guest Apps, Media, Tweaks, Hidden Apps & Accessibility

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
                self.lock.withLock { self._transferStatus = "Opened \(bundleID)" }
            } catch {
                self.lock.withLock { self._transferStatus = "Open failed: \(error.localizedDescription)" }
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
            let (build, packaged) = self.lock.withLock { (self._build, self._packaged) }
            do {
                let result = try await CrossPlatformMedia.importMedia(
                    at: localURL,
                    board: self.board,
                    build: build,
                    link: link,
                    agent: agent,
                    packaged: packaged,
                    toolSearchRoots: self.toolSearchRoots
                ) { [weak self] status in
                    guard let self else { return }
                    self.lock.withLock { self._transferStatus = status }
                    self.notify()
                }
                let destName: String =
                    switch result.kind {
                    case .photo: "Photos"
                    case .song: "Music"
                    case .video: "Videos"
                    }
                self.lock.withLock {
                    self._transferStatus =
                        result.committedToLibrary
                        ? "Imported \(result.title) into \(destName)"
                        : "Copied \(result.title) to device"
                }
            } catch {
                self.lock.withLock { self._transferStatus = "Import failed: \(error.localizedDescription)" }
            }
            self.notify()
        }
    }

    public func updateTweakSettings(
        _ mutate: @Sendable (inout TweakSettings) -> Void,
        iosVersion: String? = nil,
        statusLabel: String? = nil
    ) {
        let (next, ver, packaged) = lock.withLock { () -> (TweakSettings, String, Bool) in
            mutate(&_tweakSettings)
            if let iosVersion, !iosVersion.isEmpty { _iosVersion = iosVersion }
            return (_tweakSettings, _iosVersion, _packaged)
        }
        notify()
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard await GuestAppTools.ensureAwake(link: link, agent: agent) else { return }
            do {
                let res = try await GuestAppTools.applyTweakSettings(
                    next,
                    version: ver,
                    agent: agent,
                    packaged: packaged,
                    again: true
                )
                self.lock.withLock {
                    self._tweakSettings = res.settings
                    if let statusLabel { self._transferStatus = statusLabel }
                }
            } catch {
                self.lock.withLock {
                    self._transferStatus = "Tweak failed: \(error.localizedDescription)"
                }
            }
            self.notify()
        }
    }

    public func applyTweak(_ tweak: Tweak, enabled: Bool, iosVersion: String) {
        updateTweakSettings(
            { s in
                if enabled { s.on.insert(tweak) } else { s.on.remove(tweak) }
            },
            iosVersion: iosVersion,
            statusLabel: "\(tweak.title) \(enabled ? "enabled" : "disabled")"
        )
    }

    public func refreshHiddenApps() {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard await GuestAppTools.ensureAwake(link: link, agent: agent, seconds: 10) else { return }
            let packaged = self.lock.withLock { self._packaged }
            if let found = try? await GuestAppTools.listHiddenApps(agent: agent, packaged: packaged) {
                self.lock.withLock { self._hiddenApps = found }
                self.notify()
            }
        }
    }

    public func openHiddenApp(_ app: HiddenApp) {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            let packaged = self.lock.withLock { self._packaged }
            do {
                try await GuestAppTools.openHiddenApp(
                    bundleID: app.bundleID,
                    link: link,
                    agent: agent,
                    packaged: packaged
                )
                self.lock.withLock { self._transferStatus = "Opened \(app.name)" }
            } catch {
                self.lock.withLock { self._transferStatus = "Couldn’t open \(app.name)" }
            }
            self.notify()
        }
    }

    public func setAccessibility(_ feature: AccessibilityFeature, enabled: Bool, iosVersion: String = "") {
        guard let link else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            let agent = GuestAgent(link: link, cache: self.agentCache)
            guard await GuestAppTools.ensureAwake(link: link, agent: agent) else { return }
            let (packaged, ver) = self.lock.withLock {
                (self._packaged, iosVersion.isEmpty ? self._iosVersion : iosVersion)
            }
            do {
                try await GuestAppTools.setAccessibility(feature, enabled: enabled, agent: agent, packaged: packaged)
                self.lock.withLock {
                    if enabled {
                        self._activeAccessibility.insert(feature)
                    } else {
                        self._activeAccessibility.remove(feature)
                    }
                    self._transferStatus = "\(feature.title(version: ver)) \(enabled ? "on" : "off")"
                }
            } catch {
                self.lock.withLock {
                    self._transferStatus = "Accessibility failed: \(error.localizedDescription)"
                }
            }
            self.notify()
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
        let baseURL = lock.withLock { _baseDirectoryURL }
        let tweaks = lock.withLock { Tweak.allCases.filter { _tweakSettings.isOn($0) }.map(\.title) }
        let ax = lock.withLock {
            AccessibilityFeature.allCases
                .filter { _activeAccessibility.contains($0) }
                .map { $0.title(version: iosVersion) }
        }
        let proxyDesc: String? =
            switch webProxy.mode {
            case .direct: nil
            case .offline: "off"
            case .archive(let d): "archive (\(d))"
            }
        let info = GuestAppTools.bugReportText(
            deviceName: deviceName,
            board: board.rawValue,
            iosVersion: iosVersion,
            build: build,
            state: isRunning ? "Running" : "Stopped",
            webProxyMode: proxyDesc,
            activeTweaks: tweaks,
            activeAccessibility: ax,
            baseDirectoryURL: baseURL,
            appLogURL: appLogs.first
        )
        let secrets = GuestAppTools.collectSecrets(baseDirectoryURL: baseURL)
        try await DiagnosticsExport.write(
            to: destination,
            logs: appLogs,
            deviceLogs: [serialLogURL],
            info: info,
            secrets: secrets
        )
    }
}
