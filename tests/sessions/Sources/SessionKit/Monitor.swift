import Foundation

/// QEMU's monitor (QMP), for the guest's microphone and cameras and a key the app has no way to send: on a loopback port
/// that was free, as a sandboxed helper binds no path.
public struct Monitor: Sendable {
    private let port: UInt16
    public var arguments: [String] { ["-qmp", "tcp:127.0.0.1:\(port),server=on,wait=off"] }

    public init() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = Self.loopback(0)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        port = UInt16(bigEndian: address.sin_port)
    }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    /// Sets a property of the machine: mic-file (the guest's microphone hears a 16-bit PCM WAV once, from now) or
    /// camera-file (its cameras see a picture). QEMU's answer.
    public func setMachine(_ property: String, _ path: String) -> String {
        execute("qom-set", ["path": "/machine", "property": property, "value": path])
    }

    /// A key with Command held, by QEMU's name for it: the app keeps those for its own menus.
    @discardableResult public func pressCommand(_ key: String) -> String {
        let keys = ["meta_l", key].map { ["type": "qcode", "data": $0] }
        return execute("send-key", ["keys": keys, "hold-time": 100])
    }

    private func execute(_ command: String, _ arguments: [String: Any]) -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        let monitor = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var address = Self.loopback(port)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { return "no monitor" }
        var answer = ""
        for command: [String: Any] in [
            ["execute": "qmp_capabilities"], ["execute": command, "arguments": arguments, "id": "set"]
        ] {
            try? monitor.write(contentsOf: JSONSerialization.data(withJSONObject: command) + Data("\n".utf8))
        }
        while !answer.contains("\"set\""), case let part = monitor.availableData, !part.isEmpty {
            answer += String(decoding: part, as: UTF8.self)
        }
        return answer.split(separator: "\n").last.map(String.init) ?? ""
    }
}
