// Notices a running device's files being pulled out from under its helper:
// base/, overlay/ and the overlay's files (the pages and NOR QEMU has open)
// deleted, renamed or replaced. Only what the guest owns: never Devices/<uuid>
// itself, where the app rewrites device.plist, web-proxy.*, work/ and IPAs/ while
// the device runs (those fired the notice on every boot and proxy toggle). The
// helper keeps running on the unlinked inodes and the guest never notices; the
// app says so, and Stop skips flushing into a dead inode. Foundation only:
// tests/drivers/helper-driver compiles it.

import Foundation

public nonisolated final class DeviceFileWatch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LightTouch.files")
    #if os(macOS)
        private var sources: [any DispatchSourceFileSystemObject] = []
    #else
        private var watchedCount = 0
        private var timer: (any DispatchSourceTimer)?
    #endif

    /// What the notice says once anything under the device moved.
    public static func notice(shortName: String) -> String {
        "Files of this \(shortName) were changed while it was running. Shut it down and start it again; unsaved changes may be lost."
    }

    /// `directories` and each of their direct children, and `files` (a NOR kept
    /// outside the overlay), are watched for delete, rename and revoke; `base`
    /// also for writes (nothing may add or remove an entry there).
    /// `onChange(path)` once per event, on a private queue.
    public init(directories: [URL], files: [URL] = [], base: URL?, onChange: @escaping @Sendable (String) -> Void) {
        let fm = FileManager.default
        #if os(macOS)
            var watched: [(URL, DispatchSource.FileSystemEvent)] = (directories + files).map {
                ($0, [.delete, .rename, .revoke])
            }
            for directory in directories {
                for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where !name.hasPrefix(".") {
                    watched.append((directory.appendingPathComponent(name), [.delete, .rename, .revoke]))
                }
            }
            if let base { watched.append((base, [.delete, .rename, .revoke, .write])) }
            for (url, events) in watched {
                let fd = open(url.path, O_EVTONLY)
                guard fd >= 0 else { continue }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: events, queue: queue)
                let path = url.path
                source.setEventHandler { onChange(path) }
                source.setCancelHandler { close(fd) }
                source.resume()
                sources.append(source)
            }
        #else
            var paths: [String] = (directories + files).map(\.path)
            for directory in directories {
                for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where !name.hasPrefix(".") {
                    paths.append(directory.appendingPathComponent(name).path)
                }
            }
            if let base { paths.append(base.path) }
            let existing = paths.filter { fm.fileExists(atPath: $0) }
            watchedCount = existing.count
            var baseline: [String: Date?] = [:]
            for p in existing {
                baseline[p] = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date
            }
            let basePath = base?.path
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
            timer.setEventHandler {
                let manager = FileManager.default
                for (path, origMod) in baseline {
                    if !manager.fileExists(atPath: path) {
                        onChange(path)
                        baseline.removeValue(forKey: path)
                    } else if path == basePath,
                        let mod = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                        mod != origMod
                    {
                        onChange(path)
                        baseline[path] = mod
                    }
                }
            }
            timer.resume()
            self.timer = timer
        #endif
    }

    public var count: Int {
        #if os(macOS)
            sources.count
        #else
            watchedCount
        #endif
    }

    deinit {
        #if os(macOS)
            for source in sources { source.cancel() }
        #else
            timer?.cancel()
        #endif
    }
}
