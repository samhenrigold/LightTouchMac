import FirmwareSchema
import Foundation
import Testing

@testable import FirmwareKit

struct A6SiblingRamdiskTests {
    private static func makeIMG3(_ plain: Data, iv: Data, key: Data) throws -> Data {
        let pad = (16 - (plain.count % 16)) % 16
        let enc = try AESCBC.crypt(plain + Data(count: pad), iv: iv, key: key, decrypt: false)
        let le = { (v: Int) in DeviceTree.Value.le([UInt32(v)]) }
        let tag = Data("ATAD".utf8) + le(12 + enc.count) + le(plain.count) + enc
        return Data("3gmI".utf8) + le(0x14 + tag.count) + Data(count: 12) + tag
    }

    /// `Preparer.siblingRamdisk` defaults to UpdateRamDisk (used by A4 keybag one-shots) and chooses RestoreRamDisk
    /// when `preferRestore: true` (required by A5/A6 `A6RestoreBundle`, which demands `restored_external`).
    @Test func siblingRamdiskHonorsPreferRestore() throws {
        try Oracle.withTemp { dir in
            let iv = Data(repeating: 0x11, count: 16)
            let key = Data(repeating: 0x22, count: 32)
            let updatePlain = Data("update-ramdisk-payload".utf8)
            let restorePlain = Data("restore-ramdisk-payload".utf8)
            try Self.makeIMG3(updatePlain, iv: iv, key: key)
                .write(to: dir.appendingPathComponent("update.dmg"))
            try Self.makeIMG3(restorePlain, iv: iv, key: key)
                .write(to: dir.appendingPathComponent("restore.dmg"))
            let manifest: [String: Any] = [
                "BuildIdentities": [
                    [
                        "Info": ["DeviceClass": "k93ap"],
                        "Manifest": [
                            "UpdateRamDisk": ["Info": ["Path": "update.dmg"]],
                            "RestoreRamDisk": ["Info": ["Path": "restore.dmg"]]
                        ]
                    ]
                ]
            ]
            try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
                .write(to: dir.appendingPathComponent("BuildManifest.plist"))
            try K48Oracle.sh(
                ["/usr/bin/zip", "-q", "sibling.ipsw", "BuildManifest.plist", "update.dmg", "restore.dmg"],
                cwd: dir
            )

            let ivHex = iv.map { String(format: "%02x", $0) }.joined()
            let keyHex = key.map { String(format: "%02x", $0) }.joined()
            let entryJSON = """
                {
                  "id": "k93ap-8F191",
                  "board": "k93ap",
                  "product_type": "iPad2,1",
                  "version": "4.3",
                  "build": "8F191",
                  "status": "supported",
                  "source": {"kind": "ipsw", "url": "https://example.invalid/s.ipsw", "sha1": "00", "bytes": 1},
                  "keys": {
                    "UpdateRamDisk": {"file": "update.dmg", "iv": "\(ivHex)", "key": "\(keyHex)"},
                    "RestoreRamDisk": {"file": "restore.dmg", "iv": "\(ivHex)", "key": "\(keyHex)"}
                  },
                  "emulator": {"min_protocol": 9},
                  "estimates": {"prepared_bytes": 1, "peak_bytes": 1, "seconds": 1}
                }
                """
            let entryURL = dir.appendingPathComponent("entry.json")
            try Data(entryJSON.utf8).write(to: entryURL)
            let entry = try FirmwareEntry.load(from: entryURL)
            let ipsw = dir.appendingPathComponent("sibling.ipsw")

            let defaultOut = try Preparer.siblingRamdisk(entry, ipsw: ipsw, work: dir)
            #expect(try Data(contentsOf: defaultOut) == updatePlain)

            let restoreOut = try Preparer.siblingRamdisk(entry, ipsw: ipsw, work: dir, preferRestore: true)
            #expect(try Data(contentsOf: restoreOut) == restorePlain)
        }
    }

    /// `A6RestoreBundle.write` accepts an explicit sibling `inputs.ramdisk` even when `decrypted` has no ramdisk file
    /// of its own (as on iPad 2 iOS 4.3.1–4.3.5, whose ramdisk keys aren't public).
    @Test func restoreBundleUsesExplicitSiblingRamdisk() throws {
        try Oracle.withTemp { dir in
            let dec = dir.appendingPathComponent("dec")
            let work = dir.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: dec, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            // Minimal kernel + K93AP device tree in `dec` — intentionally NO `*-ramdisk.dmg` in `dec`.
            try KBootTests.kernel(at: 0x8000_0000).write(to: dec.appendingPathComponent("kernelcache.mach"))
            var dt = try DeviceTree(KBootTests.dtBlob)
            try dt.add("", "compatible", Data("K93AP\0iPad2,1\0AppleARM\0".utf8))
            try dt.data.write(to: dec.appendingPathComponent("DeviceTree.bin"))

            // Explicit sibling Restore ramdisk outside `dec`, containing restored_external + launchd plist.
            let siblingRD = dir.appendingPathComponent("sibling-038-0789-002-ramdisk.dmg")
            try HFSPlusWriter.makeHFS(siblingRD, size: 8 << 20, journaled: false)
            let rw = try HFSPlusWriter(siblingRD)
            for folder in [
                "usr", "usr/local", "usr/local/bin", "System", "System/Library", "System/Library/LaunchDaemons"
            ] {
                try rw.makeDirectory(folder)
            }
            try rw.put(Data("orig".utf8), at: "usr/local/bin/restored_external", mode: 0o755)
            try rw.put(
                Data("<plist/>".utf8),
                at: "System/Library/LaunchDaemons/com.apple.restored_external.plist",
                mode: 0o644
            )
            try rw.close()

            let initializer = dir.appendingPathComponent("it_restore")
            try Data("new-init".utf8).write(to: initializer)

            var inputs = A6RestoreBundle.Inputs(decrypted: dec, initializer: initializer)
            inputs.streamOnly = true
            // Without explicit ramdisk, `dec` has none -> fails.
            #expect(throws: FirmwareError.self) {
                try A6RestoreBundle.write(inputs, work: work, identity: KBootTests.placeholder)
            }
            // With explicit sibling ramdisk, bundle builds restore-ramdisk.hfs and kboot-restore.bin.
            inputs.ramdisk = siblingRD
            try A6RestoreBundle.write(inputs, work: work, identity: KBootTests.placeholder)
            let outRD = work.appendingPathComponent("restore-ramdisk.hfs")
            let vol = try HFSPlusVolume(outRD)
            #expect(try vol.contents(vol.record(at: "usr/local/bin/restored_external")) == Data("new-init".utf8))
            #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("kboot-restore.bin").path))
        }
    }
}
