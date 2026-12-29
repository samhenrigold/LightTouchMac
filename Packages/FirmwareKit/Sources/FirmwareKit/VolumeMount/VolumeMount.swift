// VolumeMount: a raw HFS+ image attached and mounted through macOS, for Finder and for what a stopped edit made there
// needs (mount, unmount, fsck_hfs), as an ordinary user. What FirmwareKit itself writes goes through HFSPlusWriter.
//
// A mount is noowners: chown is refused, so owners are set afterwards with HFSPlusVolume.setOwner. The device wrote
// what is on it, links included: files are read and written through DevicePath, and it is mounted nosuid and nodev.

import Foundation

public enum VolumeMount {
    /// What macOS drops on a mounted volume; removed from its root before unmounting.
    public static let junk = [".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DS_Store"]

    /// Mounts `image` read-write at `mountPoint` (created if needed), runs `body` with the mount root, then
    /// removes `junk`, unmounts (retrying while Spotlight or fseventsd hold the volume), checks it with
    /// `fsck_hfs -fn` and detaches (findings that are only folder counts are set offline and rechecked:
    /// `repairingFolderCounts`). A volume that would not unmount is never fsck'd (a mounted volume
    /// reports bogus damage); it is force-detached and the call throws. When `body` throws, its error wins.
    nonisolated(nonsending) public static func withMounted<T>(
        _ image: URL,
        at mountPoint: URL,
        _ body: (URL) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let mountPoint = try DevicePath.real(mountPoint)
        let journal = (try? HFSPlusVolume(image).journalSnapshot()) ?? nil
        let dev = try await attach(image)
        let value: T
        do {
            try await mount(dev, at: mountPoint, options: "nobrowse,noowners,nosuid,nodev")
            try Task.checkCancellation()
            value = try await body(mountPoint)
            try Task.checkCancellation()
        } catch {
            // Original body/cancellation diagnostic wins; cleanup failure is explicit.
            do { _ = try await finish(dev: dev, mountPoint: mountPoint, check: false) } catch {
                FirmwareDiagnostics.write(Data("mount cleanup: \(error)\n".utf8))
            }
            throw error
        }
        let fsck = try await repairingFolderCounts(
            image,
            try await finish(dev: dev, mountPoint: mountPoint, check: true)
        )
        guard fsck.ok else {
            throw FirmwareError(
                .internal,
                "fsck_hfs is not happy with \(image.lastPathComponent): \(fsck.output.prefix(400)) … \(fsck.output.suffix(600))"
            )
        }
        if let journal { try HFSPlusVolume(image, writable: true).restore(journal) }
        return value
    }

    private static func finish(dev: String, mountPoint: URL, check shouldCheck: Bool) async throws -> (
        ok: Bool, output: String
    ) {
        try await Task.detached {
            for name in junk { try? FileManager.default.removeItem(at: mountPoint.appendingPathComponent(name)) }
            var unmounted = false
            for _ in 0..<20 {
                if (try? await run("/sbin/umount", [mountPoint.path])) != nil {
                    unmounted = true
                    break
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            var checked: (ok: Bool, output: String) = (false, "")
            do {
                if unmounted && shouldCheck { checked = try await check(dev) }
            } catch {
                await cleanupDetach(dev)
                throw error
            }
            try await detach(dev, force: !unmounted)
            guard unmounted else { throw FirmwareError(.internal, "could not unmount \(mountPoint.path) (\(dev))") }
            return checked
        }.value
    }

    /// Awaited independent teardown; callers retain their resource owner until it returns.
    static func cleanupDetach(_ dev: String, force: Bool = false) async {
        do { try await detach(dev, force: force) } catch {
            FirmwareDiagnostics.write(Data("detach cleanup: \(error)\n".utf8))
        }
    }

    /// Attaches a raw image without mounting it; returns its /dev/diskN.
    public static func attach(_ image: URL) async throws -> String { try await DiskImage.attach(image).device }

    /// The device writes these volumes and is untrusted: a mount for Finder is quarantined (Gatekeeper checks what is
    /// opened from it, and a file copied out carries the quarantine), and its setuid bits and device nodes mean nothing
    /// on the Mac.
    static let finderOptions = "noowners,quarantine,nosuid,nodev"
    static let hiddenOptions = "nobrowse," + finderOptions

    /// mount(8), not diskutil: on a folder inside a volume mounted noowners (a data volume on its system volume's
    /// private/var) diskutil fails on macOS 15, and on 27 asks for an administrator's password, with every other mount on
    /// the Mac waiting for the answer. As diskutil does, a volume that wasn't unmounted cleanly is repaired first.
    private static func mount(_ dev: String, at mountPoint: URL, options: String, readOnly: Bool = false) async throws {
        if !readOnly, try await exec("/sbin/fsck_hfs", ["-q", dev]).0 != 0 {
            try await run("/sbin/fsck_hfs", ["-y", dev])
        }
        try await run(
            "/sbin/mount", ["-t", "hfs", "-o", options + (readOnly ? ",rdonly" : ""), dev, mountPoint.path])
    }

    /// Attaches `image` and mounts it where Finder shows it (diskutil's /Volumes/<name>), with finderOptions.
    public static func attachVisible(_ image: URL, readOnly: Bool = false) async throws -> DiskImage.Attached {
        let dev = try await DiskImage.attach(image, readOnly: readOnly).device
        do {
            try await run(
                "/usr/sbin/diskutil",
                ["mount"] + (readOnly ? ["readOnly"] : []) + ["-mountOptions", finderOptions, dev]
            )
            let info = try await run("/usr/sbin/diskutil", ["info", "-plist", dev])
            let plist = info.range(of: "<?xml").flatMap {
                try? PropertyListSerialization.propertyList(from: Data(info[$0.lowerBound...].utf8), format: nil)
            }
            guard let mountPoint = (plist as? [String: Any])?["MountPoint"] as? String, !mountPoint.isEmpty else {
                throw FirmwareError(.internal, "diskutil mounted \(dev) nowhere: \(info.suffix(600))")
            }
            return DiskImage.Attached(device: dev, mountPoint: mountPoint)
        } catch {
            await cleanupDetach(dev, force: true)
            throw error
        }
    }

    /// Attaches `image` and mounts it at `mountPoint` (created if needed) out of Finder's sidebar and Desktop
    /// (nobrowse), owners ignored, for a Finder window opened on the folder (hiddenOptions). Detaching the device
    /// unmounts it. The mount point it returns is the folder's real path (DevicePath).
    public static func attachHidden(_ image: URL, at mountPoint: URL, readOnly: Bool = false) async throws
        -> DiskImage.Attached
    {
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let mountPoint = try DevicePath.real(mountPoint)
        let dev = try await DiskImage.attach(image, readOnly: readOnly).device
        do {
            try await mount(dev, at: mountPoint, options: hiddenOptions, readOnly: readOnly)
        } catch {
            await cleanupDetach(dev, force: true)
            throw error
        }
        return DiskImage.Attached(device: dev, mountPoint: mountPoint.path)
    }

    /// `image` attached hidden on the folder `path` of the device volume mounted at `volume` (a data volume on its
    /// system volume's private/var): a folder on that volume, reached without following a link, never one a link
    /// there leads to.
    public static func attachHidden(_ image: URL, on volume: String, at path: String, readOnly: Bool = false)
        async throws -> DiskImage.Attached
    {
        let folder = URL(fileURLWithPath: volume).appendingPathComponent(path)
        guard DevicePath.isDirectory(folder) else {
            throw FirmwareError(.unsupported, "\(folder.path): not a folder on the volume (links are not followed)")
        }
        return try await attachHidden(image, at: folder, readOnly: readOnly)
    }

    /// Detaches `dev`, retrying; with `force`, the retries force it.
    /// Failure remains observable so callers cannot release ownership as if detached.
    public static func detach(_ dev: String, force: Bool = false) async throws {
        try await DiskImage.detach(dev, force: force)
    }

    /// `fsck_hfs -fn` (check only; -f because the data volume is journaled) of an attached, unmounted device.
    public static func check(_ dev: String) async throws -> (ok: Bool, output: String) {
        let (status, out) = try await exec("/sbin/fsck_hfs", ["-fn", dev])
        return (status == 0 && out.contains("appears to be OK"), out)
    }

    /// smoke #36: macOS 27's HFS driver now and then writes a directory's HFSX folder count as 0 at the unmount
    /// (seen on directories the edit only read, e.g. 7B500's private/var/log, and on fresh data volumes), so
    /// fsck finds "Incorrect folder count in a directory". When those are fsck's only findings, set the counts
    /// it names in the detached image and check again; the result of that check is what counts. Any other
    /// finding is returned as is.
    static func repairingFolderCounts(_ image: URL, _ fsck: (ok: Bool, output: String)) async throws -> (
        ok: Bool, output: String
    ) {
        guard !fsck.ok, let counts = folderCountFindings(fsck.output) else { return fsck }
        FirmwareDiagnostics.write(
            Data("\(image.lastPathComponent): fsck_hfs found only folder counts, set offline: \(counts)\n".utf8)
        )
        try HFSPlusVolume(image, writable: true).setFolderCounts(counts)
        let dev = try await attach(image)
        let again: (ok: Bool, output: String)
        do { again = try await check(dev) } catch {
            await cleanupDetach(dev)
            throw error
        }
        try await detach(dev)
        return again.ok ? again : (false, fsck.output + "\nafter setting the folder counts:\n" + again.output)
    }

    /// CNID -> the count fsck_hfs wants, when every finding in `output` is "Incorrect folder count in a directory
    /// (id = N)" + "(It should be X instead of Y)"; nil when there is any other finding (or none).
    static func folderCountFindings(_ output: String) -> [UInt32: UInt32]? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter {
                !$0.isEmpty && !$0.hasPrefix("** ") && !$0.hasPrefix("Executing fsck_hfs")
                    && !$0.hasPrefix("The volume name is ")
            }
        guard !lines.isEmpty, lines.count % 2 == 0 else { return nil }
        var counts: [UInt32: UInt32] = [:]
        for i in stride(from: 0, to: lines.count, by: 2) {
            guard
                let id = lines[i].wholeMatch(of: /Incorrect folder count in a directory \(id = (\d+)\)/).flatMap({
                    UInt32($0.1)
                }),
                let n = lines[i + 1].wholeMatch(of: /\(It should be (\d+) instead of \d+\)/).flatMap({ UInt32($0.1) })
            else { return nil }
            counts[id] = n
        }
        return counts
    }

    /// Runs a tool; throws with its output on a non-zero exit. Returns its output.
    @discardableResult
    static func run(_ tool: String, _ args: [String]) async throws -> String { try await DiskImage.run([tool] + args) }

    /// (status, stdout and stderr).
    static func exec(_ tool: String, _ args: [String]) async throws -> (Int32, String) {
        try await DiskImage.exec([tool] + args)
    }
}
