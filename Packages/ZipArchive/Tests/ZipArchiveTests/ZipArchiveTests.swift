import Foundation
import Testing

@testable import ZipArchive

@Suite("ZipArchive")
struct ZipArchiveTests {
    @Test func roundTripStoreAndDeflate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zip-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("sample.zip")
        let payloadA = Data("Hello, cross-platform ZIP world!".utf8)
        let payloadB = Data(repeating: 0x41, count: 64 * 1024) + Data("tail-marker".utf8)

        do {
            let writer = try Archive(url: zipURL, accessMode: .create)
            try writer.addEntry(
                with: "hello.txt", type: .file, uncompressedSize: Int64(payloadA.count), compressionMethod: .none
            ) { pos, size in
                payloadA.subdata(in: Int(pos)..<Int(pos) + size)
            }
            try writer.addEntry(with: "dir/", type: .directory, uncompressedSize: 0, compressionMethod: .none) { _, _ in
                Data()
            }
            try writer.addEntry(
                with: "dir/big.bin", type: .file, uncompressedSize: Int64(payloadB.count), compressionMethod: .deflate
            ) { pos, size in
                payloadB.subdata(in: Int(pos)..<Int(pos) + size)
            }
        }

        let reader = try Archive(url: zipURL, accessMode: .read)
        let paths = reader.map(\.path).sorted()
        #expect(paths == ["dir/", "dir/big.bin", "hello.txt"])

        let entryA = try #require(reader["hello.txt"])
        #expect(entryA.type == .file)
        #expect(entryA.uncompressedSize == UInt64(payloadA.count))
        var outA = Data()
        _ = try reader.extract(entryA) { outA.append($0) }
        #expect(outA == payloadA)

        let entryB = try #require(reader["dir/big.bin"])
        #expect(entryB.type == .file)
        #expect(entryB.uncompressedSize == UInt64(payloadB.count))
        var outB = Data()
        _ = try reader.extract(entryB) { outB.append($0) }
        #expect(outB == payloadB)

        let entryDir = try #require(reader["dir/"])
        #expect(entryDir.type == .directory)
    }

    @Test func crc32MatchesKnownVector() {
        let data = Data("123456789".utf8)
        #expect(data.crc32(checksum: 0) == 0xCBF4_3926)
    }

    @Test func rawDeflateProducesSmallerOutput() throws {
        let input = Data(repeating: 0x5A, count: 16384)
        let compressed = try input.rawDeflated()
        #expect(compressed.count < 256)
    }

    @Test func rejectsInvalidArchive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zip-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let badURL = dir.appendingPathComponent("bad.zip")
        try Data("not a zip file".utf8).write(to: badURL)
        #expect(throws: Error.self) {
            _ = try Archive(url: badURL, accessMode: .read)
        }
    }
}
