// FirmwareDecryptor: ipad1_fw.main. Decrypts an IPSW's boot chain, kernelcache, ramdisks and rootfs into a
// directory laid out like the Python decrypt cache:
//   iBSS.bin iBEC.bin iBoot.bin LLB.bin DeviceTree.bin AppleLogo.bin kernelcache.mach
//   <RestoreRamDisk>-ramdisk.dmg <UpdateRamDisk>-ramdisk.dmg rootfs.dmg (unencrypted UDIF)
//
//   let r = try FirmwareDecryptor.decrypt(ipsw: ipsw, entry: entry, into: dir)   // r.plainTail: 2.x img3s
//   try FirmwareDecryptor.decrypt(ipsw: ipsw, entry: entry, into: dir, rootfs: false)
//
// The tail convention (3.x+: the final partial AES block is encrypted into the tag padding; 2.x: left in
// plaintext) is decided on the kernelcache, the one component with a checksum: if its complzss length or
// Adler-32 fails with the padded decrypt, every img3 of the IPSW is decrypted with a plaintext tail.
//
// 1.x components are 8900 containers (Apple8900) and need no keys: all_flash images come out as their IMG2
// payload (iBoot.bin is the image the machine enters), everything else as the container's body. Only the
// rootfs is keyed.

import Foundation

public enum FirmwareDecryptor {
    /// Output name -> BuildManifest component.
    public static let components = [
        ("iBSS", "iBSS"), ("iBEC", "iBEC"), ("iBoot", "iBoot"), ("LLB", "LLB"),
        ("DeviceTree", "DeviceTree"), ("AppleLogo", "AppleLogo"), ("Kernelcache", "KernelCache")
    ]

    public struct Result: Sendable {
        public var plainTail: Bool
        /// Component -> IPSW path.
        public var paths: [String: String]
        /// Output file names written, in order.
        public var files: [String]
    }

    /// The decryption cache's name for the ramdisk at `path` in the IPSW (018-1234-001.dmg: 018-1234-001-ramdisk.dmg):
    /// its last component only, so a manifest's path never names a file outside the cache.
    static func ramdiskName(_ path: String) -> String {
        String((path as NSString).lastPathComponent.dropLast(4)) + "-ramdisk.dmg"
    }

    public static func decrypt(ipsw url: URL, entry: FirmwareEntry, into dir: URL, rootfs: Bool = true) throws -> Result
    {
        let ipsw = IPSWArchive(url)
        let comp = try BuildComponents.load(ipsw, board: entry.board)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func path(_ c: String) throws -> String {
            guard let p = comp[c] else { throw FirmwareError(.unsupported, "\(entry.id): the IPSW names no \(c)") }
            return p
        }
        func img3Key(_ p: String) throws -> (iv: Data, key: Data) {
            let k = try entry.key(forPath: p)
            guard let ivHex = k.iv, let iv = Data(hex: ivHex), let key = Data(hex: k.key) else {
                throw FirmwareError(.keyMissing, "\(entry.id): no IV/key for \(k.file)")
            }
            return (iv, key)
        }
        func dec(_ p: String, plainTail: Bool) throws -> Data {
            let raw = try ipsw.read(p)
            if Apple8900.isContainer(raw) {
                let body = try Apple8900.body(raw)
                return body.prefix(4) == Data("2gmI".utf8) ? try IMG2.payload(body) : body
            }
            // Clear IMG3s (including later firmware) have no KBAG and need no key.
            if try IMG3.tags(raw)["KBAG"] == nil { return try IMG3.payload(raw) }
            let (iv, key) = try img3Key(p)
            return try IMG3.decrypt(raw, iv: iv, key: key, plainTail: plainTail)
        }

        let kcPath = try path("KernelCache")
        let kcRaw = try ipsw.read(kcPath)
        var plainTail = false
        var kernel: Data
        if Apple8900.isContainer(kcRaw) {
            kernel = try LZSS.complzss(Apple8900.body(kcRaw))
        } else if try IMG3.tags(kcRaw)["KBAG"] == nil {
            kernel = try LZSS.complzss(IMG3.payload(kcRaw))
        } else {
            let (kcIV, kcKey) = try img3Key(kcPath)
            do {
                kernel = try LZSS.complzss(IMG3.decrypt(kcRaw, iv: kcIV, key: kcKey))
            } catch {
                plainTail = true
                kernel = try LZSS.complzss(IMG3.decrypt(kcRaw, iv: kcIV, key: kcKey, plainTail: true))
            }
        }

        // Components no recipe reads after this (the DFU stage, the ramdisks) are skipped without a key rather
        // than failing the build: public key pages lack them for several builds. A step that
        // does need one (the 4.x keybag's Update ramdisk) fails on the missing file with its own message.
        // An 8900 container needs none. AppleLogo is only the boot splash KBoot draws when it has one, so a build
        // whose logo key no public page lists (n90ap 11D169) boots the same without it.
        var files: [String] = []
        // An 8900 container, or an img3 without a KBAG (N18 4.3.4/4.3.5 ship their ramdisks in the clear), needs none.
        func keyed(_ p: String) -> Bool {
            (try? entry.key(forPath: p)) != nil || (try? Apple8900.isContainer(ipsw.read(p))) == true
                || (try? IMG3.tags(ipsw.read(p))["KBAG"] == nil) == true
        }
        for (name, c) in components {
            if c == "KernelCache" {
                try kernel.write(to: dir.appendingPathComponent("kernelcache.mach"))
                files.append("kernelcache.mach")
            } else if c == "iBEC", comp[c] == nil {
                continue  // 1.0: no iBEC (no update path)
            } else {
                let p = try path(c)
                if ["iBSS", "iBEC", "AppleLogo"].contains(c), !keyed(p), try IMG3.tags(ipsw.read(p))["KBAG"] != nil {
                    FirmwareDiagnostics.write(Data("warning: \(entry.id): no key for \(c) (\(p)); skipped\n".utf8))
                    continue
                }
                try dec(p, plainTail: plainTail).write(to: dir.appendingPathComponent("\(name).bin"))
                files.append("\(name).bin")
            }
        }
        for c in ["RestoreRamDisk", "UpdateRamDisk"] {
            guard let p = comp[c] else { continue }
            guard keyed(p) else {
                FirmwareDiagnostics.write(Data("warning: \(entry.id): no key for \(c) (\(p)); skipped\n".utf8))
                continue
            }
            let out = ramdiskName(p)
            try dec(p, plainTail: plainTail).write(to: dir.appendingPathComponent(out))
            files.append(out)
        }
        if rootfs {
            let os = try path("OS")
            let out = dir.appendingPathComponent("rootfs.dmg")
            let keyProvider: () throws -> Data = {
                let k = try entry.key(forPath: os)
                guard let key = Data(hex: k.key), key.count == 36 else {
                    throw FirmwareError(.keyMissing, "\(entry.id): no key for the root filesystem \(os)")
                }
                return key
            }
            #if os(Windows)
                let tmp = dir.appendingPathComponent(".rootfs-\(UUID().uuidString).dmg")
                defer { try? FileManager.default.removeItem(at: tmp) }
                try ipsw.extract(os, to: tmp)
                let fd = open(tmp.path, O_RDONLY)
                guard fd >= 0 else { throw FirmwareError(.internal, "open \(tmp.path)") }
                defer { close(fd) }
                try RootFilesystemImage.extract(from: fd, output: out, key: keyProvider)
            #else
                try ipsw.stream(os) { input in
                    try RootFilesystemImage.extract(from: input.fileDescriptor, output: out, key: keyProvider)
                }
            #endif
            files.append("rootfs.dmg")
        }
        return Result(plainTail: plainTail, paths: comp, files: files)
    }
}
