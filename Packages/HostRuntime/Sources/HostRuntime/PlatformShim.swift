import Foundation

#if canImport(CoreGraphics)
    import CoreGraphics
#else
    public struct CGVector: Hashable, Sendable {
        public var dx: CGFloat
        public var dy: CGFloat

        public static let zero = CGVector(dx: 0, dy: 0)

        public init(dx: CGFloat, dy: CGFloat) {
            self.dx = dx
            self.dy = dy
        }

        public init(dx: Double, dy: Double) {
            self.dx = CGFloat(dx)
            self.dy = CGFloat(dy)
        }

        public init(dx: Int, dy: Int) {
            self.dx = CGFloat(dx)
            self.dy = CGFloat(dy)
        }
    }
#endif

public typealias ProcessID = Int32

#if !canImport(OSLog)
    public enum LogPrivacy: Sendable {
        case `public`
        case `private`
        case auto
        case sensitive
    }

    public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
        public let text: String

        public init(stringLiteral value: String) {
            self.text = value
        }

        public init(stringInterpolation: StringInterpolation) {
            self.text = stringInterpolation.output
        }

        public struct StringInterpolation: StringInterpolationProtocol {
            var output = ""
            public init(literalCapacity: Int, interpolationCount: Int) {
                output.reserveCapacity(literalCapacity + interpolationCount * 8)
            }
            public mutating func appendLiteral(_ literal: String) {
                output.append(literal)
            }
            public mutating func appendInterpolation<T>(_ value: T) {
                output.append(String(describing: value))
            }
            public mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy) {
                output.append(String(describing: value))
            }
        }
    }

    public struct Logger: Sendable {
        public let subsystem: String
        public let category: String

        public init(subsystem: String, category: String) {
            self.subsystem = subsystem
            self.category = category
        }

        public func debug(_ message: LogMessage) {}
        public func info(_ message: LogMessage) {}
        public func notice(_ message: LogMessage) {}
        public func warning(_ message: LogMessage) {}
        public func error(_ message: LogMessage) {}
        public func fault(_ message: LogMessage) {}
        public func log(_ message: LogMessage) {}
    }
#endif

#if canImport(os)
    import os
    public typealias PlatformLock<State> = OSAllocatedUnfairLock<State>
#else
    public final class PlatformLock<State>: @unchecked Sendable {
        private let lock = NSLock()
        private var state: State
        public init(initialState: State) { self.state = initialState }
        public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
            lock.lock()
            defer { lock.unlock() }
            return try body(&state)
        }
        public func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R {
            lock.lock()
            defer { lock.unlock() }
            return try body(&state)
        }
    }
    public typealias OSAllocatedUnfairLock<State> = PlatformLock<State>
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(WinSDK)
    import WinSDK
    import ucrt
#endif

public enum PlatformFS {
    public static func canonicalPath(_ path: String) -> String {
        #if os(Windows)
            return path.withCString(encodedAs: UTF16.self) { wide in
                let handle = CreateFileW(
                    wide,
                    0,
                    DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    nil,
                    DWORD(OPEN_EXISTING),
                    DWORD(FILE_FLAG_BACKUP_SEMANTICS),
                    nil
                )
                guard handle != INVALID_HANDLE_VALUE else { return path }
                defer { CloseHandle(handle) }
                var buf = [WCHAR](repeating: 0, count: 4096)
                let n = GetFinalPathNameByHandleW(handle, &buf, DWORD(buf.count), DWORD(FILE_NAME_NORMALIZED))
                guard n > 0, Int(n) < buf.count else { return path }
                var result = String(decoding: buf[0..<Int(n)], as: UTF16.self)
                if result.hasPrefix(#"\\?\"#) { result = String(result.dropFirst(4)) }
                return result.replacingOccurrences(of: #"\"#, with: "/")
            }
        #else
            return realpath(path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            } ?? path
        #endif
    }

    public static func cloneFile(from source: URL, to destination: URL) throws {
        #if os(macOS)
            guard clonefile(source.path, destination.path, 0) == 0 else {
                throw CocoaError(
                    .fileWriteUnknown,
                    userInfo: [
                        NSFilePathErrorKey: source.path,
                        NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    ]
                )
            }
        #elseif os(Linux)
            try copySparsePOSIX(from: source, to: destination)
        #elseif os(Windows)
            try copySparseWindows(from: source, to: destination)
        #else
            try FileManager.default.copyItem(at: source, to: destination)
        #endif
    }

    public static func copyFileClone(from source: URL, to destination: URL) throws {
        #if os(macOS)
            guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
                throw CocoaError(
                    .fileWriteUnknown,
                    userInfo: [
                        NSFilePathErrorKey: source.path,
                        NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    ]
                )
            }
        #else
            try cloneFile(from: source, to: destination)
        #endif
    }

    #if os(Linux)
        private static func copySparsePOSIX(from source: URL, to destination: URL) throws {
            var st = stat()
            guard lstat(source.path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFDIR {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                    try copySparsePOSIX(
                        from: source.appendingPathComponent(name),
                        to: destination.appendingPathComponent(name)
                    )
                }
                _ = chmod(destination.path, st.st_mode & 0o7777)
                return
            }
            if kind == S_IFLNK {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
                try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
                return
            }
            let inFD = open(source.path, O_RDONLY)
            guard inFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(inFD) }
            let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, st.st_mode & 0o7777)
            guard outFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(outFD) }
            let total = st.st_size
            if total == 0 { return }
            // Try kernel reflink first (FICLONE = 0x40049409 on Linux)
            if ioctl(outFD, 0x4004_9409, inFD) == 0 { return }
            guard ftruncate(outFD, total) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let seekData: Int32 = 3
            let seekHole: Int32 = 4
            var buf = [UInt8](repeating: 0, count: 1 << 20)
            var pos: off_t = 0
            while pos < total {
                var dataStart = lseek(inFD, pos, seekData)
                if dataStart < 0 {
                    if errno == ENXIO { break }
                    dataStart = pos
                }
                var dataEnd = lseek(inFD, dataStart, seekHole)
                if dataEnd < 0 || dataEnd > total { dataEnd = total }
                var cur = dataStart
                while cur < dataEnd {
                    let want = Int(min(off_t(buf.count), dataEnd - cur))
                    let got = buf.withUnsafeMutableBytes { pread(inFD, $0.baseAddress, want, cur) }
                    if got <= 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    var written = 0
                    while written < got {
                        let w = buf.withUnsafeBytes {
                            pwrite(outFD, $0.baseAddress!.advanced(by: written), got - written, cur + off_t(written))
                        }
                        if w <= 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        written += w
                    }
                    cur += off_t(got)
                }
                pos = dataEnd
            }
        }
    #endif

    #if os(Windows)
        private static func copySparseWindows(from source: URL, to destination: URL) throws {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: source.path])
            }
            if isDir.boolValue {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                    try copySparseWindows(
                        from: source.appendingPathComponent(name),
                        to: destination.appendingPathComponent(name)
                    )
                }
                return
            }
            let inH: HANDLE = source.path.withCString(encodedAs: UTF16.self) { w in
                CreateFileW(
                    w, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil, DWORD(OPEN_EXISTING),
                    DWORD(FILE_FLAG_SEQUENTIAL_SCAN), nil)
            }
            guard inH != INVALID_HANDLE_VALUE else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path])
            }
            defer { CloseHandle(inH) }
            var sizeLI = LARGE_INTEGER()
            guard GetFileSizeEx(inH, &sizeLI) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path])
            }
            let total = sizeLI.QuadPart
            let outH: HANDLE = destination.path.withCString(encodedAs: UTF16.self) { w in
                CreateFileW(w, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_NEW), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
            }
            guard outH != INVALID_HANDLE_VALUE else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
            defer { CloseHandle(outH) }
            if total == 0 { return }
            // Mark destination sparse (FSCTL_SET_SPARSE = 0x000900C4)
            var bytesReturned: DWORD = 0
            _ = DeviceIoControl(outH, 0x0009_00C4, nil, 0, nil, 0, &bytesReturned, nil)
            // Copy non-zero chunks only, leaving holes unallocated
            var buf = [UInt8](repeating: 0, count: 1 << 20)
            var offset: Int64 = 0
            var lastWrittenEnd: Int64 = 0
            while offset < total {
                let want = DWORD(min(Int64(buf.count), total - offset))
                var got: DWORD = 0
                let ok = buf.withUnsafeMutableBytes { ReadFile(inH, $0.baseAddress, want, &got, nil) }
                guard ok else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path]) }
                if got == 0 { break }
                let n = Int(got)
                let allZero = buf.prefix(n).allSatisfy { $0 == 0 }
                if !allZero {
                    if offset != lastWrittenEnd {
                        var pos = LARGE_INTEGER()
                        pos.QuadPart = offset
                        _ = SetFilePointerEx(outH, pos, nil, DWORD(FILE_BEGIN))
                    }
                    var written: DWORD = 0
                    let wok = buf.withUnsafeBytes { WriteFile(outH, $0.baseAddress, got, &written, nil) }
                    guard wok, written == got else {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
                    }
                    lastWrittenEnd = offset + Int64(got)
                }
                offset += Int64(got)
            }
            if lastWrittenEnd < total {
                var endLI = LARGE_INTEGER()
                endLI.QuadPart = total
                _ = SetFilePointerEx(outH, endLI, nil, DWORD(FILE_BEGIN))
                _ = SetEndOfFile(outH)
            }
        }
    #endif

    static func makeWritable(_ url: URL, mode: Int) throws {
        #if os(macOS)
            guard chflags(url.path, 0) == 0, chmod(url.path, mode_t(mode)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #elseif os(Windows)
            url.path.withCString(encodedAs: UTF16.self) { wide in
                let attrs = GetFileAttributesW(wide)
                if attrs != INVALID_FILE_ATTRIBUTES {
                    _ = SetFileAttributesW(wide, attrs & ~DWORD(FILE_ATTRIBUTE_READONLY))
                }
            }
        #else
            guard chmod(url.path, mode_t(mode)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #endif
    }

    static func syncFile(_ url: URL) {
        #if os(macOS)
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return }
            _ = fcntl(fd, F_FULLFSYNC)
            close(fd)
        #elseif os(Windows)
            url.path.withCString(encodedAs: UTF16.self) { wide in
                let h = CreateFileW(
                    wide,
                    DWORD(GENERIC_WRITE),
                    DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                    nil,
                    DWORD(OPEN_EXISTING),
                    DWORD(FILE_ATTRIBUTE_NORMAL),
                    nil
                )
                if h != INVALID_HANDLE_VALUE {
                    _ = FlushFileBuffers(h)
                    CloseHandle(h)
                }
            }
        #else
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return }
            _ = fsync(fd)
            close(fd)
        #endif
    }

    public static func atomicRename(from source: URL, to destination: URL) throws {
        #if os(Windows)
            let ok = source.path.withCString(encodedAs: UTF16.self) { src in
                destination.path.withCString(encodedAs: UTF16.self) { dst in
                    MoveFileExW(src, dst, DWORD(MOVEFILE_REPLACE_EXISTING))
                }
            }
            guard ok else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
        #else
            guard rename(source.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #endif
    }
}

#if !canImport(CryptoKit)
    /// Pure-Swift SHA-256 and SHA-1 for non-Apple platforms so HostRuntime stays dependency-free.
    enum PlatformDigest {
        static func sha256(_ data: Data) -> [UInt8] {
            let k: [UInt32] = [
                0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
                0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
                0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
                0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
                0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
                0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
                0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
                0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2
            ]
            var h: [UInt32] = [
                0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19
            ]
            var bytes = Array(data)
            let bitLen = UInt64(bytes.count) &* 8
            bytes.append(0x80)
            while bytes.count % 64 != 56 { bytes.append(0) }
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: bitLen >> shift))
            }
            @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
            var w = [UInt32](repeating: 0, count: 64)
            for chunk in stride(from: 0, to: bytes.count, by: 64) {
                for i in 0..<16 {
                    let b = chunk + i * 4
                    w[i] =
                        (UInt32(bytes[b]) << 24) | (UInt32(bytes[b + 1]) << 16) | (UInt32(bytes[b + 2]) << 8)
                        | UInt32(bytes[b + 3])
                }
                for i in 16..<64 {
                    let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                    let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                    w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
                }
                var a = h[0]
                var b = h[1]
                var c = h[2]
                var d = h[3]
                var e = h[4]
                var f = h[5]
                var g = h[6]
                var hh = h[7]
                for i in 0..<64 {
                    let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                    let ch = (e & f) ^ ((~e) & g)
                    let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                    let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                    let maj = (a & b) ^ (a & c) ^ (b & c)
                    let t2 = s0 &+ maj
                    hh = g
                    g = f
                    f = e
                    e = d &+ t1
                    d = c
                    c = b
                    b = a
                    a = t1 &+ t2
                }
                h[0] &+= a
                h[1] &+= b
                h[2] &+= c
                h[3] &+= d
                h[4] &+= e
                h[5] &+= f
                h[6] &+= g
                h[7] &+= hh
            }
            return h.flatMap {
                [UInt8(($0 >> 24) & 0xff), UInt8(($0 >> 16) & 0xff), UInt8(($0 >> 8) & 0xff), UInt8($0 & 0xff)]
            }
        }

        static func sha1(_ data: Data) -> [UInt8] {
            var h: [UInt32] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476, 0xc3d2_e1f0]
            var bytes = Array(data)
            let bitLen = UInt64(bytes.count) &* 8
            bytes.append(0x80)
            while bytes.count % 64 != 56 { bytes.append(0) }
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: bitLen >> shift))
            }
            @inline(__always) func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
            var w = [UInt32](repeating: 0, count: 80)
            for chunk in stride(from: 0, to: bytes.count, by: 64) {
                for i in 0..<16 {
                    let b = chunk + i * 4
                    w[i] =
                        (UInt32(bytes[b]) << 24) | (UInt32(bytes[b + 1]) << 16) | (UInt32(bytes[b + 2]) << 8)
                        | UInt32(bytes[b + 3])
                }
                for i in 16..<80 { w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1) }
                var a = h[0]
                var b = h[1]
                var c = h[2]
                var d = h[3]
                var e = h[4]
                for i in 0..<80 {
                    let (f, k): (UInt32, UInt32) =
                        switch i {
                        case 0..<20: ((b & c) | ((~b) & d), 0x5a82_7999)
                        case 20..<40: (b ^ c ^ d, 0x6ed9_eba1)
                        case 40..<60: ((b & c) | (b & d) | (c & d), 0x8f1b_bcdc)
                        default: (b ^ c ^ d, 0xca62_c1d6)
                        }
                    let t = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
                    e = d
                    d = c
                    c = rotl(b, 30)
                    b = a
                    a = t
                }
                h[0] &+= a
                h[1] &+= b
                h[2] &+= c
                h[3] &+= d
                h[4] &+= e
            }
            return h.flatMap {
                [UInt8(($0 >> 24) & 0xff), UInt8(($0 >> 16) & 0xff), UInt8(($0 >> 8) & 0xff), UInt8($0 & 0xff)]
            }
        }
    }
#endif

#if !os(macOS)
    /// Pure-Swift RFC 1951 raw DEFLATE decompressor (used by GuestPack on non-Apple platforms).
    enum PlatformInflate {
        private struct BitReader {
            let data: [UInt8]
            var pos = 0
            var bitBuf: UInt32 = 0
            var bitCount = 0

            mutating func readBits(_ n: Int) throws -> Int {
                while bitCount < n {
                    guard pos < data.count else { throw CocoaError(.fileReadCorruptFile) }
                    bitBuf |= UInt32(data[pos]) << bitCount
                    pos += 1
                    bitCount += 8
                }
                let val = Int(bitBuf & ((1 << n) - 1))
                bitBuf >>= n
                bitCount -= n
                return val
            }

            mutating func alignByte() {
                bitBuf = 0
                bitCount = 0
            }

            mutating func readBytes(_ n: Int) throws -> ArraySlice<UInt8> {
                alignByte()
                guard pos + n <= data.count else { throw CocoaError(.fileReadCorruptFile) }
                defer { pos += n }
                return data[pos..<(pos + n)]
            }
        }

        private struct Huffman {
            var counts = [Int](repeating: 0, count: 16)
            var symbols: [Int] = []

            init(lengths: [Int]) throws {
                for len in lengths where len > 0 { counts[len] += 1 }
                var offs = [Int](repeating: 0, count: 16)
                var total = 0
                for bits in 1..<16 {
                    offs[bits] = total
                    total += counts[bits]
                }
                symbols = [Int](repeating: 0, count: total)
                for (sym, len) in lengths.enumerated() where len > 0 {
                    symbols[offs[len]] = sym
                    offs[len] += 1
                }
            }

            func decode(_ r: inout BitReader) throws -> Int {
                var code = 0
                var first = 0
                var index = 0
                for len in 1..<16 {
                    code |= try r.readBits(1)
                    let count = counts[len]
                    if code - count < first { return symbols[index + (code - first)] }
                    index += count
                    first = (first + count) << 1
                    code <<= 1
                }
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        static func rawDeflate(_ input: Data) throws -> Data {
            var r = BitReader(data: Array(input))
            var out: [UInt8] = []
            let lenBase = [
                3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195,
                227, 258
            ]
            let lenExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
            let distBase = [
                1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                4097, 6145, 8193, 12289, 16385, 24577
            ]
            let distExtra = [
                0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
            ]
            let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

            var finalBlock = false
            while !finalBlock {
                finalBlock = (try r.readBits(1)) != 0
                let btype = try r.readBits(2)
                if btype == 0 {
                    let hdr = try Array(r.readBytes(4))
                    let len = Int(hdr[0]) | (Int(hdr[1]) << 8)
                    let nlen = Int(hdr[2]) | (Int(hdr[3]) << 8)
                    guard (len ^ 0xffff) == nlen else { throw CocoaError(.fileReadCorruptFile) }
                    out.append(contentsOf: try r.readBytes(len))
                } else if btype == 1 || btype == 2 {
                    let litTree: Huffman
                    let distTree: Huffman
                    if btype == 1 {
                        var ll = [Int](repeating: 8, count: 288)
                        for i in 144..<256 { ll[i] = 9 }
                        for i in 256..<280 { ll[i] = 7 }
                        litTree = try Huffman(lengths: ll)
                        distTree = try Huffman(lengths: [Int](repeating: 5, count: 32))
                    } else {
                        let hlit = try r.readBits(5) + 257
                        let hdist = try r.readBits(5) + 1
                        let hclen = try r.readBits(4) + 4
                        var cl = [Int](repeating: 0, count: 19)
                        for i in 0..<hclen { cl[order[i]] = try r.readBits(3) }
                        let clTree = try Huffman(lengths: cl)
                        var lengths: [Int] = []
                        while lengths.count < hlit + hdist {
                            let sym = try clTree.decode(&r)
                            if sym < 16 {
                                lengths.append(sym)
                            } else if sym == 16 {
                                guard let prev = lengths.last else { throw CocoaError(.fileReadCorruptFile) }
                                let rep = try r.readBits(2) + 3
                                lengths.append(contentsOf: repeatElement(prev, count: rep))
                            } else if sym == 17 {
                                let rep = try r.readBits(3) + 3
                                lengths.append(contentsOf: repeatElement(0, count: rep))
                            } else {
                                let rep = try r.readBits(7) + 11
                                lengths.append(contentsOf: repeatElement(0, count: rep))
                            }
                        }
                        litTree = try Huffman(lengths: Array(lengths[0..<hlit]))
                        distTree = try Huffman(lengths: Array(lengths[hlit..<(hlit + hdist)]))
                    }
                    while true {
                        let sym = try litTree.decode(&r)
                        if sym < 256 {
                            out.append(UInt8(sym))
                        } else if sym == 256 {
                            break
                        } else {
                            let li = sym - 257
                            guard li < lenBase.count else { throw CocoaError(.fileReadCorruptFile) }
                            let length = lenBase[li] + (try r.readBits(lenExtra[li]))
                            let di = try distTree.decode(&r)
                            guard di < distBase.count else { throw CocoaError(.fileReadCorruptFile) }
                            let dist = distBase[di] + (try r.readBits(distExtra[di]))
                            guard dist <= out.count else { throw CocoaError(.fileReadCorruptFile) }
                            for _ in 0..<length { out.append(out[out.count - dist]) }
                        }
                    }
                } else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            return Data(out)
        }
    }
#endif
