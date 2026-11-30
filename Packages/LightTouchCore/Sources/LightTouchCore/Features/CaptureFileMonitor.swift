import Foundation

/// Watches the captured file itself so a Finder move to Trash dismisses its banner.
@MainActor
public final class CaptureFileMonitor {
    #if os(macOS)
        private var source: (any DispatchSourceFileSystemObject)?
    #else
        private nonisolated(unsafe) var source: (any DispatchSourceTimer)?
    #endif

    public init?(url: URL, onRemoval: @escaping @MainActor () -> Void) {
        #if os(macOS)
            let descriptor = open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.delete, .rename, .revoke],
                queue: .main
            )
            self.source = source
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.source != nil else { return }
                    // Renaming or moving the file also invalidates the banner's URL.
                    guard !FileManager.default.fileExists(atPath: url.path) else { return }
                    self.cancel()
                    onRemoval()
                }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
        #else
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let source = DispatchSource.makeTimerSource(queue: .main)
            self.source = source
            source.schedule(deadline: .now() + 1.0, repeating: 1.0)
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.source != nil else { return }
                    guard !FileManager.default.fileExists(atPath: url.path) else { return }
                    self.cancel()
                    onRemoval()
                }
            }
            source.resume()
        #endif
    }

    public func cancel() {
        source?.cancel()
        source = nil
    }
    deinit { source?.cancel() }
}
