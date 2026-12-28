// SandboxPatch: the kernel patch a jailbroken device carries so Mobile Substrate's launcher, which inserts
// /Library/MobileSubstrate/MobileSubstrate.dylib into every job through DYLD_INSERT_LIBRARIES, does not get the
// inserted library's read denied inside a built-in sandbox profile (MobileSafari, MobileMail): the Seatbelt
// sandbox kext's sb_evaluate is made to allow (return 0), as the era's untethers patched it, so a sandboxed
// process may read the dylib dyld inserts. Applied only when the device is prepared jailbroken, to the decrypted
// kernelcache the boot runs: the kboot boards bake the patched Mach-O into kboot.bin; the iBoot board installs it
// as the kernelcache the fsboot chain loads.
//
// sb_evaluate is located by byte pattern, not a fixed offset: the Seatbelt kext's "bad opcode" string (the profile
// interpreter's bad-opcode report, inside sb_evaluate) is found, its reference in the kext text walked for (both
// the 4.x/5.x absolute literal-pool form and the 6.x/7.x PC-relative ldr/add form), and the function it sits in is
// taken as the Thumb push{..,lr} prologue nearest before it, which becomes the allow in `patch`. The ARMv6 kernels'
// kext is ARM code, not Thumb: the same function, found and patched the same way in it (`locateARM`).

import BinaryParsing
import Foundation

public enum SandboxPatch {
    /// Return "allowed" at once, writing the decision the caller reads back. sb_evaluate returns its verdict through
    /// the caller's `result` struct (r0 on entry, returned in r0): an errno at +0 (0 = allow) and an action byte at +4,
    /// whose `switchBit` lets the execve hook move a sandboxed process into the exec'd program's own profile. A bare
    /// `return 0` left that struct unwritten and the sandboxed daemons faulted. So: `movs r1,#0; str r1,[r0];
    /// movs r1,#switchBit; strb r1,[r0,#4]; bx lr`.
    static func patch(switchBit: UInt8) -> [UInt8] {
        [0x00, 0x21, 0x01, 0x60, switchBit, 0x21, 0x01, 0x71, 0x70, 0x47]
    }
    static let patchSize = 10
    /// `patch` in ARM code: mov r1, #0; str r1, [r0]; mov r1, #switchBit; strb r1, [r0, #4]; bx lr.
    static func patchARM(switchBit: UInt8) -> [UInt8] {
        [0xE3A0_1000, 0xE580_1000, 0xE3A0_1000 | UInt32(switchBit), 0xE5C0_1004, 0xE12F_FF1E].flatMap(le)
    }

    /// The execve hook's report when a sandboxed process may not switch to the exec'd program's own profile. BTServer
    /// runs BlueTool that way, so without the flag this message's test wants, BTServer was killed at every start of a
    /// jailbroken device and launchd restarted it all session.
    static let switchMessage = "already in a sandbox, unable to switch to: "

    /// The flag the hook tests: the single-bit `tst.w`/`ands.w` nearest each reference to its message, which sits just
    /// before the literal load (4.x/5.x: `tst.w; it eq; ldreq`) or just after `add rD, pc` (6.x/7.x); nil unless
    /// every reference agrees.
    static func switchBit(references: [UInt32], flagTests: [(address: UInt32, bit: UInt8)]) -> UInt8? {
        let bits = references.compactMap { r in
            flagTests.filter { $0.address &+ 12 >= r && $0.address <= r &+ 8 }
                .min { abs(Int64($0.address) - Int64(r)) < abs(Int64($1.address) - Int64(r)) }?.bit
        }
        guard let bit = bits.first, bits.allSatisfy({ $0 == bit }) else { return nil }
        return bit
    }

    public struct Found: Sendable {
        /// The virtual address of sb_evaluate's prologue (the patch site).
        public let address: UInt32
        /// The bytes there before the patch (a push{..,lr} prologue), for the record.
        public let original: [UInt8]
        /// The action flag the execve hook tests before a sandboxed process may switch profiles on exec; nil on a
        /// kernel where that test isn't found, which still gets the allow, without the switch.
        public let switchBit: UInt8?
        /// The function is ARM code (ARMv6), not Thumb.
        public var isARM = false
        var patch: [UInt8] {
            isARM ? SandboxPatch.patchARM(switchBit: switchBit ?? 0) : SandboxPatch.patch(switchBit: switchBit ?? 0)
        }
    }

    public enum Error: Swift.Error, CustomStringConvertible {
        case notMachO, noSandboxKext, noKextText, noString, noReference, noPrologue, badPatchSite
        public var description: String {
            switch self {
            case .notMachO: return "not a 32-bit Mach-O kernelcache"
            case .noSandboxKext: return "no com.apple.security.sandbox kext in the prelink info"
            case .noKextText: return "the sandbox kext has no __text"
            case .noString: return "the sandbox kext has no \"bad opcode\" string (sb_evaluate's report)"
            case .noReference: return "no reference to the \"bad opcode\" string in the kext text"
            case .noPrologue: return "no push{..,lr} prologue before the reference"
            case .badPatchSite: return "the patch site is not a push{..,lr} prologue"
            }
        }
    }

    /// Locate sb_evaluate in a decrypted, decompressed kernelcache Mach-O. Throws when the kernel has no Seatbelt
    /// kext (iOS before the prelinked sandbox) or the pattern does not resolve.
    public static func locate(_ kernel: [UInt8]) throws -> Found { try locate(Image(kernel)) }

    static func locate(_ img: Image) throws -> Found {
        let kernel = img.bytes
        guard let klo = img.kextLoadAddr() else { throw Error.noSandboxKext }
        guard let (taddr, tsize) = img.kextText(klo) else { throw Error.noKextText }
        guard let so = img.findCString("bad opcode"), let saddr = img.offToAddr(so) else { throw Error.noString }
        let switchAddress = img.findCString(switchMessage).flatMap { img.offToAddr($0) }
        guard let toff = img.addrToOff(taddr), toff + Int(tsize) <= kernel.count else { throw Error.noKextText }

        // Resilient Thumb walk of the kext text: collect push{..,lr} prologues and references to saddr.
        var prologues: [UInt32] = []
        var refs: [UInt32] = []
        var switchRefs: [UInt32] = []
        var flagTests: [(address: UInt32, bit: UInt8)] = []  // tst.w / ands.w rN, #single bit
        var regWord: [Int: UInt32] = [:]  // register -> last pc-relative word loaded
        var pos = 0
        while pos + 1 < tsize {
            let at = toff + pos
            let addr = taddr &+ UInt32(pos)
            let hw1 = img.u16(at)
            let len = (hw1 & 0xF800) >= 0xE800 ? 4 : 2
            if len == 4 && pos + 3 >= tsize { break }
            let hw2 = len == 4 ? img.u16(at + 2) : 0

            if len == 2, hw1 & 0xFE00 == 0xB400, hw1 & 0x0100 != 0 {
                prologues.append(addr)  // push {.., lr}
            } else if len == 4, hw1 == 0xE92D, hw2 & 0x4000 != 0 {
                prologues.append(addr)  // push.w {.., lr}
            } else if len == 2, hw1 & 0xF800 == 0x4800 {
                // ldr rT, [pc, #imm]  (T1)
                let rt = Int((hw1 >> 8) & 7)
                let base = (addr &+ 4) & ~3
                let la = base &+ UInt32((hw1 & 0xFF)) &* 4
                reference(img, la: la, saddr: saddr, rt: rt, at: addr, regWord: &regWord, refs: &refs)
                literal(img, la: la, target: switchAddress, at: addr, refs: &switchRefs)
            } else if len == 4, hw1 & 0xFF7F == 0xF85F {
                // ldr.w rT, [pc, #imm12]  (T2)
                let rt = Int((hw2 >> 12) & 0xF)
                let base = (addr &+ 4) & ~3
                let imm = UInt32(hw2 & 0xFFF)
                let la = (hw1 & 0x0080) != 0 ? base &+ imm : base &- imm
                reference(img, la: la, saddr: saddr, rt: rt, at: addr, regWord: &regWord, refs: &refs)
                literal(img, la: la, target: switchAddress, at: addr, refs: &switchRefs)
            } else if len == 2, hw1 & 0xFF78 == 0x4478 {
                // add rD, pc  (Rm == pc): resolve a PC-relative delta loaded earlier (sb_evaluate's string: r0-r7 only)
                let rd = Int((hw1 & 7) | (hw1 >> 4 & 8))
                if let w = regWord[rd] {
                    let resolved = addr &+ 4 &+ w
                    if resolved == saddr, rd < 8 { refs.append(addr) }
                    if resolved == switchAddress { switchRefs.append(addr) }
                }
            } else if len == 4, hw1 & 0xFBF0 == 0xF010, hw1 & 0x0400 == 0, hw2 & 0xF000 == 0 {
                // tst.w / ands.w rN, #imm8 (i = imm3 = 0): a flag test
                let imm = UInt8(hw2 & 0xFF)
                if imm.nonzeroBitCount == 1 { flagTests.append((addr, imm)) }
            }
            pos += len
        }
        guard let x = refs.min() else {
            return try locateARM(
                img, text: taddr..<(taddr &+ tsize), offset: toff, saddr: saddr, switchAddress: switchAddress)
        }
        guard let entry = prologues.filter({ $0 <= x }).max() else { throw Error.noPrologue }
        guard let eo = img.addrToOff(entry), eo + patchSize <= kernel.count else { throw Error.noPrologue }
        let orig = Array(kernel[eo..<eo + 4])
        // A real prologue: push {..,lr} (0xB5xx) or push.w {..,lr} (0xE92D, lr bit set).
        let hw = UInt16(orig[0]) | UInt16(orig[1]) << 8
        let isPush16 = hw & 0xFE00 == 0xB400 && hw & 0x0100 != 0
        let isPush32 = hw == 0xE92D && (UInt16(orig[2]) | UInt16(orig[3]) << 8) & 0x4000 != 0
        guard isPush16 || isPush32 else { throw Error.badPatchSite }
        return Found(
            address: entry, original: orig,
            switchBit: switchBit(references: switchRefs, flagTests: flagTests)
        )
    }

    /// `locate` in ARM code: `ldr rT, [pc, #imm]` of the strings' literals (conditional ones too), `push {.., lr}`
    /// prologues, and `tst rN, #bit` for the flag.
    private static func locateARM(
        _ img: Image, text: Range<UInt32>, offset: Int, saddr: UInt32, switchAddress: UInt32?
    ) throws -> Found {
        var refs: [UInt32] = []
        var switchRefs: [UInt32] = []
        var prologues: [UInt32] = []
        var flagTests: [(address: UInt32, bit: UInt8)] = []
        for addr in stride(from: text.lowerBound, to: text.upperBound &- 3, by: 4) {
            let word = img.u32(offset + Int(addr - text.lowerBound))
            if word & 0xFFFF_4000 == 0xE92D_4000 {
                prologues.append(addr)
            } else if word & 0x0F7F_0000 == 0x051F_0000 {
                let imm = word & 0xFFF
                let la = word & 1 << 23 != 0 ? addr &+ 8 &+ imm : addr &+ 8 &- imm
                literal(img, la: la, target: saddr, at: addr, refs: &refs)
                literal(img, la: la, target: switchAddress, at: addr, refs: &switchRefs)
            } else if word & 0xFFF0_FF00 == 0xE310_0000, UInt8(word & 0xFF).nonzeroBitCount == 1 {
                flagTests.append((addr, UInt8(word & 0xFF)))
            }
        }
        guard let x = refs.min() else { throw Error.noReference }
        guard let entry = prologues.last(where: { $0 <= x }), let eo = img.addrToOff(entry),
            eo + patchARM(switchBit: 0).count <= img.bytes.count
        else { throw Error.noPrologue }
        return Found(
            address: entry, original: Array(img.bytes[eo..<eo + 4]),
            switchBit: switchBit(references: switchRefs, flagTests: flagTests), isARM: true)
    }

    /// Apply the patch in place, returning the patched kernelcache and where it landed.
    public static func apply(_ kernel: [UInt8]) throws -> (kernel: [UInt8], found: Found) {
        let found = try locate(kernel)
        var out = kernel
        guard let o = try Image(kernel).addrToOff(found.address), o + found.patch.count <= out.count else {
            throw Error.badPatchSite
        }
        out.replaceSubrange(o..<o + found.patch.count, with: found.patch)
        return (out, found)
    }

    /// Apply the patch inside a kboot.bin, whose `0..<imageBytes` is the kernel laid out by address (KBoot.build), for a
    /// stopped device being jailbroken: preparation patches the Mach-O before that layout, and the Mach-O is gone by now.
    public static func applyLoaded(_ kboot: inout [UInt8], imageBytes: Int) throws -> Found {
        guard imageBytes > 0, imageBytes <= kboot.count else { throw Error.notMachO }
        let img = try Image(loaded: Array(kboot[0..<imageBytes]))
        let found = try locate(img)
        guard let o = img.addrToOff(found.address), o + found.patch.count <= imageBytes else {
            throw Error.badPatchSite
        }
        kboot.replaceSubrange(o..<o + found.patch.count, with: found.patch)
        return found
    }

    // MARK: - The real-iBoot kernelcache (k48, n72)

    /// The kernelcache `member` (`raw`) for a jailbroken device whose own iBoot loads it: sandbox-patched, and back in
    /// its IMG3 re-encrypted with the component's key, so iBoot decrypts it as it does the stock one. An unresolved
    /// kernel stays the stock one (nil); the recipe's sandbox-patch fit records it.
    static func jailbrokenKernelcache(_ c: Recipe.Context, member: String, raw: Data) throws -> Data? {
        let k = try c.e.key(forPath: member)
        guard let ivHex = k.iv, let iv = Data(hex: ivHex), let key = Data(hex: k.key),
            let plain = try? Data(contentsOf: c.decFile("kernelcache.mach")),
            let patched = try? rewrapKernelcache(original: raw, plaintextKernel: [UInt8](plain), iv: iv, key: key)
        else { return nil }
        c.log(
            "[sandbox] kernelcache re-wrapped with sb_evaluate patched at 0x\(String(patched.found.address, radix: 16))"
        )
        return patched.img3
    }

    /// `jailbrokenKernelcache` for a device already prepared, whose kernelcache `raw` is on its volume and whose AES
    /// engine's table `blobs` (gid-blobs.bin: rows of KBAG, IV and key) has the key: nil for a kernel the patch doesn't
    /// resolve on, or a table without it.
    static func jailbrokenKernelcache(raw: Data, blobs: Data) throws -> Data? {
        // the iPad's has a development KBAG after the production one, both AES-256
        let kbags = try IMG3.tagList(raw).filter { $0.magic == "KBAG" }.compactMap {
            try N72Board.productionKBAG(raw, $0, name: "kernelcache")
                ?? N72Board.productionKBAG(raw, $0, name: "kernelcache", bits: 256)
        }
        guard let kbag = kbags.first else { return nil }
        let size = kbag.count
        let row = stride(from: blobs.startIndex, to: blobs.endIndex, by: 2 * size)
            .first { blobs[$0...].prefix(size).elementsEqual(kbag) && blobs.endIndex - $0 >= 2 * size }
        guard let row else { return nil }
        let (iv, key) = (Data(blobs[row + size..<row + size + 16]), Data(blobs[row + size + 16..<row + 2 * size]))
        let plain = try LZSS.complzss(IMG3.decrypt(raw, iv: iv, key: key))
        return try? rewrapKernelcache(original: raw, plaintextKernel: [UInt8](plain), iv: iv, key: key).img3
    }

    /// Patch the plaintext kernel, then put it back in the IMG3 the fsboot iBoot loads: complzss-wrap and re-encrypt
    /// with the component's own key so iBoot decrypts it through the same KBAG as the stock one, and rebuild the IMG3
    /// around the original's tags (TYPE/KBAG/SHSH/… unchanged). The patched iBoot does not check the signature.
    public static func rewrapKernelcache(
        original raw: Data, plaintextKernel kernel: [UInt8], iv: Data, key: Data
    ) throws -> (img3: Data, found: Found) {
        let patched = try apply(kernel)
        var payload = complzssWrap(patched.kernel)
        if payload.count % 16 != 0 { payload.append(contentsOf: repeatElement(0, count: 16 - payload.count % 16)) }
        let cipher = try AESCBC.crypt(Data(payload), iv: iv, key: key, decrypt: false)
        return (try rebuildIMG3(raw, data: [UInt8](cipher)), patched.found)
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

    /// A literal-pool word at `la` that is `target`'s address: a reference to it from `at`.
    private static func literal(_ img: Image, la: UInt32, target: UInt32?, at: UInt32, refs: inout [UInt32]) {
        guard let target, let lo = img.addrToOff(la), lo + 4 <= img.bytes.count, img.u32(lo) == target else { return }
        refs.append(at)
    }

    private static func reference(
        _ img: Image, la: UInt32, saddr: UInt32, rt: Int, at: UInt32, regWord: inout [Int: UInt32], refs: inout [UInt32]
    ) {
        guard let lo = img.addrToOff(la), lo + 4 <= img.bytes.count else { return }
        let w = img.u32(lo)
        if w == saddr {
            refs.append(at)  // absolute literal-pool reference (4.x/5.x)
        } else {
            regWord[rt] = w  // a delta, to be resolved by a later add rD, pc (6.x/7.x)
        }
    }
}

/// A read view over the kernelcache Mach-O (MachO.load): outer segments for address<->offset, the prelink info, and
/// the kext Mach-O's own __text.
struct Image {
    let bytes: [UInt8]
    let segs: [MachO.Segment]

    init(_ b: [UInt8]) throws {
        guard let load = try? parsing(b, "kernelcache", { s in try MachO.load(&s) }), load.cputype == 12 else {
            throw SandboxPatch.Error.notMachO
        }
        bytes = b
        segs = load.segments
    }

    /// A kernel laid out by address (KBoot.build): its header on a page near the start, each segment at its vmaddr less
    /// the kernel's base, so the file offsets its load commands name no longer hold.
    init(loaded b: [UInt8]) throws {
        let header = stride(from: 0, to: min(b.count, 0x10000), by: 0x1000).first { at in
            at + 8 <= b.count && Array(b[at..<at + 4]) == [0xCE, 0xFA, 0xED, 0xFE] && b[at + 4] == 12
        }
        guard let header,
            let load = try? parsing(
                b, "kernel",
                { s in
                    try s.seek(toAbsoluteOffset: header)
                    return try MachO.load(&s)
                }),
            let lowest = load.segments.filter({ $0.vmsize > 0 && $0.vmaddr > 0 }).map(\.vmaddr).min()
        else { throw SandboxPatch.Error.notMachO }
        let base = lowest & 0xF000_0000
        bytes = b
        segs = load.segments.compactMap { segment in
            guard segment.vmaddr >= base, segment.vmsize > 0 else { return nil }
            var flat = segment
            flat.fileoff = segment.vmaddr &- base
            flat.filesize = min(segment.filesize, segment.vmsize)
            guard Int(flat.fileoff) + Int(flat.filesize) <= b.count else { return nil }
            flat.sections = segment.sections.map { section in
                var moved = section
                moved.offset = section.addr &- base
                return moved
            }
            return flat
        }
    }

    /// The Thumb halfword at `o`, which the caller has kept within the kext text it checked against the file.
    func u16(_ o: Int) -> UInt16 { UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }

    func addrToOff(_ a: UInt32) -> Int? {
        for s in segs where a >= s.vmaddr && a < s.vmaddr &+ s.vmsize && (a &- s.vmaddr) < s.filesize {
            return Int(s.fileoff &+ (a &- s.vmaddr))
        }
        return nil
    }
    func offToAddr(_ o: Int) -> UInt32? {
        for s in segs where o >= Int(s.fileoff) && o < Int(s.fileoff) + Int(s.filesize) {
            return s.vmaddr &+ UInt32(o - Int(s.fileoff))
        }
        return nil
    }

    func findCString(_ s: String) -> Int? {
        let needle = [UInt8]((s + "\0").utf8)
        guard let r = bytes.firstRange(of: needle) else { return nil }
        return r.lowerBound
    }

    /// The load address of the kext `bundle`, the first text of __PRELINK_INFO to have it (`>…<`: its own identifier, not
    /// another's dependency on it): the _PrelinkExecutableLoadAddr in the same kext dict as the bundle id. The key sits ahead of the id on 5.x-7.x but after it on 4.x, so take the
    /// occurrence nearest the id (its own dict's) rather than the last one before it (which on 4.x is the prior kext's).
    func kextLoadAddr(_ bundle: String = "com.apple.security.sandbox") -> UInt32? {
        guard
            let section = segs.lazy.flatMap(\.sections).first(where: {
                $0.name == "__info" && $0.segment == "__PRELINK_INFO"
            })
        else { return nil }
        let lo = min(Int(section.offset), bytes.count)
        let info = String(decoding: bytes[lo..<min(bytes.count, lo + Int(section.size))], as: UTF8.self)
        guard let idRange = info.range(of: bundle) else { return nil }
        let anchor = idRange.lowerBound
        let key = "_PrelinkExecutableLoadAddr</key><integer"
        var before: (Range<String.Index>, UInt32)?  // last occurrence before the id
        var after: (Range<String.Index>, UInt32)?  // first occurrence at or after the id
        var search = info.startIndex
        while let k = info.range(of: key, range: search..<info.endIndex) {
            if let gt = info.range(of: ">", range: k.upperBound..<info.endIndex),
                let lt = info.range(of: "<", range: gt.upperBound..<info.endIndex)
            {
                let hex = info[gt.upperBound..<lt.lowerBound].trimmingCharacters(in: .whitespaces)
                if hex.hasPrefix("0x"), let v = UInt32(hex.dropFirst(2), radix: 16) {
                    if k.lowerBound < anchor { before = (k, v) } else if after == nil { after = (k, v) }
                }
            }
            search = k.upperBound
        }
        guard let before else { return after?.1 }
        guard let after else { return before.1 }
        let distBefore = info.distance(from: before.0.upperBound, to: anchor)
        let distAfter = info.distance(from: anchor, to: after.0.lowerBound)
        return distBefore <= distAfter ? before.1 : after.1
    }

    /// The kext Mach-O's own __text (addr, size) given its load address.
    func kextText(_ kaddr: UInt32) -> (UInt32, UInt32)? {
        guard let koff = addrToOff(kaddr),
            let kext = try? parsing(
                bytes, "sandbox kext",
                { s in
                    try s.seek(toAbsoluteOffset: koff)
                    return try MachO.load(&s)
                }),
            let text = kext.segments.lazy.flatMap(\.sections).first(where: { $0.name == "__text" })
        else { return nil }
        return (text.addr, text.size)
    }
}
