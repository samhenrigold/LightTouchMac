import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

struct ActivationTests {
    /// iOS 8 to 10: a daemon that asks ShouldHactivate and activates on its yes, in either release's words, gets the
    /// native cache's route with its bytes unchanged; one that only asks, or neither, gets none.
    @Test func nativeCachePlanNeedsTheDaemonsOwnShortCircuit() throws {
        let path = Activation.activationDaemons[0]
        for words in [
            "Short circuiting activation state to Activated",
            "Hactivation is enabled, short circuiting activation state to Activated."
        ] {
            let daemon = Data("ShouldHactivate\0\(words)\0".utf8)
            let plan = try #require(Activation.nativeGestaltPlan(component: daemon, path: path))
            #expect(plan.nativeCacheRequired == true && plan.component == path)
            #expect(plan.inputSHA256 == plan.outputSHA256 && plan.patch == nil && plan.dataArk == nil)
            #expect(plan.gestaltOverrides == ["a6vjPkzcRjrsXmniFsm0dg": true])
        }
        #expect(Activation.nativeGestaltPlan(component: Data("ShouldHactivate\0".utf8), path: path) == nil)
        #expect(Activation.nativeGestaltPlan(component: Data(), path: path) == nil)
    }

    /// 6.0's newer-baseband branch is found by the handler's name just after it, and becomes b.w with the same target;
    /// the same test elsewhere is not it, and twice, or in an executable that has the short circuit, it is refused.
    @Test func newerBasebandBranchIsFoundByTheHandlersName() throws {
        let name = 0x200
        /// bl; cmp r0, #1; bne.w; a few instructions; then the string at `name` in r1
        func test(at: Int, names: Bool = true) -> [UInt8] {
            let offset = name - (at + 20 + 4)
            func move(_ op: Int, _ value: Int) -> [UInt8] {
                let h = op | value >> 12 | (value >> 11 & 1) << 10
                let l = (value >> 8 & 7) << 12 | 1 << 8 | value & 0xff
                return [UInt8(h & 255), UInt8(h >> 8), UInt8(l & 255), UInt8(l >> 8)]
            }
            return [0x0a, 0xf0, 0x72, 0xf9, 0x01, 0x28, 0x40, 0xf0, 0x67, 0x83, 0x00, 0x20]
                + (names ? move(0xf240, offset & 0xffff) + move(0xf2c0, offset >> 16) + [0x79, 0x44] : [])
        }
        func lockdownd(_ tests: [(Int, [UInt8])], _ more: String = "") -> Data {
            var b = [UInt8](repeating: 0, count: 0x400)
            for (at, code) in tests { b.replaceSubrange(at..<(at + code.count), with: code) }
            let strings = Array("\0determine_activation_state_new\0\(more)".utf8)
            b.replaceSubrange((name - 1)..<(name - 1 + strings.count), with: strings)
            return Data(b)
        }
        let found = lockdownd([(0x40, test(at: 0x40)), (0x100, test(at: 0x100, names: false))])
        let patch = try #require(Activation.newerBasebandBranch(found))
        #expect(patch.offset == 0x46 && patch.original == Data([0x40, 0xf0, 0x67, 0x83]))
        #expect(patch.replacement == Data([0x00, 0xf0, 0x67, 0xbb]))  // b.w, the same 0x6ce on
        #expect(Activation.newerBasebandBranch(lockdownd([(0x40, test(at: 0x40)), (0x100, test(at: 0x100))])) == nil)
        #expect(
            Activation.newerBasebandBranch(
                lockdownd([(0x40, test(at: 0x40))], "Short circuiting activation state to Activated.")) == nil)
        #expect(Activation.newerBasebandBranch(Data()) == nil)
    }

    /// An iOS 9 beta's daemon: the older handler's question goes and every device takes that handler; the newer one's
    /// question and one elsewhere stay, and two in the handler are refused.
    @Test func factoryQuestionIsTheOlderHandlersOwn() throws {
        /// `questions`: where a "was it FactoryActivated?" is; the older handler's message is at 0x280, the
        /// newer one's at 0xb0, after the branch, and 0x140.
        func daemon(_ questions: [Int], deactivates: Bool = false) -> Data {
            var b = [UInt8](repeating: 0, count: 0x800)
            func word(_ at: Int, _ value: Int) {
                for i in 0..<4 { b[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
            for (at, value) in [
                (0, 0xfeed_face), (4, 12), (12, 2), (16, 2), (20, 112), (28, 1), (32, 56), (52, 0x4000), (56, 0x700),
                (64, 0x700), (84, 1), (88, 56), (108, 0x4700), (112, 0x100), (116, 0x700), (120, 0x100),
                (0x700 + 8, 0x4000 + 0x600)
            ] { word(at, value) }
            b.replaceSubrange(36..<42, with: "__TEXT".utf8)
            b.replaceSubrange(92..<98, with: "__DATA".utf8)
            /// movw, movt, add r1, pc: r1 takes `target`
            func take(_ at: Int, _ target: Int) {
                let offset = target - (at + 8 + 4)
                for (i, value) in [offset & 0xffff, offset >> 16 & 0xffff].enumerated() {
                    let h = (i == 0 ? 0xf240 : 0xf2c0) | value >> 12 | (value >> 11 & 1) << 10
                    word(at + 4 * i, h | ((value >> 8 & 7) << 12 | 1 << 8 | value & 0xff) << 16)
                }
                word(at + 8, 0x4479)
            }
            for (at, s) in [
                (0x5ff, "\0FactoryActivated\0"), (0x620, "\0determine_activation_state_new\0"),
                (0x650, "\0determine_activation_state_old\0")
            ] { b.replaceSubrange(at..<(at + s.utf8.count), with: s.utf8) }
            word(0xa4, 0xf972_f00a)  // bl; cmp r0, #1; bne.w
            word(0xa8, 0xf040_2801)
            word(0xac, 0x8367)
            take(0xb0, 0x621)
            take(0x140, 0x621)
            take(0x280, 0x651)
            if deactivates {
                b.replaceSubrange(0x680..<(0x680 + 37), with: "\0Failed to verify the AR - deleteing\0".utf8)
                word(0x340, 0xd019_2800)  // cmp r0, #0; beq 0x378
                take(0x378, 0x681)
            }
            for at in questions {
                take(at, 0x700)
                word(at + 10, 0xeee4_f078)  // blx CFEqual
                word(at + 14, 0xf000_2800)  // cmp r0, #0; beq.w
                word(at + 18, 0x819e)
            }
            return Data(b)
        }
        let patches = try #require(Activation.factoryQuestion(daemon([0x100, 0x200, 0x300])))
        #expect(patches.map(\.offset) == [0x210, 0xaa])
        #expect(patches[0].replacement == Data([0x00, 0xbf, 0x00, 0xbf]))
        #expect(patches[0].original == Data([0x00, 0xf0, 0x9e, 0x81]))
        #expect(patches[1].replacement == Data([0x00, 0xf0, 0x67, 0xbb]))
        #expect(Activation.factoryQuestion(daemon([0x100, 0x300])) == nil)
        // one that deactivates at its start without a record
        let started = try #require(Activation.factoryQuestion(daemon([0x200], deactivates: true)))
        #expect(started.map(\.offset) == [0x342, 0x210, 0xaa])
        #expect(started[0].replacement == Data([0x00, 0xbf]))
        #expect(Activation.factoryQuestion(daemon([0x1c0, 0x200])) == nil)
    }

    /// An iOS 10 beta's daemon: the property nothing sets answers yes; one that asks MobileGestalt is left alone.
    @Test func hactivationGetterIsFoundInTheMethodList() throws {
        func daemon(_ more: String = "", types: String = "c8@0:4") -> Data {
            var b = [UInt8](repeating: 0, count: 0x400)
            func word(_ at: Int, _ value: Int) {
                for i in 0..<4 { b[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
            word(0, 0xfeed_face)
            word(4, 12)
            word(12, 2)
            word(16, 1)
            word(20, 56)
            word(28, 1)  // LC_SEGMENT __TEXT at 0x4000
            word(32, 56)
            b.replaceSubrange(36..<42, with: "__TEXT".utf8)
            for (at, value) in [(52, 0x4000), (56, 0x400), (64, 0x400)] { word(at, value) }
            let strings =
                "\0should_hactivate\0\(types)\0should_hactivate\0short circuiting activation state to Activated.\0\(more)\0"
            b.replaceSubrange(0x200..<(0x200 + strings.utf8.count), with: strings.utf8)
            word(0x300, 0x4201)  // the selector alone
            for (i, value) in [0x4201, 0x4212, 0x4101].enumerated() { word(0x340 + 4 * i, value) }
            return Data(b)
        }
        let patch = try #require(Activation.hactivationGetter(daemon()))
        #expect(patch.offset == 0x100 && patch.replacement == Data([0x01, 0x20, 0x70, 0x47]))
        #expect(Activation.hactivationGetter(daemon("ShouldHactivate")) == nil)
        #expect(Activation.hactivationGetter(daemon(types: "v12@0:4c8")) == nil)
    }

    @Test func gestaltRouteRequiresTheNativeFirmwareCache() throws {
        let lockdownd = Data("ShouldHactivate\0Short circuiting activation state to Activated\0".utf8)
        let cache: [String: Any] = [
            "CacheVersion": "11A465", "CacheUUID": UUID().uuidString,
            "CacheData": Data([1, 2, 3]), "CacheExtra": ["Other": "keep"]
        ]
        func encode(_ p: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: p, format: .binary, options: 0)
        }
        let result = Activation.gestaltRoute(lockdownd: lockdownd, cache: try encode(cache), build: "11A465")
        #expect(result?.gestaltOverrides == ["a6vjPkzcRjrsXmniFsm0dg": true])
        #expect(result?.inputSHA256 == result?.outputSHA256)
        #expect(result?.dataArk == nil && result?.patch == nil)
        #expect(Activation.gestaltRoute(lockdownd: lockdownd, cache: try encode(cache), build: "12A365") == nil)
        for key in ["CacheVersion", "CacheUUID", "CacheData", "CacheExtra"] {
            var missing = cache
            missing.removeValue(forKey: key)
            #expect(Activation.gestaltRoute(lockdownd: lockdownd, cache: try encode(missing), build: "11A465") == nil)
        }
        #expect(Activation.gestaltRoute(lockdownd: Data(), cache: try encode(cache), build: "11A465") == nil)
    }

    private func u32(_ b: [UInt8], _ o: Int, big: Bool = true) -> Int {
        (0..<4).reduce(0) { $0 | Int(b[o + $1]) << (big ? 24 - 8 * $1 : 8 * $1) }
    }

    /// iOS 6: lockdownd naming the lockdown_cache domain and FactoryActivated gets the data route, unchanged.
    @Test func dataArkRoute() {
        let ld = Data("xx\0com.apple.mobile.lockdown_cache\0FactoryActivated\0".utf8)
        let r = Activation.dataArkRoute(lockdownd: ld)
        #expect(r?.dataArk == ["com.apple.mobile.lockdown_cache-ActivationState": "FactoryActivated"])
        #expect(r?.inputSHA256 == r?.outputSHA256 && r?.patch == nil)
        #expect(Activation.dataArkRoute(lockdownd: Data("com.apple.mobile.lockdown_cache\0".utf8)) == nil)
    }

    // Independently check every code-page hash and retained special blobs in real fixtures.
    @Test(.enabled(if: FixtureRequirements.corpusEnabled, "Firmware corpus test; set FK_TEST_CORPUS=1 to run"))
    func activationCorpus() throws {
        let corpus = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Developer/qemu-ios-files/activation-native/corpus-stock")
        guard FileManager.default.fileExists(atPath: corpus.path) else {
            try FixtureRequirements.missing(
                #"ActivationTests.swift: FileManager.default.fileExists(atPath: corpus.path)"#
            )
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: corpus.path)
        for name in names where name.hasSuffix(".lockdownd") {
            try Oracle.withTemp { dir in
                let target = dir.appendingPathComponent("lockdownd")
                try FileManager.default.copyItem(at: corpus.appendingPathComponent(name), to: target)
                try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: target.path)
                let before = [UInt8](try Data(contentsOf: target))
                let result = try Activation.run(on: target)
                let after = [UInt8](try Data(contentsOf: target))
                #expect(result.inputSHA256 != result.outputSHA256)
                let patch = try #require(result.patch)
                #expect(!patch.strategy.isEmpty && !patch.isa.isEmpty)
                #expect(patch.original != patch.replacement)
                #expect(Data(before[patch.offset..<(patch.offset + patch.original.count)]) == patch.original)
                #expect(Data(after[patch.offset..<(patch.offset + patch.replacement.count)]) == patch.replacement)
                if name.contains("9B206") {
                    #expect(patch.strategy == "development-activation-shortcut")
                    #expect(patch.original == Data([0x3f, 0xf4, 0x71, 0xaf]))
                    #expect(patch.replacement == Data([0, 0xbf, 0, 0xbf]))
                }
                if name.contains("9A5220p") {  // a pointer load (LDR immediate) between the log arguments
                    #expect(
                        patch.offset == 35502 && patch.original == Data([0x81, 0xd0])
                            && patch.replacement == Data([0, 0xbf])
                    )
                }
                #expect(
                    (try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?
                        .intValue == 0o751
                )
                if name.contains("4B1") {
                    #expect(MachOSignature.codeSignature(in: Data(after)) == nil)
                    #expect(throws: ActivationFailure.self) { try Activation.run(on: target) }
                    #expect(try Data(contentsOf: target) == Data(after))
                    return
                }
                let start = try #require(MachOSignature.codeSignature(in: Data(after))).offset
                let count = u32(after, start + 8)
                for index in 0..<count {
                    let type = u32(after, start + 12 + index * 8)
                    #expect(type != 0x10000)
                    let blob = start + u32(after, start + 16 + index * 8)
                    let length = u32(after, blob + 4)
                    if type == 0 || (0x1000...0x1005).contains(type) {
                        #expect(u32(after, blob + 12) & 2 == 2)
                        let hashOffset = u32(after, blob + 16)
                        let special = u32(after, blob + 24)
                        let slots = u32(after, blob + 28)
                        let limit = u32(after, blob + 32)
                        let size = Int(after[blob + 36])
                        let page = 1 << Int(after[blob + 39])
                        #expect(
                            after[(blob + hashOffset - special * size)..<(blob + hashOffset)]
                                == before[(blob + hashOffset - special * size)..<(blob + hashOffset)]
                        )
                        for slot in 0..<slots {
                            let bytes = Data(after[(slot * page)..<min(limit, (slot + 1) * page)])
                            let digest =
                                after[blob + 37] == 1
                                ? Array(Insecure.SHA1.hash(data: bytes)) : Array(SHA256.hash(data: bytes))
                            #expect(
                                Array(
                                    after[(blob + hashOffset + slot * size)..<(blob + hashOffset + (slot + 1) * size)]
                                ) == digest
                            )
                        }
                    } else {
                        #expect(after[blob..<(blob + length)] == before[blob..<(blob + length)])
                    }
                }
                #expect(throws: ActivationFailure.self) { try Activation.run(on: target) }
                #expect(try Data(contentsOf: target) == Data(after))
            }
        }
    }

    /// 1.0 (1A543a): no strategy before this one matched; the no-record initializer is conditional code
    /// (cmp; moveq brick,#1; ldreq state,=Unactivated; ...; beq store). Only it changes.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: Self.lockdownd10.path), "needs the 1A543a lockdownd"))
    func iPhone10() throws {
        try Oracle.withTemp { dir in
            let target = dir.appendingPathComponent("lockdownd")
            try FileManager.default.copyItem(at: Self.lockdownd10, to: target)
            let before = try Data(contentsOf: target)
            let patch = try #require(try Activation.run(on: target).patch)
            #expect(
                patch.strategy == "conditional-no-record-initializer" && patch.isa == "arm" && patch.offset == 0x90a4
            )
            #expect(patch.original == Data([0x01, 0xa0, 0xa0, 0x03, 0x3c, 0x53, 0x9f, 0x05]))
            // moveq r10,#0; ldreq r5,=Activated
            #expect(patch.replacement == Data([0x00, 0xa0, 0xa0, 0x03, 0x44, 0x53, 0x9f, 0x05]))
            let after = try Data(contentsOf: target)
            #expect(after.count == before.count && zip(before, after).filter { $0 != $1 }.count == 2)
            #expect(throws: ActivationFailure.self) { try Activation.run(on: target) }
        }
    }
    static let lockdownd10 = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Developer/qemu-ios-files/m68/m68_10/lockdownd.copy")

    @Test func olderPreparationRecordsRemainReadable() throws {
        let old = Data(#"{"inputSHA256":"input","outputSHA256":"output"}"#.utf8)
        let result = try JSONDecoder().decode(Activation.Result.self, from: old)
        #expect(result.patch == nil)
        #expect(result.inputSHA256 == "input")
    }

    /// A 32-bit Mach-O of 512 bytes signed over its first page (256 bytes, code from offset 44 free): a SHA-1 code
    /// directory at `cd`, a requirements blob at 364, an entitlements blob at 380 and a CMS slot.
    static let cd = 292
    static func syntheticMachO() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 512)
        func put(_ offset: Int, _ value: UInt32, big: Bool = true) {
            for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (big ? 24 - i * 8 : i * 8)) }
        }
        put(0, 0xfeed_face, big: false)
        put(16, 1, big: false)
        put(20, 16, big: false)
        put(28, 0x1d, big: false)
        put(32, 16, big: false)
        put(36, 256, big: false)
        put(40, 256, big: false)
        put(256, 0xfade_0cc0)
        put(260, 140)
        put(264, 3)
        put(268, 0)
        put(272, 36)
        put(276, 5)
        put(280, 108)
        put(284, 0x10000)
        put(288, 124)
        put(cd, 0xfade_0c02)
        put(cd + 4, 72)
        put(cd + 8, 0x20001)
        put(cd + 16, 52)
        put(cd + 20, 44)
        put(cd + 28, 1)
        put(cd + 32, 256)
        bytes[cd + 36] = 20
        bytes[cd + 37] = 1
        bytes[cd + 39] = 12
        put(364, 0xfade_7171)
        put(368, 16)
        put(380, 0xfade_0b01)
        put(384, 16)
        return bytes
    }

    @Test func activationSignsSyntheticMachO() throws {
        var bytes = Self.syntheticMachO()
        let cd = Self.cd
        let output = [UInt8](try Activation.signed(Data(bytes)))
        #expect(u32(output, 264) == 2)
        #expect(u32(output, cd + 12) == 2)
        #expect(Array(output[(cd + 52)..<(cd + 72)]) == Array(Insecure.SHA1.hash(data: Data(bytes[0..<256]))))
        #expect(output[364..<380] == bytes[364..<380])
        // Invalid signing layouts fail rather than guessing at page mappings.
        bytes[cd + 39] = 0
        #expect(throws: ActivationFailure.self) { try Activation.signed(Data(bytes)) }
    }

    @Test func activationRejectsMalformedSignatures() throws {
        for length in [0, 27, 28, 128] {
            #expect(throws: ActivationFailure.self) { try Activation.signed(Data(repeating: 0, count: length)) }
        }
    }

    @Test func metadataSigningPreservesOnlyAnEmptyCMSWrapper() throws {
        var bytes = Self.syntheticMachO()
        #expect(throws: ActivationFailure.self) {
            try Activation.signed(Data(bytes), preservingEmptyCMS: true)
        }
        // The fixture's CMS slot points at 380; reduce its blob to an empty
        // wrapper, matching the native metadata image's representation.
        bytes[387] = 8
        let output = [UInt8](try Activation.signed(Data(bytes), preservingEmptyCMS: true))
        #expect(u32(output, 264) == 3)
        #expect(output[268..<292] == bytes[268..<292])
        #expect(output[380..<388] == bytes[380..<388])
        #expect(try Activation.signed(Data(output), preservingEmptyCMS: true) == Data(output))
        #expect(u32([UInt8](try Activation.signed(Data(bytes))), 264) == 2)
    }
}
