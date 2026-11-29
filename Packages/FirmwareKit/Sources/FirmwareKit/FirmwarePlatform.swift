import Foundation

#if os(Windows)
    import HostRuntime
    import WinSDK
    import ucrt

    public typealias mode_t = UInt16
    typealias off_t = Int64
    typealias ssize_t = Int
    typealias copyfile_flags_t = UInt32

    let COPYFILE_CLONE: UInt32 = 0
    let CLONE_NOFOLLOW: UInt32 = 0
    let UF_IMMUTABLE: UInt32 = 0x2
    let UF_COMPRESSED: UInt32 = 0x20
    let SEEK_DATA: Int32 = 3
    let SEEK_HOLE: Int32 = 4
    let S_IFMT: mode_t = 0o170000
    let S_IFDIR: mode_t = 0o040000
    let S_IFREG: mode_t = 0o100000
    let S_IFLNK: mode_t = 0o120000
    let O_CLOEXEC: Int32 = 0
    let O_NOFOLLOW: Int32 = 0

    func lseek(_ fd: Int32, _ offset: off_t, _ whence: Int32) -> off_t {
        if whence == SEEK_DATA || whence == SEEK_HOLE {
            return -1
        }
        return _lseeki64(fd, offset, whence)
    }

    func syncFileHandle(_ path: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return }
        let h: HANDLE = path.withCString(encodedAs: UTF16.self) { wide in
            CreateFileW(
                wide,
                DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        if h != INVALID_HANDLE_VALUE {
            _ = FlushFileBuffers(h)
            CloseHandle(h)
        }
    }

    func open(_ path: String, _ flags: Int32, _ mode: mode_t = 0o600) -> Int32 {
        var fd: Int32 = -1
        let pmode: Int32 = (mode & 0o200 != 0) ? (_S_IREAD | _S_IWRITE) : _S_IREAD
        let rc = _sopen_s(&fd, path, flags | _O_BINARY, _SH_DENYNO, pmode)
        return rc == 0 ? fd : -1
    }

    func memmem(
        _ haystack: UnsafeRawPointer?,
        _ haystackLen: Int,
        _ needle: UnsafeRawPointer?,
        _ needleLen: Int
    ) -> UnsafeMutableRawPointer? {
        guard let haystack, let needle else { return nil }
        if needleLen == 0 { return UnsafeMutableRawPointer(mutating: haystack) }
        guard haystackLen >= needleLen else { return nil }
        let first = needle.load(as: UInt8.self)
        var cur = haystack
        var remaining = haystackLen - needleLen + 1
        while remaining > 0 {
            guard let found = memchr(cur, Int32(first), remaining) else { return nil }
            if needleLen == 1 || memcmp(found, needle, needleLen) == 0 {
                return found
            }
            let foundRaw = UnsafeRawPointer(found)
            let advance = cur.distance(to: foundRaw) + 1
            cur = foundRaw.advanced(by: 1)
            remaining -= advance
        }
        return nil
    }

    @discardableResult
    func close(_ fd: Int32) -> Int32 {
        _close(fd)
    }

    func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        Int(_read(fd, buf, UInt32(min(count, Int(UInt32.max)))))
    }

    func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ count: Int) -> Int {
        Int(_write(fd, buf, UInt32(min(count, Int(UInt32.max)))))
    }

    func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T {
        try body()
    }

    @discardableResult
    func fchmod(_ fd: Int32, _ mode: mode_t) -> Int32 { 0 }

    func getuid() -> UInt32 { 0 }
    func getgid() -> UInt32 { 0 }

    func atomicWriteFile(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp)
        syncFileHandle(tmp.path)
        let moved = tmp.path.withCString(encodedAs: UTF16.self) { srcW in
            destination.path.withCString(encodedAs: UTF16.self) { dstW in
                MoveFileExW(srcW, dstW, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            }
        }
        guard moved else {
            throw FirmwareError(.internal, "MoveFileExW failed for \(destination.path)")
        }
    }

    func lstat(_ path: String, _ st: UnsafeMutablePointer<stat>?) -> Int32 {
        stat(path, st)
    }

    func ftruncate(_ fd: Int32, _ length: off_t) -> Int32 {
        _chsize_s(fd, length)
    }

    func truncate(_ path: String, _ length: off_t) -> Int32 {
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { return -1 }
        defer { close(fd) }
        return ftruncate(fd, length)
    }

    func fsync(_ fd: Int32) -> Int32 {
        _commit(fd)
    }

    @discardableResult
    func chmod(_ path: String, _ mode: mode_t) -> Int32 {
        path.withCString(encodedAs: UTF16.self) { wide in
            let attrs = GetFileAttributesW(wide)
            guard attrs != INVALID_FILE_ATTRIBUTES else { return -1 }
            if mode & 0o200 != 0 {
                _ = SetFileAttributesW(wide, attrs & ~DWORD(FILE_ATTRIBUTE_READONLY))
            } else {
                _ = SetFileAttributesW(wide, attrs | DWORD(FILE_ATTRIBUTE_READONLY))
            }
            return 0
        }
    }

    @discardableResult
    func chflags(_ path: String, _ flags: UInt32) -> Int32 {
        if flags == 0 {
            return chmod(path, 0o700)
        }
        return 0
    }

    func pread(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ count: Int, _ offset: off_t) -> Int {
        guard let buf, count >= 0 else { return -1 }
        if count == 0 { return 0 }
        let raw = _get_osfhandle(fd)
        guard raw != -1, let handle = HANDLE(bitPattern: Int(raw)) else { return -1 }
        var total = 0
        while total < count {
            let pos = UInt64(offset) + UInt64(total)
            var ov = OVERLAPPED()
            ov.Offset = DWORD(truncatingIfNeeded: pos)
            ov.OffsetHigh = DWORD(truncatingIfNeeded: pos >> 32)
            var got: DWORD = 0
            let chunk = DWORD(min(count - total, 1 << 30))
            let ok = ReadFile(handle, buf.advanced(by: total), chunk, &got, &ov)
            if !ok {
                if GetLastError() == DWORD(ERROR_HANDLE_EOF) { break }
                return total > 0 ? total : -1
            }
            if got == 0 { break }
            total += Int(got)
        }
        return total
    }

    func pwrite(_ fd: Int32, _ buf: UnsafeRawPointer?, _ count: Int, _ offset: off_t) -> Int {
        guard let buf, count >= 0 else { return -1 }
        if count == 0 { return 0 }
        let raw = _get_osfhandle(fd)
        guard raw != -1, let handle = HANDLE(bitPattern: Int(raw)) else { return -1 }
        var total = 0
        while total < count {
            let pos = UInt64(offset) + UInt64(total)
            var ov = OVERLAPPED()
            ov.Offset = DWORD(truncatingIfNeeded: pos)
            ov.OffsetHigh = DWORD(truncatingIfNeeded: pos >> 32)
            var written: DWORD = 0
            let chunk = DWORD(min(count - total, 1 << 30))
            let ok = WriteFile(handle, buf.advanced(by: total), chunk, &written, &ov)
            if !ok { return -1 }
            if written == 0 { break }
            total += Int(written)
        }
        return total
    }

    func clonefile(_ src: String, _ dst: String, _ flags: UInt32) -> Int32 {
        do {
            try PlatformFS.cloneFile(from: URL(fileURLWithPath: src), to: URL(fileURLWithPath: dst))
            return 0
        } catch {
            return -1
        }
    }

    func copyfile(_ src: String, _ dst: String, _ state: OpaquePointer?, _ flags: copyfile_flags_t) -> Int32 {
        clonefile(src, dst, flags)
    }
#elseif os(Linux)
    import Foundation
    import Glibc
    import HostRuntime

    typealias copyfile_flags_t = UInt32
    let COPYFILE_CLONE: UInt32 = 0
    let CLONE_NOFOLLOW: UInt32 = 0
    let UF_IMMUTABLE: UInt32 = 0x2
    let UF_COMPRESSED: UInt32 = 0x20
    let SEEK_DATA: Int32 = 3
    let SEEK_HOLE: Int32 = 4

    func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T {
        try body()
    }

    @discardableResult
    func chflags(_ path: String, _ flags: UInt32) -> Int32 {
        0
    }

    func clonefile(_ src: String, _ dst: String, _ flags: UInt32) -> Int32 {
        do {
            try PlatformFS.cloneFile(from: URL(fileURLWithPath: src), to: URL(fileURLWithPath: dst))
            return 0
        } catch {
            return -1
        }
    }

    func copyfile(_ src: String, _ dst: String, _ state: OpaquePointer?, _ flags: copyfile_flags_t) -> Int32 {
        clonefile(src, dst, flags)
    }
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

enum POSIXFD {
    static func open(_ path: String, _ flags: Int32, _ mode: mode_t = 0o600) -> Int32 {
        #if canImport(Darwin)
            Darwin.open(path, flags, mode)
        #elseif canImport(Glibc)
            Glibc.open(path, flags, mode)
        #else
            var fd: Int32 = -1
            let pmode: Int32 = (mode & 0o200 != 0) ? (_S_IREAD | _S_IWRITE) : _S_IREAD
            let rc = _sopen_s(&fd, path, flags | _O_BINARY, _SH_DENYNO, pmode)
            return rc == 0 ? fd : -1
        #endif
    }

    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.close(fd)
        #elseif canImport(Glibc)
            Glibc.close(fd)
        #else
            _close(fd)
        #endif
    }
}

/// Decodes a property list dictionary into a recursively mutable `NSMutableDictionary` on all platforms.
/// On Apple platforms `PropertyListSerialization` returns `NSMutableDictionary` directly; on Linux and Windows
/// (`swift-corelibs-foundation`) it returns Swift value-type collections (`[String: Any]`, `[Any]`), so we
/// wrap them into `NSMutableDictionary` / `NSMutableArray` trees.
func mutablePlistDictionary(
    from data: Data,
    format: UnsafeMutablePointer<PropertyListSerialization.PropertyListFormat>? = nil
) throws -> NSMutableDictionary? {
    let raw = try PropertyListSerialization.propertyList(
        from: data,
        options: .mutableContainersAndLeaves,
        format: format
    )
    #if canImport(Darwin)
        return raw as? NSMutableDictionary
    #else
        return makeMutablePlistValue(raw) as? NSMutableDictionary
    #endif
}

#if !canImport(Darwin)
    private func makeMutablePlistValue(_ value: Any) -> Any {
        if let dict = value as? NSDictionary {
            let out = NSMutableDictionary(capacity: dict.count)
            for (k, v) in dict {
                if let key = k as? String { out.setObject(makeMutablePlistValue(v), forKey: NSString(string: key)) }
            }
            return out
        }
        if let dict = value as? [String: Any] {
            let out = NSMutableDictionary(capacity: dict.count)
            for (k, v) in dict { out.setObject(makeMutablePlistValue(v), forKey: NSString(string: k)) }
            return out
        }
        if let arr = value as? NSArray {
            let out = NSMutableArray(capacity: arr.count)
            for v in arr { out.add(makeMutablePlistValue(v)) }
            return out
        }
        if let arr = value as? [Any] {
            let out = NSMutableArray(capacity: arr.count)
            for v in arr { out.add(makeMutablePlistValue(v)) }
            return out
        }
        return value
    }
#endif
