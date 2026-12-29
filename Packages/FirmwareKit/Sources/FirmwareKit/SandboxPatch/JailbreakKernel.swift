// JailbreakKernel: what a jailbroken device's kernel is patched with, by iOS version, wherever the kernel is (the
// kernelcache Mach-O a preparation starts from, or the image inside a prepared device's kboot.bin). Each patch is
// found by pattern (SandboxPatch, RootMountPatch), and a kernel one of them isn't found in is refused, never booted
// half patched.
//
//   3.2 to 6.x   SandboxPatch, for Substrate's library in Safari and Mail. 3.0 to 3.1.3's Seatbelt lets it in.
//   3.0, 3.0.1   cs_invalid_page, which kills a process at its first page changed in memory, always lets it be, as
//                later AMFI has it for the cs_enforcement_disable boot-arg and theirs doesn't: Substrate's installer was
//                killed.
//   7.0 on       RootMountPatch, for a system volume dpkg can write. No SandboxPatch: Substrate isn't installed.
//   10           and A6TrustTable.trustingAll, so launchd and AMFI run the bootstrap's programs and what Cydia installs,
//                and SetIDPatch, so cydo (Cydia's set-user-ID root helper) is root.
//
// 3.1 to 3.1.3 need none. Nor does 2.x: its Safari has no sandbox profile, it gets no Substrate, and its launchd mounts / read-write.

import Foundation

enum JailbreakKernel {
    static func apply(_ kernel: [UInt8], major: Int) throws -> [UInt8] {
        guard major >= 3 else { return kernel }
        var out = kernel
        try patch(&out, Image(kernel), major: major)
        return out
    }

    /// Inside a kboot.bin whose `0..<imageBytes` is the kernel laid out by address (KBoot.build).
    static func applyLoaded(_ kboot: inout [UInt8], imageBytes: Int, major: Int) throws {
        guard major >= 3 else { return }
        guard imageBytes > 0, imageBytes <= kboot.count else { throw SandboxPatch.Error.notMachO }
        try patch(&kboot, Image(loaded: Array(kboot[0..<imageBytes])), major: major)
    }

    /// 3.0 to 3.1.3's prelink info names no sandbox kext; 3.2's does.
    static func needsSandboxPatch(_ image: Image, major: Int) -> Bool {
        SystemEdits.Cydia.substrateMajors.contains(major) && (major > 3 || image.kextLoadAddr() != nil)
    }

    private static func patch(_ kernel: inout [UInt8], _ image: Image, major: Int) throws {
        if major >= 7 { try RootMountPatch.locate(image).write(into: &kernel) }
        if major >= 10 {
            for at in try SetIDPatch.locate(image) { kernel[at + 2] = 0 }
            kernel = try [UInt8](A6TrustTable(kernel: Data(kernel)).trustingAll(in: Data(kernel)))
        }
        if needsSandboxPatch(image, major: major) {
            try SandboxPatch.write(SandboxPatch.locate(image), image, into: &kernel)
        }
        if major == 3, !image.contains("\0cs_enforcement_disable\0") {
            guard let at = image.symbol("_cs_invalid_page").flatMap({ image.addrToOff($0 & ~1) }),
                image.u16(at) & 0xFF00 == 0xB500
            else { throw FirmwareError(.unsupported, "the kernel's cs_invalid_page wasn't found") }
            kernel.replaceSubrange(at..<at + SandboxPatch.zero.count, with: SandboxPatch.zero)
        }
    }

    // MARK: - The real-iBoot kernelcache (k48, n72, n45, m68)

    /// The kernelcache `member` (`raw`) for a jailbroken device whose own iBoot loads it: patched, and back in its
    /// IMG3 re-encrypted with the component's key, so iBoot decrypts it as it does the stock one. `raw` itself for a
    /// version that needs no patch.
    static func jailbrokenKernelcache(_ c: Recipe.Context, member: String, raw: Data) throws -> Data {
        let k = try c.e.key(forPath: member)
        guard let ivHex = k.iv, let iv = Data(hex: ivHex), let key = Data(hex: k.key) else {
            throw FirmwareError(.keyMissing, "\(member): no key and IV to patch it with")
        }
        let plain = try Data(contentsOf: c.decFile("kernelcache.mach"))
        let major = Int(c.e.version.prefix { $0 != "." }) ?? 0
        return try rewrapKernelcache(original: raw, plaintextKernel: [UInt8](plain), iv: iv, key: key, major: major)
    }

    /// `jailbrokenKernelcache` for a device already prepared, whose kernelcache `raw` is on its volume and whose AES
    /// engine's table `blobs` (gid-blobs.bin: rows of KBAG, IV and key) has the key: nil for a table without it.
    static func jailbrokenKernelcache(raw: Data, blobs: Data, major: Int) throws -> Data? {
        // a KBAG's data: its state (1 production), the key's size in bits (128, or 256 on the iPad), the IV and key
        let bags = try IMG3.tagList(raw).filter { $0.magic == "KBAG" && $0.dataLength >= 40 }
        guard let tag = try bags.first(where: { try le32([UInt8](raw), $0.offset + 12) == 1 }) else { return nil }
        let size = 16 + Int(try le32([UInt8](raw), tag.offset + 16)) / 8
        guard [32, 48].contains(size), tag.dataLength >= 8 + size else { return nil }
        let start = raw.startIndex + tag.offset + 20
        let kbag = raw[start..<start + size]
        let row = stride(from: blobs.startIndex, to: blobs.endIndex - 2 * size + 1, by: 2 * size)
            .first { blobs[$0..<$0 + size].elementsEqual(kbag) }
        guard let row else { return nil }
        let (iv, key) = (Data(blobs[row + size..<row + size + 16]), Data(blobs[row + size + 16..<row + 2 * size]))
        let plain = try IMG3.kernel(raw, iv: iv, key: key).kernel
        return try rewrapKernelcache(original: raw, plaintextKernel: [UInt8](plain), iv: iv, key: key, major: major)
    }

    /// Patch the plaintext kernel, then put it back in the IMG3 the fsboot iBoot loads: complzss-wrap and re-encrypt
    /// with the component's own key so iBoot decrypts it through the same KBAG as the stock one, and rebuild the IMG3
    /// around the original's tags (TYPE/KBAG/SHSH/… unchanged). The patched iBoot does not check the signature.
    static func rewrapKernelcache(
        original raw: Data, plaintextKernel kernel: [UInt8], iv: Data, key: Data, major: Int
    ) throws -> Data {
        let patched = try apply(kernel, major: major)
        guard patched != kernel else { return raw }
        var payload = complzssWrap(patched)
        if payload.count % 16 != 0 { payload.append(contentsOf: repeatElement(0, count: 16 - payload.count % 16)) }
        let cipher = try AESCBC.crypt(Data(payload), iv: iv, key: key, decrypt: false)
        return try rebuildIMG3(raw, data: [UInt8](cipher))
    }

    /// The complzss container a decrypted kernelcache is (LZSS.complzss reads it back): "complzss", adler32, ulen,
    /// clen big-endian in a 0x180 header, the LZSS body after it.
    static func complzssWrap(_ kernel: [UInt8]) -> Data {
        let body = LZSS.compress(kernel)
        var h = [UInt8](repeating: 0, count: 0x180)
        h.replaceSubrange(0..<8, with: "complzss".utf8)
        func beAt(_ o: Int, _ v: UInt32) { for k in 0..<4 { h[o + k] = UInt8(truncatingIfNeeded: v >> (8 * (3 - k))) } }
        beAt(8, Adler32.checksum(Data(kernel)))
        beAt(12, UInt32(kernel.count))
        beAt(16, UInt32(body.count))
        return Data(h) + Data(body)
    }

    /// Rebuild an IMG3 with a new DATA payload, every other tag kept, the header sizes recomputed.
    static func rebuildIMG3(_ raw: Data, data newData: [UInt8]) throws -> Data {
        let d = [UInt8](raw)
        var body: [UInt8] = []
        var signedEnd = 0  // tags before SHSH are the signed area
        for t in try IMG3.tagList(d) {
            if t.magic == "DATA" {
                var tag = Array(d[t.offset..<t.offset + 4])  // file magic bytes, as stored
                tag += le(UInt32(12 + newData.count)) + le(UInt32(newData.count)) + newData
                body += tag
            } else {
                body += Array(d[t.offset..<t.offset + t.total])
            }
            if t.magic != "SHSH" && t.magic != "CERT" { signedEnd = body.count }
        }
        var out = Array(d[0..<IMG3.headerSize])
        putLE(&out, 4, UInt32(0x14 + body.count))  // fullSize
        putLE(&out, 8, UInt32(body.count))  // size without the header
        putLE(&out, 12, UInt32(signedEnd))  // signed area (tags up to SHSH)
        return Data(out + body)
    }

    private static func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private static func putLE(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        for k in 0..<4 { b[o + k] = UInt8(truncatingIfNeeded: v >> (8 * k)) }
    }
}

extension Image {
    fileprivate func contains(_ s: String) -> Bool { bytes.firstRange(of: Array(s.utf8)) != nil }
}

/// From 10.3 on mount_common makes every mount nosuid, / too: after it clears the flags a mount can change
/// (`and rN, #0xED8FFB01`), an `orr.w rA, rB, #8` (MNT_NOSUID), whose 8 becomes 0. Data still is: launchd asks for it.
enum SetIDPatch {
    static func locate(_ image: Image) throws -> [Int] {
        let b = image.bytes
        // movw rN, #0xFB01 and, just after it, movt rN, #0xED8F
        let masks = stride(from: 0, to: b.count - 64, by: 2).filter { o in
            image.u16(o) == 0xF64F && image.u16(o + 2) & 0xF0FF == 0x3001
                && stride(from: o + 4, through: o + 16, by: 2).contains {
                    image.u16($0) == 0xF6CE && image.u16($0 + 2) & 0xF0FF == 0x508F
                }
        }
        guard masks.count == 1 else {
            throw FirmwareError(.unsupported, "the kernel's mount flags mask was found \(masks.count) times, not once")
        }
        return stride(from: masks[0], to: masks[0] + 64, by: 2).filter {
            image.u16($0) & 0xFFF0 == 0xF040 && image.u16($0 + 2) & 0xF0FF == 0x0008
        }
    }
}

/// The kernel patch that lets a jailbroken device's launchd mount / read-write (its fstab's rw) from iOS 7 on, as the
/// jailbreaks' "remount" patch did: XNU's __mac_mount refuses the root volume unless the mount is read-only
/// (vfs_syscalls.c, SECURE_KERNEL: "Release kernels are not allowed to mount "/" as rw").
///
/// The check is the one place that tests a vnode's VROOT, then its mount's MNT_ROOTFS (0x4000, read as a byte: `tst
/// #0x40`), then the flags' MNT_RDONLY (1). Its last branch is patched: a `beq` to the refusal becomes a nop, a `bne`
/// past it is always taken.
enum RootMountPatch {
    enum Error: Swift.Error, CustomStringConvertible {
        case notFound(Int)
        var description: String {
            switch self {
            case .notFound(let n): "the kernel's refusal to mount / read-write was found \(n) times, not once"
            }
        }
    }

    struct Found {
        /// The branch's virtual address, its place in the file, and what goes there.
        let address: UInt32, offset: Int, patch: [UInt8]
        func write(into kernel: inout [UInt8]) {
            kernel.replaceSubrange(offset..<offset + patch.count, with: patch)
        }
    }

    static func locate(_ image: Image) throws -> Found {
        guard
            let text = image.segs.lazy.flatMap(\.sections).first(where: {
                $0.name == "__text" && $0.segment == "__TEXT"
            }),
            let start = image.addrToOff(text.addr), start + Int(text.size) <= image.bytes.count, text.size > 256
        else { throw Error.notFound(0) }
        /// `tst.w rN, #1`
        func testsOne(_ o: Int) -> Bool { image.u16(o) & 0xFFF0 == 0xF010 && image.u16(o + 2) == 0x0F01 }
        /// A conditional 16-bit branch's target.
        func target(_ o: Int) -> Int { o + 4 + 2 * Int(Int8(truncatingIfNeeded: image.u16(o))) }
        var found: [Found] = []
        for o in stride(from: start + 32, to: start + Int(text.size) - 64, by: 2) {
            // ldrb.w rA, [rB, #n] of mnt_flag's second byte (+0x3D through iOS 9, +0x39 and +0x41 on 10); tst.w rA, #0x40
            guard image.u16(o) & 0xFFF0 == 0xF890, [0x39, 0x3D, 0x41].contains(image.u16(o + 2) & 0xFFF),
                image.u16(o + 4) == 0xF010 | image.u16(o + 2) >> 12, image.u16(o + 6) == 0x0F40,
                stride(from: o - 26, to: o, by: 2).contains(where: testsOne)
            else { continue }
            // the root volume's path: past a beq, or where a bne goes (9.0)
            let root: Int
            switch image.u16(o + 8) & 0xFF00 {
            case 0xD000: root = o + 10
            case 0xD100: root = target(o + 8)
            default: continue
            }
            guard root >= start, root + 40 <= start + Int(text.size) else { continue }
            guard let readOnly = stride(from: root, to: root + 32, by: 2).first(where: testsOne) else {
                // 7.0's first beta turns the mount into an update (orr.w rN, rN, #MNT_UPDATE) and refuses nothing
                if stride(from: root, to: root + 16, by: 2).contains(where: {
                    image.u16($0) & 0xFFF0 == 0xF440 && image.u16($0 + 2) & 0xF0FF == 0x3080
                }), let address = image.offToAddr(root) {
                    found.append(Found(address: address, offset: root, patch: []))
                }
                continue
            }
            let at = readOnly + 4
            let branch = image.u16(at)
            let patch: [UInt8]
            if branch & 0xFF00 == 0xD100 {  // bne past the refusal: b, the same distance
                let distance = (target(at) - at - 4) / 2 & 0x7FF
                patch = [UInt8(distance & 0xFF), 0xE0 | UInt8(distance >> 8)]
            } else if branch & 0xFF00 == 0xD000 {  // beq to it: nop
                patch = [0x00, 0xBF]
            } else if branch & 0xFBC0 == 0xF000, image.u16(at + 2) & 0xD000 == 0x8000 {  // beq.w: nop; nop
                patch = [0x00, 0xBF, 0x00, 0xBF]
            } else {
                continue
            }
            guard let address = image.offToAddr(at) else { continue }
            found.append(Found(address: address, offset: at, patch: patch))
        }
        guard found.count == 1 else { throw Error.notFound(found.count) }
        return found[0]
    }
}
