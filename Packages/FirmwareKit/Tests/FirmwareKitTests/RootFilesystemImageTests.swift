import Foundation
import Testing

@testable import FirmwareKit

struct RootFilesystemImageTests {
    private func image() -> Data {
        var image = Data(count: 1024)
        var trailer = Data("koly".utf8) + be(4, 4) + be(512, 4)
        trailer += Data(count: 512 - trailer.count)
        trailer.replaceSubrange(0xD8..<0xE8, with: be(512, 8) + be(128, 8))
        image += trailer
        return image
    }

    private func be(_ value: UInt64, _ count: Int) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    @Test func plaintextNeedsNoKeyAndPreservesBytes() throws {
        try Oracle.withTemp { dir in
            let source = dir.appendingPathComponent("plain.dmg")
            let output = dir.appendingPathComponent("out.dmg")
            let bytes = image()
            try bytes.write(to: source)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            try RootFilesystemImage.extract(from: input.fileDescriptor, output: output) {
                Issue.record("a clear UDIF must not request a key")
                throw FirmwareError(.keyMissing, "no key")
            }
            #expect(try Data(contentsOf: output) == bytes)
        }
    }

    @Test(arguments: [0, 1, 2]) func rejectsMalformedPlaintext(_ damage: Int) throws {
        try Oracle.withTemp { dir in
            var bytes = image()
            switch damage {
            case 0: bytes[1024] = 0  // no koly signature
            case 1: bytes.replaceSubrange(1024 + 0xD8..<1024 + 0xE0, with: be(UInt64.max, 8))
            default: bytes = Data(bytes.prefix(300))
            }
            let source = dir.appendingPathComponent("bad.dmg")
            let output = dir.appendingPathComponent("out.dmg")
            try bytes.write(to: source)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            #expect(throws: FirmwareError.self) {
                try RootFilesystemImage.extract(from: input.fileDescriptor, output: output) { Data() }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }

    private func bareHFS(signature: String, blockSize: UInt64 = 4096, totalBlocks: UInt64 = 2) -> Data {
        var volume = Data(count: Int(blockSize * totalBlocks))
        volume.replaceSubrange(1024..<1026, with: Data(signature.utf8))
        volume.replaceSubrange(1026..<1028, with: be(signature == "HX" ? 5 : 4, 2))
        volume.replaceSubrange(1024 + 40..<1024 + 44, with: be(blockSize, 4))
        volume.replaceSubrange(1024 + 44..<1024 + 48, with: be(totalBlocks, 4))
        return volume
    }

    @Test(arguments: ["H+", "HX"]) func bareHFSNeedsNoKeyAndPreservesBytes(_ signature: String) throws {
        try Oracle.withTemp { dir in
            let source = dir.appendingPathComponent("bare.dmg")
            let output = dir.appendingPathComponent("out.dmg")
            let bytes = bareHFS(signature: signature)
            try bytes.write(to: source)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            try RootFilesystemImage.extract(from: input.fileDescriptor, output: output) {
                Issue.record("a bare HFS+ rootfs must not request a key")
                throw FirmwareError(.keyMissing, "no key")
            }
            #expect(try Data(contentsOf: output) == bytes)
        }
    }

    @Test(arguments: [0, 1, 2]) func rejectsMalformedBareHFS(_ damage: Int) throws {
        try Oracle.withTemp { dir in
            var bytes = bareHFS(signature: "HX")
            switch damage {
            case 0: bytes.replaceSubrange(1026..<1028, with: be(4, 2))  // HX requires version 5
            case 1: bytes.replaceSubrange(1024 + 40..<1024 + 44, with: be(3000, 4))  // non-power-of-two block size
            default: bytes.replaceSubrange(1024 + 44..<1024 + 48, with: be(100, 4))  // volume exceeds file size
            }
            let source = dir.appendingPathComponent("bad-hfs.dmg")
            let output = dir.appendingPathComponent("out.dmg")
            try bytes.write(to: source)
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            #expect(throws: FirmwareError.self) {
                try RootFilesystemImage.extract(from: input.fileDescriptor, output: output) { Data() }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }
}
