import Foundation
import Testing

@testable import FirmwareKit

struct A6FirstBootTests {
    private static let fixtureKeys = ["FK_A6_MG_MIGRATOR_14G61", "FK_A6_MC_MIGRATOR_14G61"]
    private static var hasFixtures: Bool { fixtureKeys.allSatisfy { ProcessInfo.processInfo.environment[$0] != nil } }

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

    @Test(.enabled(if: hasFixtures, "Set paths to the two original 14G61 migrators; no Apple fixtures are distributed"))
    func boundsEditsAndVerifiesEverySignedPage() throws {
        for (component, original) in zip(A6FirstBoot.components, try fixtures()) {
            let prepared = try A6FirstBoot.prepare(original, component: component)
            #expect(prepared.count == original.count)
            let signature = try #require(MachOSignature.codeSignature(in: original))
            let changes = zip(original, prepared).prefix(signature.offset).filter { $0 != $1 }.count
            #expect(changes > 0 && changes <= component.count * component.replacement.count)
            #expect(try A6GuestAssets.verifiedCodeDirectories(prepared).count > 0)
            #expect(try A6FirstBoot.prepare(prepared, component: component) == prepared)
        }
    }

    @Test(.enabled(if: hasFixtures, "Set paths to original 14G61 migrators for native HFS staging validation"))
    func stagesFreshVolumesAndRegistersActualPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { TemporaryTrees.remove(root) }
        let system = root.appendingPathComponent("system.img")
        let data = root.appendingPathComponent("data.img")
        for file in [system, data] { try HFSPlusWriter.makeHFS(file, size: 16 << 20, journaled: false) }
        let s = try HFSPlusWriter(system)
        let d = try HFSPlusWriter(data)
        s.owner = (0, 0)
        d.owner = (0, 0)
        try s.makeDirectory("System/Library/CoreServices", mode: 0o755)
        try s.put(
            PropertyListSerialization.data(
                fromPropertyList: ["ProductBuildVersion": "14G61", "ProductVersion": "10.3.4"], format: .binary,
                options: 0),
            at: "System/Library/CoreServices/SystemVersion.plist")
        for (component, bytes) in zip(A6FirstBoot.components, try fixtures()) {
            try s.makeDirectory((component.path as NSString).deletingLastPathComponent, mode: 0o755)
            try s.put(bytes, at: component.path, mode: 0o755)
        }
        try d.makeDirectory((A6FirstBoot.cloudPath as NSString).deletingLastPathComponent, mode: 0o755)
        try d.put(
            PropertyListSerialization.data(
                fromPropertyList: ["CloudConfigurationUIComplete": true], format: .binary, options: 0),
            at: A6FirstBoot.cloudPath)
        try s.close()
        try d.close()
        let plan = try PropertyListSerialization.data(
            fromPropertyList: ["Build": "14G61", "Overrides": ["a6vjPkzcRjrsXmniFsm0dg": true]], format: .binary,
            options: 0)
        let record = try A6FirstBoot.install(system: system, data: data, activationPlan: plan)
        #expect(
            (try JSONSerialization.jsonObject(with: record) as? [String: Any])?["mode"] as? String
                == "first-normal-boot")
        #expect(try A6FirstBoot.preparedPaths(in: HFSPlusVolume(system)) == A6FirstBoot.components.map(\.path))
        let before = try HFSPlusVolume(data)
        let metadata = try A6FirstBoot.groups.map {
            try before.contents(before.record(at: A6FirstBoot.groupRoot + $0 + "/" + A6FirstBoot.metadataName))
        }
        _ = try A6FirstBoot.install(system: system, data: data, activationPlan: plan)
        let after = try HFSPlusVolume(data)
        for (group, bytes) in zip(A6FirstBoot.groups, metadata) {
            let path = A6FirstBoot.groupRoot + group + "/" + A6FirstBoot.metadataName
            #expect(try after.contents(after.record(at: path)) == bytes)  // no identity churn
        }
        let partial = try HFSPlusWriter(system)
        try partial.put(fixtures()[1], at: A6FirstBoot.components[1].path, mode: 0o755)
        try partial.close()
        #expect(throws: FirmwareError.self) { try A6FirstBoot.preparedPaths(in: HFSPlusVolume(system)) }
    }
}
