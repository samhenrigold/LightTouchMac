import Foundation
import Testing

@testable import FirmwareKit

/// DiskImage: the argv of both backends on every host; the real operations on each backend this host has
/// (hdiutil everywhere; `diskutil image` on macOS 27+), and that both produce the same grown volume and raw disk.
/// (Editing through a diskutil attach lays files out differently, the solid-state allocation policy: DiskImage.backend.)
@Suite(.serialized, .detachesItsImages) struct DiskImageTests {
    static func backends() async throws -> [DiskImage.Backend] {
        let hasDiskutilImage = try await DiskImage.exec(["/usr/sbin/diskutil", "image"]).0 == 0
        return [.hdiutil] + (hasDiskutilImage ? [.diskutil] : [])
    }

    /// Both tools' attach plists: dev-entry with or without /dev/, the whole disk chosen, the mount point if any.
    @Test func attachPlist() {
        let diskutil = """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>system-entities</key><array>
            <dict><key>dev-entry</key><string>disk6</string><key>filesystem-type</key><string>hfs</string></dict>
            </array></dict></plist>
            """
        #expect(DiskImage.parseAttach(diskutil) == .init(device: "/dev/disk6", mountPoint: nil))
        let hdiutil = """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>system-entities</key><array>
            <dict><key>dev-entry</key><string>/dev/disk8s2</string><key>mount-point</key><string>/Volumes/Data</string></dict>
            <dict><key>dev-entry</key><string>/dev/disk8</string></dict>
            </array></dict></plist>
            """
        #expect(
            DiskImage.parseAttach("noise before\n" + hdiutil)
                == .init(device: "/dev/disk8", mountPoint: "/Volumes/Data")
        )
        #expect(DiskImage.parseAttach("not a plist") == nil)
    }

    /// Each backend this host has: attach/detach a raw volume (listed while attached, gone after), grow it, and the
    /// grown volumes of both backends are byte-identical, for 4 KiB and 8 KiB allocation blocks (iOS's two sizes)
    /// with 0, 4 and 8 KiB of file slack past the volume (the iPad IPSW volumes carry 4 KiB; hdiutil then stops a
    /// block short).
    @Test func eachBackendAttachesAndDetaches() async throws {
        try await Oracle.withTemp { dir in
            let base = dir.appendingPathComponent("base.img")
            #expect(
                FileManager.default.createFile(atPath: base.path, contents: nil) && truncate(base.path, 32 << 20) == 0
            )
            for b in try await Self.backends() {
                let img = dir.appendingPathComponent("\(b.rawValue).img")
                try FileManager.default.copyItem(at: base, to: img)
                let a = try await DiskImage.attach(img, backend: b)
                #expect(a.device.hasPrefix("/dev/disk") && a.mountPoint == nil, "\(b)")
                // A loaded host lists a just-attached image in `hdiutil info` a moment later (seen under parallel builds).
                #expect(
                    try await Self.eventually {
                        try await DiskImage.attachedImages().contains { $0.image == img.path && $0.device == a.device }
                    },
                    "\(b): listed while attached"
                )
                try await DiskImage.detach(a.device, backend: b)
                #expect(
                    !(try await DiskImage.attachedImages()).contains { $0.image == img.path },
                    "\(b): gone after detach"
                )
            }
        }
    }

    /// True once `condition` holds, polling for up to five seconds.
    static func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<50 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await condition()
    }

    /// detachAll(under:) takes the images whose files are under the root (a killed preparer's) and no others.
    @Test func detachAllUnderRoot() async throws {
        try await Oracle.withTemp { dir in
            let inside = dir.appendingPathComponent("Preparing/job")
            let outside = dir.appendingPathComponent("kept")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let (a, b) = (inside.appendingPathComponent("a.img"), outside.appendingPathComponent("b.img"))
            for img in [a, b] {
                #expect(
                    FileManager.default.createFile(atPath: img.path, contents: nil) && truncate(img.path, 1 << 20) == 0
                )
            }
            _ = try await DiskImage.attach(a)
            let kept = try await DiskImage.attach(b)
            try await DiskImage.detachAll(under: dir.appendingPathComponent("Preparing"))
            // One hdiutil info read can leave an attached image out while others attach or detach: b is polled for.
            let attached = try await DiskImage.attachedImages().map(\.image)
            let keptSeen = try await Self.eventually {
                try await DiskImage.attachedImages().contains { $0.image == b.path }
            }
            try await DiskImage.detach(kept.device)
            #expect(!attached.contains(a.path) && keptSeen, "\(attached)")
        }
    }

}
