// Cross-platform loopback HTTP + TLS 1.0 HTTPS MITM & Wayback Machine proxy for Windows and Linux.
// Bound on 127.0.0.1:<ephemeralPort> and wired into QEMU slirp via
// `BootRecipe.wifiNetdev(guestForward: proxy.guestForward, ...)`.
//
// Features:
// - Per-device RSA-2048 Root CA (`ca.der` + `ca.key.der`) + cached per-host SHA-1 X.509v3 leaf certs
//   (valid from 2000-01-01 so dated betas accept them), matching macOS `WebProxyCA`.
// - Dynamic OpenSSL (`libcrypto` + `libssl`) loader with memory BIOs (`BIO_s_mem`), `TLS1_VERSION`
//   (`0x0301`), and `DEFAULT:@SECLEVEL=0` so legacy iPhone OS 1–6 Safari completes TLS 1.0 handshakes
//   and loads modern TLS 1.3 HTTPS sites in BOTH Direct Web and Wayback Machine (`yyyyMMdd`) modes!
// - Zero external processes or console windows ever spawned.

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

// MARK: - Minimal ASN.1 DER Builder (matching DeviceRuntime/WebProxyCA.swift)

nonisolated enum ProxyDER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 {
            length.append(UInt8(content.count))
        } else {
            var n = content.count
            var bytes: [UInt8] = []
            while n > 0 {
                bytes.insert(UInt8(n & 0xFF), at: 0)
                n >>= 8
            }
            length = Data([0x80 | UInt8(bytes.count)] + bytes)
        }
        return Data([tag]) + length + content
    }

    static func seq(_ parts: Data...) -> Data {
        tlv(0x30, parts.reduce(Data(), +))
    }

    static let null = Data([0x05, 0x00])

    static func integer(_ bytes: Data) -> Data {
        var value = bytes.drop { $0 == 0 }
        if value.first.map({ $0 & 0x80 != 0 }) ?? true {
            value.insert(0, at: value.startIndex)
        }
        return tlv(0x02, Data(value))
    }

    static func bitString(_ bytes: Data) -> Data {
        tlv(0x03, Data([0]) + bytes)
    }

    static func oid(_ dotted: String) -> Data {
        let arcs = dotted.split(separator: ".").compactMap { UInt($0) }
        guard arcs.count >= 2 else { return Data() }
        var out = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for var arc in arcs.dropFirst(2) {
            var chunk = [UInt8(arc & 0x7F)]
            arc >>= 7
            while arc > 0 {
                chunk.insert(UInt8(arc & 0x7F) | 0x80, at: 0)
                arc >>= 7
            }
            out.append(contentsOf: chunk)
        }
        return tlv(0x06, out)
    }

    static func name(_ commonName: String) -> Data {
        seq(tlv(0x31, seq(oid("2.5.4.3"), tlv(0x0C, Data(commonName.utf8)))))
    }

    static func ext(_ id: String, critical: Bool, _ value: Data) -> Data {
        seq(oid(id), critical ? tlv(0x01, Data([0xFF])) : Data(), tlv(0x04, value))
    }

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy"
        let generalized = (Int(formatter.string(from: date)) ?? 0) >= 2050
        formatter.dateFormat = generalized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
        return tlv(generalized ? 0x18 : 0x17, Data(formatter.string(from: date).utf8))
    }

    static func parseIPv4(_ host: String) -> Data? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            bytes.append(b)
        }
        return Data(bytes)
    }
}

// MARK: - Dynamic OpenSSL 3 Table (Zero Compile-Time Header Dependency)

private nonisolated final class DynamicOpenSSL: @unchecked Sendable {
    static let shared: DynamicOpenSSL? = DynamicOpenSSL()

    typealias FnBNNew = @convention(c) () -> OpaquePointer?
    typealias FnBNSetWord = @convention(c) (OpaquePointer?, UInt) -> Int32
    typealias FnBNFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnRSANew = @convention(c) () -> OpaquePointer?
    typealias FnRSAGen = @convention(c) (OpaquePointer?, Int32, OpaquePointer?, OpaquePointer?) -> Int32
    typealias FnRSAFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnPKEYNew = @convention(c) () -> OpaquePointer?
    typealias FnPKEYSet1RSA = @convention(c) (OpaquePointer?, OpaquePointer?) -> Int32
    typealias FnPKEYFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnI2DPUBKEY =
        @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?) -> Int32
    typealias FnI2DPrivKey =
        @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?) -> Int32
    typealias FnD2IPrivKey =
        @convention(c) (
            Int32,
            UnsafeMutablePointer<OpaquePointer?>?,
            UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
            Int
        ) -> OpaquePointer?
    typealias FnMDCTXNew = @convention(c) () -> OpaquePointer?
    typealias FnMDCTXFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnEVPSha1 = @convention(c) () -> OpaquePointer?
    typealias FnDigestSignInit =
        @convention(c) (
            OpaquePointer?,
            UnsafeMutablePointer<OpaquePointer?>?,
            OpaquePointer?,
            OpaquePointer?,
            OpaquePointer?
        ) -> Int32
    typealias FnDigestSign =
        @convention(c) (
            OpaquePointer?,
            UnsafeMutablePointer<UInt8>?,
            UnsafeMutablePointer<Int>?,
            UnsafePointer<UInt8>?,
            Int
        ) -> Int32
    typealias FnBIOSMem = @convention(c) () -> OpaquePointer?
    typealias FnBIONew = @convention(c) (OpaquePointer?) -> OpaquePointer?
    typealias FnBIORead = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int32) -> Int32
    typealias FnBIOWrite = @convention(c) (OpaquePointer?, UnsafeRawPointer?, Int32) -> Int32

    typealias FnTLSServerMethod = @convention(c) () -> OpaquePointer?
    typealias FnSSLCTXNew = @convention(c) (OpaquePointer?) -> OpaquePointer?
    typealias FnSSLCTXFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnSSLCTXCtrl = @convention(c) (OpaquePointer?, Int32, Int, UnsafeMutableRawPointer?) -> Int
    typealias FnSSLCTXSetCipherList = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    typealias FnSSLCTXUseCertASN1 = @convention(c) (OpaquePointer?, Int32, UnsafePointer<UInt8>?) -> Int32
    typealias FnSSLCTXUsePrivKey = @convention(c) (OpaquePointer?, OpaquePointer?) -> Int32
    typealias FnSSLNew = @convention(c) (OpaquePointer?) -> OpaquePointer?
    typealias FnSSLFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnSSLSetBIO = @convention(c) (OpaquePointer?, OpaquePointer?, OpaquePointer?) -> Void
    typealias FnSSLAccept = @convention(c) (OpaquePointer?) -> Int32
    typealias FnSSLRead = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int32) -> Int32
    typealias FnSSLWrite = @convention(c) (OpaquePointer?, UnsafeRawPointer?, Int32) -> Int32
    typealias FnSSLShutdown = @convention(c) (OpaquePointer?) -> Int32
    typealias FnSSLGetError = @convention(c) (OpaquePointer?, Int32) -> Int32

    let bnNew: FnBNNew
    let bnSetWord: FnBNSetWord
    let bnFree: FnBNFree
    let rsaNew: FnRSANew
    let rsaGenerateKeyEx: FnRSAGen
    let rsaFree: FnRSAFree
    let evpPkeyNew: FnPKEYNew
    let evpPkeySet1RSA: FnPKEYSet1RSA
    let evpPkeyFree: FnPKEYFree
    let i2dPubkey: FnI2DPUBKEY
    let i2dPrivateKey: FnI2DPrivKey
    let d2iPrivateKey: FnD2IPrivKey
    let evpMdCtxNew: FnMDCTXNew
    let evpMdCtxFree: FnMDCTXFree
    let evpSha1: FnEVPSha1
    let evpDigestSignInit: FnDigestSignInit
    let evpDigestSign: FnDigestSign
    let bioSMem: FnBIOSMem
    let bioNew: FnBIONew
    let bioRead: FnBIORead
    let bioWrite: FnBIOWrite

    let tlsServerMethod: FnTLSServerMethod
    let sslCtxNew: FnSSLCTXNew
    let sslCtxFree: FnSSLCTXFree
    let sslCtxCtrl: FnSSLCTXCtrl
    let sslCtxSetCipherList: FnSSLCTXSetCipherList
    let sslCtxUseCertificateASN1: FnSSLCTXUseCertASN1
    let sslCtxUsePrivateKey: FnSSLCTXUsePrivKey
    let sslNew: FnSSLNew
    let sslFree: FnSSLFree
    let sslSetBio: FnSSLSetBIO
    let sslAccept: FnSSLAccept
    let sslRead: FnSSLRead
    let sslWrite: FnSSLWrite
    let sslShutdown: FnSSLShutdown
    let sslGetError: FnSSLGetError

    private init?() {
        #if os(Windows)
            let cryptoCandidates = [
                "libcrypto-3-x64.dll",
                "C:\\msys64\\ucrt64\\bin\\libcrypto-3-x64.dll",
                "C:\\Program Files\\Git\\mingw64\\bin\\libcrypto-3-x64.dll"
            ]
            let sslCandidates = [
                "libssl-3-x64.dll",
                "C:\\msys64\\ucrt64\\bin\\libssl-3-x64.dll",
                "C:\\Program Files\\Git\\mingw64\\bin\\libssl-3-x64.dll"
            ]
            var cryptoMod: HMODULE?
            for c in cryptoCandidates {
                if let h = c.withCString({ LoadLibraryA($0) }) {
                    cryptoMod = h
                    break
                }
            }
            var sslMod: HMODULE?
            for s in sslCandidates {
                if let h = s.withCString({ LoadLibraryA($0) }) {
                    sslMod = h
                    break
                }
            }
            guard let cHandle = cryptoMod, let sHandle = sslMod else { return nil }
            func sym<T>(_ mod: HMODULE, _ name: String) -> T? {
                guard let p = name.withCString({ GetProcAddress(mod, $0) }) else { return nil }
                return unsafeBitCast(p, to: T.self)
            }
        #else
            #if canImport(Darwin)
                let cryptoCandidates = [
                    "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib",
                    "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib",
                    "libcrypto.3.dylib"
                ]
                let sslCandidates = [
                    "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib",
                    "/usr/local/opt/openssl@3/lib/libssl.3.dylib",
                    "libssl.3.dylib"
                ]
            #else
                let cryptoCandidates = [
                    "libcrypto.so.3",
                    "/lib/x86_64-linux-gnu/libcrypto.so.3",
                    "/usr/lib/x86_64-linux-gnu/libcrypto.so.3",
                    "/lib/aarch64-linux-gnu/libcrypto.so.3",
                    "libcrypto.so.1.1"
                ]
                let sslCandidates = [
                    "libssl.so.3",
                    "/lib/x86_64-linux-gnu/libssl.so.3",
                    "/usr/lib/x86_64-linux-gnu/libssl.so.3",
                    "/lib/aarch64-linux-gnu/libssl.so.3",
                    "libssl.so.1.1"
                ]
            #endif
            var cryptoMod: UnsafeMutableRawPointer?
            for c in cryptoCandidates {
                if let h = dlopen(c, RTLD_NOW | RTLD_GLOBAL) {
                    cryptoMod = h
                    break
                }
            }
            var sslMod: UnsafeMutableRawPointer?
            for s in sslCandidates {
                if let h = dlopen(s, RTLD_NOW | RTLD_GLOBAL) {
                    sslMod = h
                    break
                }
            }
            guard let cHandle = cryptoMod, let sHandle = sslMod else { return nil }
            func sym<T>(_ mod: UnsafeMutableRawPointer, _ name: String) -> T? {
                guard let p = dlsym(mod, name) else { return nil }
                return unsafeBitCast(p, to: T.self)
            }
        #endif

        guard
            let bnNew: FnBNNew = sym(cHandle, "BN_new"),
            let bnSetWord: FnBNSetWord = sym(cHandle, "BN_set_word"),
            let bnFree: FnBNFree = sym(cHandle, "BN_free"),
            let rsaNew: FnRSANew = sym(cHandle, "RSA_new"),
            let rsaGen: FnRSAGen = sym(cHandle, "RSA_generate_key_ex"),
            let rsaFree: FnRSAFree = sym(cHandle, "RSA_free"),
            let pkeyNew: FnPKEYNew = sym(cHandle, "EVP_PKEY_new"),
            let pkeySet1RSA: FnPKEYSet1RSA = sym(cHandle, "EVP_PKEY_set1_RSA"),
            let pkeyFree: FnPKEYFree = sym(cHandle, "EVP_PKEY_free"),
            let i2dPub: FnI2DPUBKEY = sym(cHandle, "i2d_PUBKEY"),
            let i2dPriv: FnI2DPrivKey = sym(cHandle, "i2d_PrivateKey"),
            let d2iPriv: FnD2IPrivKey = sym(cHandle, "d2i_PrivateKey"),
            let mdNew: FnMDCTXNew = sym(cHandle, "EVP_MD_CTX_new"),
            let mdFree: FnMDCTXFree = sym(cHandle, "EVP_MD_CTX_free"),
            let sha1: FnEVPSha1 = sym(cHandle, "EVP_sha1"),
            let signInit: FnDigestSignInit = sym(cHandle, "EVP_DigestSignInit"),
            let signOne: FnDigestSign = sym(cHandle, "EVP_DigestSign"),
            let bioMem: FnBIOSMem = sym(cHandle, "BIO_s_mem"),
            let bioNew: FnBIONew = sym(cHandle, "BIO_new"),
            let bioRead: FnBIORead = sym(cHandle, "BIO_read"),
            let bioWrite: FnBIOWrite = sym(cHandle, "BIO_write"),
            let tlsSrv: FnTLSServerMethod = sym(sHandle, "TLS_server_method"),
            let ctxNew: FnSSLCTXNew = sym(sHandle, "SSL_CTX_new"),
            let ctxFree: FnSSLCTXFree = sym(sHandle, "SSL_CTX_free"),
            let ctxCtrl: FnSSLCTXCtrl = sym(sHandle, "SSL_CTX_ctrl"),
            let ctxCipher: FnSSLCTXSetCipherList = sym(sHandle, "SSL_CTX_set_cipher_list"),
            let ctxCert: FnSSLCTXUseCertASN1 = sym(sHandle, "SSL_CTX_use_certificate_ASN1"),
            let ctxKey: FnSSLCTXUsePrivKey = sym(sHandle, "SSL_CTX_use_PrivateKey"),
            let sslNew: FnSSLNew = sym(sHandle, "SSL_new"),
            let sslFree: FnSSLFree = sym(sHandle, "SSL_free"),
            let sslSetBio: FnSSLSetBIO = sym(sHandle, "SSL_set_bio"),
            let sslAccept: FnSSLAccept = sym(sHandle, "SSL_accept"),
            let sslRead: FnSSLRead = sym(sHandle, "SSL_read"),
            let sslWrite: FnSSLWrite = sym(sHandle, "SSL_write"),
            let sslShutdown: FnSSLShutdown = sym(sHandle, "SSL_shutdown"),
            let sslGetErr: FnSSLGetError = sym(sHandle, "SSL_get_error")
        else {
            return nil
        }

        self.bnNew = bnNew
        self.bnSetWord = bnSetWord
        self.bnFree = bnFree
        self.rsaNew = rsaNew
        self.rsaGenerateKeyEx = rsaGen
        self.rsaFree = rsaFree
        self.evpPkeyNew = pkeyNew
        self.evpPkeySet1RSA = pkeySet1RSA
        self.evpPkeyFree = pkeyFree
        self.i2dPubkey = i2dPub
        self.i2dPrivateKey = i2dPriv
        self.d2iPrivateKey = d2iPriv
        self.evpMdCtxNew = mdNew
        self.evpMdCtxFree = mdFree
        self.evpSha1 = sha1
        self.evpDigestSignInit = signInit
        self.evpDigestSign = signOne
        self.bioSMem = bioMem
        self.bioNew = bioNew
        self.bioRead = bioRead
        self.bioWrite = bioWrite
        self.tlsServerMethod = tlsSrv
        self.sslCtxNew = ctxNew
        self.sslCtxFree = ctxFree
        self.sslCtxCtrl = ctxCtrl
        self.sslCtxSetCipherList = ctxCipher
        self.sslCtxUseCertificateASN1 = ctxCert
        self.sslCtxUsePrivateKey = ctxKey
        self.sslNew = sslNew
        self.sslFree = sslFree
        self.sslSetBio = sslSetBio
        self.sslAccept = sslAccept
        self.sslRead = sslRead
        self.sslWrite = sslWrite
        self.sslShutdown = sslShutdown
        self.sslGetError = sslGetErr
    }

    func generateRSA2048() -> OpaquePointer? {
        guard let bn = bnNew() else { return nil }
        defer { bnFree(bn) }
        guard bnSetWord(bn, 65537) == 1, let rsa = rsaNew() else { return nil }
        defer { rsaFree(rsa) }
        guard rsaGenerateKeyEx(rsa, 2048, bn, nil) == 1, let pkey = evpPkeyNew() else { return nil }
        guard evpPkeySet1RSA(pkey, rsa) == 1 else {
            evpPkeyFree(pkey)
            return nil
        }
        return pkey
    }

    func exportSPKI(_ pkey: OpaquePointer) -> Data? {
        let len = Int(i2dPubkey(pkey, nil))
        guard len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        let written = buf.withUnsafeMutableBufferPointer { bp -> Int32 in
            var ptr = bp.baseAddress
            return i2dPubkey(pkey, &ptr)
        }
        guard written == Int32(len) else { return nil }
        return Data(buf)
    }

    func exportPrivateKeyDER(_ pkey: OpaquePointer) -> Data? {
        let len = Int(i2dPrivateKey(pkey, nil))
        guard len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        let written = buf.withUnsafeMutableBufferPointer { bp -> Int32 in
            var ptr = bp.baseAddress
            return i2dPrivateKey(pkey, &ptr)
        }
        guard written == Int32(len) else { return nil }
        return Data(buf)
    }

    func importPrivateKeyDER(_ data: Data) -> OpaquePointer? {
        let evpPkeyRSA: Int32 = 6
        return data.withUnsafeBytes { raw -> OpaquePointer? in
            var ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return d2iPrivateKey(evpPkeyRSA, nil, &ptr, data.count)
        }
    }

    func signSHA1RSA(tbs: Data, issuerKey: OpaquePointer) -> Data? {
        guard let mdctx = evpMdCtxNew(), let sha1 = evpSha1() else { return nil }
        defer { evpMdCtxFree(mdctx) }
        guard evpDigestSignInit(mdctx, nil, sha1, nil, issuerKey) == 1 else { return nil }
        var sigLen = 0
        let sized = tbs.withUnsafeBytes { raw -> Int32 in
            let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return evpDigestSign(mdctx, nil, &sigLen, p, tbs.count)
        }
        guard sized == 1, sigLen > 0 else { return nil }
        var sig = [UInt8](repeating: 0, count: sigLen)
        let ok = tbs.withUnsafeBytes { raw -> Int32 in
            let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return sig.withUnsafeMutableBufferPointer { sb in
                evpDigestSign(mdctx, sb.baseAddress, &sigLen, p, tbs.count)
            }
        }
        guard ok == 1 else { return nil }
        return Data(sig.prefix(sigLen))
    }

    func buildCertificate(
        subjectKey: OpaquePointer,
        issuerKey: OpaquePointer,
        issuerName: Data,
        subjectName: Data,
        days: Int,
        host: String?
    ) -> Data? {
        guard let spki = exportSPKI(subjectKey) else { return nil }
        var serial = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        serial[0] &= 0x7F
        let now = Date()
        let validFrom = Date(timeIntervalSince1970: 946_684_800)  // 2000-01-01T00:00:00Z
        let extensions: [Data]
        if let host {
            let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard !cleanHost.isEmpty, cleanHost.utf8.count <= 253 else { return nil }
            let san =
                ProxyDER.parseIPv4(cleanHost).map { ProxyDER.tlv(0x87, $0) }
                ?? ProxyDER.tlv(0x82, Data(cleanHost.utf8))
            extensions = [
                // CA:FALSE
                ProxyDER.ext("2.5.29.19", critical: true, ProxyDER.seq()),
                // digitalSignature, keyEncipherment
                ProxyDER.ext("2.5.29.15", critical: true, Data([0x03, 0x02, 0x05, 0xA0])),
                ProxyDER.ext("2.5.29.17", critical: false, ProxyDER.seq(san)),
                // serverAuth
                ProxyDER.ext("2.5.29.37", critical: false, ProxyDER.seq(ProxyDER.oid("1.3.6.1.5.5.7.3.1")))
            ]
        } else {
            extensions = [
                // CA:TRUE, pathlen:0
                ProxyDER.ext(
                    "2.5.29.19",
                    critical: true,
                    ProxyDER.seq(ProxyDER.tlv(0x01, Data([0xFF])), ProxyDER.integer(Data([0])))
                ),
                // keyCertSign, cRLSign
                ProxyDER.ext("2.5.29.15", critical: true, Data([0x03, 0x02, 0x01, 0x06]))
            ]
        }
        let sha1RSA = ProxyDER.seq(ProxyDER.oid("1.2.840.113549.1.1.5"), ProxyDER.null)
        let tbs = ProxyDER.seq(
            ProxyDER.tlv(0xA0, ProxyDER.integer(Data([2]))),
            ProxyDER.integer(serial),
            sha1RSA,
            issuerName,
            ProxyDER.seq(ProxyDER.time(validFrom), ProxyDER.time(now + Double(days) * 86400)),
            subjectName,
            spki,
            ProxyDER.tlv(0xA3, ProxyDER.seq(extensions.reduce(Data(), +)))
        )
        guard let signature = signSHA1RSA(tbs: tbs, issuerKey: issuerKey) else { return nil }
        return ProxyDER.seq(tbs, sha1RSA, ProxyDER.bitString(signature))
    }
}

// MARK: - CrossPlatformWebProxy

public nonisolated final class CrossPlatformWebProxy: @unchecked Sendable {
    private let lock = NSLock()
    private var _mode: CrossPlatformProxyMode = .direct
    private var _port: UInt16 = 0
    private var _running = false
    private var _caDirectory: URL?
    private var _caCertDER: Data?
    private var _caKey: OpaquePointer?
    private var _leafKey: OpaquePointer?
    private var _leafCertCache: [String: Data] = [:]
    private let caSubject = ProxyDER.name("Light Touch Device Proxy")

    #if os(Windows)
        private var listenSock: SOCKET = INVALID_SOCKET
    #else
        private var listenSock: Int32 = -1
    #endif

    public init(caDirectory: URL? = nil) {
        self._caDirectory = caDirectory
    }

    deinit {
        stop()
        if let ssl = DynamicOpenSSL.shared {
            if let k = _caKey { ssl.evpPkeyFree(k) }
            if let lk = _leafKey { ssl.evpPkeyFree(lk) }
        }
    }

    public var mode: CrossPlatformProxyMode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    public var port: UInt16 {
        lock.withLock { _port }
    }

    /// True when OpenSSL (`libssl` + `libcrypto`) was loaded and TLS 1.0 MITM is active.
    public var supportsTLSMITM: Bool {
        DynamicOpenSSL.shared != nil
    }

    /// Ensures the per-device Root CA (`ca.der` + `ca.key.der`) is loaded or generated,
    /// returning the public `ca.der` certificate bytes to trust in the guest via `ittrust`.
    public func prepareRootCA(in directory: URL? = nil) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let existing = _caCertDER, _caKey != nil {
            return existing
        }
        guard let ssl = DynamicOpenSSL.shared else { return nil }
        let dir = directory ?? _caDirectory
        if let dir {
            _caDirectory = dir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let certURL = dir.appendingPathComponent("ca.der")
            let keyURL = dir.appendingPathComponent("ca.key.der")
            if let certData = try? Data(contentsOf: certURL),
                let keyData = try? Data(contentsOf: keyURL),
                let pkey = ssl.importPrivateKeyDER(keyData),
                !certData.isEmpty
            {
                _caCertDER = certData
                _caKey = pkey
                if _leafKey == nil { _leafKey = ssl.generateRSA2048() }
                return certData
            }
        }
        guard let pkey = ssl.generateRSA2048(),
            let certDER = ssl.buildCertificate(
                subjectKey: pkey,
                issuerKey: pkey,
                issuerName: caSubject,
                subjectName: caSubject,
                days: 3650,
                host: nil
            ),
            let keyDER = ssl.exportPrivateKeyDER(pkey)
        else {
            return nil
        }
        if let dir {
            try? certDER.write(to: dir.appendingPathComponent("ca.der"), options: .atomic)
            try? keyDER.write(to: dir.appendingPathComponent("ca.key.der"), options: .atomic)
        }
        _caKey = pkey
        _caCertDER = certDER
        if _leafKey == nil { _leafKey = ssl.generateRSA2048() }
        return certDER
    }

    private func leafMaterial(for host: String) -> (certDER: Data, leafKey: OpaquePointer)? {
        guard let ssl = DynamicOpenSSL.shared else { return nil }
        if _caCertDER == nil { _ = prepareRootCA() }
        lock.lock()
        defer { lock.unlock() }
        guard let caKey = _caKey else { return nil }
        if _leafKey == nil { _leafKey = ssl.generateRSA2048() }
        guard let leafKey = _leafKey else { return nil }
        let key = host.lowercased()
        if let cached = _leafCertCache[key] {
            return (cached, leafKey)
        }
        let cn = key.utf8.count <= 64 ? key : "Light Touch Device Proxy"
        guard
            let der = ssl.buildCertificate(
                subjectKey: leafKey,
                issuerKey: caKey,
                issuerName: caSubject,
                subjectName: ProxyDER.name(cn),
                days: 30,
                host: key
            )
        else {
            return nil
        }
        if _leafCertCache.count > 256 { _leafCertCache.removeAll(keepingCapacity: true) }
        _leafCertCache[key] = der
        return (der, leafKey)
    }

    /// The QEMU slirp `guestfwd` argument pointing 10.0.2.100:3128 to this proxy.
    public var guestForward: String {
        let p = port
        return p > 0 ? ",guestfwd=tcp:10.0.2.100:3128-tcp:127.0.0.1:\(p)" : ""
    }

    /// Starts the loopback TCP listener on an ephemeral port. Safe to call multiple times.
    @discardableResult
    public func start() -> UInt16 {
        let existing = lock.withLock { _running ? _port : 0 }
        if existing > 0 { return existing }
        _ = prepareRootCA()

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

    /// Rewrites an HTTP/HTTPS URL to its Wayback Machine archive URL for the given `yyyyMMdd` date.
    public static func waybackURL(for target: String, date: String) -> URL? {
        let digits = String(date.filter(\.isNumber).prefix(8))
        let stamp = digits.count == 8 ? digits : "20100601"
        return URL(string: "https://web.archive.org/web/\(stamp)id_/\(target)")
    }

    /// Rewrites `https://` links in archived HTML responses when TLS MITM isn't active.
    public static func rewriteArchivedHTML(_ data: Data, contentType: String) -> Data {
        guard contentType.lowercased().contains("text/html"),
            let text = String(data: data, encoding: .utf8)
        else { return data }
        let rewritten = text.replacingOccurrences(of: "https://", with: "http://")
        return Data(rewritten.utf8)
    }

    // MARK: - TLS 1.0 MITM Session Handler (OS-Agnostic via Memory BIOs)

    private func handleConnectMITM(
        host: String,
        port: String,
        mode: CrossPlatformProxyMode,
        recvBytes: () -> Data?,
        sendBytes: (Data) -> Bool
    ) -> Bool {
        guard let ssl = DynamicOpenSSL.shared,
            let leaf = leafMaterial(for: host),
            let method = ssl.tlsServerMethod(),
            let ctx = ssl.sslCtxNew(method)
        else {
            return false
        }
        defer { ssl.sslCtxFree(ctx) }

        // Allow TLS 1.0 (0x0301) + legacy RSA/SHA-1/RC4/3DES/AES-CBC cipher suites used by iOS 1–6
        let sslCtrlSetMinProtoVersion: Int32 = 123
        let tls1Version = 0x0301
        _ = ssl.sslCtxCtrl(ctx, sslCtrlSetMinProtoVersion, tls1Version, nil)
        _ = "DEFAULT:@SECLEVEL=0".withCString { ssl.sslCtxSetCipherList(ctx, $0) }

        let certOK = leaf.certDER.withUnsafeBytes { raw -> Bool in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            return ssl.sslCtxUseCertificateASN1(ctx, Int32(leaf.certDER.count), p) == 1
        }
        guard certOK, ssl.sslCtxUsePrivateKey(ctx, leaf.leafKey) == 1 else {
            return false
        }

        // Tell the guest proxy client the CONNECT tunnel is established before starting TLS 1.0
        guard sendBytes(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) else {
            return true
        }

        guard let bioMethod = ssl.bioSMem(),
            let rbio = ssl.bioNew(bioMethod),
            let wbio = ssl.bioNew(bioMethod),
            let conn = ssl.sslNew(ctx)
        else {
            return true
        }
        ssl.sslSetBio(conn, rbio, wbio)
        defer { ssl.sslFree(conn) }

        func flushWBIO() -> Bool {
            var tmp = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = ssl.bioRead(wbio, &tmp, Int32(tmp.count))
                if n <= 0 { break }
                if !sendBytes(Data(tmp.prefix(Int(n)))) { return false }
            }
            return true
        }

        // 1. Complete TLS 1.0 server handshake
        let sslErrorWantRead: Int32 = 2
        while true {
            let rc = ssl.sslAccept(conn)
            if !flushWBIO() { return true }
            if rc == 1 { break }
            let err = ssl.sslGetError(conn, rc)
            if err == sslErrorWantRead {
                guard let incoming = recvBytes(), !incoming.isEmpty else { return true }
                _ = incoming.withUnsafeBytes { raw in
                    ssl.bioWrite(rbio, raw.baseAddress, Int32(incoming.count))
                }
            } else {
                return true
            }
        }

        // 2. Read decrypted HTTP/1.x request inside TLS tunnel
        var plainReq = Data()
        var plainBuf = [UInt8](repeating: 0, count: 16384)
        while plainReq.count < 262_144 {
            let n = ssl.sslRead(conn, &plainBuf, Int32(plainBuf.count))
            if n > 0 {
                plainReq.append(contentsOf: plainBuf.prefix(Int(n)))
                if plainReq.range(of: Data("\r\n\r\n".utf8)) != nil { break }
                continue
            }
            let err = ssl.sslGetError(conn, n)
            if err == sslErrorWantRead {
                guard let incoming = recvBytes(), !incoming.isEmpty else { break }
                _ = incoming.withUnsafeBytes { raw in
                    ssl.bioWrite(rbio, raw.baseAddress, Int32(incoming.count))
                }
            } else {
                break
            }
        }
        guard !plainReq.isEmpty else { return true }

        // 3. Resolve `https://<host><path>` via host URLSession (Direct TLS 1.3 or Wayback Machine)
        let defaultPortSuffix = (port == "443" || port.isEmpty) ? "" : ":\(port)"
        let reply = Self.processHTTPRequest(
            plainReq,
            mode: mode,
            defaultOrigin: "https://\(host)\(defaultPortSuffix)",
            rewriteHTTPSLinks: false
        )

        // 4. Write HTTP response back over TLS 1.0 to the guest
        var offset = 0
        reply.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < reply.count {
                let chunk = min(16384, reply.count - offset)
                let w = ssl.sslWrite(conn, base.advanced(by: offset), Int32(chunk))
                if w <= 0 { break }
                offset += Int(w)
                if !flushWBIO() { break }
            }
        }
        _ = ssl.sslShutdown(conn)
        _ = flushWBIO()
        return true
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
            if let (host, port) = Self.parseConnectTarget(reqData) {
                let mitmHandled = handleConnectMITM(
                    host: host,
                    port: port,
                    mode: currentMode,
                    recvBytes: {
                        var rbuf = [UInt8](repeating: 0, count: 16384)
                        let r = rbuf.withUnsafeMutableBytes { ptr in
                            recv(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
                        }
                        return r > 0 ? Data(rbuf.prefix(Int(r))) : nil
                    },
                    sendBytes: { out in
                        let w = out.withUnsafeBytes { ptr in
                            send(client, ptr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(ptr.count), 0)
                        }
                        return w > 0
                    }
                )
                if mitmHandled { return }
                if currentMode == .direct {
                    tunnelConnectWindows(client: client, host: host, port: port)
                    return
                }
            }
            let reply = Self.processHTTPRequest(
                reqData,
                mode: currentMode,
                defaultOrigin: nil,
                rewriteHTTPSLinks: !supportsTLSMITM
            )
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
            if let (host, port) = Self.parseConnectTarget(reqData) {
                let mitmHandled = handleConnectMITM(
                    host: host,
                    port: port,
                    mode: currentMode,
                    recvBytes: {
                        var rbuf = [UInt8](repeating: 0, count: 16384)
                        let r = recv(client, &rbuf, rbuf.count, 0)
                        return r > 0 ? Data(rbuf.prefix(Int(r))) : nil
                    },
                    sendBytes: { out in
                        let w = out.withUnsafeBytes { ptr in
                            send(client, ptr.baseAddress, ptr.count, 0)
                        }
                        return w > 0
                    }
                )
                if mitmHandled { return }
                if currentMode == .direct {
                    tunnelConnectPOSIX(client: client, host: host, port: port)
                    return
                }
            }
            let reply = Self.processHTTPRequest(
                reqData,
                mode: currentMode,
                defaultOrigin: nil,
                rewriteHTTPSLinks: !supportsTLSMITM
            )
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

    /// Synchronously resolves one HTTP/1.x request (either direct HTTP proxy or decrypted HTTPS inside TLS MITM).
    static func processHTTPRequest(
        _ reqData: Data,
        mode: CrossPlatformProxyMode,
        defaultOrigin: String? = nil,
        rewriteHTTPSLinks: Bool = false
    ) -> Data {
        let headerSplit = reqData.range(of: Data("\r\n\r\n".utf8))
        let headerData = headerSplit.map { reqData[..<$0.lowerBound] } ?? reqData[...]
        let bodyData = headerSplit.map { Data(reqData[$0.upperBound...]) } ?? Data()

        guard let reqText = String(data: headerData, encoding: .isoLatin1) else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }
        let lines = reqText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return Data("HTTP/1.0 400 Bad Request\r\nConnection: close\r\n\r\n".utf8)
        }
        let method = String(parts[0]).uppercased()
        var rawTarget = String(parts[1])

        if method == "CONNECT" {
            return Data(
                "HTTP/1.0 502 Bad Gateway\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nTLS proxy unavailable."
                    .utf8
            )
        }

        if rawTarget.hasPrefix("/") {
            if let origin = defaultOrigin {
                rawTarget = origin + rawTarget
            } else if let hostLine = lines.dropFirst().first(where: { $0.lowercased().hasPrefix("host:") }) {
                let hostVal = hostLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
                rawTarget = "http://\(hostVal)\(rawTarget)"
            }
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
        req.httpMethod = method
        req.timeoutInterval = 20
        var hasUA = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()
            if ["host", "proxy-connection", "connection", "accept-encoding", "content-length"].contains(lower) {
                continue
            }
            if lower == "user-agent" { hasUA = true }
            req.setValue(val, forHTTPHeaderField: name)
        }
        if !hasUA {
            req.setValue("Mozilla/5.0 (iPhone; U; CPU iPhone OS 3_1_3 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        }
        if !bodyData.isEmpty && (method == "POST" || method == "PUT") {
            req.httpBody = bodyData
        }

        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var status = 502
            var contentType = "text/plain"
            var location: String?
            var body = Data()
        }
        let box = ResultBox()
        let task = URLSession.shared.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                box.status = http.statusCode
                box.contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                box.location = http.value(forHTTPHeaderField: "Location")
            }
            if let data {
                if case .archive = mode, rewriteHTTPSLinks {
                    box.body = Self.rewriteArchivedHTML(data, contentType: box.contentType)
                } else {
                    box.body = data
                }
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 22)

        var hdr = "HTTP/1.0 \(box.status) OK\r\nContent-Type: \(box.contentType)\r\n"
        if let loc = box.location, !loc.isEmpty {
            hdr += "Location: \(loc)\r\n"
        }
        hdr += "Content-Length: \(box.body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(hdr.utf8)
        if method != "HEAD" {
            out.append(box.body)
        }
        return out
    }
}
