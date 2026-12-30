import Foundation
import HostRuntime

extension StoppedVolumeEdit {
    /// The jailbreak option on an existing, stopped device (firmwarekit edit --action jailbreak): the edits a
    /// jailbroken preparation makes (SystemEdits.installJailbreak from `bootstrap`, Cydia.bootstrap's; on 1.x
    /// installJailbreak1x with the Installer.app beside `guestTools`, and no bootstrap fetched), in one stopped edit, so the device keeps its
    /// apps and data. The new generation's lock says `jailbroken` (DeviceLock.jailbroken), its kernel has the patches
    /// of its version (JailbreakKernel: on the volume where the device's own iBoot loads it, else in kboot.bin), and on
    /// the K48 family its boot files carry the jailbroken boot-args (K48Board.jailbreakBootFiles).
    nonisolated(nonsending) public static func jailbreak(
        device: URL,
        bootstrap: @autoclosure () throws -> URL,
        guestTools: () throws -> URL? = { nil },
        restore: () throws -> Restore? = { nil },
        policy: StorageRecordPolicy = .standalone,
        log: @escaping (String) -> Void = { _ in }
    ) async throws {
        let (lock, boot) = try {
            let owner = try OwnedStorageRecord.acquire(device: device, policy: policy)
            defer { withExtendedLifetime(owner) {} }
            let base = try VolumeExport.ResolvedSource(owner: owner).base.deletingLastPathComponent()
            let boot = ["gid-blobs.bin", "iBoot.bin"].compactMap {
                try? Data(contentsOf: base.appendingPathComponent($0))  // host file
            }
            return try (DeviceLock.read(base: base), boot)
        }()
        guard let lock, let major = Int(lock.productVersion?.split(separator: ".").first ?? "") else {
            throw FirmwareError(.unsupported, "the jailbreak: no iPhone OS version in the device's lock")
        }
        guard !lock.jailbroken else { throw FirmwareError(.unsupported, "this device is jailbroken already") }
        if major < 2 {
            guard let tools = try guestTools() else { throw FirmwareError(.internal, "jailbreak: no guest tools") }
            return try await jailbreak1x(
                device: device,
                installer: SystemEdits.InstallerApp.bundled(guestTools: tools),
                policy: policy,
                log: log
            )
        }
        let bootstrap = try bootstrap()
        if let phone = HostRuntime.Board(rawValue: lock.board ?? ""), phone.isPPN {  // N42Jailbreak.swift
            guard let restore = try restore() else { throw FirmwareError(.internal, "jailbreak: no restore inputs") }
            return try await jailbreakPPN(
                device: device, phone: phone, bootstrap: bootstrap, restore: restore, policy: policy, log: log)
        }
        let session = try await begin(device: device, policy: policy, log: log)
        do {
            guard let point = try await mount(device: device, id: session.id, policy: policy).mountPoint else {
                throw FirmwareError(.internal, "jailbreak: the volume isn't mounted")
            }
            let volume = MountedVolume(root: URL(fileURLWithPath: point))
            let jb = try SystemEdits.installJailbreak(volume, bootstrap: bootstrap, typeinBySubstrate: true)
            // 7.x's read-only root kept setup's one shutdown (it_seal). Now that it can delete itself, it would take
            // the device for one just set up and shut it down once more.
            try volume.remove("System/Library/LaunchDaemons/" + SystemEdits.Helpers.sealJob)
            try volume.remove(SystemEdits.Helpers.seal.1)
            log(jb.afc2)
            log(jb.cydia)
            var iboot: Data?
            // these machines boot every device with what Substrate needs; the K48 family's boot-args say it
            let armv6 = ["n72ap", "n45ap", "m68ap"].contains(lock.board)
            if SystemEdits.Cydia.substrateMajors.contains(major), boot.count == 2 {
                // its own iBoot loads the kernelcache from the volume, so what its version needs patched goes there, and
                // iBoot no longer checks the signature that breaks (the iPad's never does)
                var found = false
                let caches = URL(fileURLWithPath: point).appendingPathComponent(String(N72Board.kcPrefix.dropFirst()))
                for name in try DevicePath.contents(caches) {
                    let file = caches.appendingPathComponent(name)
                    guard try DevicePath.kind(file) == S_IFREG else { continue }
                    let raw = try DevicePath.read(file)
                    guard
                        let patched = try JailbreakKernel.jailbrokenKernelcache(raw: raw, blobs: boot[0], major: major)
                    else { continue }
                    found = true
                    guard patched != raw else { continue }
                    if armv6 {
                        iboot = try K48IBoot.patchIBoot(
                            boot[1], patcher: K48IBoot.patcher(helper: nil), bootArgs: nil, log: log)
                    }
                    try DevicePath.write(patched, file)  // in place: its catalog record keeps its owner
                    log("\(name): patched")
                }
                guard found else {
                    throw FirmwareError(
                        .unsupported, "jailbreak: no kernelcache on the volume that gid-blobs.bin has the key of")
                }
            }
            var bootFile: String?
            try await commit(device: device, id: session.id, policy: policy, log: log) { system, base in
                let volume = try HFSPlusVolume(system, writable: true)
                for (path, mode) in jb.modes { try volume.setOwner([path], uid: 0, gid: 0, mode: mode) }
                if !armv6 { bootFile = try K48Board.jailbreakBootFiles(base: base, major: major) }
                try iboot?.write(to: base.appendingPathComponent("iBoot.bin"))  // host file
                return ["jailbroken": true]
            }
            if let bootFile { log("\(bootFile): boot-args += \(K48Board.jailbreakBootArg)") }
        } catch {
            try? await discard(device: device, id: session.id, policy: policy)
            throw error
        }
    }

    /// 1.x (SystemEdits.installJailbreak1x): its files made root's, as the recipe owns them, and the lock's
    /// `jailbroken` through the 1.x commit's amend.
    nonisolated(nonsending) static func jailbreak1x(
        device: URL,
        installer: URL,
        policy: StorageRecordPolicy,
        log: (String) -> Void
    ) async throws {
        let session = try await begin(device: device, policy: policy, log: log)
        do {
            // the session image edited in place, as Preferences1x edits it
            let jb = try HFSPlusWriter.edit(session.image) { v in
                try SystemEdits.installJailbreak1x(v, installer: installer)
            }
            jb.lines.forEach(log)
            try await commit(device: device, id: session.id, policy: policy, log: log) { system, _ in
                let volume = try HFSPlusVolume(system, writable: true)
                if !jb.root.isEmpty { _ = try volume.setOwner(jb.root, uid: 0, gid: 0) }
                return ["jailbroken": true]
            }
        } catch {
            try? await discard(device: device, id: session.id, policy: policy)
            throw error
        }
    }
}
