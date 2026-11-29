#if os(Windows)
    import Foundation
    import ucrt
    import WinSDK

    let R_OK: Int32 = 4
    let W_OK: Int32 = 2
    let F_OK: Int32 = 0
    let UF_IMMUTABLE: UInt32 = 2

    @inline(__always)
    func access(_ path: String, _ mode: Int32) -> Int32 {
        _access(path, mode)
    }

    @discardableResult
    func lchflags(_ path: String, _ flags: UInt32) -> Int32 {
        0
    }

    @inline(__always)
    func closeFD(_ fd: Int32) {
        _ = ucrt._close(fd)
    }

    @discardableResult
    func setenv(_ name: String, _ value: String, _ overwrite: Int32) -> Int32 {
        _putenv_s(name, value)
    }
#elseif os(Linux)
    import Glibc

    let UF_IMMUTABLE: UInt32 = 2

    @discardableResult
    func lchflags(_ path: String, _ flags: UInt32) -> Int32 {
        0
    }

    @inline(__always)
    func closeFD(_ fd: Int32) {
        _ = Glibc.close(fd)
    }
#endif
