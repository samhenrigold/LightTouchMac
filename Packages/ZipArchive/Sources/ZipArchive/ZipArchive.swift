import Foundation

#if canImport(zlib)
    import zlib
#else
    import CZipZlib
#endif

/// Unified cross-platform ZIP / ZIP64 archive reader and writer backed by zlib
/// across macOS, Linux, and Windows.
public typealias Entry = Archive.Entry

public final class Archive: Sequence, @unchecked Sendable {
    public enum AccessMode: Sendable { case read, create }
    public enum CompressionMethod: UInt16, Sendable {
        case none = 0
        case deflate = 8
    }
    public enum ArchiveError: Error {
        case unreadableArchive
        case invalidEntry
        case unsupportedCompression
        case crcMismatch
        case ioError
    }

    public struct Entry: Sendable {
        public enum EntryType: Equatable, Sendable { case file, directory, symlink }
        public let path: String
        public let type: EntryType
        public let uncompressedSize: UInt64
        public let compressedSize: UInt64
        public let crc32: UInt32
        public let compressionMethod: UInt16
        public let localHeaderOffset: UInt64
        public let posixPermissions: UInt16

        public var fileAttributes: [FileAttributeKey: Any] {
            [.posixPermissions: NSNumber(value: posixPermissions)]
        }
    }

    private enum Backing {
        case file(FileHandle, UInt64)
        case memory(Data)
        case writer(URL, Data)
    }

    private var backing: Backing
    private var entries: [Entry]
    private var byPath: [String: Entry]

    public init(url: URL, accessMode: AccessMode, pathEncoding: String.Encoding? = nil) throws {
        if accessMode == .create {
            self.backing = .writer(url, Data())
            self.entries = []
            self.byPath = [:]
            try flushWriter()
            return
        }
        let fh = try FileHandle(forReadingFrom: url)
        let size = try fh.seekToEnd()
        self.backing = .file(fh, size)
        let parsed = try Self.parseCentralDirectory(backing: self.backing, totalSize: size)
        self.entries = parsed
        self.byPath = Dictionary(parsed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public init(data: Data, accessMode: AccessMode) throws {
        self.backing = .memory(data)
        let parsed = try Self.parseCentralDirectory(backing: self.backing, totalSize: UInt64(data.count))
        self.entries = parsed
        self.byPath = Dictionary(parsed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    deinit {
        if case .file(let fh, _) = backing { try? fh.close() }
    }

    public func addEntry(
        with path: String,
        type: Entry.EntryType = .file,
        uncompressedSize: Int64,
        compressionMethod: CompressionMethod = .none,
        permissions: UInt16 = 0o644,
        provider: (Int64, Int) throws -> Data
    ) throws {
        guard case .writer(let url, var payload) = backing else { throw ArchiveError.ioError }
        let body = uncompressedSize > 0 ? try provider(0, Int(uncompressedSize)) : Data()
        let crc: UInt32 = body.withUnsafeBytes {
            UInt32(zipCRC32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(body.count)))
        }
        let storedBody: Data
        let method: UInt16
        switch compressionMethod {
        case .none:
            storedBody = body
            method = 0
        case .deflate:
            storedBody = try body.rawDeflated()
            method = 8
        }
        let nameBytes = Data(path.utf8)
        let offset = UInt64(payload.count)

        // Local file header
        var lfh = Data()
        Self.appendLE32(&lfh, 0x0403_4b50)
        Self.appendLE16(&lfh, 20)  // version needed
        Self.appendLE16(&lfh, 0)  // flags
        Self.appendLE16(&lfh, method)
        Self.appendLE16(&lfh, 0)  // mod time
        Self.appendLE16(&lfh, 0)  // mod date
        Self.appendLE32(&lfh, crc)
        Self.appendLE32(&lfh, UInt32(storedBody.count))
        Self.appendLE32(&lfh, UInt32(body.count))
        Self.appendLE16(&lfh, UInt16(nameBytes.count))
        Self.appendLE16(&lfh, 0)  // extra len
        payload.append(lfh)
        payload.append(nameBytes)
        payload.append(storedBody)

        let entry = Entry(
            path: path,
            type: type,
            uncompressedSize: UInt64(body.count),
            compressedSize: UInt64(storedBody.count),
            crc32: crc,
            compressionMethod: method,
            localHeaderOffset: offset,
            posixPermissions: permissions
        )
        entries.append(entry)
        byPath[path] = entry
        backing = .writer(url, payload)
        try flushWriter()
    }

    public func addEntry(with path: String, fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL)
        try addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), permissions: 0o644) { pos, size in
            data.subdata(in: Int(pos)..<Int(pos) + size)
        }
    }

    private func flushWriter() throws {
        guard case .writer(let url, let payload) = backing else { return }
        var out = payload
        let cdOffset = UInt32(out.count)
        for e in entries {
            let nameBytes = Data(e.path.utf8)
            let fileTypeBits: UInt32 =
                switch e.type {
                case .directory: 0o040000
                case .symlink: 0o120000
                case .file: 0o100000
                }
            let extAttr: UInt32 = (fileTypeBits | UInt32(e.posixPermissions)) << 16
            Self.appendLE32(&out, 0x0201_4b50)
            Self.appendLE16(&out, (3 << 8) | 20)  // UNIX creator + version 2.0
            Self.appendLE16(&out, 20)
            Self.appendLE16(&out, 0)
            Self.appendLE16(&out, e.compressionMethod)
            Self.appendLE16(&out, 0)
            Self.appendLE16(&out, 0)
            Self.appendLE32(&out, e.crc32)
            Self.appendLE32(&out, UInt32(e.compressedSize))
            Self.appendLE32(&out, UInt32(e.uncompressedSize))
            Self.appendLE16(&out, UInt16(nameBytes.count))
            Self.appendLE16(&out, 0)
            Self.appendLE16(&out, 0)
            Self.appendLE16(&out, 0)
            Self.appendLE16(&out, 0)
            Self.appendLE32(&out, extAttr)
            Self.appendLE32(&out, UInt32(e.localHeaderOffset))
            out.append(nameBytes)
        }
        let cdSize = UInt32(out.count) - cdOffset
        Self.appendLE32(&out, 0x0605_4b50)
        Self.appendLE16(&out, 0)
        Self.appendLE16(&out, 0)
        Self.appendLE16(&out, UInt16(entries.count))
        Self.appendLE16(&out, UInt16(entries.count))
        Self.appendLE32(&out, cdSize)
        Self.appendLE32(&out, cdOffset)
        Self.appendLE16(&out, 0)
        try out.write(to: url, options: .atomic)
    }

    private static func appendLE16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(truncatingIfNeeded: v))
        d.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    private static func appendLE32(_ d: inout Data, _ v: UInt32) {
        for shift in stride(from: 0, through: 24, by: 8) {
            d.append(UInt8(truncatingIfNeeded: v >> shift))
        }
    }

    public subscript(path: String) -> Entry? { byPath[path] }

    public func makeIterator() -> IndexingIterator<[Entry]> { entries.makeIterator() }

    @discardableResult
    public func extract(
        _ entry: Entry,
        bufferSize: Int = 1 << 15,
        skipCRC32: Bool = false,
        consumer: (Data) throws -> Void
    ) throws -> UInt32 {
        let localHeader = try Self.readSlice(backing: backing, offset: entry.localHeaderOffset, count: 30)
        guard localHeader.count == 30, Self.u32(localHeader, 0) == 0x0403_4b50 else {
            throw ArchiveError.invalidEntry
        }
        let nameLen = UInt64(Self.u16(localHeader, 26))
        let extraLen = UInt64(Self.u16(localHeader, 28))
        let dataOffset = entry.localHeaderOffset + 30 + nameLen + extraLen

        var crc: uLong = 0
        if entry.compressionMethod == 0 {
            var remaining = entry.compressedSize
            var pos = dataOffset
            while remaining > 0 {
                let n = Int(Swift.min(UInt64(bufferSize), remaining))
                let chunk = try Self.readSlice(backing: backing, offset: pos, count: n)
                guard chunk.count == n else { throw ArchiveError.ioError }
                if !skipCRC32 {
                    crc = chunk.withUnsafeBytes {
                        zipCRC32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt(chunk.count))
                    }
                }
                try consumer(chunk)
                pos += UInt64(n)
                remaining -= UInt64(n)
            }
        } else if entry.compressionMethod == 8 {
            var stream = z_stream()
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw ArchiveError.ioError
            }
            defer { inflateEnd(&stream) }
            var remaining = entry.compressedSize
            var pos = dataOffset
            var outBuf = [UInt8](repeating: 0, count: Swift.max(bufferSize, 4096))
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                if stream.avail_in == 0 {
                    if remaining == 0 { break }
                    let n = Int(Swift.min(UInt64(bufferSize), remaining))
                    let inChunk = try Self.readSlice(backing: backing, offset: pos, count: n)
                    guard inChunk.count == n else { throw ArchiveError.ioError }
                    pos += UInt64(n)
                    remaining -= UInt64(n)
                    try inChunk.withUnsafeBytes { inPtr in
                        stream.next_in = UnsafeMutablePointer(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
                        stream.avail_in = uInt(inChunk.count)
                        while stream.avail_in > 0 && status != Z_STREAM_END {
                            let produced: Int = outBuf.withUnsafeMutableBytes { outPtr in
                                stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
                                stream.avail_out = uInt(outPtr.count)
                                status = inflate(&stream, Z_NO_FLUSH)
                                return outPtr.count - Int(stream.avail_out)
                            }
                            guard status == Z_OK || status == Z_STREAM_END else {
                                throw ArchiveError.invalidEntry
                            }
                            if produced > 0 {
                                let data = Data(outBuf[..<produced])
                                if !skipCRC32 {
                                    crc = data.withUnsafeBytes {
                                        zipCRC32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count))
                                    }
                                }
                                try consumer(data)
                            }
                        }
                    }
                }
            }
            guard status == Z_STREAM_END || entry.uncompressedSize == 0 else {
                throw ArchiveError.invalidEntry
            }
        } else {
            throw ArchiveError.unsupportedCompression
        }

        let finalCRC = UInt32(truncatingIfNeeded: crc)
        if !skipCRC32 && finalCRC != entry.crc32 {
            throw ArchiveError.crcMismatch
        }
        return finalCRC
    }

    private static func readSlice(backing: Backing, offset: UInt64, count: Int) throws -> Data {
        if count == 0 { return Data() }
        switch backing {
        case .memory(let data):
            guard offset <= UInt64(data.count), UInt64(count) <= UInt64(data.count) - offset else {
                throw ArchiveError.ioError
            }
            let start = Int(offset)
            return data.subdata(in: start..<(start + count))
        case .file(let fh, let total):
            guard offset <= total, UInt64(count) <= total - offset else { throw ArchiveError.ioError }
            try fh.seek(toOffset: offset)
            return try fh.read(upToCount: count) ?? Data()
        case .writer(_, let data):
            guard offset <= UInt64(data.count), UInt64(count) <= UInt64(data.count) - offset else {
                throw ArchiveError.ioError
            }
            let start = Int(offset)
            return data.subdata(in: start..<(start + count))
        }
    }

    private static func parseCentralDirectory(backing: Backing, totalSize: UInt64) throws -> [Entry] {
        guard totalSize >= 22 else { throw ArchiveError.unreadableArchive }
        let tailLen = Int(Swift.min(totalSize, 65557))
        let tailOffset = totalSize - UInt64(tailLen)
        let tail = try readSlice(backing: backing, offset: tailOffset, count: tailLen)

        var eocdPos: Int?
        var i = tail.count - 22
        while i >= 0 {
            if u32(tail, i) == 0x0605_4b50 {
                eocdPos = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdPos else { throw ArchiveError.unreadableArchive }

        var cdCount = UInt64(u16(tail, eocd + 10))
        var cdSize = UInt64(u32(tail, eocd + 12))
        var cdOffset = UInt64(u32(tail, eocd + 16))

        // Check ZIP64 End of Central Directory Locator (20 bytes before EOCD)
        let eocdAbs = tailOffset + UInt64(eocd)
        if eocdAbs >= 20 {
            let loc = try readSlice(backing: backing, offset: eocdAbs - 20, count: 20)
            if loc.count == 20, u32(loc, 0) == 0x0706_4b50 {
                let z64Offset = u64(loc, 8)
                let z64 = try readSlice(backing: backing, offset: z64Offset, count: 56)
                if z64.count == 56, u32(z64, 0) == 0x0606_4b50 {
                    cdCount = u64(z64, 32)
                    cdSize = u64(z64, 40)
                    cdOffset = u64(z64, 48)
                }
            }
        }

        guard cdSize <= UInt64(Int.max) else { throw ArchiveError.unreadableArchive }
        let cd = try readSlice(backing: backing, offset: cdOffset, count: Int(cdSize))
        var entries: [Entry] = []
        entries.reserveCapacity(Int(Swift.min(cdCount, 65536)))
        var p = 0
        while p + 46 <= cd.count {
            guard u32(cd, p) == 0x0201_4b50 else { break }
            let method = u16(cd, p + 10)
            let crc = u32(cd, p + 16)
            var compSize = UInt64(u32(cd, p + 20))
            var uncompSize = UInt64(u32(cd, p + 24))
            let nameLen = Int(u16(cd, p + 28))
            let extraLen = Int(u16(cd, p + 30))
            let commentLen = Int(u16(cd, p + 32))
            let extAttr = u32(cd, p + 38)
            var localOff = UInt64(u32(cd, p + 42))
            guard p + 46 + nameLen + extraLen + commentLen <= cd.count else { break }
            let name = String(decoding: cd[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
            // Parse ZIP64 extra field (0x0001) if any 32-bit field is saturated
            if uncompSize == 0xffff_ffff || compSize == 0xffff_ffff || localOff == 0xffff_ffff {
                var ep = p + 46 + nameLen
                let eEnd = ep + extraLen
                while ep + 4 <= eEnd {
                    let hid = u16(cd, ep)
                    let hsz = Int(u16(cd, ep + 2))
                    ep += 4
                    guard ep + hsz <= eEnd else { break }
                    if hid == 0x0001 {
                        var z = ep
                        if uncompSize == 0xffff_ffff, z + 8 <= ep + hsz {
                            uncompSize = u64(cd, z)
                            z += 8
                        }
                        if compSize == 0xffff_ffff, z + 8 <= ep + hsz {
                            compSize = u64(cd, z)
                            z += 8
                        }
                        if localOff == 0xffff_ffff, z + 8 <= ep + hsz {
                            localOff = u64(cd, z)
                            z += 8
                        }
                        break
                    }
                    ep += hsz
                }
            }
            let mode = UInt16((extAttr >> 16) & 0xffff)
            let type: Entry.EntryType
            if (mode & 0o170000) == 0o120000 {
                type = .symlink
            } else if name.hasSuffix("/") || (mode & 0o170000) == 0o040000 {
                type = .directory
            } else {
                type = .file
            }
            entries.append(
                Entry(
                    path: name,
                    type: type,
                    uncompressedSize: uncompSize,
                    compressedSize: compSize,
                    crc32: crc,
                    compressionMethod: method,
                    localHeaderOffset: localOff,
                    posixPermissions: mode == 0 ? 0o644 : (mode & 0o7777)
                )
            )
            p += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }
}

@inline(__always)
private func zipCRC32(_ crc: uLong, _ ptr: UnsafePointer<Bytef>?, _ len: uInt) -> uLong {
    #if canImport(zlib)
        return zlib.crc32(crc, ptr, len)
    #else
        return CZipZlib.crc32(crc, ptr, len)
    #endif
}

extension Data {
    /// CRC-32 checksum (IEEE 802.3).
    public func crc32(checksum: UInt32 = 0) -> UInt32 {
        withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return checksum }
            return UInt32(truncatingIfNeeded: zipCRC32(uLong(checksum), base, uInt(count)))
        }
    }

    /// Raw DEFLATE stream (no zlib header/trailer), for ZIP entries and tests.
    public func rawDeflated() throws -> Data {
        var stream = z_stream()
        guard
            deflateInit2_(
                &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
            ) == Z_OK
        else {
            throw Archive.ArchiveError.ioError
        }
        defer { deflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        try withUnsafeBytes { inRaw in
            stream.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(count)
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(outBuf.count)
                    status = deflate(&stream, Z_FINISH)
                    let produced = outBuf.count - Int(stream.avail_out)
                    if produced > 0 { out.append(outBuf.baseAddress!, count: produced) }
                }
                if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
                    throw Archive.ArchiveError.ioError
                }
            }
        }
        return out
    }

    /// Inflates a raw DEFLATE stream (no zlib header/trailer), e.g. Apple CgBI PNG IDAT data.
    public func rawInflated() throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Archive.ArchiveError.ioError
        }
        defer { inflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        try withUnsafeBytes { inRaw in
            stream.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(count)
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(outBuf.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    let produced = outBuf.count - Int(stream.avail_out)
                    if produced > 0 { out.append(outBuf.baseAddress!, count: produced) }
                }
                if status == Z_BUF_ERROR && stream.avail_in == 0 { break }
                if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
                    throw Archive.ArchiveError.ioError
                }
            }
        }
        return out
    }

    /// Standard zlib-wrapped DEFLATE stream (with zlib header and Adler-32 trailer), e.g. standard PNG IDAT data.
    public func zlibDeflated() throws -> Data {
        var stream = z_stream()
        guard
            deflateInit2_(
                &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
            ) == Z_OK
        else {
            throw Archive.ArchiveError.ioError
        }
        defer { deflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        try withUnsafeBytes { inRaw in
            stream.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(count)
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(outBuf.count)
                    status = deflate(&stream, Z_FINISH)
                    let produced = outBuf.count - Int(stream.avail_out)
                    if produced > 0 { out.append(outBuf.baseAddress!, count: produced) }
                }
                if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
                    throw Archive.ArchiveError.ioError
                }
            }
        }
        return out
    }
}
