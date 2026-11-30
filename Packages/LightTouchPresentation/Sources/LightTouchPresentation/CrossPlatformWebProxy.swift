// Cross-platform loopback HTTP/HTTPS & Wayback Machine proxy for Windows and Linux.
// Bound on 127.0.0.1:<ephemeralPort> and wired into QEMU slirp via
// `BootRecipe.wifiNetdev(guestForward: proxy.guestForward, ...)`.
// Supports `direct`, `archive` (Wayback Machine yyyyMMdd replay), and `off` (offline).

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if os(Windows)
    import WinSDK
#elseif canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

public nonisolated enum CrossPlatformProxyMode: Sendable, Equatable {
    case direct
    case archive(date: String)  // yyyyMMdd
    case offline
}

public nonisolated final class CrossPlatformWebProxy: @unchecked Sendable {
    private let lock = NSLock()
    private var _mode: CrossPlatformProxyMode = .direct
    private var _port: UInt16 = 0
    private var _running = false
    #if os(Windows)
        private var listenSock: SOCKET = INVALID_SOCKET
    #else
        private var listenSock: Int32 = -1
    #endif

    public init() {}

    deinit {
        stop()
    }

    public var mode: CrossPlatformProxyMode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    public var port: UInt16 {
        lock.withLock { _port }
    }

    /// The QEMU slirp `guestfwd` argument pointing 10.0.2.100:3128 to this proxy.
    public var guestForward: String {
        let p = port
        return p > 0 ? "tcp:10.0.2.100:3128-tcp:127.0.0.1:\(p)" : ""
    }

    /// Starts the loopback TCP listener on an ephemeral port. Safe to call multiple times.
    @discardableResult
    public func start() -> UInt16 {
        let existing = lock.withLock { _running ? _port : 0 }
        if existing > 0 { return existing }

        #if os(Windows)
            var wsa = WSADATA()
            _ = WSAStartup(WORD(0x0202), &wsa)
            let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue)
            guard sock != INVALID_SOCKET else { return 0 }
            var addr = sockaddr_in()
            addr.sin_family = ADDRESS_FAMILY(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.S_un.S_addr = htonl(u_long(INADDR_LOOPBACK))
            let bindOK = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, Int32(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            guard bindOK, listen(sock, 32) == 0 else {
                closesocket(sock)
                return 0
            }
            var bound = sockaddr_in()
            var len = Int32(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(sock, $0, &len)
                }
            }
            let boundPort = ntohs(bound.sin_port)
            lock.withLock {
                listenSock = sock
                _port = boundPort
                _running = true
            }
            Thread.detachNewThread { [weak self] in self?.acceptLoopWindows() }
            return boundPort
        #else
            #if canImport(Glibc)
                let sockType = Int32(SOCK_STREAM.rawValue)
            #else
                let sockType = SOCK_STREAM
            #endif
            let sock = socket(AF_INET, sockType, 0)
            guard sock >= 0 else { return 0 }
            var yes: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            let bindOK = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            guard bindOK, listen(sock, 32) == 0 else {
                close(sock)
                return 0
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(sock, $0, &len)
                }
            }
            let boundPort = UInt16(bigEndian: bound.sin_port)
            lock.withLock {
                listenSock = sock
                _port = boundPort
                _running = true
            }
            Thread.detachNewThread { [weak self] in self?.acceptLoopPOSIX() }
            return boundPort
        #endif
    }

    public func stop() {
        #if os(Windows)
            let s = lock.withLock { () -> SOCKET in
                _running = false
                let old = listenSock
                listenSock = INVALID_SOCKET
                _port = 0
                return old
            }
            if s != INVALID_SOCKET { closesocket(s) }
        #else
            let s = lock.withLock { () -> Int32 in
                _running = false
                let old = listenSock
                listenSock = -1
                _port = 0
                return old
            }
            if s >= 0 { close(s) }
        #endif
    }

    /// Rewrites an HTTP URL to its Wayback Machine archive URL for the given `yyyyMMdd` date.
    public static func waybackURL(for target: String, date: String) -> URL? {
        let digits = String(date.filter(\.isNumber).prefix(8))
        let stamp = digits.count == 8 ? digits : "20100601"
        return URL(string: "https://web.archive.org/web/\(stamp)id_/\(target)")
    }

    /// Rewrites `https://` links in archived HTML responses to `http://` so legacy iOS 3.x Safari
    /// can follow links without modern TLS 1.3 handshake failures.
    public static func rewriteArchivedHTML(_ data: Data, contentType: String) -> Data {
        guard contentType.lowercased().contains("text/html"),
            let text = String(data: data, encoding: .utf8)
        else { return data }
        let rewritten = text.replacingOccurrences(of: "https://", with: "http://")
        return Data(rewritten.utf8)
    }

    // MARK: - Accept & Request Handling

    #if os(Windows)
        private func acceptLoopWindows() {
            while lock.withLock({ _running }) {
                let s = lock.withLock { listenSock }
                guard s != INVALID_SOCKET else { break }
                let client = accept(s, nil, nil)
                guard client != INVALID_SOCKET else { break }
                Thread.detachNewThread { [weak self] in
                    self?.handleClientWindows(client)
                }
            }
        }

        private func handleClientWindows(_ client: SOCKET) {
            defer { closesocket(client) }
            let currentMode = mode
            if currentMode == .offline { return }
            var buf = [UInt8](repeating: 0, count: 16384)
            let n = buf.withUnsafeMutableBytes { ptr in
                recv(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
            }
            guard n > 0 else { return }
            let reqData = Data(buf.prefix(Int(n)))
            if currentMode == .direct, let (host, port) = Self.parseConnectTarget(reqData) {
                tunnelConnectWindows(client: client, host: host, port: port)
                return
            }
            let reply = Self.processHTTPRequest(reqData, mode: currentMode)
            _ = reply.withUnsafeBytes { ptr in
                send(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
            }
        }

        private func tunnelConnectWindows(client: SOCKET, host: String, port: String) {
            var hints = ADDRINFOA()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<ADDRINFOA>?
            guard getaddrinfo(host, port, &hints, &res) == 0, let addrList = res else {
                let msg = "HTTP/1.0 502 Bad Gateway\r\nConnection: close\r\n\r\n"
                _ = msg.withCString { send(client, $0, Int32(strlen($0)), 0) }
                return
            }
            defer { freeaddrinfo(addrList) }

            var upstream: SOCKET = INVALID_SOCKET
            var cur: UnsafeMutablePointer<ADDRINFOA>? = addrList
            while let ai = cur {
                let s = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
                if s != INVALID_SOCKET {
                    if connect(s, ai.pointee.ai_addr, Int32(ai.pointee.ai_addrlen)) == 0 {
                        upstream = s
                        break
                    }
                    closesocket(s)
                }
                cur = ai.pointee.ai_next
            }
            guard upstream != INVALID_SOCKET else {
                let msg = "HTTP/1.0 502 Bad Gateway\r\nConnection: close\r\n\r\n"
                _ = msg.withCString { send(client, $0, Int32(strlen($0)), 0) }
                return
            }
            let upstreamSock = upstream
            defer { closesocket(upstreamSock) }

            let ok = "HTTP/1.1 200 Connection Established\r\n\r\n"
            _ = ok.withCString { send(client, $0, Int32(strlen($0)), 0) }

            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                var b = [UInt8](repeating: 0, count: 16384)
                while true {
                    let r = b.withUnsafeMutableBytes { ptr in
                        recv(upstreamSock, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
                    }
                    if r <= 0 { break }
                    let w = b.withUnsafeBytes { ptr in
                        send(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), r, 0)
                    }
                    if w <= 0 { break }
                }
                shutdown(client, SD_SEND)
                done.signal()
            }
            var b = [UInt8](repeating: 0, count: 16384)
            while true {
                let r = b.withUnsafeMutableBytes { ptr in
                    recv(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
                }
                if r <= 0 { break }
                let w = b.withUnsafeBytes { ptr in
                    send(upstreamSock, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), r, 0)
                }
                if w <= 0 { break }
            }
            shutdown(upstreamSock, SD_SEND)
            _ = done.wait(timeout: .now() + 2)
        }
    #else
        private func acceptLoopPOSIX() {
            while lock.withLock({ _running }) {
                let s = lock.withLock { listenSock }
                guard s >= 0 else { break }
                let client = accept(s, nil, nil)
                guard client >= 0 else { break }
                Thread.detachNewThread { [weak self] in
                    self?.handleClientPOSIX(client)
                }
            }
        }

        private func handleClientPOSIX(_ client: Int32) {
            defer { close(client) }
            let currentMode = mode
            if currentMode == .offline { return }
            var buf = [UInt8](repeating: 0, count: 16384)
            let n = recv(client, &buf, buf.count, 0)
            guard n > 0 else { return }
            let reqData = Data(buf.prefix(Int(n)))
            if currentMode == .direct, let (host, port) = Self.parseConnectTarget(reqData) {
                tunnelConnectPOSIX(client: client, host: host, port: port)
                return
            }
            let reply = Self.processHTTPRequest(reqData, mode: currentMode)
            _ = reply.withUnsafeBytes { ptr in
                send(client, ptr.baseAddress, ptr.count, 0)
            }
        }

        private func tunnelConnectPOSIX(client: Int32, host: String, port: String) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            #if canImport(Glibc)
                hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
            #else
                hints.ai_socktype = SOCK_STREAM
            #endif
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, port, &hints, &res) == 0, let addrList = res else {
                let msg = Data("HTTP/1.0 502 Bad Gateway\r\nConnection: close\r\n\r\n".utf8)
                _ = msg.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
                return
            }
            defer { freeaddrinfo(addrList) }

            var upstream: Int32 = -1
            var cur: UnsafeMutablePointer<addrinfo>? = addrList
            while let ai = cur {
                let s = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
                if s >= 0 {
                    if connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 {
                        upstream = s
                        break
                    }
                    close(s)
                }
                cur = ai.pointee.ai_next
            }
            guard upstream >= 0 else {
                let msg = Data("HTTP/1.0 502 Bad Gateway\r\nConnection: close\r\n\r\n".utf8)
                _ = msg.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
                return
            }
            let upstreamSock = upstream
            defer { close(upstreamSock) }

            let ok = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
            _ = ok.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }

            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                var b = [UInt8](repeating: 0, count: 16384)
                while true {
                    let r = recv(upstreamSock, &b, b.count, 0)
                    if r <= 0 { break }
                    let w = send(client, &b, r, 0)
                    if w <= 0 { break }
                }
                shutdown(client, Int32(SHUT_WR))
                done.signal()
            }
            var b = [UInt8](repeating: 0, count: 16384)
            while true {
                let r = recv(client, &b, b.count, 0)
                if r <= 0 { break }
                let w = send(upstreamSock, &b, r, 0)
                if w <= 0 { break }
            }
            shutdown(upstreamSock, Int32(SHUT_WR))
            _ = done.wait(timeout: .now() + 2)
        }
    #endif

    static func parseConnectTarget(_ reqData: Data) -> (host: String, port: String)? {
        guard let reqText = String(data: reqData, encoding: .utf8),
            let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first
        else { return nil }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0].uppercased() == "CONNECT" else { return nil }
        let hp = String(parts[1])
        if let colon = hp.lastIndex(of: ":") {
            let h = String(hp[..<colon])
            let p = String(hp[hp.index(after: colon)...])
            if !h.isEmpty && !p.isEmpty { return (h, p) }
        }
        return (hp, "443")
    }

    /// Synchronously resolves one HTTP/1.0 proxy request (direct or Wayback Machine archive).
    static func processHTTPRequest(_ reqData: Data, mode: CrossPlatformProxyMode) -> Data {
        guard let reqText = String(data: reqData, encoding: .utf8),
            let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first
        else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        if method == "CONNECT" {
            return Data(
                "HTTP/1.0 502 Bad Gateway\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nUse HTTP in Wayback Machine mode."
                    .utf8)
        }

        let targetURL: URL?
        switch mode {
        case .offline:
            return Data()
        case .direct:
            targetURL = URL(string: rawTarget)
        case .archive(let date):
            targetURL = waybackURL(for: rawTarget, date: date)
        }
        guard let url = targetURL else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (iPhone; U; CPU iPhone OS 3_1_3 like Mac OS X)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var status = 502
            var contentType = "text/plain"
            var body = Data()
        }
        let box = ResultBox()
        let task = URLSession.shared.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                box.status = http.statusCode
                box.contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            }
            if let data {
                if case .archive = mode {
                    box.body = Self.rewriteArchivedHTML(data, contentType: box.contentType)
                } else {
                    box.body = data
                }
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 18)

        var out = Data()
        let hdr =
            "HTTP/1.0 \(box.status) OK\r\nContent-Type: \(box.contentType)\r\nContent-Length: \(box.body.count)\r\nConnection: close\r\n\r\n"
        out.append(Data(hdr.utf8))
        if method != "HEAD" {
            out.append(box.body)
        }
        return out
    }
}
