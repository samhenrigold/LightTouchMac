import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Native stream I/O preserves JSON-line ordering without holding cancellation
/// state across a blocking pipe write or occupying a cooperative worker.
public final class PipeOutput: Sendable {
    private struct State {
        var cancelled = false
        var pending = 0
        var failure: Int32?
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }
    private let state = PlatformLock(initialState: State())
    private let queue = DispatchQueue(label: "host-runtime.pipe-output")
    #if os(Windows)
        private let handle: FileHandle
    #else
        private let channel: DispatchIO
    #endif

    public init(fileDescriptor: Int32) {
        #if os(Windows)
            handle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: false)
        #else
            // Darwin supports suppressing SIGPIPE on this descriptor without changing
            // signal dispositions inherited by unrelated subprocess descriptors.
            #if canImport(Darwin)
                let signalError = fcntl(fileDescriptor, F_SETNOSIGPIPE, 1) == -1 ? errno : 0
            #else
                let signalError: Int32 = 0
            #endif
            channel = DispatchIO(type: .stream, fileDescriptor: fileDescriptor, queue: queue) { _ in }
            if signalError != 0 { state.withLock { $0.failure = signalError } }
        #endif
    }

    public func stop() {
        state.withLock { $0.cancelled = true }
        #if !os(Windows)
            channel.close(flags: .stop)
        #endif
    }

    public func write(_ data: Data) {
        #if os(Windows)
            state.withLock { state in
                guard !state.cancelled else { return }
                state.pending += 1
                queue.async { [self] in
                    var writeError: Int32 = 0
                    if !self.state.withLock({ $0.cancelled }) {
                        do {
                            try self.handle.write(contentsOf: data)
                        } catch {
                            writeError = 5
                        }
                    }
                    let (waiters, success) = self.state.withLock {
                        current -> ([CheckedContinuation<Bool, Never>], Bool) in
                        current.pending -= 1
                        if writeError != 0 && !current.cancelled { current.failure = writeError }
                        guard current.pending == 0 else { return ([], false) }
                        let waiters = current.waiters
                        current.waiters.removeAll()
                        return (waiters, current.failure == nil)
                    }
                    for waiter in waiters { waiter.resume(returning: success) }
                }
            }
        #else
            let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
            // Submission is nonblocking; the native stream channel serializes writes.
            state.withLock { state in
                guard !state.cancelled else { return }
                state.pending += 1
                channel.write(offset: 0, data: bytes, queue: queue) { [self] done, _, error in
                    guard done else { return }
                    let (waiters, success) = self.state.withLock {
                        current -> ([CheckedContinuation<Bool, Never>], Bool) in
                        current.pending -= 1
                        if error != 0 && !current.cancelled { current.failure = error }
                        guard current.pending == 0 else { return ([], false) }
                        let waiters = current.waiters
                        current.waiters.removeAll()
                        return (waiters, current.failure == nil)
                    }
                    for waiter in waiters { waiter.resume(returning: success) }
                }
            }
        #endif
    }

    /// Joins every queued native callback. True means no recorded delivery
    /// error; after stop it does not certify that cancelled bytes were delivered.
    public func finish() async -> Bool {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Bool? in
                guard state.pending != 0 else { return state.failure == nil }
                state.waiters.append(continuation)
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }
}
