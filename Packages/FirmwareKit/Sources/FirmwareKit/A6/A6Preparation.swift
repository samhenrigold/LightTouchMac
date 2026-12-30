import Foundation
import HostRuntime

/// Shared System/Data preparation for N42, using the same volume editor and
/// activation/graphics/guest-service components as the existing board recipes.
public enum A6Preparation {
    /// Match the qualified N42 guest-support handoff, including the AMFI
    /// setting already used by its restore path and earlier normal profiles.
    /// pctb=0: no trace of the performance controller, which a kernel that allows a debugger keeps and no other does. It
    /// checks each entry against memory it never set, so now and then a boot panicked at the first ("PD1 new voltage
    /// state (0) less then limit voltage state (-1)", the 4s on 6.0).
    public static let defaultBootArgs = KBoot.defaultBootArgs + " amfi_get_out_of_my_way=1 pctb=0"

    nonisolated(nonsending) public static func volumes(
        ipsw: URL, decrypted: URL, helpers: URL, out: URL,
        language: String? = nil, keyboards: [String]? = nil, fit: FitCheck.Log = FitCheck.Log(),
        seed: String? = nil, setupFinished: Date? = nil, dated: Bool = false, phone: HostRuntime.Board = .n42,
        cydia: URL? = nil,
        log: (String) -> Void = { _ in }
    ) async throws -> SystemEdits.Result {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: out.path) else {
            throw FirmwareError(.internal, "A6 volume output already exists")
        }
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let layout = try A6StorageLayout(sectorBytes: UInt64(phone.flash.sectorBytes))
        var options = SystemEdits.Options()
        options.caOGL = true
        options.webProxy = false
        options.appsync = false
        options.guestTools = false
        options.seal = false
        options.skipSetup = true
        options.nativeGestaltActivation = true
        options.locationServicesEnabled = true
        options.language = language
        options.keyboards = keyboards
        options.setupFinished = setupFinished
        options.dated = dated
        options.jailbreak = cydia != nil
        options.cydia = cydia
        let result = try await SystemEdits.buildK48(
            rootfs: decrypted.appendingPathComponent("rootfs.dmg"),
            work: out, systemBytes: Int(layout.systemBytes), dataBytes: Int64(layout.dataBytes),
            options: options, helpers: helpers, firmwareArch: phone.isSwift ? "armv7s" : "armv7",
            kernel: Data(contentsOf: decrypted.appendingPathComponent("kernelcache.mach")), fit: fit, log: log)
        let writer = try HFSPlusWriter(result.system)
        writer.owner = (0, 0)
        do {
            if SystemEdits.majorVersion(writer) == 10 {
                guard let path = SystemEdits.nativeCaches.first(where: writer.exists) else {
                    throw FirmwareError(.unsupported, "no shared cache")
                }
                try A6GuestAssets.keepStock(path, on: writer)
                let bytes = try writer.contents(at: path)
                let prepared = try A6GraphicsCache.prepare(bytes)
                if prepared != bytes { try writer.put(prepared, at: path, mode: 0o644) }
                log("development cache enables the installed OpenGLES framework; native code retained")
            }
            if phone == .n42 {  // the 4s's modem, an MDM6610, isn't modeled; the Wi-Fi iPads have none
                let files = try BasebandFirmware.installMav5(from: IPSWArchive(ipsw), board: "n42ap", system: writer)
                log("Original modem firmware: \(files.count) files")
            }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
        try SideloadTools.install(system: result.system, helpers: helpers)
        try layout.partitionTable().write(to: out.appendingPathComponent("mbr.bin"), options: .withoutOverwriting)
        try JSONSerialization.data(withJSONObject: fit.fits.map(\.object), options: [.prettyPrinted, .sortedKeys])
            .write(to: out.appendingPathComponent("fit.json"))
        if let activation = result.activation {
            try JSONSerialization.data(withJSONObject: activation.record, options: [.prettyPrinted, .sortedKeys])
                .write(to: out.appendingPathComponent("activation.json"))
            if activation.nativeCacheRequired == true, let overrides = activation.gestaltOverrides {
                let system = try HFSPlusWriter(result.system)
                let build =
                    system.plist(at: "System/Library/CoreServices/SystemVersion.plist")?["ProductBuildVersion"]
                    as? String
                let major = SystemEdits.majorVersion(system)
                // 10.0 keeps MobileGestalt's cache where iOS 9 does; a later 10 moved it to a container.
                let group =
                    try major == 10
                    && SystemEdits.nativeCaches.first(where: system.exists).map {
                        try system.contents(at: $0).range(of: Data((A6FirstBoot.groups[0] + "\0").utf8)) != nil
                    } == true
                try system.close()
                guard let build else { throw FirmwareError(.unsupported, "No native cache build identity") }
                var values: [String: Any] = ["Build": build, "Overrides": overrides]
                if group { values["SystemGroup"] = true }
                let plan = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
                try plan.write(to: out.appendingPathComponent("activation-plan.plist"), options: .withoutOverwriting)
                if major == 10 {
                    let preparation = try A6FirstBoot.install(
                        system: result.system, data: result.data, activationPlan: plan, seed: seed)
                    try preparation.write(
                        to: out.appendingPathComponent("first-boot-preparation.json"), options: .withoutOverwriting)
                    log(
                        "preparation records retained through native migration; no userland sealing boot required"
                    )
                }
                log("Native activation plan staged; require verified cache initialization before normal boot")
            }
        }
        return result
    }
}
