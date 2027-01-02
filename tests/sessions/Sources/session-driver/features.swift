// `sessions features`: one device run as the app runs it (DeviceSessionHost and EmulatorController, from a copy of the
// app's bundle this driver stands in as the executable of), every feature the app offers used once, and each judged by
// the guest's own answer or by the picture. A feature that fails is recovered from and the next one runs. Emits one
// `feature` event each: its verdict, the evidence and the seconds.

import AVFoundation
import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import SessionKit

@testable import LightTouchCore

struct FeaturesConfig: Decodable {
    /// The firmware entry whose device `sessions` published under the run's state.
    var entry: String
    var ipa: String
    /// The same app at a newer version.
    var upgradeIPA: String
    var song: String
    /// What the guest's microphone hears: a 1 kHz tone, and "What time is it?".
    var tone: String
    var question: String
    /// The guest's HTTP client (contrib/it-proxy), which says when Wi-Fi has joined.
    var httpget: String
    /// The guest's pasteboard and CoreLocation's heading and location, read by a tool of ours.
    var pbtool: String
    var heading: String
    var location: String
    /// The device's IPSW, which jailbreaking an A5 or A6 needs.
    var ipsw: String?
    /// Where firmwarekit keeps what a jailbreak downloads: never the app's own caches.
    var cache: String
    /// These features only.
    var only: Set<String>?
}

/// Why a feature didn't simply work.
enum Verdict: Error {
    case broken(String)
    case notOffered(String)
    case unjudged(String)
}

@MainActor final class FeatureRun {
    let c: FeaturesConfig
    let host = DeviceSessionHost()
    let entry: FirmwareCatalog.Entry
    let board: Board
    let version: String
    let runsAgent: Bool
    let page = GuestPage()
    let monitor = Monitor()
    let wav = work.appendingPathComponent("audio/guest.wav")
    let pad: Bool
    /// The next fresh helper's networks reach nothing but the helper.
    var restricted = false
    var copies: [String] = []
    var clipboard = ClipboardSync()
    /// The Home screen as first seen, for a guest with no agent to name it.
    var homePicture: Picture?
    /// Why Safari never showed the page: what it judges can't be judged.
    var pageFailure: String?
    var movie: URL?
    var installedID: String?
    var neverReady = false
    /// This run jailbroke the stopped device.
    var isJailbroken = false
    var fresh: Device?

    init(_ c: FeaturesConfig) {
        self.c = c
        Machines.helper = DeviceLink.Configuration.bundledHelper  // as the app's launch: what each board has
        guard let entry = FirmwareCatalog.bundled.entry(id: c.entry), let board = entry.profile else {
            fail("no catalog entry \(c.entry)")
        }
        (self.entry, self.board, version) = (entry, board, entry.version)
        runsAgent = GuestPackage.runsAgent(firmware: entry.id)
        pad = board.facts.kind == .iPad
        try? FileManager.default.createDirectory(at: wav.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Silent, with a monitor for the microphone, and the page's address on wifi0: the rest is the app's boot.
        EmulatorHostServices.current = EmulatorHostServices(
            onGuestPasteboard: { [weak self] text, _ in self?.guestCopied(text) },
            bootConfiguration: { [weak self] in self?.quiet($0) ?? $0 }
        )
    }

    private func quiet(_ built: BootConfig) -> BootConfig {
        var config = built
        for i in config.argv.indices.dropLast() {
            if config.argv[i] == "-audio" { config.argv[i + 1] = "driver=wav,path=\(wav.path)" }
            if config.argv[i] == "-netdev", config.argv[i + 1].hasPrefix("user,id=wifi0") {
                if restricted { config.argv[i + 1] += ",restrict=on" }
                config.argv[i + 1] += page.guestForward
            }
        }
        config.argv += monitor.arguments
        config.files?.readWrite.append(wav.deletingLastPathComponent().path)
        config.files?.readOnly += [c.tone, c.question]
        return config
    }

    // MARK: The device

    /// The device's controller, or its last one while it has none (stopped, being jailbroken).
    var emulator: EmulatorController {
        if let now = host.session(for: entry)?.emulator { controller = now }
        return controller
    }
    private var controller: EmulatorController!
    /// This boot's helper, with the driver's gestures.
    var d: Device {
        if fresh == nil || fresh?.controller !== emulator || fresh?.process == nil {
            fresh = Device(controller: emulator)
        }
        return fresh!
    }
    var agent: GuestAgent? { runsAgent && emulator.guestAgentAlive ? emulator.guestAgent : nil }
    func isAtLeast(_ v: String) -> Bool { version.compare(v, options: .numeric) != .orderedAscending }

    func until(_ seconds: Double, _ condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline && !Task.isCancelled
        return false
    }

    var turns: Int {
        PanelCapture.quarterTurns(guestTurn: board.panelRotation, deviceDegrees: emulator.rotationDegrees)
    }
    /// The picture as the window shows it.
    func image() -> CGImage? {
        guard let surface = emulator.link?.frontSurface()?.surface, let scan = FrameTools.image(surface) else {
            return nil
        }
        return PanelCapture.rotated(scan, clockwiseQuarterTurns: turns)
    }
    func look() throws -> Picture {
        guard let picture = image().flatMap(Picture.init) else { throw Verdict.broken("no picture") }
        return picture
    }
    @discardableResult func shot(_ name: String) -> URL? {
        let url = d.dir.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + ".png")
        return image().flatMap { FrameTools.writePNG($0, to: url) ? url : nil }
    }
    /// Waits until the picture holds still for half a second.
    func settle(_ seconds: Double = 8) async {
        var last = image().flatMap(Picture.init)
        _ = await until(seconds) {
            try? await Task.sleep(for: .milliseconds(500))
            defer { last = image().flatMap(Picture.init) }
            guard let last, let now = image().flatMap(Picture.init) else { return false }
            return now.changed(from: last, rows: 0...1) == 0
        }
    }
    /// A phone's screen's height in points of 320 across: bars and keyboards keep theirs on a taller one.
    var height: Double { 320 * board.uprightScreenPixels.height / board.uprightScreenPixels.width }
    /// A tap where the window shows (`u`, `v`), on the guest's clock.
    func tap(_ u: Double, _ v: Double, hold: Int64 = 80) async {
        let (x, y) = touchPoint(shown: u, v, turns: turns)
        await d.gesture(HostInputAutomation.tap(x, y, hold: hold), "tap")
    }
    /// The same as the window's mouse makes it.
    func click(_ u: Double, _ v: Double) async {
        let (x, y) = touchPoint(shown: u, v, turns: turns)
        emulator.link?.send(.touch(slot: 0, phase: 0, x: x, y: y))
        try? await Task.sleep(for: .milliseconds(90))
        emulator.link?.send(.touch(slot: 0, phase: 2, x: x, y: y))
    }

    /// A tap that must show in `rows` of the picture, made again if it doesn't: a guest still busy with the last thing
    /// can miss one, as it can a person's.
    func press(
        _ u: Double,
        _ v: Double,
        shows rows: ClosedRange<Double>,
        within seconds: Double = 4,
        _ what: String
    ) async throws {
        let before = try look()
        for _ in 0..<3 {
            await tap(u, v)
            if await until(seconds, { (try? self.look().changed(from: before, rows: rows)) ?? 0 > 0.003 }) { return }
        }
        throw Verdict.broken("\(what) did nothing, tapped three times")
    }

    func front() async -> (bundleID: String, name: String)? { try? await agent?.frontmost() }
    func isHome() async -> Bool {
        if agent != nil {
            let front = await front()
            return front?.bundleID == "com.apple.springboard" && front?.name == "Home Screen"
        }
        guard let homePicture, let now = try? look() else { return false }
        return now.changed(from: homePicture) < 0.1
    }
    @discardableResult func goHome() async -> Bool {
        for _ in 0..<4 {
            if await isHome() { return true }
            await d.home()
            if await until(4, { await self.isHome() }) { return true }
        }
        return false
    }
    func isLockedOrAsleep() async -> Bool {
        if emulator.isSleeping { return true }
        return (try? await agent?.isLocked()) == true
    }
    func unlock() async {
        if emulator.isSleeping || d.displaySleeping == true {
            await d.home()
            _ = await until(5) { d.displaySleeping != true }
        }
        if let agent, (try? await agent.isLocked()) == false { return }
        if agent == nil, await isHome() { return }
        await d.slideToUnlock(emulator.bootGeneration, agent: agent)
    }
    /// An app to the front: as the app opens one where there is an agent, else its icon.
    func open(_ bundleID: String, icon: String) async throws {
        if await isLockedOrAsleep() { await unlock() }  // after a pause its idle timer is long over
        if agent != nil {
            if await front()?.bundleID == bundleID { return }
            do { try await emulator.launchApp(bundleID) } catch {
                throw Verdict.broken("\(icon) didn't open: \(error)")
            }
            // Before 5.0 one bundle holds two apps: Music is com.apple.mobileipod-AudioPlayer.
            guard
                await until(
                    40,
                    { (await self.front()?.bundleID).map { $0 == bundleID || $0.hasPrefix(bundleID + "-") } == true })
            else {
                throw Verdict.broken(
                    "\(icon) isn't in front after it was opened (\(await front()?.bundleID ?? "none"))")
            }
        } else {
            await goHome()
            // The reader misses the first iPhone's "iPod" on its dock.
            let dock = icon == "iPod" ? TextReader.Line(text: icon, x: 0.875, y: 0.985) : nil
            guard
                let label = image().flatMap({ image in TextReader.read(image).first { $0.text.contains(icon) } })
                    ?? dock
            else { throw Verdict.broken("no \(icon) icon read on the Home screen") }
            let before = try look()
            await tap(label.x, label.y - 0.06)
            guard await until(15, { (try? self.look().changed(from: before)) ?? 0 > 0.3 }) else {
                throw Verdict.broken("\(icon) didn't open from its icon")
            }
        }
        await settle()
        await dismissTips()
    }
    /// What iOS says once by itself, in an alert that takes Home and Lock for itself: 4.x's tip on moving icons, and
    /// 6.x's offer of Siri some time after the first unlock.
    func dismissTips() async {
        guard !isAtLeast("7.0"), let words = image().map({ TextReader.read($0) }),
            words.contains(where: { $0.text.contains("Can Siri Help") || $0.text.contains("Edit Home Screen") }),
            let button = words.first(where: { $0.text == "Dismiss" })
        else { return }
        await tap(button.x, button.y)
        await settle()
    }
    func guestCopied(_ text: String) {
        // As the app's ClipboardSharing takes a copy while the user is at the device; the Mac's pasteboard isn't here.
        if case .take(let text) = clipboard.guestCopied(text, focused: true, lastInteraction: .now) {
            copies.append(text)
        }
    }
    func guestFile(_ path: String) async -> Data? {
        guard let agent else { return nil }
        return (try? await agent.get(path, limit: 64 << 20)) ?? nil
    }
    func guestPlist(_ domain: String) async -> [String: Any] {
        guard let data = await guestFile("\(GuestServices.preferences)/\(domain).plist") else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }
    /// Throws where the device doesn't answer over USB, which each of the app's services needs.
    func usb() async throws {
        guard await until(60, { await self.emulator.deviceReady() }) else {
            throw Verdict.broken("the device doesn't answer over USB")
        }
    }
    func spawn(probe: String, _ arguments: [String] = []) async throws -> String {
        let local = URL(fileURLWithPath: probe)
        guard let agent, let bytes = try? Data(contentsOf: local) else {
            throw Verdict.unjudged(agent == nil ? "no guest agent" : "no \(probe): build it (its build.sh)")
        }
        // locationd lets in without a prompt what is under /usr/, which from 7.0 is read only.
        var remote = "/usr/local/bin/ltm-\(local.lastPathComponent)"
        do { try await agent.put(remote, mode: 0o755, bytes) } catch {
            remote = "/tmp/ltm-\(local.lastPathComponent)"
            try await agent.put(remote, mode: 0o755, bytes)
        }
        return String(decoding: try await agent.spawn([remote] + arguments), as: UTF8.self)
    }

    // MARK: Features

    /// Uses one feature; whatever it throws is its verdict, and the device is brought back to Home after a failure.
    func feature(_ name: String, _ seconds: Double = 60, _ body: @escaping @MainActor () async throws -> String) async {
        guard c.only?.contains(name) != false || name.hasPrefix("ready") || name == "Setup or Home" else { return }
        let start = Date()
        var (verdict, evidence) = ("works", "")
        do {
            guard !emulator.isDead else { throw Verdict.broken("the device isn't running: \(emulator.statusLine)") }
            // It locks itself between features that don't touch it.
            if emulator.isRunning, await isLockedOrAsleep() { await unlock() }
            let result = await withSoftDeadline(seconds) { @MainActor () -> Result<String, Error> in
                do { return .success(try await body()) } catch { return .failure(error) }
            }
            guard let result else { throw Verdict.broken("no answer in \(Int(seconds)) s") }
            evidence = try result.get()
        } catch Verdict.notOffered(let why) {
            (verdict, evidence) = ("not offered", why)
        } catch Verdict.unjudged(let why) {
            (verdict, evidence) = ("can't judge", why)
        } catch Verdict.broken(let why) {
            (verdict, evidence) = ("broken", why)
        } catch {
            (verdict, evidence) = ("broken", "\(error)")
        }
        let picture = verdict == "broken" ? shot("broken-\(name)")?.lastPathComponent ?? "" : ""
        emit(
            "feature",
            [
                "name": name, "verdict": verdict, "evidence": evidence, "picture": picture,
                "seconds": (Date().timeIntervalSince(start) * 10).rounded() / 10
            ]
        )
        if verdict == "broken" { await recover() }
    }
    private var recovering = false
    func recover() async {
        if emulator.isPoweredOff { return }  // stopped on purpose
        if emulator.isPaused { emulator.resume() }
        if emulator.isDead {
            // Let go for a jailbreak that failed: the next boot starts it.
            // One that still doesn't start is what it is.
            guard let session = host.session(for: entry), !recovering else { return }
            recovering = true
            defer { recovering = false }
            return await boot("restarted after a failure") { self.host.restart(session) }
        }
        await unlock()
        _ = await goHome()
    }

    /// `start`, until the app says the device is ready or that it isn't, then to its first screen.
    func boot(_ what: String, _ start: @escaping @MainActor () -> Void) async {
        let old = host.session(for: entry)?.emulator
        let generation = old?.bootGeneration
        let began = Date()
        start()
        // The new boot's controller (a restart in place keeps it and renews its boot).
        _ = await until(60) {
            guard let now = host.session(for: entry)?.emulator else { return false }
            return now !== old || now.bootGeneration != generation && now.deviceReachable != true
        }
        fresh = nil
        pageFailure = nil
        await feature("ready (\(what))", board.bootBudget + 120) { [self] in
            // One that waited out its first start in vain gets half a minute on the screen at the later ones.
            var painted: Date?
            _ = await until(board.bootBudget + 60) {
                if emulator.isPainting, neverReady { painted = painted ?? Date() }
                if let painted, Date().timeIntervalSince(painted) > 30 { return true }
                return
                    emulator.deviceReachable == true || emulator.readinessFailure != nil || emulator.isDead
            }
            let e = emulator
            guard e.deviceReachable == true, e.isRunning else {
                neverReady = true
                throw Verdict.broken(
                    "the app never called it ready: \(e.statusLine), stage \(e.bootStage)"
                        + (e.deviceNotice.map { ", notice “\($0)”" } ?? "") + (e.isPainting ? ", the screen is up" : "")
                )
            }
            return "the app called it ready in \(Int(Date().timeIntervalSince(began))) s"
        }
        // What this boot started, for `sessions` to end if this driver dies first.
        let daemon = (try? String(contentsOf: emulator.instance.paths.usbmuxPID, encoding: .utf8)) ?? ""
        try? "\(emulator.link?.pid ?? 0)\n\(daemon)\n".appendLine(to: work.appendingPathComponent("pids"))
        if runsAgent { _ = await emulator.guestAgent.waitAlive(seconds: 60) }
        // “Trust This Computer?”, over everything until a person answers it.
        if isAtLeast("7.0") { await d.trustThisComputer(emulator.bootGeneration, 60) }
    }

    func run() async {
        // It would end the app, which doesn't ignore it: where, for `sessions` to report, and on.
        signal(SIGPIPE) { _ in
            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 40)
            let count = backtrace(&frames, 40)
            _ = write(STDOUT_FILENO, "SIGPIPE\n", 8)
            backtrace_symbols_fd(&frames, count, STDOUT_FILENO)
        }
        host.library.reload()
        // Straight to wifi0: the app's proxy, which an A5's or A6's guest sends everything through, refuses the page's
        // private address. The proxy has its own check.
        if let instance = host.instance(for: entry) {
            try? WebProxyConfiguration(mode: .off).save(in: WebProxyConfiguration.directory(for: instance))
        }
        await boot("first start") { self.host.start(self.entry) }
        await firstScreen()
        await buttons()
        await safari()
        await sound()
        await phone()
        await network()
        await content()
        await capture()
        await settings()
        if c.only.map({ !$0.isDisjoint(with: ["Force Stop", "Jailbreak", "Shut Down", "erased"]) }) != false {
            await machine()
        }
        for (name, why) in [
            ("camera", "being built on the camera branches; its check goes here"),
            ("Play on Phone", "needs a second device's browser"),
            (
                "bezels and zoom and Live Text",
                "the window draws them: Include Device Bezel, Select Text on Screen, Special Trick"
            ),
            ("free-form screen", "a boot of its own: sessions single --panel WxH")
        ] {
            emit("feature", ["name": name, "verdict": "can't judge", "evidence": why, "seconds": 0])
        }
        await emulator.halt().value
        let said = page.reports.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) }
        try? Data(said.joined(separator: Data("\n".utf8))).write(to: work.appendingPathComponent("page.jsonl"))
        emit("done")
        exit(0)
    }
}
