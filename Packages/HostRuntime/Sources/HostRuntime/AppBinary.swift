// What an .ipa's main binary says it runs on, read on the Mac before anything is sent: its 32-bit ARM slices and
// whether each is still FairPlay-encrypted. AppSync makes installd take either kind, so an encrypted copy, or one
// built only for a newer processor, would upload for minutes, install, and then die at launch with nothing said. An
// iPhone OS 1.x package's Mach-Os are held to the same rule (FirmwareKit's Package1x).

import CryptoKit
import Foundation

public enum AppBinary {
    /// One 32-bit ARM slice: its CPU_SUBTYPE_ARM_* (6 is v6, 9 v7, 11 v7s) and whether LC_ENCRYPTION_INFO's cryptid
    /// is set.
    public struct Slice: Equatable, Sendable {
        public var subtype: UInt32
        public var isEncrypted: Bool
        public init(subtype: UInt32, isEncrypted: Bool) {
            self.subtype = subtype
            self.isEncrypted = isEncrypted
        }
    }

    private struct Unreadable: Error {}

    /// Whether every processor here runs `slice`: anything older than ARMv7 (v6 and before), the only code the iPhone
    /// and the first iPod touch run.
    public static func isPreARMv7(_ slice: Slice) -> Bool { slice.subtype < 9 }

    /// The 32-bit ARM slices of the Mach-O that `read` gives byte ranges of (fewer bytes where it ends sooner):
    /// empty when it has none (64-bit only, or built for the Simulator), nil when it is no Mach-O this can read,
    /// whose verdict stays installd's.
    public static func slices(_ read: (Range<Int>) -> Data?) -> [Slice]? {
        try? parse(read)
    }

    /// `slices` of a whole file's `data`.
    public static func slices(_ data: Data) -> [Slice]? {
        slices { range in
            range.lowerBound < data.count
                ? data.subdata(
                    in: (data.startIndex + range.lowerBound)..<(data.startIndex + min(range.upperBound, data.count)))
                : nil
        }
    }

    /// Why a device with the processor of `soc` can't run a binary with these slices, worded for the install's
    /// row about the file `name`; nil when it can, or when nothing is known of the binary.
    public static func problem(_ slices: [Slice]?, soc: Board.SoC, name: String) -> String? {
        guard let slices else { return nil }
        // The slice dyld takes: the newest the processor runs, and anything older than ARMv7 runs on all of them.
        let newestFirst: [UInt32] =
            switch soc {
            case .s5l8900, .s5l8720: [6]
            case .s5l8920, .s5l8930: [9, 6]
            case .s5l8940, .s5l8945: [9, 6]
            case .s5l8950, .s5l8955: [11, 9, 6]
            }
        let taken =
            newestFirst.lazy.compactMap { subtype in slices.first { $0.subtype == subtype } }.first
            ?? slices.first(where: isPreARMv7)
        guard let taken else {
            return slices.isEmpty
                ? "“\(name)” has no 32-bit version, and this device runs only 32-bit apps."
                : "“\(name)” is built for a newer processor than this device’s."
        }
        return taken.isEncrypted
            ? "“\(name)” is still encrypted, so it can’t open in Light Touch. Use a decrypted copy of the app."
            : nil
    }

    /// `file` with each 32-bit ARM slice's primary code directory agreeing with its pages; nil when they all do. Many
    /// decrypted copies keep the encrypted header's hash for page 0 of each framework, and iOS 10's kernel, the only one
    /// here that enforces signing, kills an app that maps such a page. It takes any directory amfid's AppSync names.
    public static func resealed(_ file: Data) -> Data? {
        let file = Data(file)
        var fixed = file
        for base in (try? bases(file)) ?? [] { try? reseal(&fixed, of: file, at: base) }
        return fixed == file ? nil : fixed
    }

    /// Where the file's Mach-Os start.
    private static func bases(_ file: Data) throws -> [Int] {
        guard try word(file, 0, bigEndian: true) == 0xcafe_babe else { return [0] }
        let count = Int(try word(file, 4, bigEndian: true))
        guard (1..<20).contains(count) else { throw Unreadable() }
        return try (0..<count).map { Int(try word(file, 16 + 20 * $0, bigEndian: true)) }
    }

    private static func reseal(_ fixed: inout Data, of file: Data, at base: Int) throws {
        guard try word(file, base) == 0xfeed_face, try word(file, base + 4) == 12 else { return }
        var command = base + 28
        for _ in 0..<(try word(file, base + 16)) {
            let size = Int(try word(file, command + 4))
            guard size >= 8 else { throw Unreadable() }
            if try word(file, command) == 0x1d {  // LC_CODE_SIGNATURE
                let blob = base + Int(try word(file, command + 8))
                guard try word(file, blob, bigEndian: true) == 0xfade_0cc0 else { throw Unreadable() }
                for index in 0..<min(32, Int(try word(file, blob + 8, bigEndian: true)))
                where try word(file, blob + 12 + 8 * index, bigEndian: true) == 0 {
                    let directory = blob + Int(try word(file, blob + 16 + 8 * index, bigEndian: true))
                    try rehash(&fixed, of: file, at: base, directory: directory)
                }
            }
            command += size
        }
    }

    private static func rehash(_ fixed: inout Data, of file: Data, at base: Int, directory: Int) throws {
        guard try word(file, directory, bigEndian: true) == 0xfade_0c02 else { throw Unreadable() }
        let hashes = directory + Int(try word(file, directory + 16, bigEndian: true))
        let count = Int(try word(file, directory + 28, bigEndian: true))
        let limit = Int(try word(file, directory + 32, bigEndian: true))
        let kinds = try word(file, directory + 36, bigEndian: true)
        let (size, kind, shift) = (Int(kinds >> 24), kinds >> 16 & 0xff, kinds & 0xff)
        guard size == (kind == 2 ? 32 : 20), (1...3).contains(kind), (12...16).contains(shift),
            count == (limit + (1 << shift) - 1) >> shift,
            base + limit <= file.count, hashes + count * size <= file.count
        else { throw Unreadable() }
        for page in 0..<count {
            let bytes = file[base + page << shift..<base + min(limit, (page + 1) << shift)]
            let hash = kind == 1 ? Data(Insecure.SHA1.hash(data: bytes)) : Data(SHA256.hash(data: bytes)).prefix(size)
            let slot = hashes + page * size..<hashes + (page + 1) * size
            if file[slot] != hash { fixed.replaceSubrange(slot, with: hash) }
        }
    }

    private static func parse(_ read: (Range<Int>) -> Data?) throws -> [Slice] {
        guard let head = read(0..<4096) else { throw Unreadable() }
        switch try word(head, 0, bigEndian: true) {
        case 0xcafe_babe:  // fat: big-endian entries of cputype, cpusubtype, offset, size, align
            // a Java class shares the magic, with its version where the count is (45 and up)
            let count = Int(try word(head, 4, bigEndian: true))
            guard (1..<20).contains(count), count <= (head.count - 8) / 20 else { throw Unreadable() }
            return try (0..<count).compactMap { index in
                guard try word(head, 8 + 20 * index, bigEndian: true) == 12 else { return nil }
                return try thin(read, at: Int(try word(head, 16 + 20 * index, bigEndian: true)))
            }
        case 0xcefa_edfe: return try thin(read, at: 0).map { [$0] } ?? []
        case 0xcffa_edfe: return []  // 64-bit
        default: throw Unreadable()
        }
    }

    /// The slice at `base`, nil when it is not 32-bit ARM. The header and load commands are taken from 64 KiB, the
    /// window the guest's AppSync reads a signature's load command in.
    private static func thin(_ read: (Range<Int>) -> Data?, at base: Int) throws -> Slice? {
        guard let image = read(base..<base + 65536) else { throw Unreadable() }
        guard try word(image, 0) == 0xfeed_face, try word(image, 4) == 12 else { return nil }
        var offset = 28
        var encrypted = false
        for _ in 0..<(try word(image, 16)) {
            let size = Int(try word(image, offset + 4))
            guard size >= 8 else { throw Unreadable() }
            if try word(image, offset) == 0x21 { encrypted = try word(image, offset + 16) != 0 }  // LC_ENCRYPTION_INFO
            offset += size
        }
        return Slice(subtype: try word(image, 8) & 0x00ff_ffff, isEncrypted: encrypted)
    }

    private static func word(_ data: Data, _ offset: Int, bigEndian: Bool = false) throws -> UInt32 {
        guard offset >= 0, data.count >= 4, offset <= data.count - 4 else { throw Unreadable() }
        let value = data[(data.startIndex + offset)..<(data.startIndex + offset + 4)].reduce(UInt32(0)) {
            $0 << 8 | UInt32($1)
        }
        return bigEndian ? value : value.byteSwapped
    }
}
