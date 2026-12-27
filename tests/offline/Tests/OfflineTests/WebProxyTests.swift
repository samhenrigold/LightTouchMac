import Foundation
import Testing

@testable import HelperProxy

extension SharedState {
    /// The helper's web proxy upstream, against an origin on this Mac's loopback (which URLSession reaches past the
    /// proxy's egress, as it does any loopback literal; the guest side's NetworkPolicy screen is not what is tested).
    @Suite struct WebProxyTests {
        /// A guest's conditional GET reaches the origin as it sent it and the origin's 304 reaches the guest: with a
        /// URLCache on the upstream session, URLSession answered the second request from what the first had stored,
        /// a 200 with the whole body, though the origin had said 304.
        @Test func aConditionalRequestGetsTheOrigins304() throws {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-web-proxy-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let origin = try Origin()
            defer { origin.stop() }
            let proxy = WebProxy(config: work.appendingPathComponent("web-proxy.conf"))
            let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/catalog.xml"))

            let first = try fetch(proxy, URLRequest(url: url))
            #expect(first.hasPrefix("HTTP/1.0 200 OK\r\n") && first.hasSuffix("\r\n\r\n" + Origin.body), "\(first)")

            var conditional = URLRequest(url: url)
            conditional.setValue(Origin.lastModified, forHTTPHeaderField: "If-Modified-Since")
            let second = try fetch(proxy, conditional)
            #expect(second.hasPrefix("HTTP/1.0 304 Not Modified\r\n") && second.hasSuffix("\r\n\r\n"), "\(second)")
            #expect(
                origin.requests.last?.lowercased().contains("if-modified-since: \(Origin.lastModified.lowercased())")
                    == true)
        }

        /// mobileassetd's server is the proxy itself (AssetServer), in every mode and in both forms a guest asks it:
        /// Software Update's catalog is the HomePod's, which names no device this app has, and the others are Apple's own.
        @Test(arguments: ["direct", "off", "archive\n20120615"], ["", "http://10.0.2.100:3128"])
        func softwareUpdateGetsTheHomePodsCatalog(mode: String, form: String) throws {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-web-proxy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: work) }
            let config = work.appendingPathComponent("web-proxy.conf")
            let types = ["SoftwareUpdate": "audio/", "Font3": ""]
            for (type, folder) in types {
                let catalog = "assets/\(folder)com_apple_MobileAsset_\(type)/com_apple_MobileAsset_\(type).xml"
                let file = URL(fileURLWithPath: config.path + ".fixture/mesu.apple.com/" + catalog)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(type.utf8).write(to: file)
            }
            try Data(mode.utf8).write(to: config)
            let proxy = WebProxy(config: config)
            for type in types.keys {
                let target = form + "/assets/com_apple_MobileAsset_\(type)/com_apple_MobileAsset_\(type).xml"
                let reply = try serve(proxy, "GET \(target) HTTP/1.1\r\nHost: 10.0.2.100:3128\r\n\r\n")
                #expect(reply.hasPrefix("HTTP/1.0 200 OK\r\n") && reply.hasSuffix("\r\n\r\n" + type), "\(reply)")
            }
        }

        /// A guest that found an update before its server was the proxy goes on downloading it, and one not told yet asks
        /// Apple for the catalog: neither gets past the proxy, whatever its mode.
        @Test(arguments: ["direct", "off", "archive\n20120615"]) func anUpdateIsNeverDownloaded(mode: String) throws {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-web-proxy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: work) }
            let config = work.appendingPathComponent("web-proxy.conf")
            // An empty fixture: what gets past the proxy finds a 404 there, not the internet.
            try FileManager.default.createDirectory(
                atPath: config.path + ".fixture", withIntermediateDirectories: true)
            try Data(mode.utf8).write(to: config)
            let proxy = WebProxy(config: config)
            for url in [
                "http://appldnld.apple.com/ios8.4.1/031-31215/com_apple_MobileAsset_SoftwareUpdate/811881b1.zip",
                "http://mesu.apple.com/assets/com_apple_MobileAsset_SoftwareUpdate/com_apple_MobileAsset_SoftwareUpdate.xml"
            ] {
                let reply = try serve(proxy, "GET \(url) HTTP/1.1\r\n\r\n")
                #expect(reply.hasPrefix("HTTP/1.0 410 "), "\(reply)")
            }
        }

        /// The egress is loopback TCP any local process reaches, and each connection waits for its CONNECT (and the
        /// secret) on a thread of its own: past egressConnections at once, one is closed unanswered.
        @Test func theEgressServesNoMoreThanItsLimitAtOnce() throws {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-web-proxy-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let proxy = WebProxy(config: work.appendingPathComponent("web-proxy.conf"))
            try #require(proxy.egressPort != 0)
            func connect() throws -> Int32 {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                address.sin_port = proxy.egressPort.bigEndian
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                try #require(fd >= 0 && connected)
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                return fd
            }
            // Accepted in order: once the last of the limit is being served, the next is the one closed.
            let held = try (0..<WebProxy.egressConnections).map { _ in try connect() }
            defer { for fd in held { close(fd) } }
            Thread.sleep(forTimeInterval: 0.5)
            let extra = try connect()
            defer { close(extra) }
            var byte: UInt8 = 0
            #expect(read(extra, &byte, 1) == 0, "the connection past the limit was kept open")
        }

        /// The proxy's whole reply to `request`, sent as the guest sends it.
        private func serve(_ proxy: WebProxy, _ request: String) throws -> String {
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            defer { close(pair[1]) }
            try #require(Guest.writeAll(pair[1], Data(request.utf8)))
            proxy.serve(pair[0])
            return String(decoding: try FileHandle(fileDescriptor: pair[1]).readToEnd() ?? Data(), as: UTF8.self)
        }

        /// What the guest's end of a socket pair reads once the proxy has streamed `request` to the other.
        private func fetch(_ proxy: WebProxy, _ request: URLRequest) throws -> String {
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let guest = Guest(fd: pair[0])
            try proxy.stream(request, to: guest)
            guest.finish()
            defer { close(pair[1]) }
            return String(decoding: try FileHandle(fileDescriptor: pair[1]).readToEnd() ?? Data(), as: UTF8.self)
        }
    }
}

/// An origin on 127.0.0.1: 304 to a request with If-Modified-Since, else 200 with a body and its Last-Modified.
private final class Origin: @unchecked Sendable {
    static let lastModified = "Mon, 01 Jan 2024 00:00:00 GMT", body = "<catalog/>"
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var received: [String] = []
    var requests: [String] { lock.withLock { received } }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
        try #require(fd >= 0 && bound)
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() { close(fd) }

    private func serve() {
        while true {
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { return }
            var head = Data()
            var byte: UInt8 = 0
            while !head.suffix(4).elementsEqual([13, 10, 13, 10]), read(connection, &byte, 1) == 1 { head.append(byte) }
            let text = String(decoding: head, as: UTF8.self)
            lock.withLock { received.append(text) }
            let reply =
                text.lowercased().contains("\r\nif-modified-since:")
                ? "HTTP/1.1 304 Not Modified\r\nLast-Modified: \(Self.lastModified)\r\nConnection: close\r\n\r\n"
                : "HTTP/1.1 200 OK\r\nLast-Modified: \(Self.lastModified)\r\nCache-Control: max-age=0\r\n"
                    + "Content-Type: text/xml\r\nContent-Length: \(Self.body.utf8.count)\r\nConnection: close\r\n\r\n"
                    + Self.body
            _ = Guest.writeAll(connection, Data(reply.utf8))
            close(connection)
        }
    }
}
