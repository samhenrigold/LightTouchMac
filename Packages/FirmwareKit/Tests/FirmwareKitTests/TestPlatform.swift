#if os(Windows)
    import CFirmwareZlib
    import Foundation
    import WinSDK
    import ucrt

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
    import CFirmwareZlib
    import Glibc

    @discardableResult
    func lchflags(_ path: String, _ flags: UInt32) -> Int32 {
        0
    }

    @inline(__always)
    func closeFD(_ fd: Int32) {
        _ = Glibc.close(fd)
    }
#endif
