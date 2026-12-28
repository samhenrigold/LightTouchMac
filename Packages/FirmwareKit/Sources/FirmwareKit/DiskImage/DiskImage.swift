// DiskImage: raw disk images attached and detached through macOS: hdiutil while it ships (deprecated on 27,
// functional), `diskutil image` otherwise. Mounting and fsck_hfs are VolumeMount's.
//
//   let dev = try await DiskImage.attach(image)                       // -nomount, nobrowse: "/dev/diskN"
//                                                               // (VolumeMount mounts it, with its options)
//   try await DiskImage.detach(dev, force: true)                // checked cleanup
//   try await DiskImage.attachedImages()                                  // [(image path, /dev/diskN)] (hdiutil info: no
//                                                               // diskutil equivalent lists image paths)
//
// The argv of each operation is a pure function of (backend, arguments), so both backends are unit-tested on
// every macOS; the real calls are tested on the backend the host has. Tools run through swift-subprocess.
// FIRMWAREKIT_DISK_IMAGE=hdiutil|diskutil overrides the choice (tests, and a host where one misbehaves).

import Foundation
import Subprocess
import System

public enum DiskImage {
    public enum Backend: String, Sendable { case diskutil, hdiutil }

    /// hdiutil while the running macOS still has it (deprecated on 27, functional), else `diskutil image`.
    /// FIRMWAREKIT_DISK_IMAGE=hdiutil|diskutil overrides (Debug only).
    public static let backend: Backend = {
        #if DEBUG
            if let b = ProcessInfo.processInfo.environment["FIRMWAREKIT_DISK_IMAGE"].flatMap(Backend.init) {
                return b
            }
        #endif
        return FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil") ? .hdiutil : .diskutil
    }()

    public struct Attached: Sendable, Equatable {
        public let device: String  // "/dev/diskN"
        public let mountPoint: String?  // where the volume was mounted, if the attach mounted it
    }

    static let raw = ["-imagekey", "diskimage-class=CRawDiskImage"]

    // MARK: argv (pure)

    /// The device only (nobrowse), never mounted: every mount is VolumeMount's, with its options (hdiutil has no way
    /// to ask for quarantine, which it gives only an image that is itself quarantined).
    static func attachCommand(_ image: URL, readOnly: Bool, backend: Backend) -> [String] {
        switch backend {
        case .hdiutil:
            return ["/usr/bin/hdiutil", "attach", "-plist"] + raw + (readOnly ? ["-readonly"] : [])
                + ["-nomount", "-nobrowse", image.path]
        case .diskutil:
            return ["/usr/sbin/diskutil", "image", "attach", "--plist"] + (readOnly ? ["--readOnly"] : [])
                + ["--noMount", "--nobrowse", image.path]
        }
    }

    static func detachCommand(_ dev: String, force: Bool, backend: Backend) -> [String] {
        switch backend {
        case .hdiutil: return ["/usr/bin/hdiutil", "detach", dev] + (force ? ["-force"] : [])
        case .diskutil:
            return ["/usr/sbin/diskutil", force ? "unmountDisk" : "eject"] + (force ? ["force", dev] : [dev])
        }
    }

    // MARK: operations

    /// The caller must serialize attachment of this image (managed storage owns
    /// its lease). Compensation cannot distinguish a simultaneous raw attach of
    /// the same image from a newly attached device owned by this operation.
    public static func attach(_ image: URL, readOnly: Bool = false, backend: Backend = backend) async throws -> Attached
    {
        try await attach(image, readOnly: readOnly, backend: backend, execute: run)
    }
    /// Internal executor boundary lets fixtures pause after an actual OS attach
    /// but before its result is delivered; production always uses the same runner.
    static func attach(
        _ image: URL,
        readOnly: Bool = false,
        backend: Backend = backend,
        execute: @Sendable ([String]) async throws -> String
    ) async throws -> Attached {
        let path = image.resolvingSymlinksInPath().path
        let isImage: @Sendable ((image: String, device: String)) -> Bool = { item in
            URL(fileURLWithPath: item.image).resolvingSymlinksInPath().path == path
        }
        // This image's devices only: a device node another image held before can be this attach's by now.
        let prior = Set(try await checkedAttachedImages().filter(isImage).map(\.device))
        var named: String?
        do {
            let out = try await execute(attachCommand(image, readOnly: readOnly, backend: backend))
            guard let attached = parseAttach(out) else {
                throw FirmwareError(.internal, "attach \(image.lastPathComponent): no device in \(out.suffix(600))")
            }
            named = attached.device
            try Task.checkCancellation()
            return attached
        } catch {
            // A device the tool's plist named is detached by name: `hdiutil info` can leave an attached image out
            // while others attach or detach. An attach can also take effect before its interrupted tool returns a
            // plist; then only newly observed devices for this exact image are detached.
            let named = named
            do {
                try await Task.detached {
                    if let named { return try await detach(named, force: true, backend: backend) }
                    for item in try await attachedImagesSeen() where isImage(item) && !prior.contains(item.device) {
                        try await detach(item.device, force: true, backend: backend)
                    }
                }.value
            } catch {
                FirmwareDiagnostics.write(Data("attach cleanup failed; image retained: \(error)\n".utf8))
            }
            throw error
        }
    }

    /// The whole-disk entry (shortest dev-entry) of an attach plist, and the mount point of whichever entity has one.
    static func parseAttach(_ text: String) -> Attached? {
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>", options: .backwards),
            let plist = try? PropertyListSerialization.propertyList(
                from: Data(text[start.lowerBound..<end.upperBound].utf8),
                format: nil
            ) as? [String: Any],
            let entities = plist["system-entities"] as? [[String: Any]]
        else { return nil }
        let devs = entities.compactMap { $0["dev-entry"] as? String }.map { $0.hasPrefix("/dev/") ? $0 : "/dev/" + $0 }
        guard let dev = devs.min(by: { $0.count < $1.count }) else { return nil }
        return Attached(device: dev, mountPoint: entities.compactMap { $0["mount-point"] as? String }.first)
    }

    /// Detaches `dev`, retrying for 5 s; failed cleanup remains an explicit error.
    public static func detach(_ dev: String, force: Bool = false, backend: Backend = backend) async throws {
        // Cleanup is awaited, but independent of the operation's cancellation.
        try await Task.detached {
            for i in 0..<10 {
                let (status, _) = try await exec(detachCommand(dev, force: force && i > 0, backend: backend))
                if status == 0 {
                    if backend == .diskutil, force, i > 0 { try await run(["/usr/sbin/diskutil", "eject", dev]) }
                    return
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw FirmwareError(.internal, "could not detach \(dev); attached image retained")
        }.value
    }

    /// Every attached disk image: (image path, its whole-disk /dev entry). `hdiutil info` (deprecated, still
    /// functional on 27) is the only listing that names the image file; diskutil's info has no path.
    public static func attachedImages() async throws -> [(image: String, device: String)] {
        try await checkedAttachedImages()
    }

    /// Force-detaches every attached image whose file is under `root` (a killed preparer's leftovers).
    public static func detachAll(under root: URL) async throws {
        let prefix = root.resolvingSymlinksInPath().path + "/"
        for (path, dev) in try await attachedImagesSeen()
        where URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(prefix) {
            do {
                try await detach(dev, force: true)
            } catch {
                // One detached by someone else since it was listed is already what this wanted.
                if try await checkedAttachedImages().contains(where: { $0.device == dev }) { throw error }
            }
        }
    }

    /// What cleanup detaches from: the attached images over three `hdiutil info` reads 100 ms apart. While other
    /// images attach or detach, one read can leave an attached image out ("cannot find IO media"); a device listed
    /// again under another image keeps the latest.
    static func attachedImagesSeen() async throws -> [(image: String, device: String)] {
        var seen: [String: String] = [:]
        for read in 0..<3 {
            if read > 0 { try await Task.sleep(for: .milliseconds(100)) }
            for item in try await checkedAttachedImages() { seen[item.device] = item.image }
        }
        return seen.map { (image: $0.value, device: $0.key) }
    }

    /// Cleanup must distinguish an empty attachment list from a failed query.
    public static func checkedAttachedImages() async throws -> [(image: String, device: String)] {
        let (status, out) = try await exec(["/usr/bin/hdiutil", "info", "-plist"])
        return try parseAttachments(status: status, output: out)
    }
    static func parseAttachments(status: Int32, output out: String) throws -> [(image: String, device: String)] {
        guard status == 0, let start = out.range(of: "<?xml"),
            let info = try? PropertyListSerialization.propertyList(
                from: Data(out[start.lowerBound...].utf8),
                format: nil
            ) as? [String: Any],
            let images = info["images"] as? [[String: Any]]
        else {
            throw FirmwareError(.internal, "could not inspect mounted disk images: \(out.suffix(600))")
        }
        return images.compactMap { image in
            guard let path = image["image-path"] as? String,
                let dev = (image["system-entities"] as? [[String: Any]])?.compactMap({ $0["dev-entry"] as? String })
                    .min(by: { $0.count < $1.count })
            else { return nil }
            return (path, dev)
        }
    }

    // MARK: running tools

    /// Runs a tool; throws with its output on a non-zero exit. Returns its output.
    @discardableResult
    static func run(_ argv: [String]) async throws -> String {
        let (status, out) = try await exec(argv)
        guard status == 0 else {
            throw FirmwareError(
                .internal,
                "\((argv[0] as NSString).lastPathComponent) \(argv.dropFirst().prefix(2).joined(separator: " ")) failed (\(status)): \(out)"
            )
        }
        return out
    }

    /// (status, stdout then stderr), stdin closed. Suspends while the actual
    /// library owns and reaps the child; cancellation/spawn failure stay errors.
    static func exec(_ argv: [String]) async throws -> (Int32, String) {
        let result = try await Subprocess.run(
            .path(FilePath(argv[0])),
            arguments: Arguments(Array(argv.dropFirst())),
            input: .none,
            output: .string(limit: 1 << 24),
            error: .string(limit: 1 << 24)
        )
        try Task.checkCancellation()
        let status: Int32 =
            switch result.terminationStatus {
            case .exited(let code): Int32(truncatingIfNeeded: code)
            case .signaled(let signal): -Int32(truncatingIfNeeded: signal)
            }
        return (status, result.standardOutput + result.standardError)
    }
}
