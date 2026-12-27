import Foundation
import Testing

@testable import FirmwareKit

struct A6FirstBootTests {
    private static let fixtureKeys = ["FK_A6_MG_MIGRATOR_14G61", "FK_A6_MC_MIGRATOR_14G61"]

    @Test func rejectsUnknownComponentsAndForeignContainerMetadata() throws {
        #expect(throws: FirmwareError.self) {
            try A6FirstBoot.prepare(Data(count: 128), component: A6FirstBoot.components[0])
        }
        let group = A6FirstBoot.groups[0]
        var metadata = try A6FirstBoot.containerMetadata(group)
        #expect(A6FirstBoot.validMetadata(metadata, identifier: group))
        #expect(!A6FirstBoot.validMetadata(metadata, identifier: A6FirstBoot.groups[1]))
        metadata["MCMMetadataContentClass"] = 2
        #expect(!A6FirstBoot.validMetadata(metadata, identifier: group))
        metadata["MCMMetadataContentClass"] = 13
        metadata["MCMMetadataUUID"] = "not-a-uuid"
        #expect(!A6FirstBoot.validMetadata(metadata, identifier: group))
        #expect(throws: FirmwareError.self) { try A6FirstBoot.containerMetadata("unrelated.group") }
    }

    @Test func replacesTheCacheWriteWhereItsFunctionIs() throws {
        let writer = A6FirstBoot.components[0]
        var bytes = ActivationTests.syntheticMachO()
        (bytes[4], bytes[8]) = (12, 9)
        // push; mov; blx; movs; pop
        bytes.replaceSubrange(
            128..<140, with: [0x80, 0xb5, 0x6f, 0x46, 0x12, 0xf0, 0x34, 0xe8, 0x01, 0x20, 0x80, 0xbd])
        let prepared = try A6FirstBoot.prepare(Data(bytes), component: writer)
        #expect(prepared[132..<136] == Data([0x00, 0xbf, 0x00, 0xbf]))
        #expect(prepared.prefix(132) == Data(bytes).prefix(132) && prepared[136..<256] == Data(bytes)[136..<256])
        #expect(try A6FirstBoot.prepare(prepared, component: writer) == prepared)
        bytes.replaceSubrange(160..<172, with: bytes[128..<140])  // twice: which one?
        #expect(throws: FirmwareError.self) { try A6FirstBoot.prepare(Data(bytes), component: writer) }
    }

    /// Of calls that look alike, only those with the path of a cloud configuration file change.
    @Test func tellsTheRemovalsApartByWhereTheirPathComesFrom() throws {
        var b = [UInt8](repeating: 0, count: 0x400)
        func put(_ at: Int, _ value: Int, _ size: Int = 4) {
            for i in 0..<size { b[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        put(0, 0xfeed_face)
        put(16, 3)
        put(20, 192 + 24 + 80)
        put(28, 1)  // LC_SEGMENT, two sections
        put(32, 192)
        put(28 + 48, 2)
        for (i, section) in [("__text", 0x200, 0x80, 0), ("__symbolstub1", 0x280, 12, 8)].enumerated() {
            let at = 28 + 56 + 68 * i
            b.replaceSubrange(at..<(at + section.0.utf8.count), with: section.0.utf8)
            put(at + 32, section.1)
            put(at + 36, section.2)
            put(at + 40, section.1)
            put(at + 56, section.3)
            put(at + 64, 4)
        }
        put(220, 2)  // LC_SYMTAB
        put(224, 24)
        put(228, 0x300)
        put(236, 0x340)
        put(244, 11)  // LC_DYSYMTAB
        put(248, 80)
        put(244 + 56, 0x330)
        var name = 0x340
        for (i, symbol) in ["_objc_msgSend", "_MCCloudConfigurationDetailsFilePath", "_Other"].enumerated() {
            put(0x300 + 12 * i, name - 0x340)
            put(0x330 + 4 * i, i)
            b.replaceSubrange(name..<(name + symbol.utf8.count), with: symbol.utf8)
            name += symbol.utf8.count + 1
        }
        func blx(_ at: Int, stub: Int) {
            put(at, 0xf000, 2)
            put(at + 2, 0xe800 | (0x280 + 4 * stub - ((at + 4) & ~3)) >> 1, 2)
        }
        /// path = stub(); [manager removeItemAtPath:path error:nil]
        func removal(_ at: Int, path stub: Int) {
            blx(at, stub: stub)
            for (i, half) in [0x2300, 0x4628, 0x4621, 0x465a].enumerated() { put(at + 4 + 2 * i, half, 2) }
            blx(at + 12, stub: 0)
        }
        removal(0x200, path: 1)
        removal(0x230, path: 2)
        removal(0x260, path: 1)
        let sites = try #require(A6FirstBoot.sites(A6FirstBoot.components[1], in: Data(b)))
        #expect(sites.at == [0x20c, 0x26c] && !sites.prepared)
        removal(0x230, path: 1)
        #expect(A6FirstBoot.sites(A6FirstBoot.components[1], in: Data(b)) == nil)
    }

    private func fixtures() throws -> [Data] {
        try Self.fixtureKeys.map { key in
            try Data(contentsOf: URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment[key])))
        }
    }

}
