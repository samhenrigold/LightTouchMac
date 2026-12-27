import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

@Suite(.detachesItsImages) struct VolumeRebuildTests {
    // MARK: synthetic

    /// iPad: a small selfcheck-geometry store round-trips its system/data images; then an overlay block with a
    /// higher USN supersedes one system page, a lower-USN copy elsewhere does not, and the base is untouched.
    @Test func iPadStoreAndOverlay() async throws {
        let dir = try Fixtures.tempDir("rebuild-ipad")
        defer { TemporaryTrees.remove(dir) }
        let ps = 4096
        let geo = K48NAND.Geometry.selfcheck
        var mbr = [UInt8](repeating: 0, count: ps * 63)
        mbr[510] = 0x55
        mbr[511] = 0xAA
        for (i, (typ, lba, cnt)) in [(0xAF, 63, 700), (0xAF, 800, 400)].enumerated() {
            let o = 0x1be + 16 * i
            mbr[o + 4] = UInt8(typ)
            put32(&mbr, o + 8, UInt32(lba))
            put32(&mbr, o + 12, UInt32(cnt))
        }
        var rng = SystemRandomNumberGenerator()
        var sys = (0..<ps * 700).map { _ in UInt8.random(in: 0...255, using: &rng) }
        sys[1024] = UInt8(ascii: "H")
        sys[1025] = UInt8(ascii: "X")
        var data = [UInt8](repeating: 0, count: ps * 400)
        data[1024] = UInt8(ascii: "H")
        data[1025] = UInt8(ascii: "+")
        for i in ps * 100..<ps * 103 { data[i] = UInt8(truncatingIfNeeded: i) }
        let paths = ["mbr", "system.img", "data.img"].map { dir.appendingPathComponent($0) }
        try Data(mbr).write(to: paths[0])
        try Data(sys).write(to: paths[1])
        try Data(data).write(to: paths[2])
        let base = dir.appendingPathComponent("base")
        try await K48NAND.build(
            geometry: geo,
            mbr: paths[0],
            kernelVersion: Array("Darwin Kernel Version selfcheck".utf8),
            system: paths[1],
            data: .image(paths[2]),
            out: base
        )
        let baseDigest = try digest(base)

        let out1 = dir.appendingPathComponent("out1")
        let vols = try VolumeRebuild.rebuild(base: base, overlay: nil, into: out1)
        #expect(vols.map(\.name) == ["system", "data"])
        #expect(try Data(contentsOf: vols[0].image) == Data(sys))
        #expect(try Data(contentsOf: vols[1].image) == Data(data))
        #expect(vols[1].pagesWritten == 4)  // header page + 3 data pages; the rest stays a hole

        // overlay: vblock N-2 holds system page 5 at USN 1000 (wins), vblock N-3 page 6 at USN 0 (loses)
        let ovl = dir.appendingPathComponent("overlay")
        let st = try K48NAND.Store(create: ovl, geo: geo)
        var dirty = [[UInt8]](repeating: [UInt8](repeating: 0, count: geo.pagesPerCE / 8), count: geo.numCS)
        func put(vblock: Int, lpn: Int, usn: UInt32, fill: UInt8) throws {
            let (cs, pp) = geo.vpnToPhys(vblock * geo.ppsublk)
            try st.write(cs, pp, [UInt8](repeating: fill, count: ps), K48NAND.spare(UInt32(lpn), usn, K48NAND.tUser))
            dirty[cs][pp / 8] |= 1 << (pp % 8)
        }
        try put(vblock: geo.numBlocks - 2, lpn: 63 + 5, usn: 1000, fill: 0xA1)
        try put(vblock: geo.numBlocks - 3, lpn: 63 + 6, usn: 0, fill: 0xB2)
        st.close()
        for cs in 0..<geo.numCS {
            let (b, c) = geo.busCE(cs)
            try Data(dirty[cs]).write(to: ovl.appendingPathComponent("bus\(b)-ce\(c).dirty"))
        }
        let out2 = dir.appendingPathComponent("out2")
        let sys2 = [UInt8](
            try Data(
                contentsOf: try VolumeRebuild.rebuild(base: base, overlay: ovl, into: out2, only: ["system"])[0].image
            )
        )
        #expect(sys2[5 * ps..<6 * ps].allSatisfy { $0 == 0xA1 })
        #expect(sys2[6 * ps..<7 * ps] == sys[6 * ps..<7 * ps])
        #expect(sys2[..<(5 * ps)] == sys[..<(5 * ps)] && sys2[(7 * ps)...] == sys[(7 * ps)...])
        #expect(try digest(base) == baseDigest)
    }

    /// iPod: the overlay's page wins over the base's, an erased block reads blank, and absent pages are holes.
    @Test func iPodOverlay() throws {
        let dir = try Fixtures.tempDir("rebuild-ipod")
        defer { TemporaryTrees.remove(dir) }
        let base = dir.appendingPathComponent("base")
        let ovl = dir.appendingPathComponent("overlay")
        let blocks = 600
        func page(_ root: URL, _ n: Int, _ bytes: [UInt8]) throws {
            let (cs, pg) = VolumeRebuild.predict(n)
            let d = root.appendingPathComponent("cs\(cs)")
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data(bytes + [UInt8](repeating: 0, count: 64)).write(to: d.appendingPathComponent("\(pg).page"))
        }
        var vh = [UInt8](repeating: 0, count: 4096)
        vh[1024] = UInt8(ascii: "H")
        vh[1025] = UInt8(ascii: "X")
        put32(&vh, 1024 + 40, UInt32(4096).byteSwapped)  // big-endian
        put32(&vh, 1024 + 44, UInt32(blocks).byteSwapped)
        try page(base, 0, vh)
        for n in 1..<400 { try page(base, n, [UInt8](repeating: UInt8(n % 251 + 1), count: 4096)) }
        try page(ovl, 7, [UInt8](repeating: 0xEE, count: 4096))
        let (cs9, pg9) = VolumeRebuild.predict(9)
        try FileManager.default.createDirectory(
            at: ovl.appendingPathComponent("cs\(cs9)"),
            withIntermediateDirectories: true
        )
        try Data().write(to: ovl.appendingPathComponent("cs\(cs9)/blk\(pg9 / 128).erased"))

        let v = try VolumeRebuild.rebuild(base: base, overlay: ovl, into: dir.appendingPathComponent("out"))[0]
        let img = [UInt8](try Data(contentsOf: v.image))
        #expect(img.count == blocks * 4096)
        func blk(_ n: Int) -> ArraySlice<UInt8> { img[n * 4096..<(n + 1) * 4096] }
        #expect(blk(7).allSatisfy { $0 == 0xEE })
        #expect(blk(9).allSatisfy { $0 == 0 })  // its whole erase block reads blank
        #expect(blk(8).allSatisfy { $0 == 9 } && blk(399).allSatisfy { $0 == 149 })
        #expect(blk(450).allSatisfy { $0 == 0 })
    }

    // MARK: fixtures

    /// path -> (size, mtime) of every file under `dir`: cheap evidence nothing wrote there.
    func digest(_ dir: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        let e = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )!
        for case let u as URL in e {
            let v = try u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            out[u.path] = "\(v.fileSize ?? -1) \(v.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return out
    }
}
