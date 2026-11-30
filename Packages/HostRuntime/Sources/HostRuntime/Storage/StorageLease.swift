import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(WinSDK)
    import WinSDK
#endif

/// Owns the stopped/live device exclusion descriptor, never the lease pathname.
/// Keep the inode in place: unlinking it permits another owner to lock a new file.
public nonisolated final class StorageLease: Sendable {
    public enum Failure: Error, Equatable {
        case openFailed(Int32)
        case inUse
        case pendingEdit
    }
    #if os(Windows)
        private let handle: PlatformLock<UInt?>
    #else
        private let descriptor: PlatformLock<Int32?>
    #endif

    /// Resume callers may allow a pending edit only while validating their exact
    /// durable session under this same lease; ordinary boot/export/maintenance deny it.
    public init(_ path: URL, allowPendingEdit: Bool = false) throws {
        let directory = path.deletingLastPathComponent()
        #if os(Windows)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let isSymlink: Bool = path.path.withCString(encodedAs: UTF16.self) { wide in
                let attrs = GetFileAttributesW(wide)
                return attrs != INVALID_FILE_ATTRIBUTES && (attrs & DWORD(FILE_ATTRIBUTE_REPARSE_POINT)) != 0
            }
            if isSymlink { throw Failure.openFailed(ELOOP) }
            let rawHandle: HANDLE = path.path.withCString(encodedAs: UTF16.self) { wide in
                CreateFileW(
                    wide,
                    DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                    DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                    nil,
                    DWORD(OPEN_ALWAYS),
                    DWORD(FILE_ATTRIBUTE_NORMAL),
                    nil
                )
            }
            guard rawHandle != INVALID_HANDLE_VALUE else { throw Failure.openFailed(Int32(GetLastError())) }
            var overlapped = OVERLAPPED()
            let locked = LockFileEx(
                rawHandle,
                DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY),
                0,
                1,
                0,
                &overlapped
            )
            guard locked else {
                CloseHandle(rawHandle)
                throw Failure.inUse
            }
            if !allowPendingEdit
                && FileManager.default.fileExists(atPath: directory.appendingPathComponent("edit.json").path)
            {
                var ov = OVERLAPPED()
                _ = UnlockFileEx(rawHandle, 0, 1, 0, &ov)
                CloseHandle(rawHandle)
                throw Failure.pendingEdit
            }
            handle = PlatformLock(initialState: UInt(bitPattern: rawHandle))
        #else
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let fd = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Failure.openFailed(errno) }
            do {
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.inUse }
                // Inspect durable intent after exclusion, so a previous editor's exit
                // cannot admit boot/export while its unfinished transaction remains.
                if !allowPendingEdit
                    && FileManager.default.fileExists(atPath: directory.appendingPathComponent("edit.json").path)
                {
                    throw Failure.pendingEdit
                }
                descriptor = PlatformLock(initialState: fd)
            } catch {
                // Refused for a pending edit, the lock was already taken: release it as close() does, since a child
                // being spawned at this moment shares the descriptor until its exec.
                flock(fd, LOCK_UN)
                #if canImport(Darwin)
                    Darwin.close(fd)
                #else
                    Glibc.close(fd)
                #endif
                throw error
            }
        #endif
    }

    public var isClosed: Bool {
        #if os(Windows)
            handle.withLock { $0 == nil }
        #else
            descriptor.withLock { $0 == nil }
        #endif
    }

    /// End an explicitly shared ownership scope after all operations finish.
    /// Retained aliases are then closed owners; the inode remains in place.
    public func close() {
        #if os(Windows)
            handle.withLock { bits in
                guard let b = bits, let h = HANDLE(bitPattern: b) else { return }
                bits = nil
                var ov = OVERLAPPED()
                _ = UnlockFileEx(h, 0, 1, 0, &ov)
                CloseHandle(h)
            }
        #else
            descriptor.withLock { descriptor in
                guard let fd = descriptor else { return }
                descriptor = nil
                // Closing only this reference can leave a transient inherited
                // pre-exec alias holding flock despite FD_CLOEXEC. End the scope.
                flock(fd, LOCK_UN)
                #if canImport(Darwin)
                    Darwin.close(fd)
                #else
                    Glibc.close(fd)
                #endif
            }
        #endif
    }
    deinit { close() }
}
