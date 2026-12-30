import Foundation

/// A small HTTP server on one of this Mac's addresses: a host on its LAN (`sessions local-network`), or the page the
/// guest's Safari reports from (`sessions features`). It keeps the paths it was asked for and answers each with `page`.
public final class PageServer: @unchecked Sendable {
    public typealias Page = @Sendable (_ path: String) -> (type: String, body: String)
    public let port: Int
    private let fd: Int32
    private let page: Page
    private let lock = NSLock()
    private var paths: [String] = []
    public var hits: [String] { lock.withLock { paths } }

    public init?(address: String, page: @escaping Page = { _ in ("text/plain", "lan probe") }) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        inet_pton(AF_INET, address, &addr.sin_addr)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else {
            close(fd)
            return nil
        }
        self.fd = fd
        self.page = page
        port = Int(UInt16(bigEndian: addr.sin_port))
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                serve(client)
                close(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        // A guest that opens a connection and says nothing doesn't hold the others up.
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        var request = Data()
        while !request.contains(Data("\r\n\r\n".utf8)), request.count < 65536 {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            request.append(contentsOf: buffer[0..<n])
        }
        let parts = (String(decoding: request, as: UTF8.self).split(separator: "\r\n").first ?? "").split(
            separator: " ")
        guard parts.count > 1 else { return }
        let path = String(parts[1])
        lock.withLock { paths.append(path) }
        let (type, body) = page(path)
        let reply =
            "HTTP/1.0 200 OK\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        _ = reply.withCString { write(client, $0, strlen($0)) }
    }

    public func stop() { close(fd) }

    /// This Mac's address on its LAN, if it has one.
    public static var lanAddress: String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            guard ["en0", "en1"].contains(String(cString: entry.ifa_name)), let address = entry.ifa_addr,
                address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
                address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
            return String(cString: name)
        }
        return nil
    }
}
