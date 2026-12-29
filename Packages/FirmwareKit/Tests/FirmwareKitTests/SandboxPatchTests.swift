import Foundation
import Testing

@testable import FirmwareKit

/// The jailbreak sandbox patch (SandboxPatch): sb_evaluate located by the Seatbelt kext's "bad opcode" string, the
/// prologue patched to return allowed. Validated against real decrypted kernelcaches.
struct SandboxPatchTests {
    /// Locating and applying leaves exactly the four patch bytes changed, at a Thumb push{..,lr} prologue, and the
    /// result is stable (re-locating the patched kernel still points at the same prologue, now the patch bytes).
    static func check(_ kernel: [UInt8], _ label: String) throws {
        let found = try SandboxPatch.locate(kernel)
        var patched = kernel
        try SandboxPatch.write(found, Image(kernel), into: &patched)
        let changed = zip(kernel, patched).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        let img = try Image(patched)
        let o = try #require(img.addrToOff(found.address))
        let site = o..<o + found.patch.count
        #expect(Array(patched[site]) == found.patch, "\(label): the patch landed")
        #expect(changed.allSatisfy(site.contains), "\(label): only the patch site changed")
    }

    /// The verdict lets the execve hook switch profiles: an errno of 0 at +0, the hook's flag in the byte at +4, and
    /// r0 left as the result pointer. An empty action byte killed BTServer at every start on a jailbroken device.
    @Test func theVerdictCarriesTheProfileSwitchFlag() {
        #expect(SandboxPatch.patch(switchBit: 0x10) == [0x00, 0x21, 0x01, 0x60, 0x10, 0x21, 0x01, 0x71, 0x70, 0x47])
        #expect(SandboxPatch.patch(switchBit: 0x08).count == SandboxPatch.patchSize)
    }

    /// The flag is the single-bit test nearest each reference to the hook's message, and every reference must agree.
    @Test func theSwitchFlagIsTheTestBesideTheMessage() {
        let before = (address: UInt32(0x1000), bit: UInt8(0x10))
        let far = (address: UInt32(0x2000), bit: UInt8(0x40))
        #expect(SandboxPatch.switchBit(references: [0x1006], flagTests: [before, far]) == 0x10)  // 4.x/5.x
        #expect(SandboxPatch.switchBit(references: [0x0FFC], flagTests: [before, far]) == 0x10)  // 6.x/7.x
        #expect(SandboxPatch.switchBit(references: [0x1800], flagTests: [before, far]) == nil)  // none near
        #expect(SandboxPatch.switchBit(references: [], flagTests: [before]) == nil)
        #expect(SandboxPatch.switchBit(references: [0x1006, 0x2004], flagTests: [before, far]) == nil)  // disagree
    }

    /// A stopped device's Jailbreak patches the kernel inside kboot.bin as preparing it jailbroken does: for a stock
    /// base and the same row prepared jailbroken (LTM_SANDBOX_KBOOTS="stock.bin:jailbroken.bin"), the bytes match but
    /// for the boot-args. Opt-in, as no kernel is in the repository.
    @Test func aStoppedDevicesKBootMatchesAPreparedOne() throws {
        guard let pair = ProcessInfo.processInfo.environment["LTM_SANDBOX_KBOOTS"]?.split(separator: ":"),
            pair.count == 2
        else { return }
        var stock = [UInt8](try Data(contentsOf: URL(fileURLWithPath: String(pair[0]))))
        let jailbroken = [UInt8](try Data(contentsOf: URL(fileURLWithPath: String(pair[1]))))
        let t = stock.count - 24
        let bytes = Int(try le32(stock, t + 20))
        let args = Int(try le32(stock, t + 16)) - Int(try le32(stock, t + 8)) + 56
        let before = zip(stock, jailbroken).filter { $0 != $1 }.count
        try JailbreakKernel.applyLoaded(&stock, imageBytes: bytes, major: 4)
        let different = zip(stock, jailbroken).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        print(
            "kboot: \(before) bytes differed, \(different.count) now")
        #expect(different.allSatisfy { (args..<args + 256).contains($0) })
    }

    /// The iPod touch 2G's kernels (ARMv6) have the Seatbelt kext in ARM code: the function around the `ldrne` of the
    /// "bad opcode" literal gets the same verdict in ARM code, with the hook's flag from its `tst` and `ldreq`.
    @Test func anARMKextIsPatchedInARMCode() throws {
        var b = [UInt8](repeating: 0, count: 0x4000)
        func put(_ o: Int, _ words: UInt32...) {
            for (i, v) in words.enumerated() {
                for k in 0..<4 { b[o + 4 * i + k] = UInt8(truncatingIfNeeded: v >> (8 * k)) }
            }
        }
        func name(_ o: Int, _ s: String) { b.replaceSubrange(o..<o + s.utf8.count, with: s.utf8) }
        /// A Mach-O at `at` of one segment with one section.
        func image(_ at: Int, segment: String, section: String, address: UInt32, offset: UInt32, size: UInt32) {
            put(at, 0xFEED_FACE, 12, 0, 2, 1, 124, 0, 1, 124)
            name(at + 36, segment)
            put(at + 52, address, size, offset, size, 7, 7, 1, 0)
            name(at + 84, section)
            name(at + 100, segment)
            put(at + 116, address, size, offset)
        }
        // the kernel: the whole file at 0x80000000, its __info at 0x3000; the kext at 0x1000, its code at 0x2000
        image(0, segment: "__PRELINK_INFO", section: "__info", address: 0x8000_0000, offset: 0, size: 0x4000)
        put(116, 0x8000_3000, 0x400, 0x3000)
        image(0x1000, segment: "__TEXT", section: "__text", address: 0x8000_2000, offset: 0, size: 0x100)
        name(
            0x3000,
            "<key>CFBundleIdentifier</key><string>com.apple.security.sandbox</string>"
                + "<key>_PrelinkExecutableLoadAddr</key><integer size=\"32\">0x80001000</integer>")
        name(0x2200, "bad opcode")
        name(0x2220, SandboxPatch.switchMessage)
        put(0x2010, 0xE92D_40F0, 0xE28D_700C, 0xE352_0001, 0x159F_0010)  // push, add, cmp, ldrne r0, [pc, #0x10]
        put(0x2034, 0x8000_2200, 0x8000_2220)
        put(0x2040, 0xE92D_40F0, 0xE313_0008, 0x051F_6018)  // push, tst r3, #8, ldreq r6, [pc, #-0x18]
        let found = try SandboxPatch.locate(b)
        let patched = try JailbreakKernel.apply(b, major: 4)
        #expect(found.address == 0x8000_2010 && found.isARM && found.switchBit == 8)
        put(0x2010, 0xE3A0_1000, 0xE580_1000, 0xE3A0_1008, 0xE5C0_1004, 0xE12F_FF1E)
        #expect(patched == b)
    }

    /// A one-segment Mach-O of `size` bytes at 0x80000000, `words` put at their offsets.
    static func kernel(size: Int, text: Range<Int>, _ words: [(Int, [UInt16])]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: size)
        func put(_ o: Int, _ v: UInt32) { for k in 0..<4 { b[o + k] = UInt8(truncatingIfNeeded: v >> (8 * k)) } }
        for (i, v) in [0xFEED_FACE, 12, 0, 2, 1, 124, 0, 1, 124].enumerated() { put(4 * i, UInt32(v)) }
        b.replaceSubrange(36..<42, with: "__TEXT".utf8)
        for (i, v) in [0x8000_0000, size, 0, size, 7, 7, 1, 0].enumerated() { put(52 + 4 * i, UInt32(v)) }
        b.replaceSubrange(84..<90, with: "__text".utf8)
        b.replaceSubrange(100..<106, with: "__TEXT".utf8)
        for (i, v) in [0x8000_0000 + text.lowerBound, text.count, text.lowerBound].enumerated() {
            put(116 + 4 * i, UInt32(v))
        }
        for (at, halves) in words {
            for (i, h) in halves.enumerated() {
                b[at + 2 * i] = UInt8(truncatingIfNeeded: h)
                b[at + 2 * i + 1] = UInt8(h >> 8)
            }
        }
        return b
    }

    /// iOS 7's and later's refusal to mount / read-write, in each shape its compilers gave it: the branch after the test
    /// of MNT_RDONLY no longer refuses. None, or two, refuse the kernel.
    @Test func theRootMountsReadWrite() throws {
        // ldrb.w r0, [r6, #0x2c]; tst.w r0, #1; beq; ldr.w r0, [r6, #0x84]; ldrb.w r0, [r0, #n]; tst.w r0, #0x40
        func root(_ flags: UInt16) -> [UInt16] {
            [0xF896, 0x002C, 0xF010, 0x0F01, 0xD014, 0xF8D6, 0x0084, 0xF890, flags, 0xF010, 0x0F40]
        }
        let past: [UInt16] = [0xD008]
        let readOnly: [UInt16] = [0xF01B, 0x0F01]
        // the branch's offset from 0x1200, and the bytes there
        let shapes: [([(Int, [UInt16])], Int, [UInt8])] = [
            ([(0x1200, root(0x3D) + past + readOnly + [0xF001, 0x8022])], 28, [0x00, 0xBF, 0x00, 0xBF]),  // 7
            ([(0x1200, root(0x3D) + past + readOnly + [0xD103])], 28, [0x03, 0xE0]),  // 8, 9.1 on
            ([(0x1200, root(0x39) + past + readOnly + [0xD13B])], 28, [0x3B, 0xE0]),  // 10
            ([(0x1200, root(0x3D) + [0xD105]), (0x1224, readOnly + [0xD1AA])], 40, [0xAA, 0xE7])  // 9.0: out of line
        ]
        for (words, at, bytes) in shapes {
            var b = Self.kernel(size: 0x4000, text: 0x1000..<0x2000, words)
            let patched = try JailbreakKernel.apply(b, major: 7)
            b.replaceSubrange(0x1200 + at..<0x1200 + at + bytes.count, with: bytes)
            #expect(patched == b, "\(bytes)")
        }
        let twice = Self.kernel(
            size: 0x4000, text: 0x1000..<0x2000, [0x1200, 0x1400].map { ($0, shapes[1].0[0].1) })
        let none = Self.kernel(size: 0x4000, text: 0x1000..<0x2000, [])
        for kernel in [twice, none] {
            #expect(throws: RootMountPatch.Error.self) { try JailbreakKernel.apply(kernel, major: 7) }
        }
    }

    /// A kernel a patch of its version isn't found in is refused; 2.x's needs none.
    @Test func anUnknownKernelIsRefused() throws {
        let kernel = Self.kernel(size: 0x4000, text: 0x1000..<0x2000, [])
        for major in 3...10 { #expect(throws: (any Error).self) { try JailbreakKernel.apply(kernel, major: major) } }
        #expect(try JailbreakKernel.apply(kernel, major: 2) == kernel)
    }

    /// A kernel laid out by address maps each address to its place, not the file offset its load commands name.
    @Test func aLoadedImageMapsAddressesByLayout() throws {
        var b = [UInt8](repeating: 0, count: 0x4000)
        func put(_ o: Int, _ v: UInt32) { for k in 0..<4 { b[o + k] = UInt8(truncatingIfNeeded: v >> (8 * k)) } }
        put(0x1000, 0xFEED_FACE)
        put(0x1004, 12)
        put(0x1010, 1)  // ncmds
        put(0x1014, 56)
        put(0x101C, 1)  // LC_SEGMENT
        put(0x1020, 56)
        b.replaceSubrange(0x1024..<0x102A, with: Array("__TEXT".utf8))
        put(0x1034, 0x8000_1000)  // vmaddr
        put(0x1038, 0x2000)  // vmsize
        put(0x103C, 0x77)  // fileoff, which the layout ignores
        put(0x1040, 0x2000)  // filesize
        let image = try Image(loaded: b)
        #expect(image.addrToOff(0x8000_1000) == 0x1000)
        #expect(image.addrToOff(0x8000_2FFF) == 0x2FFF)
        #expect(image.offToAddr(0x2000) == 0x8000_2000)
        #expect(throws: SandboxPatch.Error.self) { try Image(loaded: [UInt8](repeating: 0, count: 0x2000)) }
    }

    /// Every decrypted kernelcache under LTM_SANDBOX_KERNELS (a directory tree of .mach files: the Decrypted cache's
    /// kernelcache.mach) takes the patches of its version (JailbreakKernel), one line each. Opt-in, as no kernel is in
    /// the repository; `swift test -c release -Xswiftc -enable-testing` goes through hundreds in a minute.
    @Test func everyCachedKernelTakesItsPatches() async {
        guard let root = ProcessInfo.processInfo.environment["LTM_SANDBOX_KERNELS"] else { return }
        let files =
            FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "mach" }.sorted { $0.path < $1.path } ?? []
        #expect(!files.isEmpty)
        await withTaskGroup(of: Void.self) { group in
            for file in files {
                group.addTask { Self.patchCached(file, name: String(file.path.dropFirst(root.count))) }
            }
        }
    }

    static func patchCached(_ file: URL, name: String) {
        do {
            let data = try Data(contentsOf: file, options: .alwaysMapped)
            let version = try #require(data.range(of: Data("Darwin Kernel Version ".utf8)))
            // Darwin 9: iPhone OS 2; 10: 3; 11 and 13: 4 to 6; 14 and 15: 7 to 9; 16: 10
            let darwin = Int(String(decoding: data[version.upperBound...].prefix { $0 != 0x2E }, as: UTF8.self)) ?? 0
            let major = darwin == 9 ? 2 : darwin < 14 ? 3 : darwin == 16 ? 10 : 7
            let kernel = [UInt8](data)
            _ = try JailbreakKernel.apply(kernel, major: major)
            var line = "OK \(name) Darwin \(darwin)"
            if major > 2, let f = try? SandboxPatch.locate(kernel) {
                try check(kernel, name)
                line +=
                    " sandbox=" + String(f.address, radix: 16)
                    + " switch=\(f.switchBit.map { String($0, radix: 16) } ?? "none")"
            }
            if major >= 7 {
                let f = try RootMountPatch.locate(Image(kernel))
                line += " mount=" + String(f.address, radix: 16) + ":" + f.patch.hexString
                if major == 10 { line += try " setid=\(SetIDPatch.locate(Image(kernel)).count)" }
            }
            print(line)
        } catch {
            print("MISS \(name) \(error)")
            Issue.record("\(name): \(error)")
        }
    }
}
