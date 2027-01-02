import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

@Suite(.serialized) struct UDIFTests {
    @Test func apmSlice() throws {
        var map = Data("ER".utf8) + Data([0x02, 0x00]) + Data(count: 508)  // block size 512
        func entry(_ type: String, start: UInt32, count: UInt32, total: UInt32) -> Data {
            let be = { (v: UInt32) in
                Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)])
            }
            var e = Data("PM".utf8) + Data(count: 2) + be(total) + be(start) + be(count) + Data(count: 32)
            e += Data(type.utf8) + Data(count: 32 - type.utf8.count)
            return e + Data(count: 512 - e.count)
        }
        map += entry("Apple_partition_map", start: 1, count: 63, total: 2)
        map += entry("Apple_HFSX", start: 64, count: 1000, total: 2)
        #expect(try APM.hfsSlice(map) == (64 * 512, 1000 * 512))
        #expect(throws: FirmwareError.self) { try APM.hfsSlice(Data("xx".utf8) + map.dropFirst(2)) }
    }

    @Test(arguments: ["H+", "HX"]) func extractsPartitionlessHFSFromUDIF(_ signature: String) throws {
        try Oracle.withTemp { dir in
            func be(_ value: UInt64, _ count: Int) -> Data {
                Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
            }
            // Synthetic bare HFS+/HFSX volume (8 sectors = 4096 bytes) stored after a 2048-byte UDIF preamble so the
            // outer .dmg does not carry the HFS magic at offset 1024 and must pass through UDIFReader.convertToRaw.
            let sectors: UInt64 = 8
            var volume = Data(count: Int(sectors * 512))
            volume.replaceSubrange(1024..<1026, with: Data(signature.utf8))
            volume.replaceSubrange(1026..<1028, with: be(signature == "HX" ? 5 : 4, 2))
            volume.replaceSubrange(2048..<2056, with: Data("PAYLOAD!".utf8))

            let dataForkOffset: UInt64 = 2048
            var mish = Data("mish".utf8) + Data(count: 200 - 4)
            mish.replaceSubrange(16..<24, with: be(sectors, 8))
            mish += be(2, 4)  // 1 raw chunk + end marker
            mish += be(1, 4) + be(0, 4) + be(0, 8) + be(sectors, 8) + be(0, 8) + be(UInt64(volume.count), 8)
            mish += be(0xFFFF_FFFF, 4) + Data(count: 36)
            let plist: [String: Any] = ["resource-fork": ["blkx": [["Name": "Whole Disk", "Data": mish]]]]
            let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

            var dmg = Data(count: Int(dataForkOffset))
            dmg += volume
            let xmlOffset = UInt64(dmg.count)
            dmg += xml
            var koly = Data("koly".utf8) + be(4, 4) + be(512, 4) + Data(count: 512 - 12)
            koly.replaceSubrange(0x18..<0x20, with: be(dataForkOffset, 8))
            koly.replaceSubrange(0xD8..<0xE8, with: be(xmlOffset, 8) + be(UInt64(xml.count), 8))
            koly.replaceSubrange(0x1EC..<0x1F4, with: be(sectors, 8))
            dmg += koly

            let src = dir.appendingPathComponent("nonui.dmg")
            let out = dir.appendingPathComponent("rootfs.img")
            try dmg.write(to: src)
            try UDIF.extractRootfs(dmg: src, to: out)
            #expect(try Data(contentsOf: out) == volume)
        }
    }

}

/// UDIFReader against hdiutil convert -format UDTO (the oracle; test only), byte for byte over every partition
/// but the free-space ones, which hdiutil fills from whatever its buffer last held (the same bytes every run).
@Suite(.serialized) struct UDIFReaderTests {
    /// SHA-256 of `raw` over the sectors of every blkx entry of `dmg` not named Apple_Free.
    static func digest(_ raw: URL, _ dmg: URL) throws -> String {
        let d = try Data(contentsOf: dmg)
        let koly = [UInt8](d.suffix(512))
        let xmlAt = Int(try be64(koly, 0xD8))
        let xml = d[xmlAt..<xmlAt + Int(try be64(koly, 0xE0))]
        let plist = try PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any]
        let blkx = (plist?["resource-fork"] as? [String: Any])?["blkx"] as? [[String: Any]] ?? []
        let r = try Data(contentsOf: raw)
        var h = SHA256()
        for b in blkx where !((b["Name"] as? String) ?? "").contains("Apple_Free") {
            let m = [UInt8](b["Data"] as? Data ?? Data())
            let first = Int(try be64(m, 8)) * 512
            h.update(data: r[first..<first + Int(try be64(m, 16)) * 512])
        }
        #expect(blkx.count > 1)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// zlib (UDZO), ADC (UDCO) and raw (UDRO) block tables, each with zero-fill runs.
    @Test(arguments: ["UDZO", "UDCO", "UDRO"]) func matchesHdiutil(_ format: String) async throws {
        try await Oracle.withTemp { dir in
            let src = dir.appendingPathComponent("src")
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            var rng = SystemRandomNumberGenerator()
            try Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
                .write(to: src.appendingPathComponent("noise"))
            try Data(String(repeating: "hello\n", count: 300_000).utf8).write(to: src.appendingPathComponent("text"))
            let dmg = dir.appendingPathComponent("t.dmg")
            try await DiskImage.run([
                "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", src.path, "-fs", "HFS+", "-volname", "T",
                "-format", format, dmg.path
            ])
            let ours = dir.appendingPathComponent("ours")
            try UDIFReader.convertToRaw(dmg, to: ours)
            let theirs = dir.appendingPathComponent("theirs.cdr")
            try await DiskImage.run([
                "/usr/bin/hdiutil", "convert", dmg.path, "-format", "UDTO", "-quiet", "-o", theirs.path
            ])
            #expect(try Self.digest(ours, dmg) == Self.digest(theirs, dmg))
        }
    }

}
