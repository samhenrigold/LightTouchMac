import ArgumentParser
import Foundation
import HostRuntime
import LightTouchCore
import SessionKit

struct FeaturesCheck: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "features",
        abstract: """
            Every feature the app offers for a device, used once on the app's own controller in one headless run, each \
            judged by the guest's own answer or the picture: works, broken, not offered here, or can't be judged. \
            features.json in the work directory has them all; one broken feature doesn't stop the rest. Prepare a 5.x \
            or later base with --skip-setup.
            """
    )
    @Argument var base: String
    @Option(help: "The device's IPSW, which jailbreaking an A5 or A6 needs.", transform: path) var ipsw: URL?
    @Option(
        help: """
            Only these features, comma-separated, by their names: the first boot's alone, unless one is a later boot's \
            (Force Stop, Jailbreak, Shut Down, erased).
            """) var only: String?
    @Option(transform: path) var ipa: URL?
    @Option(help: "The imported song's codec, as afconvert names it: aac, or alac for Apple Lossless.") var codec =
        "aac"
    @OptionGroup var inputs: Inputs

    func run() { features(self) }
}

func features(_ args: FeaturesCheck) -> Never {
    let base = Base(args.base, args.inputs)
    let work = workDirectory(args.inputs, "features")
    let tools = Tools.resolve(args.inputs, work: work)
    let ipa =
        args.ipa
        ?? checkout("qemu-ios").appendingPathComponent(
            "contrib/it-harness/build/" + (base.major >= 8 ? "Harness-armv7.ipa" : "Harness.ipa"))
    guard FileManager.default.fileExists(atPath: ipa.path) else { die("no test IPA at \(ipa.path) (--ipa)") }

    let device: DeviceInstance
    do {
        let catalog = repository.appendingPathComponent("LightTouchMac/Resources/firmware-catalog.json")
        device = try ManagedDevice.make(base: base.url, state: work, catalog: FirmwareCatalog.load(from: catalog))
        // The Mac's microphone and camera are never for a test: the driver gives the guest a file to hear.
        let off = ["microphone": false, "camera": false]
        try PropertyListSerialization.data(fromPropertyList: off, format: .xml, options: 0)
            .write(to: DeviceSettings.url(device.paths(state: work, logs: work).directory))
    } catch { die("can't make a device for \(base.url.path): \(error)") }

    let files = work.appendingPathComponent("files")
    try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    let (tone, question, song) = (
        files.appendingPathComponent("tone.wav"), files.appendingPathComponent("question.wav"),
        files.appendingPathComponent("Features Song.m4a")
    )
    try? toneWAV(hertz: 1000, seconds: 20).write(to: tone)
    // say writes the file and plays nothing
    run(
        "/usr/bin/say",
        ["-v", "Samantha", "-o", question.path, "--data-format=LEI16@44100", "[[slnc 900]] What time is it?"])
    run("/usr/bin/afconvert", ["-f", "m4af", "-d", args.codec, tone.path, song.path])
    let upgrade = files.appendingPathComponent("upgrade.ipa")
    guard newerVersion(of: ipa, at: upgrade) else { die("can't make a newer version of \(ipa.path)", code: 3) }

    let qemu = checkout("qemu-ios")
    let app = driverApp(tools, args.inputs, work: work)
    var config = driverConfig(tools, work: work)
    var features: [String: Any] = [
        "entry": base.entryID, "ipa": ipa.path, "upgradeIPA": upgrade.path, "song": song.path, "tone": tone.path,
        "question": question.path,
        "pbtool": qemu.appendingPathComponent(
            // 3.0's dyld loads only the armv6 one.
            base.armv7 && base.major > 3 ? "build/ipad1-guest/it_pbtool" : "contrib/it-pasteboard/it_pbtool"
        ).path,
        "heading": qemu.appendingPathComponent("contrib/it-heading/it_heading").path,
        "location": qemu.appendingPathComponent("contrib/it-location/it_location").path,
        "httpget": httpget(args.inputs, major: base.major).path,
        // beside the shared tools, downloaded once
        "cache": Tools.sharedTools.appendingPathComponent("cache").path
    ]
    if let ipsw = args.ipsw { features["ipsw"] = ipsw.path }
    if let only = args.only {
        features["only"] = only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    config["features"] = features
    let timeout = 3600.0
    config["timeout"] = timeout
    var environment = driverEnvironment(tools)
    environment["LTM_STATE_DIR"] = work.path
    // The worker's sandbox runs only the usbmuxd beside it.
    environment["LTM_HOST_SERVICE_WORKER"] =
        app.deletingLastPathComponent().appendingPathComponent("LightTouchServices").path
    environment["LTM_WEB_PROXY_TRACE"] = "1"
    print("\(base.entryID): every feature, from \(base.url.path)")
    let started = Date()
    let (events, status) = sessionDriver(config, work: work, timeout: timeout, environment: environment, driver: app)

    let r = Report()
    let found = events.find("feature")
    for e in found {
        let (name, verdict) = (e.string("name") ?? "", e.string("verdict") ?? "")
        let line = "\(name): \(verdict): \(e.string("evidence") ?? "") (\(format(e.double("seconds"), 0)) s)"
        if ["works", "broken"].contains(verdict) { r.check(verdict == "works", line) } else { r.note(line) }
    }
    r.check(
        events.any("done") && status == 0,
        "the run went to its end (exit \(status.map(String.init) ?? "timeout"), after \(found.last?.string("name") ?? "nothing"))"
            + (events.one("fail").string("why").map { ": \($0)" } ?? ""))
    let pipes = events.find("text", ["text": "SIGPIPE"]).count
    r.check(pipes == 0, "the app's code got no SIGPIPE, which would end the app (\(pipes); where, in driver.jsonl)")
    let table: [String: Any] = [
        "device": base.board, "version": base.version, "build": base.build, "entry": base.entryID,
        "seconds": Int(Date().timeIntervalSince(started)), "finished": events.any("done"),
        "features": found.map { $0.filter { ["name", "verdict", "evidence", "seconds", "picture"].contains($0.key) } }
    ]
    try? JSONSerialization.data(withJSONObject: table, options: [.prettyPrinted, .sortedKeys])
        .write(to: work.appendingPathComponent("features.json"))
    try? DeviceStateStorage.removeTree(
        app.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    finish(r, work: work)
}

/// A copy of the tools' bundle with session-driver as its executable: the app's own lookups (Bundle.main) then find the
/// helper, usbmuxd, firmwarekit, the guest archive and the catalog as they do in the app. The driver's path in it.
private func driverApp(_ tools: Tools, _ inputs: Inputs, work: URL) -> URL {
    upToDate("session-driver")
    let app = work.appendingPathComponent("driver/Driver.app/Contents")
    let source = tools.helper.deletingLastPathComponent().deletingLastPathComponent()
    let driver = app.appendingPathComponent("MacOS/session-driver")
    try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    var copies = ["MacOS", "Frameworks", "Resources"].map { (source.appendingPathComponent($0), app.path) }
    copies += [
        (binDirectory.appendingPathComponent("session-driver"), driver.path),
        (repository.appendingPathComponent("LightTouchMac/Resources/firmware-catalog.json"), app.path + "/Resources/")
    ]
    for (from, to) in copies where run("/bin/cp", ["-cR", from.path, to]) != 0 {
        die("could not copy \(from.path) into \(to)", code: 3)
    }
    // Never the app itself: nothing in this copy can open a window.
    try? FileManager.default.removeItem(at: app.appendingPathComponent("MacOS/LightTouchMac"))
    return driver
}

/// A 16-bit mono WAV of a sine at half level.
private func toneWAV(hertz: Double, seconds: Double) -> Data {
    let rate = 44100.0
    let samples = (0..<Int(seconds * rate)).map { Int16(16000 * sin(2 * .pi * hertz * Double($0) / rate)).littleEndian }
    let pcm = samples.withUnsafeBytes { Data($0) }
    func le(_ value: UInt32, _ bytes: Int = 4) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0.prefix(bytes)) }
    }
    var wav = Data("RIFF".utf8) + le(UInt32(36 + pcm.count)) + Data("WAVEfmt ".utf8) + le(16)
    wav += le(1, 2) + le(1, 2) + le(UInt32(rate)) + le(UInt32(rate) * 2) + le(2, 2) + le(16, 2)
    return wav + Data("data".utf8) + le(UInt32(pcm.count)) + pcm
}

/// `ipa` again at `copy`, its bundle version raised.
private func newerVersion(of ipa: URL, at copy: URL) -> Bool {
    let dir = copy.deletingPathExtension()
    guard run("/usr/bin/ditto", ["-xk", ipa.path, dir.path]) == 0,
        let app = try? FileManager.default.contentsOfDirectory(
            at: dir.appendingPathComponent("Payload"), includingPropertiesForKeys: nil
        ).first(where: { $0.pathExtension == "app" })
    else { return false }
    let info = app.appendingPathComponent("Info.plist").path
    for key in ["CFBundleVersion", "CFBundleShortVersionString"] {
        run("/usr/bin/plutil", ["-replace", key, "-string", "99.0", info])
    }
    defer { try? FileManager.default.removeItem(at: dir) }
    return run(
        "/usr/bin/ditto",
        ["-ck", "--norsrc", "--noextattr", "--keepParent", dir.appendingPathComponent("Payload").path, copy.path]) == 0
}
