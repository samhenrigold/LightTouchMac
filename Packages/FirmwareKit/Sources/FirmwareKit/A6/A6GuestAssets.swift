import CryptoKit
import Foundation

/// The local guest support files selected by the A6 preparation recipe.
/// Register exact, page-verified files while retaining the native trust set.
public enum A6GuestAssets {
    public struct Asset: Codable, Sendable {
        public let path: String, sha256: String
        public let codeDirectories: [String]
    }
    public struct Result: Sendable {
        public let kernel: Data
        public let assets: [Asset]
    }
    private static let paths = [
        "System/Library/Frameworks/OpenGLES.framework/OpenGLES",
        "usr/local/bin/it_agent", "usr/local/bin/ltm-httpget", "usr/local/bin/ltm-itproxy", "usr/local/bin/ltm-ittrust",
        "usr/lib/libappsync.dylib", "usr/libexec/installd", "usr/libexec/amfid",
        "System/Library/Caches/com.apple.xpcd/xpcd_cache.dylib"
    ]
    public static func prepare(kernel: Data, system: URL, restoreRAMDisk: URL? = nil) throws -> Result {
        let volume = try HFSPlusVolume(system)
        // Through iOS 8 the kernel runs our ad-hoc files on the boot-args alone (cs_enforcement_disable,
        // amfi_get_out_of_my_way); from iOS 9 it must have their hashes.
        let version = try PropertyListSerialization.propertyList(
            from: volume.contents(volume.record(at: "System/Library/CoreServices/SystemVersion.plist")), format: nil)
        guard let product = (version as? [String: Any])?["ProductVersion"] as? String,
            let major = product.split(separator: ".").first.flatMap({ Int($0) })
        else { throw invalid("no system version") }
        if major < 9 { return Result(kernel: kernel, assets: []) }
        var assets: [Asset] = []
        var hashes = Set<Data>()
        var amfid: [Data]?
        // iOS 9 needs only the edited cache's exact identity. Do not broaden that recipe to unrelated support binaries.
        guard let cache = SystemEdits.nativeCaches.first(where: { (try? volume.record(at: $0)) != nil }) else {
            throw invalid("no shared cache")
        }
        // what the preparation edited
        let stock =
            try (try? volume.record(at: stockPath)).flatMap {
                try PropertyListSerialization.propertyList(from: volume.contents($0), format: nil) as? [String: Data]
            } ?? [:]
        var selected = [cache]
        if major >= 10 {
            selected += paths
            selected += try A6FirstBoot.preparedPaths(in: volume)
            // the optional preparation-only sealer, and what every app loads (contrib/gles-public)
            for path in [A6Sealing.executable, SystemEdits.Helpers.typeIn.path]
            where (try? volume.record(at: path)) != nil { selected.append(path) }
            selected += stock.keys.filter { !selected.contains($0) }.sorted()
        }
        for path in selected {
            let bytes = try volume.contents(volume.record(at: path))
            let directories = try verifiedCodeDirectories(bytes)
            hashes.formUnion(directories)
            if path == amfidPath { amfid = directories }
            assets.append(
                Asset(
                    path: path, sha256: Preparer.sha256(bytes),
                    codeDirectories: directories.map(\.hexString)))
        }
        if let restoreRAMDisk, major >= 10 {
            // The temporary restore environment executes our initializer and
            // cache worker too. Derive their identities from the staged files,
            // using exactly the same signed-page validation as System support.
            let restore = try HFSPlusVolume(restoreRAMDisk)
            for path in ["usr/local/bin/restored_external", "usr/local/bin/it_mobilegestalt"] {
                guard let record = try? restore.record(at: path) else { continue }
                let bytes = try restore.contents(record)
                let directories = try verifiedCodeDirectories(bytes)
                hashes.formUnion(directories)
                assets.append(
                    Asset(
                        path: "restore:/" + path, sha256: Preparer.sha256(bytes),
                        codeDirectories: directories.map(\.hexString)))
            }
        }
        var prepared = try A6TrustTable(kernel: kernel).adding(hashes, replacing: Set(stock.values), to: kernel)
        if let amfid, let original = stock[amfidPath] {
            guard amfid.count == 1 else { throw invalid("\(amfidPath) has \(amfid.count) code directories") }
            prepared = try pinningAMFID(amfid[0], over: original, in: prepared)
        }
        return Result(kernel: prepared, assets: assets)
    }

    private static let amfidPath = "usr/libexec/amfid"
    /// The stock files' code directory hashes, by path, which the preparation keeps when it edits them.
    static let stockPath = "usr/local/share/qemu/stock-cdhashes.plist"

    /// Keeps `path`'s stock hash on the volume, before its first edit.
    static func keepStock(_ path: String, on v: any VolumeFiles) throws {
        var stock = v.plist(at: stockPath) as? [String: Data] ?? [:]
        guard stock[path] == nil else { return }
        let directories = try verifiedCodeDirectories(v.contents(at: path))
        guard directories.count == 1 else { throw invalid("\(path) has \(directories.count) code directories") }
        stock[path] = directories[0]
        try v.makeDirectory((stockPath as NSString).deletingLastPathComponent)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: LaunchdCache.ordered(stock), format: .binary, options: 0)
        try v.put(plist, at: stockPath, mode: 0o644)
    }

    /// The kernel with AMFI's amfid pin set to `cdhash`, the staged amfid's, where `stock` is: iOS 10's AMFI holds every
    /// answer's sender to that hash (_validateCodeDirectoryHashInDaemon: "unable to verify audit token came from
    /// amfid"). A kernel without the hash has no pin.
    static func pinningAMFID(_ cdhash: Data, over stock: Data, in kernel: Data) throws -> Data {
        guard cdhash.count == 20, stock.count == 20 else { throw invalid("amfid's code directory hash") }
        guard let pin = kernel.range(of: stock) else { return kernel }
        guard kernel.range(of: stock, in: pin.upperBound..<kernel.endIndex) == nil else {
            throw invalid("amfid's hash is in the kernel twice")
        }
        var result = kernel
        result.replaceSubrange(pin, with: cdhash)
        return result
    }

    private static func invalid(_ detail: String) -> FirmwareError {
        FirmwareError(.unsupported, "A6 guest assets: " + detail)
    }

    private static func number(_ b: Data, _ offset: Int, count: Int = 4, big: Bool = false) throws -> Int {
        guard offset >= 0, offset <= b.count - count, (1...8).contains(count) else {
            throw invalid("truncated metadata")
        }
        var value: UInt64 = 0
        for i in 0..<count { value |= UInt64(b[offset + i]) << (8 * (big ? count - 1 - i : i)) }
        guard value <= UInt64(Int.max) else { throw invalid("metadata integer overflow") }
        return Int(value)
    }

    /// Validate every signed page before deriving the native architecture's
    /// CodeDirectory identities. No caller-supplied digest strings are used.
    static func verifiedCodeDirectories(_ bytes: Data) throws -> [Data] {
        var base = 0
        var size = bytes.count
        var signature = 0
        var allocation = 0
        if bytes.starts(with: Data("dyld_v1".utf8)) {
            guard bytes.prefix(16).range(of: Data("armv7".utf8)) != nil else { throw invalid("not an armv7 cache") }
            signature = try number(bytes, 40, count: 8)
            allocation = try number(bytes, 48, count: 8)
            if allocation == 0 {
                // Older dyld_v1 caches leave codeSignatureSize zero. The
                // signature still has its own bounded SuperBlob length;
                // use EOF as the allocation limit, then validate it below.
                guard signature >= 56, signature <= bytes.count - 12 else {
                    throw invalid("invalid legacy cache signature extent")
                }
                allocation = bytes.count - signature
            }
        } else {
            guard let parsed = MachOSignature.images(bytes) else { throw invalid("not a signed Mach-O") }
            if parsed.fat {
                let count = try number(bytes, 4, big: true)
                var selected: (subtype: Int, base: Int, size: Int)?
                for i in 0..<count {
                    let entry = 8 + i * 20
                    let cpu = try number(bytes, entry, big: true)
                    let sub = try number(bytes, entry + 4, big: true) & 0x00ff_ffff
                    if cpu == 12, [9, 11].contains(sub), sub > (selected?.subtype ?? 0) {
                        selected = (
                            sub, try number(bytes, entry + 8, big: true), try number(bytes, entry + 12, big: true)
                        )
                    }
                }
                guard let selected else { throw invalid("no native ARM slice") }
                base = selected.base
                size = selected.size
            }
            guard size >= 28, base <= bytes.count - size,
                try number(bytes, base) == 0xfeed_face, try number(bytes, base + 4) == 12
            else {
                throw invalid("invalid native slice")
            }
            let commands = try number(bytes, base + 16)
            var cursor = base + 28
            for _ in 0..<commands {
                let command = try number(bytes, cursor)
                let length = try number(bytes, cursor + 4)
                guard length >= 8, cursor <= base + size - length else { throw invalid("invalid load command") }
                if command == 0x1d {
                    guard length >= 16, allocation == 0 else { throw invalid("ambiguous code signature") }
                    signature = base + (try number(bytes, cursor + 8))
                    allocation = try number(bytes, cursor + 12)
                }
                cursor += length
            }
        }
        guard allocation >= 12, signature >= base, signature <= base + size - allocation,
            try number(bytes, signature, big: true) == 0xfade_0cc0
        else { throw invalid("missing code signature") }
        let length = try number(bytes, signature + 4, big: true)
        let count = try number(bytes, signature + 8, big: true)
        guard length >= 12, length <= allocation, count <= (length - 12) / 8 else {
            throw invalid("invalid signature index")
        }
        var directories: [Data] = []
        for i in 0..<count {
            let relative = try number(bytes, signature + 16 + i * 8, big: true)
            guard relative >= 12 + count * 8, relative <= length - 8 else { throw invalid("invalid signature blob") }
            let cd = signature + relative
            let magic = try number(bytes, cd, big: true)
            let cdLength = try number(bytes, cd + 4, big: true)
            guard cdLength >= 8, cdLength <= length - relative else { throw invalid("truncated signature blob") }
            guard magic == 0xfade_0c02 else { continue }
            guard cdLength >= 44 else { throw invalid("truncated CodeDirectory") }
            let version = try number(bytes, cd + 8, big: true)
            let hashes = try number(bytes, cd + 16, big: true)
            let special = try number(bytes, cd + 24, big: true)
            let pages = try number(bytes, cd + 28, big: true)
            let limit = try number(bytes, cd + 32, big: true)
            let width = Int(bytes[cd + 36])
            let kind = bytes[cd + 37]
            let exponent = Int(bytes[cd + 39])
            guard (kind == 1 && width == 20) || (kind == 2 && width == 32),
                (1...20).contains(exponent), limit > 0, limit <= signature - base,
                hashes >= 44 + special * width, hashes <= cdLength,
                pages <= (cdLength - hashes) / width
            else { throw invalid("unsupported signed page layout") }
            if version >= 0x20100 {
                guard cdLength >= 48 else { throw invalid("truncated scatter metadata") }
                let scatter = try number(bytes, cd + 44, big: true)
                if scatter != 0 {
                    // A dyld cache's scatter targets describe its virtual
                    // mappings. CodeDirectory page hashes still cover the
                    // signed file range in slot order; verify every slot
                    // below, including the unmapped link-edit pages.
                    guard bytes.starts(with: Data("dyld_v1".utf8)), scatter >= 48 else {
                        throw invalid("unsupported scatter signature")
                    }
                    var entry = scatter
                    var previousEnd = 0
                    while true {
                        guard entry <= cdLength - 24 else { throw invalid("unterminated scatter vector") }
                        let count = try number(bytes, cd + entry, big: true)
                        let first = try number(bytes, cd + entry + 4, big: true)
                        let target = try number(bytes, cd + entry + 8, count: 8, big: true)
                        let spare = try number(bytes, cd + entry + 16, count: 8, big: true)
                        guard spare == 0 else { throw invalid("unsupported scatter record") }
                        if count == 0 {
                            guard first == 0, target == 0 else { throw invalid("invalid scatter terminator") }
                            break
                        }
                        guard first >= previousEnd, count <= pages, first <= pages - count,
                            target > 0, target % (1 << exponent) == 0
                        else { throw invalid("invalid scatter mapping") }
                        previousEnd = first + count
                        entry += 24
                    }
                }
            }
            let pageSize = 1 << exponent
            guard pages == (limit + pageSize - 1) / pageSize else { throw invalid("incomplete signed pages") }
            func digest(_ data: Data) -> Data {
                kind == 1 ? Data(Insecure.SHA1.hash(data: data)) : Data(SHA256.hash(data: data))
            }
            for page in 0..<pages {
                let data = bytes.subdata(in: (base + page * pageSize)..<(base + min(limit, (page + 1) * pageSize)))
                let expected = bytes.subdata(in: (cd + hashes + page * width)..<(cd + hashes + (page + 1) * width))
                guard digest(data) == expected else { throw invalid("signed page does not match its CodeDirectory") }
            }
            directories.append(Data(digest(bytes.subdata(in: cd..<(cd + cdLength))).prefix(20)))
        }
        guard !directories.isEmpty else { throw invalid("no verified CodeDirectory") }
        return directories
    }
}
