import Foundation
import Testing

@testable import FirmwareKit

struct A6NANDTests {
    @Test func matchesQualifiedFactoryAllocation() throws {
        // Frozen from the native-qualified 10A405 factory-allocation header.
        #expect(
            Preparer.sha256(A6NAND.factoryHeader())
                == "e78a752b1f3402c36510ffdffa24f90460eb7b513ad6c7b2162240688b339f15")
    }
    /// iOS 5 on the iPad 2 uses these where the table puts them: where two met, one driver erased the other's blocks,
    /// and the data-protection key in them.
    @Test func iPad2OnIOS5PartitionsShareNoBlocks() {
        let chip = A6NAND.Chip.iPad2
        let table = [UInt8](A6NAND.factoryHeader(major: 0, chip: chip))
        func word(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(table[at + $1]) << (8 * $1) } }
        let ranges = stride(from: 0x400, to: 0x600, by: 16).map { word($0 + 4)..<(word($0 + 4) + word($0 + 8)) }
            .filter { !$0.isEmpty && $0 != 0..<1 }
            .sorted { $0.lowerBound < $1.lowerBound }
        #expect(ranges.count == 4)
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
        #expect(ranges.last?.upperBound == chip.blocksPerCE)
    }
    @Test func iOS4And5UsePartitionTableMajor0AndIOS6UsesMajor1() {
        #expect(N42Board.nandPartitionMajor(version: "4.3") == 0)
        #expect(N42Board.nandPartitionMajor(version: "4.3.5") == 0)
        #expect(N42Board.nandPartitionMajor(version: "5.0") == 0)
        #expect(N42Board.nandPartitionMajor(version: "5.1.1") == 0)
        #expect(N42Board.nandPartitionMajor(version: "6.0") == 1)
        #expect(N42Board.nandPartitionMajor(version: "9.3.5") == 1)
    }

    @Test func createsErasedSparseBanksAndRefusesOverwrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { TemporaryTrees.remove(root) }
        try A6NAND.create(at: root)
        let h = try FileHandle(forReadingFrom: root.appendingPathComponent("bus1-ce0.pages"))
        defer { try? h.close() }
        let record = try #require(try h.read(upToCount: A6NAND.Chip.ppn.pageBytes + A6NAND.Chip.ppn.spareBytes))
        #expect(Data(record.prefix(1536).map { $0 ^ 255 }) == A6NAND.factoryHeader())
        try h.seek(toOffset: 1024 * 1024)
        #expect(try h.read(upToCount: 4096) == Data(repeating: 0, count: 4096))
        #expect(throws: FirmwareError.self) { try A6NAND.create(at: root) }
    }
}
