// Zip members read in process (ZIPFoundation): an .ipa's paths, modes and small files, an IPSW's Restore.plist.
// Members are named exactly, never as patterns, so `[`, `]`, `*` and `?` in a bundle name are just characters.

import Foundation
import ZipArchive

public nonisolated enum ZipMembers {
    /// Every path in the archive; empty when it is not a readable zip.
    public static func paths(_ zip: URL) -> [String] {
        guard let archive = try? Archive(url: zip, accessMode: .read, pathEncoding: nil) else { return [] }
        return archive.map(\.path)
    }

    /// The member's bytes, or nil when it is missing, empty, over `limit` bytes or unreadable.
    public static func data(_ zip: URL, _ path: String, limit: Int = 1 << 22) -> Data? {
        guard let archive = try? Archive(url: zip, accessMode: .read, pathEncoding: nil), let entry = archive[path],
            entry.type == .file, entry.uncompressedSize > 0, entry.uncompressedSize <= UInt64(limit)
        else { return nil }
        // The declared size is the archive's word: the stream itself is held to `limit` too, or a member declared
        // small could inflate until memory ran out.
        struct OverLimit: Error {}
        var data = Data()
        do {
            _ = try archive.extract(entry, skipCRC32: false) { chunk in
                guard data.count + chunk.count <= limit else { throw OverLimit() }
                data.append(chunk)
            }
        } catch { return nil }
        return data
    }

    /// `range` of the member's bytes (fewer where it ends sooner), or nil when it is missing or unreadable. Nothing
    /// past the range is inflated, so the head of a large binary costs its head.
    public static func data(_ zip: URL, _ path: String, range: Range<Int>) -> Data? {
        guard let archive = try? Archive(url: zip, accessMode: .read, pathEncoding: nil), let entry = archive[path],
            entry.type == .file
        else { return nil }
        struct Enough: Error {}
        var data = Data()
        var offset = 0
        do {
            _ = try archive.extract(entry, skipCRC32: true) { chunk in
                let wanted = range.clamped(to: offset..<(offset + chunk.count))
                data.append(chunk.dropFirst(wanted.lowerBound - offset).prefix(wanted.count))
                offset += chunk.count
                if offset >= range.upperBound { throw Enough() }
            }
        } catch is Enough {
        } catch { return nil }
        return data
    }

    /// Replaces the member's bytes in `zip` itself: stored after the others, with the archive's directory moved behind
    /// it and pointing there. Every other member stays as it is.
    public static func replace(_ path: String, with data: Data, in zip: URL) throws {
        let file = try FileHandle(forUpdating: zip)
        defer { try? file.close() }
        func number(_ d: Data, _ at: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(d[d.startIndex + at + $1]) << (8 * $1) }
        }
        func bytes(_ value: Int, _ count: Int) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        func set(_ d: inout Data, _ at: Int, _ value: Int, _ count: Int) {
            d.replaceSubrange(at..<at + count, with: bytes(value, count))
        }
        let size = Int(try file.seekToEnd())
        try file.seek(toOffset: UInt64(max(0, size - 65_557)))
        let tail = try file.readToEnd() ?? Data()
        // The end record: 22 bytes and a comment. A zip64's says ffffffff here, and is left alone.
        guard let end = tail.range(of: Data([0x50, 0x4b, 5, 6]), options: .backwards)?.lowerBound,
            tail.count - end >= 22
        else { throw CocoaError(.fileReadCorruptFile) }
        var record = Data(tail[end...])
        let (length, start) = (number(record, 12, 4), number(record, 16, 4))
        guard start + length <= size - record.count else { throw CocoaError(.fileReadCorruptFile) }
        try file.seek(toOffset: UInt64(start))
        guard var directory = try file.read(upToCount: length), directory.count == length else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let name = Data(path.utf8)
        var at = 0
        while at + 46 <= length, number(directory, at, 4) == 0x0201_4b50 {
            let nameEnd = at + 46 + number(directory, at + 28, 2)
            if nameEnd <= length, directory[at + 46..<nameEnd] == name { break }
            at = nameEnd + number(directory, at + 30, 2) + number(directory, at + 32, 2)
        }
        guard at + 46 <= length, number(directory, at, 4) == 0x0201_4b50 else { throw CocoaError(.fileNoSuchFile) }
        set(&directory, at + 8, number(directory, at + 8, 2) & 0x800, 2)  // the name's encoding; no data descriptor
        set(&directory, at + 10, 0, 2)
        set(&directory, at + 16, Int(data.crc32()), 4)
        set(&directory, at + 20, data.count, 4)
        set(&directory, at + 24, data.count, 4)
        set(&directory, at + 42, start, 4)
        let header = bytes(0x0403_4b50, 4) + directory[at + 6..<at + 30] + bytes(0, 2)
        let moved = start + header.count + name.count + data.count
        guard moved + length < 0xffff_ffff else { throw CocoaError(.fileWriteUnknown) }
        set(&record, 16, moved, 4)
        try file.seek(toOffset: UInt64(start))
        try file.write(contentsOf: header + name + data + directory + record)
        try file.truncate(atOffset: file.offset())
    }

    /// The member's POSIX permission bits, or nil when it is missing.
    public static func permissions(_ zip: URL, _ path: String) -> UInt16? {
        guard let archive = try? Archive(url: zip, accessMode: .read, pathEncoding: nil), let entry = archive[path]
        else { return nil }
        return (entry.fileAttributes[.posixPermissions] as? NSNumber).map { UInt16(truncating: $0) }
    }
}
