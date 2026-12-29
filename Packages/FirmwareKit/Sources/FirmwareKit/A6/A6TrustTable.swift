import Foundation

/// The static trust table of an iOS 9 or 10 32-bit kernel's AMFI: the code directory hashes it runs without asking
/// amfid. 256 (count, index) pairs of 16 bits, one a first byte, and after them the catalog, the other 19 bytes of
/// each hash, sorted within its bucket. The lookup reaches both by a literal it adds to its PC.
///
/// Found by its shape and by its lookup, not by address, in every kernel alike; anything not there exactly once
/// refuses the kernel.
struct A6TrustTable {
    /// The AMFI kext in the kernelcache; the rest is relative to it.
    let kext: Range<Int>
    /// The pairs, and the end of the catalog that follows them.
    let directory: Int, end: Int
    /// The lookup's two literals and the PCs they are added to.
    let directoryLiteral: (at: Int, pc: Int), catalogLiteral: (at: Int, pc: Int)
    /// Unused zeros, room for the directory: after the kext's load commands in most kernels, else past its last data
    /// (10.0's betas).
    let padding: Range<Int>
    let hashes: Set<Data>

    private static let pairs = 1024, suffix = 19

    private static func invalid(_ detail: String) -> FirmwareError {
        FirmwareError(.unsupported, "AMFI trust table: " + detail)
    }

    init(kernel: Data) throws {
        let b = [UInt8](kernel)
        func half(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func word(_ i: Int) -> Int { half(i) | half(i + 2) << 16 }
        /// The number of hashes in the table whose directory is at `at`; nil: no table.
        func count(_ at: Int) -> Int? {
            guard (1000...30000).contains(half(at + 1022)) else { return nil }
            var index = 0
            for i in 0..<256 {
                guard half(at + 4 * i + 2) == index else { return nil }
                index += half(at + 4 * i)
            }
            guard at + Self.pairs + index * Self.suffix <= b.count else { return nil }
            var entry = at + Self.pairs
            for i in 0..<256 {
                for k in 0..<half(at + 4 * i) {
                    if k > 0,
                        !b[(entry - Self.suffix)..<entry].lexicographicallyPrecedes(b[entry..<(entry + Self.suffix)])
                    {
                        return nil
                    }
                    entry += Self.suffix
                }
            }
            return index
        }
        let found = stride(from: 0, to: b.count - Self.pairs, by: 4).compactMap { at in count(at).map { (at, $0) } }
        guard found.count == 1, let (at, entries) = found.first else {
            throw Self.invalid("\(found.count) in this kernel, not one")
        }
        func isKext(_ i: Int) -> Bool { word(i) == 0xfeed_face }
        let page = 4096
        guard let start = stride(from: at / page * page, through: 0, by: -page).first(where: isKext) else {
            throw Self.invalid("in no kext")
        }
        let next = stride(from: (at / page + 1) * page, to: b.count - 4, by: page).first(where: isKext) ?? b.count
        let directory = at - start
        let end = directory + Self.pairs + entries * Self.suffix
        guard start + end <= next else { throw Self.invalid("runs past its kext") }

        /// `add rN, pc` with `target` minus that PC in the literal pool after it.
        func literal(_ target: Int) throws -> (at: Int, pc: Int) {
            var hits: [(Int, Int)] = []
            for i in stride(from: 0, to: directory - 4, by: 2) where half(start + i) & 0xff78 == 0x4478 {
                for p in stride(from: i & ~3, to: min(i + 1024, directory - 4), by: 4)
                where (word(start + p) + i + 4) & 0xffff_ffff == target { hits.append((p, i + 4)) }
            }
            guard hits.count == 1 else { throw Self.invalid("\(hits.count) references, not one") }
            return hits[0]
        }
        directoryLiteral = try literal(directory)
        catalogLiteral = try literal(directory + Self.pairs)

        // The last command's data can end in zeros of its own: 32 bytes past the last that isn't one.
        let commands = 28 + word(start + 20)
        var limit = commands + 0x80
        while limit < directory, b[start + limit] == 0 { limit += 1 }
        let used = (commands..<(commands + 0x80)).last { b[start + $0] != 0 } ?? commands
        let free = (used + 32) & ~3
        var padding = free..<max(free, limit)
        if padding.count < Self.pairs { padding = Self.dataSlack(b, kext: start..<next) ?? padding }
        self.padding = padding

        var hashes = Set<Data>()
        var entry = at + Self.pairs
        for first in 0..<256 {
            for _ in 0..<half(at + 4 * first) {
                hashes.insert(Data([UInt8(first)] + b[entry..<(entry + Self.suffix)]))
                entry += Self.suffix
            }
        }
        guard hashes.count == entries else { throw Self.invalid("a hash twice") }
        self.hashes = hashes
        self.directory = directory
        self.end = end
        kext = start..<next
    }

    /// The zeros between a kext's last __DATA section and the segment's end, relative to the kext.
    private static func dataSlack(_ b: [UInt8], kext: Range<Int>) -> Range<Int>? {
        func word(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[kext.lowerBound + i + $1]) << (8 * $1) } }
        let end = 28 + word(20)
        guard end <= 4096 - 68 else { return nil }
        var (command, base) = (28, -1)
        while command + 56 <= end, word(command + 4) >= 8 {
            defer { command += word(command + 4) }
            guard word(command) == 1 else { continue }
            if base < 0 { base = word(command + 24) }  // __TEXT, the kext's own start
            let name = b[(kext.lowerBound + command + 8)..<(kext.lowerBound + command + 15)]
            let (address, offset, size) = (word(command + 24), word(command + 32), word(command + 36))
            guard name.elementsEqual("__DATA\0".utf8), address - base == offset,
                kext.lowerBound + offset + size <= kext.upperBound
            else { continue }
            let used =
                (0..<min(word(command + 48), 32)).map {
                    word(command + 56 + 68 * $0 + 32) + word(command + 56 + 68 * $0 + 36) - address
                }.max() ?? size
            let slack = ((used + 15) & ~15)..<max(size, (used + 15) & ~15)
            guard slack.allSatisfy({ b[kext.lowerBound + offset + $0] == 0 }) else { return nil }
            return (offset + slack.lowerBound)..<(offset + slack.upperBound)
        }
        return nil
    }

    /// `kernel` whose lookup finds every hash: the jailbreak on iOS 10, where launchd runs only platform binaries (a job
    /// of any other panics) and AMFI takes no boot-arg's word for a file it has no hash of. The table has no room for
    /// the bootstrap's 150 files, nor could it know what Cydia installs. The lookup's last act, `and r0, rN, #1` of what
    /// its comparisons found, becomes `movs r0, #1`.
    func trustingAll(in kernel: Data) throws -> Data {
        let start = kernel.startIndex + kext.lowerBound + directoryLiteral.pc
        func half(_ i: Int) -> Int { Int(kernel[i]) | Int(kernel[i + 1]) << 8 }
        let ends = stride(from: start, to: start + 160, by: 2).filter {
            half($0) & 0xFFF0 == 0xF000 && half($0 + 2) == 0x0001 && half($0 + 4) == 0xE8BD  // and.w; pop.w
        }
        guard ends.count == 1 else { throw Self.invalid("\(ends.count) ends of the lookup, not one") }
        var result = kernel
        result.replaceSubrange(ends[0]..<(ends[0] + 4), with: [0x01, 0x20, 0x00, 0xBF])
        return result
    }

    /// `kernel` with `owned` in the table, in place of `replaced`, the stock files' that `owned`'s were made from. Where
    /// that makes it longer, the directory moves to the padding, and the catalog, whole, starts where the directory
    /// was, which makes room for 53 more. No code changes, only then the lookup's two literals.
    func adding(_ owned: Set<Data>, replacing replaced: Set<Data> = [], to kernel: Data) throws -> Data {
        guard !owned.isEmpty, owned.allSatisfy({ $0.count == 20 }) else { throw Self.invalid("no hashes to add") }
        if owned.isSubset(of: hashes) { return kernel }
        let all = hashes.subtracting(replaced).union(owned)
        let moves = all.count > hashes.count
        guard all.count <= 65535, !moves || padding.count >= Self.pairs && all.count <= (end - directory) / Self.suffix
        else { throw Self.invalid("no room for \(all.count - hashes.count) more") }
        let pairs = moves ? padding.lowerBound : directory
        let entries = moves ? directory : directory + Self.pairs
        var result = kernel
        func put(_ value: Int, at: Int, count: Int) {
            let i = result.startIndex + kext.lowerBound + at
            result.replaceSubrange(
                i..<(i + count), with: (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        let buckets = Dictionary(grouping: all) { Int($0[$0.startIndex]) }
        var index = 0
        var catalog = Data()
        for first in 0..<256 {
            let bucket = (buckets[first] ?? []).sorted { $0.lexicographicallyPrecedes($1) }
            put(bucket.count | index << 16, at: pairs + 4 * first, count: 4)
            for hash in bucket { catalog += hash.dropFirst() }
            index += bucket.count
        }
        let base = result.startIndex + kext.lowerBound + entries
        result.replaceSubrange(base..<(base + catalog.count), with: catalog)
        put(pairs - directoryLiteral.pc, at: directoryLiteral.at, count: 4)
        put(entries - catalogLiteral.pc, at: catalogLiteral.at, count: 4)
        return result
    }
}
