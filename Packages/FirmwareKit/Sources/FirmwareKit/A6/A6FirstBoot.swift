import CryptoKit
import Foundation

/// Retain the preparation records through iOS 10's first migration.
/// The native restore worker still generates the capability cache, and all
/// other native migrations run normally. No userland sealing boot is needed.
enum A6FirstBoot {
    /// A migrator, and the calls in it that would undo a record: each `blx` is found by the instructions around it, one
    /// of `patterns` (nil: any byte), `count` times in the executable, and becomes `replacement`. `after`: only just
    /// after a call of an imported function whose name has it.
    struct Component: Sendable {
        let path: String
        let patterns: [[UInt8?]], replacement: [UInt8], count: Int
        var after: String? = nil
    }

    static let components = [
        // the whole of a function: push; mov r7, sp; blx _MGWriteCache; movs r0, #1; pop
        Component(
            path: "System/Library/DataClassMigrators/MobileGestaltMigrator.migrator/MobileGestaltMigrator",
            patterns: [[0x80, 0xb5, 0x6f, 0x46, nil, 0xf0, nil, nil, 0x01, 0x20, 0x80, 0xbd]],
            replacement: [0x00, 0xbf, 0x00, 0xbf], count: 1),
        // -removeItemAtPath:error: of both cloud configuration files, its error nil: movs r3, #0; mov r0, rN;
        // mov r1, rN; mov r2, rN; blx _objc_msgSend. (10.0 has
        // another mov among them.) It answers yes.
        Component(
            path: "System/Library/DataClassMigrators/MCProfile.migrator/MCProfile",
            patterns: [3, 4].map {
                [0x00, 0x23] + Array(repeating: [nil, 0x46], count: $0).joined() + [nil, 0xf0, nil, nil]
            },
            replacement: [0x01, 0x20, 0x00, 0xbf], count: 2, after: "CloudConfigurationDetailsFilePath")
    ]
    static let groups = ["systemgroup.com.apple.mobilegestaltcache", "systemgroup.com.apple.configurationprofiles"]
    static let groupRoot = "containers/Shared/SystemGroup/"
    static let metadataName = ".com.apple.mobile_container_manager.metadata.plist"
    static let cloudPath = groupRoot + groups[1] + "/Library/ConfigurationProfiles/CloudConfigurationDetails.plist"

    private static func invalid(_ reason: String) -> FirmwareError {
        FirmwareError(.unsupported, "N42 first boot: " + reason)
    }

    /// Where `component`'s calls are in `bytes`, still there or already replaced; nil: neither, `count` times.
    static func sites(_ component: Component, in bytes: Data) -> (at: [Int], prepared: Bool)? {
        let b = [UInt8](bytes)
        let calls = component.after.map { name in Self.calls(in: b) { $0.contains(name) } }
        for prepared in [false, true] {
            var at: [Int] = []
            for var pattern in component.patterns {
                guard let blx = pattern.firstIndex(of: 0xf0).map({ $0 - 1 }) else { continue }
                if prepared { pattern.replaceSubrange(blx..<(blx + 4), with: component.replacement) }
                at += stride(from: 0, through: b.count - pattern.count, by: 2).filter { start in
                    pattern.indices.allSatisfy { pattern[$0] == nil || pattern[$0] == b[start + $0] }
                        && calls?.contains { $0 < start && start - $0 <= 32 } != false
                }.map { $0 + blx }
            }
            if at.count == component.count { return (at.sorted(), prepared) }
        }
        return nil
    }

    /// The Thumb `blx`es of a thin 32-bit Mach-O to its stubs of the imports `wanted` names.
    static func calls(in b: [UInt8], to wanted: (String) -> Bool) -> [Int] {
        func half(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func word(_ i: Int) -> Int { half(i) | half(i + 2) << 16 }
        guard b.count > 28, word(0) == 0xfeed_face, 28 + word(20) <= b.count else { return [] }
        var stubs: (address: Int, count: Int, size: Int, first: Int)?
        var text: (address: Int, offset: Int, size: Int)?
        var symbols = 0
        var strings = 0
        var indirect = 0
        var command = 28
        for _ in 0..<word(16) {
            guard command + 8 <= b.count, word(command + 4) >= 8, command + word(command + 4) <= b.count else {
                return []
            }
            switch word(command) {
            case 1:
                for i in 0..<word(command + 48) {
                    let s = command + 56 + 68 * i
                    guard s + 68 <= b.count else { return [] }
                    if word(s + 56) & 0xff == 8, word(s + 64) > 0 {  // S_SYMBOL_STUBS
                        stubs = (word(s + 32), word(s + 36) / word(s + 64), word(s + 64), word(s + 60))
                    }
                    if b[s..<(s + 7)].elementsEqual("__text\0".utf8) {
                        text = (word(s + 32), word(s + 40), word(s + 36))
                    }
                }
            case 2: (symbols, strings) = (word(command + 8), word(command + 16))
            case 11: indirect = word(command + 56)
            default: break
            }
            command += word(command + 4)
        }
        guard let stubs, let text, text.offset + text.size <= b.count else { return [] }
        var targets = Set<Int>()
        for i in 0..<stubs.count {
            let entry = indirect + 4 * (stubs.first + i)
            guard entry + 4 <= b.count, symbols + 12 * word(entry) + 4 <= b.count else { continue }
            let name = strings + word(symbols + 12 * word(entry))
            guard name < b.count else { continue }
            if wanted(String(decoding: b[name...].prefix { $0 != 0 }, as: UTF8.self)) {
                targets.insert(stubs.address + i * stubs.size)
            }
        }
        return stride(from: text.offset, to: text.offset + text.size - 4, by: 2).filter { i in
            let (a, c) = (half(i), half(i + 2))
            guard a & 0xf800 == 0xf000, c & 0xd001 == 0xc000 else { return false }
            let s = a >> 10 & 1
            let i1 = ~(c >> 13 ^ s) & 1
            let i2 = ~(c >> 11 ^ s) & 1
            var delta = s << 24 | i1 << 23 | i2 << 22 | (a & 0x3ff) << 12 | (c & 0x7fe) << 1
            if s == 1 { delta -= 1 << 25 }
            let pc = text.address + i - text.offset + 4
            return targets.contains((pc & ~3) + delta)
        }
    }

    static func prepare(_ original: Data, component: Component) throws -> Data {
        guard let (at, done) = sites(component, in: original) else { throw invalid("unrecognized " + component.path) }
        if done { return original }
        var prepared = original
        for site in at {
            let start = prepared.startIndex + site
            prepared.replaceSubrange(start..<(start + component.replacement.count), with: component.replacement)
        }
        prepared = try Activation.signed(prepared)
        _ = try A6GuestAssets.verifiedCodeDirectories(prepared)
        return prepared
    }

    /// `seed`: the device's identity seed, which the container's UUID is derived from (the same seed, the same
    /// files); nil: a random one.
    static func containerMetadata(_ identifier: String, seed: String? = nil) throws -> [String: Any] {
        var uuid = UUID().uuid
        if let seed {
            var b = Array(SHA256.hash(data: Data("\(seed) \(identifier)".utf8)).prefix(16))
            b[6] = b[6] & 0x0f | 0x50  // a name-based (version 5 layout) UUID
            b[8] = b[8] & 0x3f | 0x80
            uuid = (
                b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
            )
        }
        guard groups.contains(identifier) else { throw invalid("unqualified SystemGroup") }
        // Source-generated schema and a fresh identity; never import an Apple
        // metadata file or an identity from a previously initialized guest.
        return [
            "MCMMetadataIdentifier": identifier, "MCMMetadataUUID": UUID(uuid: uuid).uuidString,
            "MCMMetadataPersona": 499, "MCMMetadataContentClass": 13
        ]
    }

    static func validMetadata(_ metadata: [String: Any], identifier: String) -> Bool {
        groups.contains(identifier) && metadata["MCMMetadataIdentifier"] as? String == identifier
            && metadata["MCMMetadataPersona"] as? Int == 499
            && metadata["MCMMetadataContentClass"] as? Int == 13
            && (metadata["MCMMetadataUUID"] as? String).flatMap(UUID.init(uuidString:)) != nil
    }

    /// Inventory only the exact prepared components, retaining all native
    /// trusted identities. A partially prepared pair is never accepted.
    static func preparedPaths(in volume: HFSPlusVolume) throws -> [String] {
        let paths = try components.filter { component in
            guard let found = sites(component, in: try volume.contents(volume.record(at: component.path))) else {
                throw invalid("migration component differs")
            }
            return found.prepared
        }.map(\.path)
        guard paths.isEmpty || paths.count == components.count else {
            throw invalid("incomplete migration preparation")
        }
        return paths
    }

    static func install(system: URL, data: URL, activationPlan: Data, seed: String? = nil) throws -> Data {
        let s = try HFSPlusWriter(system)
        let d = try HFSPlusWriter(data)
        s.owner = (0, 0)
        d.owner = (0, 0)
        do {
            guard
                let build = s.plist(at: "System/Library/CoreServices/SystemVersion.plist")?["ProductBuildVersion"]
                    as? String,
                SystemEdits.majorVersion(s) == 10,
                let plan = try PropertyListSerialization.propertyList(from: activationPlan, format: nil)
                    as? [String: Any],
                plan["Build"] as? String == build,
                (plan["Overrides"] as? [String: Any])?["a6vjPkzcRjrsXmniFsm0dg"] as? Bool == true,
                d.plist(at: cloudPath)?["CloudConfigurationUIComplete"] as? Bool == true,
                !d.exists("keybags/systembag.kb"), !s.exists(A6Sealing.job), !s.exists(A6Sealing.executable)
            else {
                throw invalid("requires fresh iOS 10 volumes and the existing activation/setup plan")
            }
            // Validate every input before changing either disposable volume.
            let originals = try components.map { try s.contents(at: $0.path) }
            let prepared = try zip(components, originals).map { try prepare($0.1, component: $0.0) }
            let metadata = try groups.map { identifier -> Data in
                let path = groupRoot + identifier + "/" + metadataName
                if d.exists(path) {
                    guard let existing = d.plist(at: path) as? [String: Any],
                        validMetadata(existing, identifier: identifier)
                    else {
                        throw invalid("existing SystemGroup metadata differs")
                    }
                    return try d.contents(at: path)
                }
                return try PropertyListSerialization.data(
                    fromPropertyList: LaunchdCache.ordered(containerMetadata(identifier, seed: seed)), format: .binary,
                    options: 0)
            }
            for (component, bytes) in zip(components, prepared) { try s.put(bytes, at: component.path, mode: 0o755) }
            for (identifier, bytes) in zip(groups, metadata) {
                let path = groupRoot + identifier
                try d.makeDirectory(path, mode: 0o755)
                try d.put(bytes, at: path + "/" + metadataName, mode: 0o644)
            }
            try s.close()
            try d.close()
            return try JSONSerialization.data(
                withJSONObject: [
                    "schema": 1, "build": build, "mode": "first-normal-boot",
                    "components": components.indices.map {
                        [
                            "path": components[$0].path, "inputSHA256": Preparer.sha256(originals[$0]),
                            "outputSHA256": Preparer.sha256(prepared[$0])
                        ]
                    },
                    "containers": groups
                ], options: [.prettyPrinted, .sortedKeys])
        } catch {
            try? s.close()
            try? d.close()
            throw error
        }
    }
}
