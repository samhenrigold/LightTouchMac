import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

struct K48NANDTests {
    @Test(arguments: ["nand-xor-ff-v2", "future-format", ""])
    func physicalAndUnknownFormatsRefusedBeforePageMapping(_ format: String) throws {
        try Oracle.withTemp { dir in
            var geometry = try #require(
                JSONSerialization.jsonObject(with: Data(K48NAND.Geometry.selfcheck.json.utf8)) as? [String: Any]
            )
            geometry["storage_format"] = format
            try JSONSerialization.data(withJSONObject: geometry).write(to: dir.appendingPathComponent("geometry.json"))
            // No page files: refusal must occur before mmap or any filesystem interpretation.
            #expect(throws: FirmwareError.self) { try K48NAND.geometry(store: dir) }
            #expect(throws: FirmwareError.self) { try K48NAND.StoreReader(dir, geo: .selfcheck) }
            #expect(throws: FirmwareError.self) { try K48NAND.check(store: dir) }
        }
    }

    @Test(arguments: ["spare_bytes", "chip_id"])
    func geometryRejectsDifferentPhysicalContract(_ field: String) throws {
        try Oracle.withTemp { dir in
            var geometry = try #require(
                JSONSerialization.jsonObject(with: Data(K48NAND.Geometry.selfcheck.json.utf8)) as? [String: Any]
            )
            if field == "chip_id" { geometry[field] = "0xFFFFFFFF" } else { geometry[field] = 64 }
            try JSONSerialization.data(withJSONObject: geometry).write(to: dir.appendingPathComponent("geometry.json"))
            #expect(throws: FirmwareError.self) { try K48NAND.geometry(store: dir) }
        }
    }

    @Test func legacyFormatAndOverlayCompatibility() throws {
        try Oracle.withTemp { dir in
            var geometry = try #require(
                JSONSerialization.jsonObject(with: Data(K48NAND.Geometry.selfcheck.json.utf8)) as? [String: Any]
            )
            try JSONSerialization.data(withJSONObject: geometry).write(to: dir.appendingPathComponent("geometry.json"))
            #expect(try K48NAND.geometry(store: dir).name == "selfcheck")
            geometry["storage_format"] = "legacy-zero-blank-v1"
            try JSONSerialization.data(withJSONObject: geometry).write(to: dir.appendingPathComponent("geometry.json"))
            #expect(try K48NAND.geometry(store: dir).name == "selfcheck")
            let overlay = dir.appendingPathComponent("overlay")
            try FileManager.default.createDirectory(at: overlay, withIntermediateDirectories: false)
            try Data("nand-xor-ff-v2\n".utf8).write(to: overlay.appendingPathComponent("storage-format"))
            #expect(throws: FirmwareError.self) { try K48NAND.StoreReader(dir, geo: .selfcheck, overlay: overlay) }
            #expect(throws: FirmwareError.self) { try K48NAND.StoreReader(dir, geo: .k48With16GB) }
        }
    }

    @Test func physicalExportRefusalPublishesNoFilesystem() async throws {
        try await Oracle.withTemp { dir in
            let base = dir.appendingPathComponent("nand")
            let out = dir.appendingPathComponent("export")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            var geometry = try #require(
                JSONSerialization.jsonObject(with: Data(K48NAND.Geometry.k48With16GB.json.utf8)) as? [String: Any]
            )
            geometry["storage_format"] = "nand-xor-ff-v2"
            try JSONSerialization.data(withJSONObject: geometry).write(to: base.appendingPathComponent("geometry.json"))
            await #expect(throws: FirmwareError.self) {
                try await VolumeExport.export(.init(base: base, overlay: nil), out: out)
            }
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }
    }

    /// The FIL's epoch getter, `ldr rN, [pc, #8]; blx rN; adds r0, #0x30; uxtb r0, r0; pop {r7, pc}` naming `movs r0, #2;
    /// bx lr`: r3 as on 4.3.5, r0 as on the 5.0 betas; no getter (4.3.0, 5.0 GM on) is epoch 1.
    @Test(arguments: [(UInt8(3), UInt8(2)), (0, 2), (nil, 1)]) func signatureEpochFromTheGetter(
        _ reg: UInt8?,
        _ want: UInt8
    ) throws {
        var k = KBootTests.kernel(at: 0x8000_0000)  // __TEXT at 0x80001000 from file offset 0
        if let reg {
            k.replaceSubrange(
                0x200..<0x208,
                with: Data([0x02, 0x48 | reg, 0x80 | reg << 3, 0x47, 0x30, 0x30, 0xC0, 0xB2])
            )
            k.replaceSubrange(0x208..<0x20a, with: Data([0x80, 0xBD]))
            k.replaceSubrange(0x20c..<0x210, with: DeviceTree.Value.le([0x8000_1301]))  // the getter, Thumb
            k.replaceSubrange(0x300..<0x304, with: Data([0x02, 0x20, 0x70, 0x47]))  // movs r0, #2; bx lr
        }
        try Oracle.withTemp { dir in
            let url = dir.appendingPathComponent("kernelcache.mach")
            try k.write(to: url)
            #expect(try K48NAND.signatureEpoch(kernelcache: url) == want)
        }
    }

    /// make_mbr reproduces the 16 GB unit's sector 0.
    @Test func mbrMatchesUnit() {
        let head = [UInt8](K48NAND.makeMBR())
        let unit = Data(
            hex: "00010100affeffff3f00000000000500" + "00feffffaefeffff6d0005002fe53600"
                + "00feffffaffeffff4000050008000000"
        )!
        #expect(Data(head[0x1be..<0x1ee]) == unit && head[510] == 0x55 && head[511] == 0xAA)
        #expect((head[..<0x1be] + head[0x1ee..<510] + head[512...]).allSatisfy { $0 == 0 })
    }

    /// A small store's bytes, whitened and plain, are the ones recorded before Store.write inverted its records a word
    /// at a time instead of a byte at a time.
    @Test(arguments: [
        (true, "219fe8ceb8e5a1dc"), (false, "6bf30b844fe046c4")
    ]) func storeBytesAreUnchanged(whitening: Bool, recorded: String) async throws {
        let dir = try Fixtures.tempDir("nand-bytes")
        defer { TemporaryTrees.remove(dir) }
        let ps = 4096
        var mbr = [UInt8](repeating: 0, count: ps * 63)
        mbr[510] = 0x55
        mbr[511] = 0xAA
        for (i, (typ, lba, cnt)) in [(0xAF, 63, 300), (0xAE, 400, 100), (0xAF, 363, 8)].enumerated() {
            let o = 0x1be + 16 * i
            mbr[o + 4] = UInt8(typ)
            put32(&mbr, o + 8, UInt32(lba))
            put32(&mbr, o + 12, UInt32(cnt))
        }
        let mbrURL = dir.appendingPathComponent("mbr")
        let system = dir.appendingPathComponent("system.img")
        try Data(mbr).write(to: mbrURL)
        try Data((0..<ps * 300).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) }).write(to: system)
        let out = dir.appendingPathComponent("store")
        try await K48NAND.build(
            geometry: .selfcheck,
            mbr: mbrURL,
            kernelVersion: Array("Darwin Kernel Version selfcheck".utf8),
            system: system,
            data: .none,
            out: out,
            whitening: whitening
        )
        var hash = SHA256()
        for name in try FileManager.default.contentsOfDirectory(atPath: out.path).sorted() {
            hash.update(data: try Data(contentsOf: out.appendingPathComponent(name)))
        }
        let got = String(hash.finalize().map { String(format: "%02x", $0) }.joined().prefix(16))
        #expect(got == recorded, "the store's SHA-256 begins \(got)")
    }

}
