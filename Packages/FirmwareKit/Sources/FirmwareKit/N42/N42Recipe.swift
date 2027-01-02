// N42Board: the iPhone 5's (n42ap, recipe "n42", -M iPhone-5) side of Recipe.create, and those of the iPhone 4s (n94ap,
// "n94"), iPad 2 (k93ap, "k93"), iPad 3 (j1ap, "j1") and iPad 4 (p101ap, "p101"), whose flash and restore are the same. Its store isn't written on
// the Mac: the volumes step is A6Preparation's bake, and the store step formats new PPN media and restores it in
// the guest, as a restore does: a factory NAND (A6NAND), the volumes as an allocated-block restore stream
// (A6RestoreStream), and one LightTouchDevice one-shot of the IPSW's own restore ramdisk with qemu-ios's
// it_initialize as its restored_external (A6RestoreBundle), which writes the stream through the guest's disk
// driver, formats Data, makes the system keybag, seeds Data and the MobileGestalt cache, and halts. Then kboot.bin,
// the normal boot (its kernel trusts the staged guest helpers, A6GuestAssets). No NOR. Then its first normal boot, to
// its Home screen and a clean halt (seal), so a new device's first Start skips iOS's minutes-long data migration.

import CryptoKit
import Foundation
import HostRuntime

final class N42Board: Board {
    let arch = "armv7"
    var seedPrefix: String { [.n94: "iphone4s", .k93: "ipad2", .j1: "ipad3", .p101: "ipad4"][phone] ?? "iphone5" }
    var kboot: KBoot.Board { [.n94: .n94, .k93: .k93, .j1: .j1, .p101: .p101][phone] ?? .n42 }
    let bootStep = "Writing the identity"
    let volumesStep = "Building the system and data volumes"
    let storeStep = restoreStep
    let keybagStep = "Creating the data-protection keybag"
    let dataProtection = false
    /// The first normal boot, run here: iOS's data migration (a progress bar under the logo) takes minutes in the
    /// emulator, past the app's boot budget, so the device's first Start would read as a failed boot; on 7 to 9 one to
    /// two and a half, and on 9.3 iOS's own watchdog could end backboardd, which waits for it (a Home screen that never
    /// came). iOS 5 and 6 are at their Home screen within half a minute of their first boot.
    let needsSeal: Bool
    let shipped = ["kboot.bin"]
    static let restoreStep = "Restoring the flash"
    /// What check() requires in --guest-tools besides the volumes' helpers.
    static let initializer = "it_initialize", mobileGestalt = "it_mobilegestalt"
    static let restoreDone = "A6RESTORE DONE"
    /// What the normal boot passes: guest support, root on the LwVM System partition.
    static let bootArgs = A6Preparation.defaultBootArgs + " rd=disk0s1"
    /// A beta's: 8.0 beta 1's cc_fips_test finds its corecrypto altered, which no release's does, and launchd shuts the
    /// device down for it. The test's own switch skips it.
    /// shortcut: why the beta's hash differs isn't known; look at libcorecrypto's integrity check if a release fails it.
    var bootArgs: String { Self.bootArgs + (recipe.rtcEpoch == nil ? "" : " fips_mode=0") }
    /// What every boot of the device carries (the lock's machine): the PPN store, the cameras, no verbose handoff,
    /// the modem's IMEI (the identity's; BootRecipe.iPhone5 gives it to the modem), and a beta's pinned clock.
    var machineOptions: [String: String] {
        var options = ["ppn": "on", "camera": "on", "quiet-boot": "on"]
        options["imei"] = ident?["imei"]
        // a developer beta stops activating past its expiry date
        options["rtc-epoch"] = recipe.rtcEpoch.map(String.init)
        return options
    }

    let phone: HostRuntime.Board
    let recipe: FirmwareEntry.Recipe, major: Int
    var helper: URL?, hardware: DeviceInfo?, ident: UnitIdentity?
    var vols: SystemEdits.Result?, records: URL?
    var restoreRamdisk: String?
    /// The restore boot's limit: 14G61's took 157 s on an M4 Max, unloaded.
    var restoreTimeout: Double = 1200
    /// The first boot's limit: 14G61's migration lit SpringBoard after 380-430 s at a host load of 5, 800 s at 30.
    var firstBootTimeout: Double = 2400

    init(_ o: Preparer.Options, _ phone: HostRuntime.Board) throws {
        self.phone = phone
        guard let recipe = o.entry.recipe else { throw FirmwareError(.unsupported, "\(o.entry.id): no recipe") }
        self.recipe = recipe
        major = Int(o.entry.version.prefix { $0 != "." }) ?? 0
        needsSeal = Self.needsSeal(version: o.entry.version)
    }

    static func needsSeal(version: String) -> Bool {
        (version.split(separator: ".").first.flatMap { Int($0) } ?? 0) >= 7
    }

    static func nandPartitionMajor(version: String) -> Int {
        (version.split(separator: ".").first.flatMap { Int($0) } ?? 0) < 6 ? 0 : 1
    }

    func check(_ c: Recipe.Context) throws {
        guard recipe.storage == "16g", recipe.boot ?? "kboot" == "kboot" else {
            throw FirmwareError(.unsupported, "\(c.e.id): storage \(recipe.storage), boot \(recipe.boot ?? "none")")
        }
        guard let helper = c.o.helper, FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw FirmwareError(
                .internal,
                "the restore boot needs --helper (LightTouchDevice); got \(c.o.helper?.path ?? "none")"
            )
        }
        self.helper = helper
        Machines.helper = helper
        guard let hardware = phone.hardware else {
            throw FirmwareError(
                .internal, "\(helper.lastPathComponent)'s emulator library has no machine for \(phone.rawValue)")
        }
        self.hardware = hardware
        let missing = [
            Self.initializer, Self.mobileGestalt, "launchd-cache-template", "it_agent", "httpget-armv7",
            "itproxy-armv7", "ittrust-armv7", "libappsync.dylib"
        ]
        .filter { !FileManager.default.fileExists(atPath: c.o.guestTools.appendingPathComponent($0).path) }
        guard missing.isEmpty else {
            throw FirmwareError(
                .internal, "--guest-tools \(c.o.guestTools.path) lacks \(missing.joined(separator: ", "))")
        }
    }

    func identity(seed: String) throws -> UnitIdentity {
        var ident = try UnitIdentity.synthesize(
            seed: seed, storage: recipe.storage, modelNumber: kboot.modelNumber
        ).addingIMEI(seed: seed, usesECIDForUDID: true)
        if !phone.isPhone { ident = UnitIdentity(fields: ident.fields.filter { $0.key != "imei" }) }
        self.ident = ident
        return ident
    }

    /// kboot.bin waits for the volumes (its kernel trusts the staged helpers); here only its boot-args' fit.
    func bootFiles(_ c: Recipe.Context) throws {
        let kernel = try Data(contentsOf: c.decFile("kernelcache.mach"), options: .alwaysMapped)
        try FitCheck.checkBootArgs(c.fit, kernel: kernel, args: Self.bootArgs)
        if c.cydia != nil { try FitCheck.checkJailbreakKernel(c.fit, kernel: kernel, major: major) }
    }

    /// A6Preparation's System and Data, left in work/ as system.img and data.img (--stop-after volumes keeps them);
    /// its records (the activation plan) in work/a6.
    nonisolated(nonsending) func volumes(_ c: Recipe.Context) async throws {
        let records = c.work.appendingPathComponent("a6")
        self.records = records
        var vols = try await A6Preparation.volumes(
            ipsw: c.source.filled("the verified IPSW"),
            decrypted: c.decrypted(),
            helpers: c.o.guestTools,
            out: records,
            language: c.o.language,
            keyboards: c.o.keyboards,
            fit: c.fit,
            // the same seed and build, the same files: Setup finished on the build's release day
            seed: c.seed,
            setupFinished: c.e.released.flatMap { ISO8601DateFormatter().date(from: $0 + "T12:00:00Z") },
            dated: recipe.rtcEpoch != nil,
            phone: phone,
            cydia: c.cydia,
            log: c.log
        )
        let fm = FileManager.default
        for (from, name) in [(vols.system, "system.img"), (vols.data, "data.img")] {
            let to = c.work.appendingPathComponent(name)
            try fm.moveItem(at: from, to: to)
            if name == "system.img" { vols.system = to } else { vols.data = to }
        }
        self.vols = vols
        for n in vols.notes { c.emit(.warning(n)) }
        c.activation = vols.activation
        c.guestPackage = vols.guestPackage
        c.engine = vols.engine
    }

    /// The restore boot (above), then kboot.bin.
    nonisolated(nonsending) func store(_ c: Recipe.Context) async throws {
        let fm = FileManager.default
        let vols = try self.vols.filled("the volumes")
        let ident = try self.ident.filled("the identity")
        let work = c.work
        let stream = work.appendingPathComponent("initial.a6di")
        try A6RestoreStream.writeInitial(
            system: vols.system, data: vols.data, output: stream,
            layout: A6StorageLayout(sectorBytes: UInt64(phone.flash.sectorBytes)))
        try A6NAND.create(at: c.nand, major: Self.nandPartitionMajor(version: c.e.version), chip: phone.flash)
        let sibling = try siblingRestoreRamdisk(c)
        defer { if let sibling { try? fm.removeItem(at: sibling.url) } }
        var inputs = A6RestoreBundle.Inputs(
            decrypted: try c.decrypted(),
            initializer: c.o.guestTools.appendingPathComponent(Self.initializer)
        )
        inputs.ramdisk = sibling?.url
        inputs.mobileGestalt = c.o.guestTools.appendingPathComponent(Self.mobileGestalt)
        inputs.factoryFormat = true
        inputs.dataSeed = vols.data
        inputs.seedBaseSystem = vols.system
        let plan = try records.filled("the volume records").appendingPathComponent("activation-plan.plist")
        inputs.activationPlan = fm.fileExists(atPath: plan.path) ? plan : nil
        inputs.guestAssetsSystem = vols.system
        try A6RestoreBundle.write(inputs, work: work, identity: ident, log: c.log)
        restoreRamdisk = sibling?.name ?? "restore-ramdisk.hfs"
        try bootImage(c, system: vols.system)
        try? fm.removeItem(at: vols.system)
        try? fm.removeItem(at: vols.data)
        try restoreBoot(c, stream: stream, nand: c.nand, done: Preparer.keybagDone)
    }

    /// The sibling entry's Restore ramdisk when this build has no public ramdisk key (`recipe.keybag_ramdisk_from`).
    private func siblingRestoreRamdisk(_ c: Recipe.Context) throws -> (url: URL, name: String)? {
        guard let from = c.recipe.keybagRamdiskFrom else { return nil }
        guard let sib = c.o.sibling, sib.entry.id == from else {
            throw FirmwareError(
                .unsupported,
                "\(c.e.id): the restore ramdisk comes from \(from); pass --sibling-entry/--sibling-ipsw for it"
            )
        }
        guard let sibSHA1 = sib.entry.source.sha1 else {
            throw FirmwareError(.unsupported, "\(sib.entry.id) pins no IPSW sha1")
        }
        let sibIPSW = try Preparer.pinnedCopy(sib.ipsw, sha1: sibSHA1, entry: sib.entry.id, into: c.work)
        defer { try? FileManager.default.removeItem(at: sibIPSW) }
        let rd = try Preparer.siblingRamdisk(sib.entry, ipsw: sibIPSW, work: c.work, preferRestore: true)
        c.log("restore ramdisk: \(from):\(rd.lastPathComponent) (this build has no ramdisk key)")
        return (rd, "\(from):\(rd.lastPathComponent)")
    }

    /// kboot.bin, the normal boot, whose kernel trusts the helpers staged in the System image `system` (and has a
    /// jailbroken device's patches).
    private func bootImage(_ c: Recipe.Context, system: URL) throws {
        var kernel = try Data(contentsOf: c.decFile("kernelcache.mach"), options: .alwaysMapped)
        if c.cydia != nil { kernel = try Data(JailbreakKernel.apply([UInt8](kernel), major: major)) }
        let assets = try A6GuestAssets.prepare(kernel: kernel, system: system)
        try KBoot.write(
            decrypted: c.decrypted(), to: c.file("kboot.bin"), identity: ident.filled("the identity"),
            bootArgs: bootArgs, kernelOverride: assets.kernel, rootDevice: "disk0s1"
        )
    }

    /// A System volume, prepared as `volumes` leaves it, over the one of a device already in use, whose flash is `nand`
    /// (writable): the same restore boot, but only `stream`'s blocks (A6RestoreBundle.streamOnly), so Data, its keybag
    /// and the flash's own tables stay. Then the kboot.bin that goes with it.
    func replaceSystem(_ c: Recipe.Context, nand: URL) throws {
        let vols = try self.vols.filled("the volumes")
        let empty = c.work.appendingPathComponent("empty")
        let stream = c.work.appendingPathComponent("system.a6di")
        try Data().write(to: empty)
        var options = A6RestoreStream.Options()
        options.allocatedOnly = true
        options.sectorBytes = phone.flash.sectorBytes
        try A6RestoreStream.writeDelta(base: empty, image: vols.system, output: stream, options: options)
        let sibling = try siblingRestoreRamdisk(c)
        defer { if let sibling { try? FileManager.default.removeItem(at: sibling.url) } }
        var inputs = A6RestoreBundle.Inputs(
            decrypted: try c.decrypted(), initializer: c.o.guestTools.appendingPathComponent(Self.initializer))
        inputs.ramdisk = sibling?.url
        inputs.streamOnly = true
        inputs.guestAssetsSystem = vols.system
        try A6RestoreBundle.write(inputs, work: c.work, identity: ident.filled("the identity"), log: c.log)
        try bootImage(c, system: vols.system)
        try restoreBoot(c, stream: stream, nand: nand, done: A6RestoreBundle.keybagMissing)
    }

    /// One boot of kboot-restore.bin with `stream` for its initializer, to its clean halt: `done` is the last thing it says.
    private func restoreBoot(_ c: Recipe.Context, stream: URL, nand: URL, done: String) throws {
        let work = c.work
        let serial = work.appendingPathComponent("restore.log")
        var options = machineOptions
        options["restore-image"] = stream.path
        var phone = BootRecipe.IPad(
            boot: .kernel(image: work.appendingPathComponent("kboot-restore.bin").path, writableNOR: nil),
            nand: nand.path,
            overlay: nil,
            dieID: nil,
            usbAddress: nil,
            wifi: false,
            machineOptions: options,
            oneShot: true
        )
        phone.imei = options.removeValue(forKey: "imei")
        phone.machineOptions = options
        let config = BootRecipe.iPhone5(
            phone,
            hardware: try hardware.filled("the board's hardware"),
            serial: "file:\(serial.path)",
            audio: ["-audio", "driver=none"],
            netdev: nil,
            restore: []
        )
        let (r, text) = try Preparer.oneshot(
            helper.filled("the helper"),
            argv: config.argv,
            machine: config.machine,
            serial: serial,
            stop: "A6RESTORE FAIL",  // the initializer doesn't halt after it
            timeout: restoreTimeout,
            work: work,
            grants: [.init(c.o.out, .readWrite), .init(nand, .readWrite)],
            log: c.log
        )
        for line in text.split(separator: "\n")
        where line.contains("A6RESTORE") || line.contains("A6NATIVE") || line.contains("it_keybag:") {
            c.log(String(line))
        }
        guard r.exited, text.contains(Self.restoreDone), text.contains(done) else {
            let why =
                text.split(separator: "\n").lazy.compactMap { line -> String? in
                    for marker in ["A6RESTORE FAIL", "it_keybag: FAILED", "panic("] {
                        if let at = line.range(of: marker) { return String(line[at.lowerBound...].prefix(160)) }
                    }
                    return nil
                }.first
                ?? (r.exited ? "halted without the keybag" : "no halt after \(Int(r.seconds)) s")
            throw FirmwareError(.oneshotFailed, "restore boot: \(why)")
        }
        for file in [stream] + ["restore-ramdisk.hfs", "kboot-restore.bin"].map(work.appendingPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// What iOS 10's first boot shows once its migration is done and the Home screen is up (SpringBoard's start); before
    /// it, the guest agent's word is taken.
    static let firstBootDone = "Process SpringBoard ("

    /// The first normal boot (needsSeal; the other boards' seal boot): kboot.bin on the restored store until
    /// SpringBoard is up, then the guest's own shutdown (the machine's powerdown, through the agent's halt), so the
    /// store keeps the migration done and a clean FTL. One that ends without both before its limit (a guest
    /// that is stuck, or panicked) is started again once, from a copy of the store taken before it.
    func seal(_ c: Recipe.Context) throws {
        let serial = c.work.appendingPathComponent("seal.log")
        var options = machineOptions
        var phone = BootRecipe.IPad(
            boot: .kernel(image: c.file("kboot.bin").path, writableNOR: nil),
            nand: c.nand.path,
            overlay: nil,
            dieID: nil,
            usbAddress: nil,
            wifi: false,
            oneShot: true
        )
        phone.imei = options.removeValue(forKey: "imei")
        phone.machineOptions = options
        let config = BootRecipe.iPhone5(
            phone,
            hardware: try hardware.filled("the board's hardware"),
            serial: "file:\(serial.path)",
            audio: ["-audio", "driver=none"],
            netdev: nil,
            restore: []
        )
        let fm = FileManager.default
        let pre = c.work.appendingPathComponent("store.pre")
        try fm.copyItem(at: c.nand, to: pre)
        let attempts = 2
        for attempt in 1...attempts {
            let (r, text) = try Preparer.oneshot(
                helper.filled("the helper"),
                argv: config.argv,
                machine: config.machine,
                serial: serial,
                stop: nil,
                powerdown: (Self.firstBootDone, 30),
                powerdownAtHome: true,
                stopWhenStuck: true,
                timeout: firstBootTimeout,
                work: c.work,
                grants: [.init(c.o.out, .readWrite)],
                log: c.log
            )
            let home = r.home || text.contains(Self.firstBootDone)
            if r.exited, home { break }
            let why = "\(home ? "no clean halt" : "no Home screen") after \(Int(r.seconds)) s"
            guard attempt < attempts, r.seconds < firstBootTimeout else {
                throw FirmwareError(.oneshotFailed, "first boot: \(why)")
            }
            c.emit(.warning("first boot attempt \(attempt)/\(attempts) failed: \(why); retrying"))
            try fm.removeItem(at: c.nand)
            try fm.copyItem(at: pre, to: c.nand)
        }
        try? fm.removeItem(at: pre)
    }

    func lock(_ c: Recipe.Context) throws -> [String: Any] {
        let helper = try self.helper.filled("the helper")
        return [
            "boot_strategy": "kboot",
            "tool": ["helper": helper.path, "helper_sha256": try Preparer.digest(helper, SHA256())],
            "inputs": [
                "kernelcache": "kernelcache.mach", "devicetree": "DeviceTree.bin",
                "restore_ramdisk": restoreRamdisk.map { $0 as Any } ?? NSNull()
            ],
            "outputs": ["nand": ["files": c.nandHashes], "kboot": try Recipe.fileRecord(c, "kboot.bin")],
            "skip_setup": true,
            // the agent is in the image (SideloadTools), as the iPod touch 2G's (N72Board): no guest package carries it
            "derived": ["guest_tools": "installed"],
            "machine": machineOptions
        ]
    }
}

extension HostRuntime.Board {
    var flash: A6NAND.Chip { self == .k93 ? .iPad2 : .ppn }
}
