// The jailbreak of an A5 or A6 device already in use (StoppedVolumeEdit.jailbreak). Its flash is written by iOS's own
// storage driver, which the Mac doesn't read, so its System volume is prepared again from the IPSW, jailbroken, and the
// restore boot writes it over the old one (N42Board.replaceSystem); from iOS 7 on that volume was read-only and is
// what preparation wrote. Data, with the apps and the user's files, isn't touched: what the jailbreak keeps there
// waits in System for the first boot (SystemEdits.stageJailbreakVar). All of it on a clone, published whole.

import CryptoKit
import FirmwareSchema
import Foundation
import HostRuntime

extension StoppedVolumeEdit {
    /// What that takes besides the device: its firmware's IPSW, LightTouchDevice, the guest tools, and the decrypt cache.
    public struct Restore: Sendable {
        public var ipsw: URL?, helper: URL, guestTools: URL, cache: URL
        public init(ipsw: URL?, helper: URL, guestTools: URL, cache: URL) {
            self.ipsw = ipsw
            self.helper = helper
            self.guestTools = guestTools
            self.cache = cache
        }
    }

    nonisolated(nonsending) static func jailbreakPPN(
        device: URL,
        phone: HostRuntime.Board,
        bootstrap: URL,
        restore: Restore,
        policy: StorageRecordPolicy,
        log: @escaping (String) -> Void
    ) async throws {
        let owner = try OwnedStorageRecord.acquire(device: device, policy: policy)
        let source = VolumeExport.ResolvedSource(owner: owner)
        let base = source.base.resolvingSymlinksInPath().deletingLastPathComponent()
        let lock = try object(base.appendingPathComponent(DeviceLock.fileName))
        guard let entry = (lock["entry"] as? [String: Any])?["content"],
            let seed = (lock["identity"] as? [String: Any])?["seed"] as? String
        else { throw FirmwareError(.unsupported, "the jailbreak: the device's lock doesn't say how it was prepared") }
        let e = try JSONDecoder().decode(FirmwareEntry.self, from: JSONSerialization.data(withJSONObject: entry))
        guard let recipe = e.recipe, let sha1 = e.source.sha1 else {
            throw FirmwareError(.unsupported, "\(e.id): no recipe")
        }
        guard let ipsw = restore.ipsw else {
            throw FirmwareError(
                .unsupported,
                "Jailbreaking this device needs its iOS \(e.version) firmware file (IPSW), which isn't on this Mac.")
        }
        let edit = try StorageGeneration.begin(owner: owner)
        try await StorageGeneration.withOwner(edit) { edit in
            do {
                try clone(base, to: edit.base)
                try makeWritable(edit.base)
                if let overlay = source.overlay {
                    try clone(overlay, to: edit.overlay)
                } else {
                    try fm.createDirectory(at: edit.overlay, withIntermediateDirectories: false)
                }
                // the overlay belongs to the generation's key now (PreparedDeviceBoot.pinOverlay)
                try Data(edit.id.uuidString.utf8).write(
                    to: edit.overlay.appendingPathComponent(".base-identity"), options: .atomic)

                let out = edit.root.appendingPathComponent("restore")
                try fm.createDirectory(at: out, withIntermediateDirectories: false)
                var options = Preparer.Options(
                    entry: e, ipsw: ipsw, out: out, seed: seed, helper: restore.helper, guestTools: restore.guestTools,
                    cache: restore.cache)
                options.language = "en-US"  // Data's alone, which stays as it is
                let c = Recipe.Context(options, recipe: recipe, emit: { _ in })
                try fm.createDirectory(at: c.work, withIntermediateDirectories: false)
                let board = try N42Board(options, phone)
                try board.check(c)
                c.source = try Preparer.pinnedCopy(ipsw, sha1: sha1, entry: e.id, into: c.work)
                let lease = try FirmwareCache.consume(root: restore.cache)
                defer { withExtendedLifetime(lease) {} }
                c.dec = try DecryptionCache.resolve(
                    root: restore.cache, identity: .init(ipsw: sha1.lowercased(), entry: e),
                    produce: { tmp in
                        try FirmwareDecryptor.decrypt(ipsw: c.source.filled("the verified IPSW"), entry: e, into: tmp)
                            .files
                    })
                c.cydia = bootstrap
                c.seed = seed
                let identity = try UnitIdentity.load(from: edit.base.appendingPathComponent("identity.json"))
                c.ident = identity
                board.ident = identity
                try board.bootFiles(c)
                try await board.volumes(c)
                let vols = try board.vols.filled("the volumes")
                try SystemEdits.stageJailbreakVar(vols.jailbreakVar, in: vols.system)
                try board.replaceSystem(
                    c,
                    nand: PreparedDeviceBoot.liveNAND(
                        base: edit.base.appendingPathComponent("nand"), overlay: edit.overlay))

                let kboot = edit.base.appendingPathComponent("kboot.bin")
                try fm.removeItem(at: kboot)
                try fm.moveItem(at: c.file("kboot.bin"), to: kboot)
                try fm.removeItem(at: out)
                let lockURL = edit.base.appendingPathComponent(DeviceLock.fileName)
                let before = try Data(contentsOf: lockURL)
                let json = Recipe.merged(
                    lock,
                    [
                        "jailbroken": true, "fit": c.fit.object, "system_preparation": PreparationChanges.serial,
                        "outputs": ["kboot": ["path": "kboot.bin", "sha256": try Preparer.digest(kboot, SHA256())]],
                        "maintenance": [
                            "kind": "system-replaced", "generation": edit.id.uuidString,
                            "original_lock_sha256": StorageGeneration.hash(before)
                        ]
                    ])
                let data = try DeviceLock(json: json).data()
                try StorageGeneration.write(data, to: lockURL)
                try Preparer.readOnly(edit.base)
                try await edit.publish(
                    record: edit.candidateRecord(
                        provenance: ["lock": try edit.recordPath(lockURL), "sha256": StorageGeneration.hash(data)],
                        format: DeviceRecord.imageFormat))
                log("published storage generation \(edit.id.uuidString)")
            } catch {
                try? await edit.discard()
                throw error
            }
        }
    }
}
