import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

/// Oracle plumbing for the HFS+ tests: an independent listing through hdiutil mounts, run on temp copies.
enum HFSOracle {
    /// One path as the mounted volume shows it; uid/gid only where the owners-on mount could read them, sha256 only
    /// for readable regular files, link only for symlinks.
    struct Walked {
        var uid: Int?
        var gid: Int?
        var mode = 0
        var flags = 0
        var size = 0
        var sha256: String?
        var link: String?
    }

    /// A listing through two read-only mounts of IMG (-owners on for uid/gid where reachable, off for the
    /// rest), keyed by path relative to the volume root ("" for the root). Independent of the catalog reader.
    static func walk(_ img: URL) async throws -> [String: Walked] {
        var owners: [String: (Int, Int)] = [:]
        try await mounted(img, owners: "on") { rel, _, st in owners[rel] = (Int(st.st_uid), Int(st.st_gid)) }
        var out: [String: Walked] = [:]
        try await mounted(img, owners: "off") { rel, p, st in
            var e = Walked(uid: owners[rel]?.0, gid: owners[rel]?.1)
            e.mode = Int(st.st_mode)
            e.flags = Int(st.st_flags)
            let type = st.st_mode & S_IFMT
            e.size = type == S_IFDIR ? 0 : Int(st.st_size)
            if type == S_IFLNK {
                e.link = try FileManager.default.destinationOfSymbolicLink(atPath: p)
            } else if type == S_IFREG, access(p, R_OK) == 0 {
                e.sha256 = try sha256(of: p)
            }
            out[rel] = e
        }
        return out
    }

    /// Attaches IMG read-only at a temp mount point and calls BODY(relative path, path, lstat) for the root and
    /// everything under it (symlinked directories not followed, unreadable directories skipped), then detaches.
    static func mounted(
        _ img: URL,
        owners: String,
        _ body: (String, String, stat) throws -> Void
    ) async throws {
        let mnt = FileManager.default.temporaryDirectory.appendingPathComponent("fk-walk.\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: mnt) }
        let attach = try await DiskImage.run([
            "/usr/bin/hdiutil", "attach", "-readonly", "-owners", owners, "-nobrowse", "-noverify", "-imagekey",
            "diskimage-class=CRawDiskImage", "-mountpoint", mnt, img.path
        ])
        let dev = String(attach.split(whereSeparator: \.isWhitespace).first ?? "")
        do {
            func visit(_ rel: String) throws {
                let p = rel.isEmpty ? mnt : mnt + "/" + rel
                var st = stat()
                guard lstat(p, &st) == 0 else { throw FirmwareError(.internal, "lstat \(p): errno \(errno)") }
                try body(rel, p, st)
            }
            try visit("")
            let e = FileManager.default.enumerator(atPath: mnt)!
            while let rel = e.nextObject() as? String { try visit(rel) }
        } catch {
            _ = try? await DiskImage.run(["/usr/bin/hdiutil", "detach", dev])
            throw error
        }
        _ = try await DiskImage.run(["/usr/bin/hdiutil", "detach", dev])
    }

    static func sha256(of path: String) throws -> String {
        let f = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? f.close() }
        var h = SHA256()
        while let c = try f.read(upToCount: 1 << 22), !c.isEmpty { h.update(data: c) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let ipads = ["k48ap-7B500", "k48ap-8C148"].map(Oracle.firmware)
}

@Suite(.serialized, .detachesItsImages) struct HFSPlusTests {
}

@Suite(.detachesItsImages) struct HFSPlusNameTests {
    /// A name holding ":" on the host is stored with "/" in the catalog (1.0's zoneinfo/Etc/GMT-0:15): paths
    /// and lookups use the host's form, so the stopped edit can restore its metadata.
    @Test func slashInCatalogName() async throws {
        let dir = try Fixtures.tempDir("hfs-colon")
        defer { TemporaryTrees.remove(dir) }
        let image = dir.appendingPathComponent("v.img")
        try await VolumeMount.makeHFS(image, size: 8 << 20, name: "Colon")
        try await VolumeMount.withMounted(image, at: dir.appendingPathComponent("m")) { root in
            try Data("x".utf8).write(to: root.appendingPathComponent("GMT-0:15"))
        }
        let v = try HFSPlusVolume(image)
        #expect(try v.catalog().contains { $0.name == "GMT-0/15" })
        #expect(try v.paths().contains { $0.path == "GMT-0:15" })
        #expect(try v.contents(v.record(at: "GMT-0:15")) == Data("x".utf8))
    }
}
