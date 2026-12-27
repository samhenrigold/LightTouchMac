import Foundation
import Testing

@testable import FirmwareKit

/// Fixture plumbing shared by the wave-A2 tests: firmware lives in ~/Developer/qemu-ios-files and
/// ~/Downloads, qemu-ios builds in Oracle.qemuIOS (~/Developer/qemu-ios). Nothing is written there; every
/// output goes to a temp dir that the test deletes.
enum Fixtures {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let files = home.appendingPathComponent("Developer/qemu-ios-files")
    static let qemu = Oracle.qemuIOS

    static func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    /// Decrypted system volumes carrying the shared caches.
    static let rootfs: [String: (image: URL, raw: Bool, cache: String)] = [
        "7B500": (files.appendingPathComponent("ipad1/7B500/dec/rootfs.dmg"), false, "dyld_shared_cache_armv7"),
        "8C148": (files.appendingPathComponent("ipad1/repro-8C148/dec/rootfs.dmg"), false, "dyld_shared_cache_armv7"),
        "9B206": (
            files.appendingPathComponent("ipad1/repro/cache/ad9b607439250f2337fe132890dadc4c487beca8/rootfs.dmg"),
            false,
            "dyld_shared_cache_armv7"
        ),
        "7E18": (files.appendingPathComponent("ipod-ipsw/scratch/stock-7E18.img"), true, "dyld_shared_cache_armv6"),
        "8C148-ipod": (
            files.appendingPathComponent("ipod-ipsw/cache/b9efddc7bb4350c237a8d3846af61bbfc8a2f647/rootfs.dmg"), false,
            "dyld_shared_cache_armv6"
        ),
        // before shared caches: iPod touch 2G 2.2.1, and the original iPhone's 1.0 in the app's decrypt cache
        "5H11a": (
            files.appendingPathComponent("ipod-ipsw/cache/9af5625ea34acdd8abeb6fce71a72651d0c815d5/rootfs.dmg"), false,
            ""
        ),
        "1A543a": (
            home.appendingPathComponent(
                "Library/Caches/gold.samhenri.LightTouchMac/Decrypted/decrypted-v2/fb8bb3ee2e9a997affbb97868599f2995c78209c/d6a7625a6d54ad917a51a2bbd4a1a3aaa43ea34e0993dcd0798cbf10b31eaf2e/rootfs.dmg"
            ), false, ""
        ),
        // no persistent decrypted 7B367 rootfs; point FK_7B367_ROOTFS at one (ipad1_fw.py output) to include it
        "7B367": (
            URL(fileURLWithPath: ProcessInfo.processInfo.environment["FK_7B367_ROOTFS"] ?? "/nonexistent"), false,
            "dyld_shared_cache_armv7"
        )
    ]

    static func tempDir(_ tag: String) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fk-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        TestDirectories.current?.add(u)
        TemporaryTrees.remember(u)
        return u
    }

    /// A journaled case-sensitive volume at `image` that `body` fills offline (HFSPlusWriter), for a test whose subject
    /// is what is done to the volume afterwards: no attach or mount, which the host's disk arbitration serializes
    /// across every test running (seconds each on a loaded Mac). New items are the host user's; set owners after.
    static func makeVolume(_ image: URL, size: Int64, name: String, _ body: (HFSPlusWriter) throws -> Void) throws {
        try HFSPlusWriter.makeHFS(image, size: size, name: name)
        let w = try HFSPlusWriter(image)
        try body(w)
        try w.close()
    }

    @discardableResult
    static func run(_ args: [String], env: [String: String] = [:]) throws -> (status: Int32, out: Data, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, o, String(decoding: e, as: UTF8.self))
    }

    /// Copies `paths` (relative to the volume root) out of a read-only attach of the build's volume into `dir`.
    /// Attaches are serialized and each file is extracted once per test run (into `shared`, removed at exit);
    /// a volume someone already has mounted is read where it is, and left mounted.
    static func extract(build: String, paths: [String], to dir: URL) throws -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        var missing = paths.filter { !exists(sharedFile(build, $0)) }
        if !missing.isEmpty {
            let fs = rootfs[build]!
            var mnt = mountedAt(fs.image)
            let ours = mnt == nil
            if ours {
                let m = shared.appendingPathComponent("mnt-\(build)")
                try FileManager.default.createDirectory(at: m, withIntermediateDirectories: true)
                var args = ["hdiutil", "attach", "-readonly", "-nobrowse", "-noverify", "-mountpoint", m.path]
                if fs.raw { args += ["-imagekey", "diskimage-class=CRawDiskImage"] }
                let r = try run(args + [fs.image.path])
                guard r.status == 0 else { throw FirmwareError(.internal, "hdiutil attach: \(r.err)") }
                mnt = m
            }
            defer {
                if ours {
                    _ = try? run(["hdiutil", "detach", mnt!.path])
                    try? FileManager.default.removeItem(at: mnt!)
                }
            }
            for rel in missing {
                try FileManager.default.copyItem(at: mnt!.appendingPathComponent(rel), to: sharedFile(build, rel))
            }
            missing = []
        }
        return try paths.map { rel in
            let dst = dir.appendingPathComponent("\(build)-" + (rel as NSString).lastPathComponent)
            try FileManager.default.copyItem(at: sharedFile(build, rel), to: dst)
            return dst
        }
    }

    static let lock = NSLock()
    static let shared: URL = {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(
            "fk-fixtures-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        atexit { TemporaryTrees.remove(Fixtures.shared) }
        return u
    }()
    static func sharedFile(_ build: String, _ rel: String) -> URL {
        shared.appendingPathComponent(build + "-" + rel.replacingOccurrences(of: "/", with: "_"))
    }

    /// Where `image` is already attached and mounted, if it is.
    static func mountedAt(_ image: URL) -> URL? {
        guard let r = try? run(["hdiutil", "info", "-plist"]), r.status == 0,
            let info = try? PropertyListSerialization.propertyList(from: r.out, format: nil) as? [String: Any],
            let images = info["images"] as? [[String: Any]]
        else { return nil }
        let want = image.resolvingSymlinksInPath().path
        for img in images
        where (img["image-path"] as? String).map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) == want {
            for e in img["system-entities"] as? [[String: Any]] ?? [] {
                if let m = e["mount-point"] as? String { return URL(fileURLWithPath: m) }
            }
        }
        return nil
    }

    static func cache(_ build: String, to dir: URL) throws -> URL {
        try extract(build: build, paths: ["System/Library/Caches/com.apple.dyld/" + rootfs[build]!.cache], to: dir)[0]
    }
}

@Suite(.detachesItsImages) struct SharedCacheTests {
    @Test func thumbEntryCheck() {
        #expect(AppSyncCachePatch.looksLikeThumbEntry([0x80, 0xb5, 0x00, 0xaf]))  // push {r7,lr}  (3.x/4.x/5.0b)
        #expect(AppSyncCachePatch.looksLikeThumbEntry([0x2d, 0xe9, 0xf0, 0x4f]))  // push.w with lr
        #expect(AppSyncCachePatch.looksLikeThumbEntry([0x00, 0x22, 0xff, 0xf7]))  // 5.x thunk: movs r2,#0 ; b.w
        #expect(!AppSyncCachePatch.looksLikeThumbEntry([0x2d, 0xe9, 0xf0, 0x0f]))  // push.w without lr
        #expect(!AppSyncCachePatch.looksLikeThumbEntry([0x00, 0x20, 0x70, 0x47]))  // movs r0,#0 ; bx lr (no branch)
        #expect(!AppSyncCachePatch.looksLikeThumbEntry([0x00, 0x22, 0x00, 0x22]))  // movs ; movs (no branch)
        #expect(!AppSyncCachePatch.looksLikeThumbEntry([0x00, 0x00, 0x00, 0x00]))  // data
    }

}
