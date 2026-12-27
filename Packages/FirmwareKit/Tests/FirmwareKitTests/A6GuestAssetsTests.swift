import Crypto
import Foundation
import Testing

@testable import FirmwareKit

struct A6GuestAssetsTests {
    /// Below iOS 9 the kernel is left alone (any kernel: 6.x's has no table we know); from 9 an unknown one is refused.
    @Test(arguments: [("6.1.4", false), ("8.0", false), ("9.0", true), ("10.3.4", true)])
    func onlyIOS9AndLaterNeedTheTrustTable(version: String, needed: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let system = folder.appendingPathComponent("system.img")
        try HFSPlusWriter.makeHFS(system, size: 8 << 20, name: "System", journaled: false)
        let writer = try HFSPlusWriter(system)
        try writer.makeDirectory("System/Library/CoreServices", mode: 0o755)
        try writer.put(
            PropertyListSerialization.data(fromPropertyList: ["ProductVersion": version], format: .xml, options: 0),
            at: "System/Library/CoreServices/SystemVersion.plist", mode: 0o644)
        try writer.close()
        let kernel = Data("a kernel".utf8)
        if needed {
            #expect(throws: (any Error).self) { try A6GuestAssets.prepare(kernel: kernel, system: system) }
        } else {
            let result = try A6GuestAssets.prepare(kernel: kernel, system: system)
            #expect(result.kernel == kernel && result.assets.isEmpty)
        }
    }

    @Test func iOS7OnRunsItsMigrationInPreparation() {
        #expect(["5.1.1", "6.0", "6.1.4"].allSatisfy { !N42Board.needsSeal(version: $0) })
        #expect(["7.0", "8.4.1", "9.3.6", "10.3.4"].allSatisfy { N42Board.needsSeal(version: $0) })
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["FK_A6_RESTORE_SYSTEM"] != nil,
            "Set native iOS 10 System, restore RAM disk and original kernel paths"))
    func includesStagedRestoreExecutables() throws {
        let env = ProcessInfo.processInfo.environment
        let system = URL(fileURLWithPath: try #require(env["FK_A6_RESTORE_SYSTEM"]))
        let ramdisk = URL(fileURLWithPath: try #require(env["FK_A6_RESTORE_RAMDISK"]))
        let kernel = try Data(contentsOf: URL(fileURLWithPath: #require(env["FK_A6_ORIGINAL_KERNEL"])))
        let prepared = try A6GuestAssets.prepare(kernel: kernel, system: system, restoreRAMDisk: ramdisk)
        let restore = try HFSPlusVolume(ramdisk)
        let helpers = prepared.assets.filter { $0.path.hasPrefix("restore:/") }
        #expect(helpers.count == 2)
        for row in helpers {
            let path = String(row.path.dropFirst("restore:/".count))
            let bytes = try restore.contents(restore.record(at: path))
            #expect(row.sha256 == Preparer.sha256(bytes))
            #expect(try row.codeDirectories == A6GuestAssets.verifiedCodeDirectories(bytes).map(\.hexString))
        }
        let systemVolume = try HFSPlusVolume(system)
        if let record = try? systemVolume.record(at: A6Sealing.executable) {
            let bytes = try systemVolume.contents(record)
            let row = try #require(prepared.assets.first { $0.path == A6Sealing.executable })
            #expect(row.sha256 == Preparer.sha256(bytes))
            #expect(try row.codeDirectories == A6GuestAssets.verifiedCodeDirectories(bytes).map(\.hexString))
        }
        #expect(prepared.kernel != kernel)
    }

    @Test func verifiesPagesBeforeAcceptingAssetIdentities() throws {
        var bytes = ActivationTests.syntheticMachO()
        bytes[4] = 12
        bytes[8] = 9
        let signed = try Activation.signed(Data(bytes))
        #expect(try A6GuestAssets.verifiedCodeDirectories(signed).count == 1)
        var corrupt = signed
        corrupt[44] ^= 1
        #expect(throws: FirmwareError.self) { try A6GuestAssets.verifiedCodeDirectories(corrupt) }
    }

    /// A kernel with a trust table of `count` made-up hashes in its second page's kext, `spare` zeros after the load
    /// commands and the lookup's two references.
    static func trustedKernel(count: Int = 1100, spare: Int = 1400) -> (kernel: Data, hashes: Set<Data>) {
        let (kext, commands, directory) = (0x1000, 28 + 100, 0x1000)
        var b = [UInt8](repeating: 0, count: 0xa000)
        func put(_ at: Int, _ value: Int, _ size: Int = 4) {
            for i in 0..<size { b[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        let hashes = Set((0..<count).map { Data(Insecure.SHA1.hash(data: Data("\($0)".utf8))) })
        for at in [0, kext, 0x9000] { put(at, 0xfeed_face) }
        put(kext + 20, 100)
        b[kext + commands - 1] = 1
        let code = commands + spare
        put(kext + code, 0x4478, 2)  // add r0, pc
        put(kext + code + 2, 0x4479, 2)  // add r1, pc
        put(kext + code + 8, directory - (code + 4))
        put(kext + code + 12, directory + 1024 - (code + 6))
        var (index, at) = (0, kext + directory + 1024)
        for first in 0..<256 {
            let bucket = hashes.filter { Int($0[0]) == first }.sorted { $0.lexicographicallyPrecedes($1) }
            put(kext + directory + 4 * first, bucket.count, 2)
            put(kext + directory + 4 * first + 2, index, 2)
            for hash in bucket {
                b.replaceSubrange(at..<(at + 19), with: hash.dropFirst())
                at += 19
            }
            index += bucket.count
        }
        b[at] = 0xee  // what follows the table stays
        return (Data(b), hashes)
    }

    @Test func addsToTheTrustTableOrSwapsInIt() throws {
        let (kernel, hashes) = Self.trustedKernel()
        let table = try A6TrustTable(kernel: kernel)
        #expect(table.hashes == hashes)
        let ours = Data(repeating: 0x5a, count: 20)
        let stock = try #require(hashes.first)
        // longer: the directory moves, and the lookup's literals with it
        let longer = try table.adding([ours], to: kernel)
        func word(_ at: Int, _ size: Int = 4) -> Int {
            (0..<size).reduce(0) { $0 | Int(longer[0x1000 + at + $1]) << (8 * $1) }
        }
        func target(_ literal: (at: Int, pc: Int)) -> Int { (word(literal.at) + literal.pc) & 0xffff_ffff }
        let (pairs, catalog) = (target(table.directoryLiteral), target(table.catalogLiteral))
        #expect(pairs == table.padding.lowerBound && catalog == table.directory)
        var read = Set<Data>()
        for first in 0..<256 {
            for i in 0..<word(pairs + 4 * first, 2) {
                let at = 0x1000 + catalog + 19 * (word(pairs + 4 * first + 2, 2) + i)
                read.insert(Data([UInt8(first)]) + longer[at..<(at + 19)])
            }
        }
        #expect(read == hashes.union([ours]))
        #expect(longer.count == kernel.count && longer[0x9000...] == kernel[0x9000...])
        // no longer: nothing moves, and a kernel without the room for that will do
        let (tight, _) = Self.trustedKernel(spare: 200)
        #expect(throws: FirmwareError.self) { try A6TrustTable(kernel: tight).adding([ours], to: tight) }
        // unless there is room past its data: a __DATA whose one section ends early
        var roomy = tight
        for (at, value) in [
            (0x1000 + 20, 56 + 124), (0x1000 + 28, 1), (0x1000 + 32, 56), (0x1000 + 52, 0x8000_0000),
            (0x1000 + 84, 1), (0x1000 + 88, 124), (0x1000 + 108, 0x8000_7000), (0x1000 + 112, 0x1000),
            (0x1000 + 116, 0x7000), (0x1000 + 120, 0x1000), (0x1000 + 132, 1), (0x1000 + 172, 0x8000_7000),
            (0x1000 + 176, 0x100)
        ] {
            for i in 0..<4 { roomy[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        roomy.replaceSubrange((0x1000 + 92)..<(0x1000 + 98), with: "__DATA".utf8)
        let slack = try A6TrustTable(kernel: roomy)
        #expect(slack.padding == 0x7100..<0x8000)
        #expect(try slack.adding([ours], to: roomy)[0x8100..<0x8500] != Data(count: 0x400))
        let swapped = try A6TrustTable(kernel: tight).adding([ours], replacing: [stock], to: tight)
        #expect(try A6TrustTable(kernel: swapped).hashes == hashes.subtracting([stock]).union([ours]))
        #expect(swapped.prefix(0x2000) == tight.prefix(0x2000))
        #expect(try table.adding([stock], to: kernel) == kernel)
        // more than the directory's old place holds, no table, and a bucket out of order
        let many = Set((0..<54).map { Data(repeating: UInt8($0), count: 20) })
        #expect(throws: FirmwareError.self) { try table.adding(many, to: kernel) }
        #expect(throws: FirmwareError.self) { try A6TrustTable(kernel: Data(count: 0x4000)) }
        var broken = kernel
        broken[0x2000 + 1024] ^= 0xff
        #expect(throws: FirmwareError.self) { try A6TrustTable(kernel: broken) }
    }

    /// AMFI takes amfid's answers only from the amfid whose code directory hash it pins: the staged amfid's replaces
    /// the stock one there; a kernel without it has no pin.
    @Test func pinsTheStagedAMFID() throws {
        let (stock, staged) = (Data(1...20), Data(repeating: 0xa5, count: 20))
        let kernel = Data(count: 100) + stock + Data(count: 44)
        let pinned = try A6GuestAssets.pinningAMFID(staged, over: stock, in: kernel)
        #expect(pinned == Data(count: 100) + staged + Data(count: 44))
        #expect(try A6GuestAssets.pinningAMFID(staged, over: stock, in: pinned) == pinned)
        #expect(throws: FirmwareError.self) {
            try A6GuestAssets.pinningAMFID(staged, over: stock, in: kernel + stock)
        }
    }
}
