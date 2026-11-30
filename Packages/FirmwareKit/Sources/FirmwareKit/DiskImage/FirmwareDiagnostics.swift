import Foundation
import HostRuntime

#if canImport(Darwin)
    import Darwin
#endif

/// Best-effort command diagnostics. A lost or blocked consumer must never
/// interrupt owned disk/child cleanup. Normal command delivery is awaited by
/// the CLI after resources have been released; cancellation stops this stream.
public enum FirmwareDiagnostics {
    #if os(macOS)
        private static let output = PipeOutput(fileDescriptor: STDERR_FILENO)
        public static func write(_ data: Data) { output.write(data) }
        public static func stop() { output.stop() }
        public static func finish() async -> Bool { await output.finish() }
    #else
        public static func write(_ data: Data) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
        public static func stop() {}
        public static func finish() async -> Bool { true }
    #endif
}
