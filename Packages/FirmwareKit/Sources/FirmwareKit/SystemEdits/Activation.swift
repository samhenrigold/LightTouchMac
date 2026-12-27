import BinaryParsing
import CActivation
import CryptoKit
import Foundation

public struct ActivationFailure: Error, CustomStringConvertible, Sendable {
    public let code = "activation_failed"
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { "\(code): \(message)" }
}

/// An unconditional part of preparing a new device. No executable or strategy is supplied by callers.
public enum Activation {
    public struct Result: Sendable, Equatable, Codable {
        public let inputSHA256: String, outputSHA256: String
        // Optional so device records written by earlier releases remain decodable.
        public var patch: Patch? = nil
        /// The data route (iOS 6): lockdownd left stock, these keys seeded into /var/root/Library/Lockdown/data_ark.plist.
        public var dataArk: [String: String]? = nil
        public var gestaltOverrides: [String: Bool]? = nil
        /// The native component that owns a data-only activation shortcut,
        /// when it has moved out of lockdownd (iOS 8's mobactivationd).
        public var component: String? = nil
        /// A fresh device must generate its authentic cache in the native
        /// restore environment before this configuration can be finalized.
        public var nativeCacheRequired: Bool? = nil
        var record: [String: Any] {
            var result: [String: Any] = ["input_sha256": inputSHA256, "output_sha256": outputSHA256]
            if let dataArk { result["data_ark"] = dataArk }
            if let component { result["component"] = component }
            if let gestaltOverrides { result["gestalt_overrides"] = gestaltOverrides }
            if let nativeCacheRequired { result["native_cache_required"] = nativeCacheRequired }
            if let patch {
                result["patch"] = [
                    "strategy": patch.strategy, "isa": patch.isa, "offset": patch.offset,
                    "original": patch.original.hexString,
                    "replacement": patch.replacement.hexString
                ]
            }
            return result
        }
    }
    public struct Patch: Sendable, Equatable, Codable {
        public let strategy: String, isa: String
        public let offset: Int
        public let original: Data, replacement: Data
    }

    /// lockdownd at `path` on the volume activated in place: its catalog record and metadata kept. A mounted
    /// volume's file is written through `run(on:)` (which makes a read-only file writable for the write).
    /// `a6`: the iPhone 5's lockdownd forms too (lt_activate_report); off, every other board's is matched as recorded.
    public static func run(on v: any VolumeFiles, _ path: String, a6: Bool = false) throws -> Result {
        if let m = v as? MountedVolume { return try run(on: m.url(path), a6: a6) }
        let (after, result) = try activated(try v.contents(at: path), a6: a6)
        try v.put(after, at: path)
        return result
    }

    public static func run(on file: URL, a6: Bool = false) throws -> Result {
        let (after, result) = try activated(try Data(contentsOf: file), a6: a6)
        try overwrite(file, with: after)
        return result
    }

    static func activated(_ before: Data, a6: Bool = false) throws -> (Data, Result) {
        var after = before
        if a6, let branch = newerBasebandBranch(before) {
            let at = after.startIndex + branch.offset
            after.replaceSubrange(at..<(at + branch.replacement.count), with: branch.replacement)
            after = try signed(after)
            return (
                after,
                Result(
                    inputSHA256: Preparer.sha256(before), outputSHA256: Preparer.sha256(after), patch: branch,
                    dataArk: dataArkRoute(lockdownd: before)?.dataArk)
            )
        }
        var error: UnsafePointer<CChar>?
        var report = LTActivationReport()
        let success = after.withUnsafeMutableBytes {
            lt_activate_report($0.bindMemory(to: UInt8.self).baseAddress, $0.count, a6, &report, &error)
        }
        guard success != 0 else {
            throw ActivationFailure(error.map { String(cString: $0) } ?? "Unsupported activation path")
        }
        // 1.x ships unsigned lockdownd and predates mandatory code signing. Only
        // the positively recognized 1.x path may remain unsigned; later paths
        // still require a valid signature allocation. Existing signatures are refreshed.
        if success != 2 || MachOSignature.codeSignature(in: after) != nil {
            after = try signed(after)
        }
        let patch = Patch(
            strategy: String(cString: report.strategy),
            isa: String(cString: report.isa),
            offset: report.offset,
            original: withUnsafeBytes(of: report.original) { Data($0.prefix(Int(report.width))) },
            replacement: withUnsafeBytes(of: report.replacement) { Data($0.prefix(Int(report.width))) }
        )
        return (after, Result(inputSHA256: Preparer.sha256(before), outputSHA256: Preparer.sha256(after), patch: patch))
    }

    /// The A5's and A6's 6.0 to 6.0.2, and the betas after them whose daemon still decides that way, have no development
    /// short circuit. They keep the data ark's FactoryActivated without a record, as the iPhone 4's do
    /// (`dataArkRoute`), but not on a phone with a newer baseband (the iPhone 4s and 5): that takes its state from
    /// another handler, determine_activation_state_new. The branch past it, which every other device takes, is
    /// `bl; cmp r0, #1; bne.w` just before the first message that names the handler; it becomes b.w. Wanted once; nil:
    /// another executable.
    static func newerBasebandBranch(_ before: Data) -> Patch? {
        let handler = Data("\0determine_activation_state_new\0".utf8)
        guard before.range(of: Data("hort circuiting activation state".utf8)) == nil,
            let name = before.range(of: handler).map({ $0.lowerBound - before.startIndex + 1 })
        else { return nil }
        let b = [UInt8](before)
        let found = stride(from: 4, through: b.count - 8, by: 2).filter { i in
            b[i] == 0x01 && b[i + 1] == 0x28 && b[i + 2] == 0x40 && b[i + 3] == 0xf0 && b[i + 5] & 0xf8 == 0x80
                && b[i - 3] & 0xf8 == 0xf0 && b[i - 1] & 0xd0 == 0xd0
                && takes([name], in: (i + 6)..<(i + 0xa0), of: b)
        }
        guard found.count == 1, let offset = found.first.map({ $0 + 2 }) else { return nil }
        return Patch(
            strategy: "older-baseband-handler", isa: "thumb", offset: offset, original: Data(b[offset..<(offset + 4)]),
            replacement: Data([0x00, 0xf0, b[offset + 2], b[offset + 3] | 0x38]))
    }

    /// Whether the Thumb code in `range` of `b` takes the address of one of `targets` (offsets in __TEXT, or a CFString's
    /// in __DATA where the file is laid out as it loads): movw, movt, add rN, pc.
    private static func takes(_ targets: Set<Int>, in range: Range<Int>, of b: [UInt8]) -> Bool {
        func half(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        var registers: [Int: Int] = [:]
        var i = range.lowerBound
        while i < min(range.upperBound, b.count - 4) {
            let (h, l) = (half(i), half(i + 2))
            if h & 0xfb70 == 0xf240 {  // movw, movt
                let value = (h & 15) << 12 | (h >> 10 & 1) << 11 | (l >> 12 & 7) << 8 | l & 0xff
                let r = l >> 8 & 15
                registers[r] = h & 0x80 == 0 ? value : (registers[r] ?? 0) & 0xffff | value << 16
            } else if h & 0xff78 == 0x4478, let offset = registers[h & 7],
                targets.contains((i + 4 + offset) & 0xffff_ffff)
            {
                return true
            }
            i += h >> 11 >= 0x1d ? 4 : 2
        }
        return false
    }

    /// iOS 9's betas moved 6.0's two handlers into the activation daemon. Without a record the older one asks one
    /// question, was the state FactoryActivated (`CFEqual; cmp r0, #0; beq.w`), and keeps that on yes; something at
    /// boot resets the saved state, so the question goes instead: the branch becomes a nop, and every device takes that
    /// handler (`newerBasebandBranch`). One, whose next message is the older handler's (the compiler mixes their code);
    /// otherwise nil. And the daemon asks no handler at its start without a record it can verify: it deactivates, which
    /// is what the reset was. That branch, to its message, goes as well.
    static func factoryQuestion(_ before: Data) -> [Patch]? {
        func strings(_ s: String) -> Int? {
            before.range(of: Data("\0\(s)\0".utf8)).map { $0.lowerBound - before.startIndex + 1 }
        }
        guard before.range(of: Data("hort circuiting activation state".utf8)) == nil,
            let branch = newerBasebandBranch(before), let new = strings("determine_activation_state_new"),
            let old = strings("determine_activation_state_old"),
            let factory = strings("FactoryActivated"), let macho = try? MachO(before),
            let text = macho.segments.first(where: { $0.name == "__TEXT" }), text.fileoff == 0,
            let data = macho.segments.first(where: { $0.name == "__DATA" }),
            data.vmaddr - text.vmaddr == data.fileoff
        else { return nil }
        let b = [UInt8](before)
        // the CFString objects of the state: isa, flags, characters, length
        let characters = withUnsafeBytes(of: (text.vmaddr + UInt32(factory)).littleEndian) { Array($0) }
        let state = Set(
            stride(from: 8, to: b.count - 4, by: 4).filter { b[$0..<($0 + 4)].elementsEqual(characters) }.map { $0 - 8 }
        )
        /// Whether an instruction at `i` ends taking `name`: only an add rN, pc can.
        func ends(_ name: Int, at i: Int) -> Bool {
            b[i + 1] == 0x44 && b[i] & 0x78 == 0x78 && takes([name], in: max(0, i - 0x20)..<(i + 2), of: b)
        }
        let found = stride(from: 0x24, to: min(new, old), by: 2).filter { i in
            guard
                b[i] == 0x00 && b[i + 1] == 0x28 && b[i + 2] & 0xc0 == 0x00 && b[i + 3] & 0xfb == 0xf0
                    && b[i + 5] & 0xd0 == 0x80 && b[i - 3] & 0xf8 == 0xf0 && b[i - 1] & 0xc0 == 0xc0
                    && takes(state, in: (i - 0x20)..<(i - 4), of: b)
            else { return false }
            let next = stride(from: i + 6, to: min(i + 0x100, min(new, old)), by: 2)
                .first { ends(new, at: $0) || ends(old, at: $0) }
            return next.map { ends(old, at: $0) } ?? false
        }
        guard found.count == 1, let at = found.first.map({ $0 + 2 }) else { return nil }
        let failed = strings("Failed to verify the AR - deleteing")
        let deactivations =
            failed.map { message in
                stride(from: 0, to: min(new, old), by: 2).filter { i in
                    // cmp r0, #0; beq
                    guard b[i] == 0x00, b[i + 1] == 0x28, b[i + 3] == 0xd0 else { return false }
                    let target = i + 6 + 2 * Int(Int8(bitPattern: b[i + 2]))
                    return target > i && takes([message], in: target..<(target + 0x20), of: b)
                }
            } ?? []
        guard deactivations.count == (failed == nil ? 0 : 1) else { return nil }
        return deactivations.map { i in
            Patch(
                strategy: "no-record-deactivation", isa: "thumb", offset: i + 2,
                original: Data(b[(i + 2)..<(i + 4)]), replacement: Data([0x00, 0xbf]))
        } + [
            Patch(
                strategy: "factory-activation", isa: "thumb", offset: at, original: Data(b[at..<(at + 4)]),
                replacement: Data([0x00, 0xbf, 0x00, 0xbf])),
            branch
        ]
    }

    /// iOS 10's betas have the daemon's short circuit but never ask the question: its should_hactivate property stays
    /// no. The property's getter, found by its name in the class's method list, answers yes.
    static func hactivationGetter(_ before: Data) -> Patch? {
        guard before.range(of: Data("hort circuiting activation state to Activated".utf8)) != nil,
            before.range(of: Data("\0ShouldHactivate\0".utf8)) == nil,
            let text = (try? MachO(before))?.segments.first(where: { $0.name == "__TEXT" })
        else { return nil }
        // the property's name is another string than the method's, where both are
        var names: Set<Int> = []
        let name = Data("\0should_hactivate\0".utf8)
        var from = before.startIndex
        while let found = before.range(of: name, in: from..<before.endIndex) {
            names.insert(found.lowerBound - before.startIndex + 1)
            from = found.upperBound - 1
        }
        let b = [UInt8](before)
        func word(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[i + $1]) << (8 * $1) } }
        /// The file offset of an address in __TEXT.
        func offset(_ address: Int) -> Int? {
            let i = address - Int(text.vmaddr)
            return i >= 0 && i < Int(text.filesize) ? i + Int(text.fileoff) : nil
        }
        // a method: its name, its types ("c8@0:4": a BOOL of no arguments), its Thumb implementation
        let types = Array("c8@0:4\0".utf8)
        let getters = stride(from: 0, through: b.count - 12, by: 4).compactMap { i -> Int? in
            guard offset(word(i)).map(names.contains) == true, word(i + 8) & 1 == 1, let type = offset(word(i + 4)),
                type + types.count <= b.count, b[type..<(type + types.count)].elementsEqual(types)
            else { return nil }
            return offset(word(i + 8) & ~1)
        }
        guard getters.count == 1, let at = getters.first, at + 4 <= b.count else { return nil }
        return Patch(
            strategy: "hactivation-getter", isa: "thumb", offset: at, original: Data(b[at..<(at + 4)]),
            replacement: Data([0x01, 0x20, 0x70, 0x47]))  // movs r0, #1; bx lr
    }

    /// A beta's activation daemon at `path`, which `nativeGestaltPlan` has nothing for: edited by the one route it has.
    static func betaPlan(component: Data, path: String) throws -> (Data, Result)? {
        let getter = hactivationGetter(component)
        guard let patches = getter.map({ [$0] }) ?? factoryQuestion(component),
            let patch = patches.first(where: { $0.strategy != "no-record-deactivation" })
        else { return nil }
        var after = component
        for patch in patches {
            let at = after.startIndex + patch.offset
            after.replaceSubrange(at..<(at + patch.replacement.count), with: patch.replacement)
        }
        after = try signed(after)
        return (
            after,
            Result(
                inputSHA256: Preparer.sha256(component), outputSHA256: Preparer.sha256(after), patch: patch,
                gestaltOverrides: getter == nil ? nil : ["a6vjPkzcRjrsXmniFsm0dg": true],
                component: path, nativeCacheRequired: getter == nil ? nil : true)
        )
    }

    private static func overwrite(_ file: URL, with after: Data) throws {
        // Preserve the HFS catalog record and its metadata; this file is on a disposable staging volume.
        let metadata = open(file.path, O_RDONLY | O_NOFOLLOW)
        guard metadata >= 0 else { throw ActivationFailure("Cannot open activation target") }
        var original = stat()
        guard fstat(metadata, &original) == 0, (UInt32(original.st_mode) & 0o170000) == 0o100000 else {
            close(metadata)
            throw ActivationFailure("Activation target is not a regular file")
        }
        defer {
            _ = fchmod(metadata, original.st_mode & 0o7777)
            close(metadata)
        }
        guard fchmod(metadata, original.st_mode & 0o7777 | 0o200) == 0 else {
            throw ActivationFailure("Cannot make activation target writable")
        }
        let out = open(file.path, O_WRONLY | O_NOFOLLOW)
        guard out >= 0 else { throw ActivationFailure("Cannot open activation target") }
        defer { close(out) }
        try after.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }  // empty: nothing to write
            var offset = 0
            while offset < bytes.count {
                let count = write(out, start.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ActivationFailure("Cannot write activation target") }
                offset += count
            }
        }
    }

    /// iOS 6 lockdownd, which no binary strategy matches, takes its activation state from its data ark: the
    /// lockdown_cache domain's ActivationState, which a factory unit carries as FactoryActivated. Offered only when
    /// lockdownd names that domain and state; the binary stays stock.
    public static func dataArkRoute(lockdownd: Data) -> Result? {
        guard lockdownd.range(of: Data("com.apple.mobile.lockdown_cache\0".utf8)) != nil,
            lockdownd.range(of: Data("FactoryActivated\0".utf8)) != nil
        else { return nil }
        let h = Preparer.sha256(lockdownd)
        return Result(
            inputSHA256: h,
            outputSHA256: h,
            dataArk: ["com.apple.mobile.lockdown_cache-ActivationState": "FactoryActivated"]
        )
    }

    /// iOS 7/8's local development-activation flag, as used by Hacktiv8's
    /// jailbroken-device recipe. Only modify a real cache for this exact build;
    /// never fabricate its opaque CacheData or firmware identity.
    /// Reference: github.com/overcast302/hacktiv8/blob/main/exploits/sftp/sftp.py
    public static func gestaltRoute(lockdownd: Data, cache: Data, build: String) -> Result? {
        guard lockdownd.range(of: Data("ShouldHactivate\0".utf8)) != nil,
            lockdownd.range(of: Data("Short circuiting activation state to Activated".utf8)) != nil,
            let plist = try? PropertyListSerialization.propertyList(from: cache, format: nil) as? [String: Any],
            plist["CacheVersion"] as? String == build,
            let uuid = plist["CacheUUID"] as? String, UUID(uuidString: uuid) != nil,
            let opaque = plist["CacheData"] as? Data, !opaque.isEmpty,
            plist["CacheExtra"] is [String: Any]
        else { return nil }
        let hash = Preparer.sha256(lockdownd)
        return Result(
            inputSHA256: hash, outputSHA256: hash,
            gestaltOverrides: ["a6vjPkzcRjrsXmniFsm0dg": true])
    }

    /// Where iOS 8 to 10 keep the daemon that decides activation: 9.3 renamed it.
    static let activationDaemons = [
        "usr/libexec/mobileactivationd",
        "System/Library/PrivateFrameworks/MobileActivation.framework/Support/mobactivationd"
    ]

    /// iOS 8 to 10's data-only route for a new device: `component`, the activation daemon at `path`, asks MobileGestalt
    /// ShouldHactivate and short-circuits to Activated on its yes.
    /// No opaque cache is manufactured here: the native initializer must
    /// generate and verify it before a normal boot is permitted.
    public static func nativeGestaltPlan(component: Data, path: String) -> Result? {
        guard component.range(of: Data("ShouldHactivate\0".utf8)) != nil,
            component.range(of: Data("hort circuiting activation state to Activated".utf8)) != nil
        else { return nil }
        let hash = Preparer.sha256(component)
        return Result(
            inputSHA256: hash, outputSHA256: hash,
            gestaltOverrides: ["a6vjPkzcRjrsXmniFsm0dg": true],
            component: path,
            nativeCacheRequired: true)
    }

    /// Rebuild the existing code-page hashes as an ad-hoc signature, retaining entitlements and
    /// special-slot hashes. Patching does not change the binary's size or its signing allocation.
    static func signed(_ data: Data, preservingEmptyCMS: Bool = false) throws -> Data {
        var b = [UInt8](data)
        func invalid() -> ActivationFailure { ActivationFailure("Unsupported code signature") }
        guard let cs = MachOSignature.codeSignature(in: data) else { throw invalid() }
        let (start, size) = cs
        guard size >= 12, start <= b.count - size, try be32(b, start) == 0xFADE_0CC0 else { throw invalid() }
        let length = Int(try be32(b, start + 4))
        let count = Int(try be32(b, start + 8))
        guard length >= 12, length <= size, count <= (length - 12) / 8 else { throw invalid() }
        var entries: [(UInt32, Int)] = []
        var directories = 0
        for i in 0..<count {
            let type = try be32(b, start + 12 + i * 8)
            let offset = Int(try be32(b, start + 16 + i * 8))
            guard offset >= 12 + count * 8, offset <= length - 8 else { throw invalid() }
            let blob = start + offset
            let blobLength = Int(try be32(b, blob + 4))
            guard blobLength >= 8, blobLength <= length - offset else { throw invalid() }
            if preservingEmptyCMS && type == 0x10000 {
                // Some native metadata images carry an empty CMS wrapper as
                // part of their ad-hoc signature. Retain that representation,
                // but never preserve a stale, nonempty CMS signature.
                guard blobLength == 8, try be32(b, blob) == 0xFADE_0B01 else { throw invalid() }
            }
            if type == 0 || (0x1000...0x1005).contains(type) {
                guard blobLength >= 44, try be32(b, blob) == 0xFADE_0C02 else { throw invalid() }
                let hashOffset = Int(try be32(b, blob + 16))
                let special = Int(try be32(b, blob + 24))
                let slots = Int(try be32(b, blob + 28))
                let limit = Int(try be32(b, blob + 32))
                let hashSize = Int(b[blob + 36])
                let hashType = b[blob + 37]
                let exponent = Int(b[blob + 39])
                guard exponent > 0, exponent <= 20, limit > 0, limit <= start,
                    (hashType == 1 && hashSize == 20) || (hashType == 2 && hashSize == 32),
                    hashOffset >= 44 + special * hashSize,
                    hashOffset <= blobLength, slots <= (blobLength - hashOffset) / hashSize
                else { throw invalid() }
                let page = 1 << exponent
                guard slots == (limit + page - 1) / page else { throw invalid() }
                // Scatter layouts require a different page mapping, so fail before touching disk.
                if try be32(b, blob + 8) >= 0x20100 {
                    guard blobLength >= 48, try be32(b, blob + 44) == 0 else { throw invalid() }
                }
                putBE32(&b, blob + 12, try be32(b, blob + 12) | 2)  // CS_ADHOC
                for slot in 0..<slots {
                    let bytes = Data(b[(slot * page)..<min(limit, (slot + 1) * page)])
                    let digest =
                        hashType == 1 ? Array(Insecure.SHA1.hash(data: bytes)) : Array(SHA256.hash(data: bytes))
                    b.replaceSubrange(
                        (blob + hashOffset + slot * hashSize)..<(blob + hashOffset + (slot + 1) * hashSize),
                        with: digest
                    )
                }
                directories += 1
            }
            if type != 0x10000 || preservingEmptyCMS { entries.append((type, offset)) }
        }
        guard directories > 0, entries.contains(where: { $0.0 == 0 }) else { throw invalid() }
        for i in 0..<count {
            putBE32(&b, start + 12 + i * 8, i < entries.count ? entries[i].0 : 0)
            putBE32(&b, start + 16 + i * 8, i < entries.count ? UInt32(entries[i].1) : 0)
        }
        putBE32(&b, start + 8, UInt32(entries.count))
        return Data(b)
    }
}

/// Mach-O header checks for the guest helpers: thin/fat files, their slices' cpu, load commands and
/// LC_CODE_SIGNATURE.
enum MachOSignature {
    static let armCPU: Int32 = 12, armv7: Int32 = 9  // CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7
    static let lcCodeSignature: UInt32 = 0x1D, lcVersionMinIphoneos: UInt32 = 0x25, lcBuildVersion: UInt32 = 0x32
    static let lcMain: UInt32 = 0x8000_0028, lcDyldInfoOnly: UInt32 = 0x8000_0022

    /// One thin image: its cpu, and each load command's cmd and offset in the file.
    struct Image {
        var cputype: Int32, cpusubtype: Int32, is64Bit: Bool
        var commands: [(cmd: UInt32, offset: Int)]
    }

    /// The images of a thin or fat Mach-O (nil for anything else, or anything cut short), and whether it was fat.
    /// Each command's offset is its offset in the file.
    static func images(_ data: Data) -> (images: [Image], fat: Bool)? {
        // mach_header(_64): magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags (, reserved); then the
        // load commands, each (cmd, cmdsize) and its body, all within the image
        func thin(_ s: inout ParserSpan) throws(ParsingError) -> Image? {
            let magic = try UInt32(parsingLittleEndian: &s)
            guard magic == 0xFEED_FACE || magic == 0xFEED_FACF else { return nil }
            let cpu = try UInt32(parsingLittleEndian: &s)
            let sub = try UInt32(parsingLittleEndian: &s)
            try s.seek(toRelativeOffset: 4)
            let ncmds = try UInt32(parsingLittleEndian: &s)
            try s.seek(toRelativeOffset: magic == 0xFEED_FACF ? 12 : 8)
            var commands: [(cmd: UInt32, offset: Int)] = []
            for _ in 0..<ncmds {
                let offset = s.startPosition
                var c = try s.seeking(toRelativeOffset: 0)
                let cmd = try UInt32(parsingLittleEndian: &c)
                let size = try UInt32(parsingLittleEndian: &c)
                guard size >= 8 else { return nil }
                _ = try s.sliceSpan(byteCount: size)
                commands.append((cmd, offset))
            }
            return Image(
                cputype: Int32(bitPattern: cpu),
                cpusubtype: Int32(bitPattern: sub),
                is64Bit: magic == 0xFEED_FACF,
                commands: commands
            )
        }
        // fat_header: magic, nfat_arch (big-endian); then each fat_arch: cputype, cpusubtype, offset, size, align
        return try? [UInt8](data).withParserSpan { s throws(ParsingError) -> (images: [Image], fat: Bool)? in
            var whole = try s.seeking(toRelativeOffset: 0)
            if let image = try? thin(&whole) { return ([image], false) }
            guard try UInt32(parsingBigEndian: &s) == 0xCAFE_BABE else { return nil }
            let count = try UInt32(parsingBigEndian: &s)
            guard count > 0, count < 32 else { return nil }
            var slices: [Image] = []
            for _ in 0..<count {
                var arch = try s.sliceSpan(byteCount: 20)
                try arch.seek(toRelativeOffset: 8)
                let offset = try UInt32(parsingBigEndian: &arch)
                let size = try UInt32(parsingBigEndian: &arch)
                var file = try s.seeking(toAbsoluteOffset: offset)
                var slice = try file.sliceSpan(byteCount: size)
                guard let image = try thin(&slice) else { return nil }
                slices.append(image)
            }
            return (slices, true)
        }
    }

    static func isSigned(_ image: Image) -> Bool { image.commands.contains { $0.cmd == lcCodeSignature } }

    /// ipad1_rootfs.guest_tool_problem: nil for a thin armv7 Mach-O that 3.2's dyld takes (no LC_MAIN, no
    /// LC_VERSION_MIN_IPHONEOS) and that is signed; else why not.
    static func guestToolProblem(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let (images, fat) = images(data), !fat, let m = images.first,
            !m.is64Bit
        else { return "not a thin 32-bit Mach-O" }
        guard m.cputype == armCPU, m.cpusubtype == armv7 else { return "cpu \(m.cputype)/\(m.cpusubtype), not armv7" }
        if m.commands.contains(where: { [lcMain, lcVersionMinIphoneos].contains($0.cmd) }) {
            return "carries LC_MAIN/LC_VERSION_MIN (not run through machotool mkold)"
        }
        return isSigned(m) ? nil : "unsigned (ldid -S)"
    }

    /// ipad1_rootfs.appsync_problem: nil for a fat Mach-O with an armv7 slice and a signature per slice.
    static func appSyncProblem(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let (slices, fat) = images(data), fat else {
            return "not a fat Mach-O (expected armv6+armv7)"
        }
        for (i, s) in slices.enumerated() where !isSigned(s) {
            return "slice \(i) (cpu \(s.cputype)/\(s.cpusubtype)) is not ldid-signed"
        }
        return slices.contains { $0.cputype == armCPU && $0.cpusubtype == armv7 } ? nil : "no armv7 slice"
    }

    /// 2.x/3.0 dyld needs classic relocations and an ARMv6 slice; fail before baking a modern helper.
    static func earlyARMProblem(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let (images, _) = images(data) else { return "not a Mach-O" }
        guard let image = images.first(where: { $0.cputype == armCPU && $0.cpusubtype == 6 }) else {
            return "no armv6 slice"
        }
        if image.commands.contains(where: {
            [lcDyldInfoOnly, lcMain, lcVersionMinIphoneos, lcBuildVersion].contains($0.cmd)
        }) {
            return "requires a newer dyld; rebuild with LEGACY_LINK=1"
        }
        return isSigned(image) ? nil : "unsigned armv6 slice"
    }

    /// LC_CODE_SIGNATURE's (dataoff, datasize) of a thin 32-bit Mach-O in memory (Activation.signed patches the buffer).
    static func codeSignature(in data: Data) -> (offset: Int, size: Int)? {
        guard let (images, fat) = images(data), !fat, let image = images.first, !image.is64Bit,
            let cs = image.commands.first(where: { $0.cmd == lcCodeSignature })
        else { return nil }
        // linkedit_data_command: cmd, cmdsize, dataoff, datasize
        return try? [UInt8](data).withParserSpan { s throws(ParsingError) -> (offset: Int, size: Int) in
            (Int(try s.le32(at: cs.offset + 8)), Int(try s.le32(at: cs.offset + 12)))
        }
    }
}
