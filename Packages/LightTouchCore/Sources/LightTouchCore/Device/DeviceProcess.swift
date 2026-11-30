import DeviceRuntime
import Foundation
import HostRuntime

#if canImport(CoreGraphics)
    import CoreGraphics
#endif

/// GUI presentation and native-log capture around the shared session owner.
/// Spawn, boot, cancellation, death ordering and exclusive reaping live in DeviceRuntime.
@MainActor public final class DeviceProcess {
    public let profile: Board
    private let process: DeviceSessionProcess
    private let log: ProcessLogCapture?
    public private(set) var deathReason: String?
    public var link: DeviceLink { process.link }
    public var info: HelperInfo? { process.info }
    public var status: SharedStatus? { process.status }
    public var isDead: Bool { process.isDead }
    /// How the helper ended, once it has: deathReason's classification.
    public var death: DeviceProcessDeath? { process.death }
    /// How the helper process terminated, if it was spawned and reaped.
    public var termination: DeviceTermination? { process.termination }
    /// QEMU's own exit code from the helper's last event, if any.
    public var qemuExitCode: Int32? { process.qemuExitCode }
    /// The underlying error thrown by stopped-storage preparation before spawn, if any.
    public var preparationError: (any Error)? { process.preparationError }
    /// How the helper's process ended ("signaled(11), QEMU exit none"), once it has.
    public private(set) var exitStatus: String?
    /// Structured, PII-free telemetry fields and underlying error for `Device.helperDied`.
    public var deathTelemetry: (error: (any Error)?, parameters: [String: String])? {
        guard let death else { return nil }
        return Self.deathTelemetry(
            death: death,
            termination: termination,
            qemuExitCode: qemuExitCode,
            preparationError: preparationError
        )
    }
    public var onAudio: ((LinkEvent) -> Void)? {
        get { process.onAudio }
        set { process.onAudio = newValue }
    }
    public var onGuestPasteboard: ((String) -> Void)? {
        get { process.onGuestPasteboard }
        set { process.onGuestPasteboard = newValue }
    }
    public var onAgentReport: ((String) -> Void)? {
        get { process.onAgentReport }
        set { process.onAgentReport = newValue }
    }
    public var onGLESRefusals: ((String) -> Void)? {
        get { process.onGLESRefusals }
        set { process.onGLESRefusals = newValue }
    }
    public var onDeath: ((String) -> Void)?

    public init(
        instance: UUID,
        profile: Board,
        log url: URL,
        lease: URL? = nil,
        helper: URL? = nil,
        requirement: String? = nil
    ) {
        self.profile = profile
        do { log = try ProcessLogCapture(url: url) } catch {
            logEvent("device helper: native.log unavailable at \(url.path): \(error.localizedDescription)")
            log = nil
        }
        var configuration = DeviceLink.Configuration(instance: instance, outputDescriptor: log?.writeDescriptor ?? -1)
        if let helper { configuration.helper = helper }
        configuration.board = profile.rawValue
        configuration.requirement = requirement
        configuration.lease = lease
        process = DeviceSessionProcess(configuration: configuration)
        var terminationLog: String?
        process.onTermination = { [weak self] pid, termination, code in
            let status = "\(termination), QEMU exit \(code.map(String.init) ?? "none")"
            self?.exitStatus = status
            terminationLog = "device helper \(pid): \(status)"
        }
        process.onDeath = { [weak self] death in
            guard let self else { return }
            let reason = Self.reason(death, profile: self.profile)
            self.deathReason = reason
            if let terminationLog { logEvent("\(terminationLog) — \(reason)") }
            self.log?.flush()
            self.onDeath?(reason)
        }
    }

    public func start(
        _ configure: @escaping (HelperInfo) -> BootConfig?,
        preparation: (@MainActor () async throws -> Void)? = nil,
        completion: @escaping (Result<HelperInfo, DeviceLinkError>) -> Void
    ) {
        process.start(
            { [weak self] info in
                self?.checkBoard(info)
                return configure(info)
            },
            preparation: preparation,
            completion: { result in
                if case .failure(let error) = result { logEvent("device helper: didn’t start: \(error)") }
                completion(result)
            }
        )
    }

    public func terminate() { process.terminate() }
    public func kill() { process.kill() }
    public func waitForExit(timeout: TimeInterval) async -> Bool { await process.waitForExit(timeout: timeout) }

    public static func reason(_ death: DeviceProcessDeath, profile: Board) -> String {
        switch death {
        case .startFailed(.helperFailure(DeviceLinkWire.leaseRefusal)): DeviceLinkWire.leaseRefusal
        case .startFailed: "The \(profile.shortName) didn’t start."
        case .stopped: profile.stoppedReason
        case .unexpected: "The \(profile.shortName) stopped unexpectedly."
        }
    }

    /// Structured, PII-free telemetry for a helper's death: process termination (`exitCode`/`signal`/`termination`),
    /// QEMU exit code, death classification, start-failure reason, and the underlying error (the preparation error
    /// itself rather than its `DeviceLinkError.helperFailure` wrapper).
    public static func deathTelemetry(
        death: DeviceProcessDeath,
        termination: DeviceTermination?,
        qemuExitCode: Int32?,
        preparationError: (any Error)?
    ) -> (error: (any Error)?, parameters: [String: String]) {
        var parameters: [String: String] = [:]
        switch termination {
        case .exited(let code):
            parameters["termination"] = "exited"
            parameters["exitCode"] = String(code)
        case .signaled(let sig):
            parameters["termination"] = "signaled"
            parameters["signal"] = String(sig)
        case .unknown:
            parameters["termination"] = "unknown"
        case nil:
            parameters["termination"] = "notSpawned"
        }
        if let qemuExitCode { parameters["qemuExit"] = String(qemuExitCode) }
        var error: (any Error)?
        switch death {
        case .stopped:
            parameters["death"] = "stopped"
        case .unexpected:
            parameters["death"] = "unexpected"
        case .startFailed(let linkError):
            parameters["death"] = "startFailed"
            if let preparationError {
                parameters["reason"] = "preparationFailed"
                error = preparationError
            } else {
                error = linkError
                switch linkError {
                case .spawnFailed(let code):
                    parameters["reason"] = "spawnFailed"
                    parameters["errno"] = String(code)
                case .rendezvous: parameters["reason"] = "rendezvous"
                case .rejected: parameters["reason"] = "rejected"
                case .timedOut: parameters["reason"] = "timedOut"
                case .protocolMismatch: parameters["reason"] = "protocolMismatch"
                case .helperFailure(let message):
                    if message == DeviceLinkWire.leaseRefusal {
                        parameters["reason"] = "leaseRefused"
                    } else if message == "not booted" {
                        parameters["reason"] = "notBooted"
                    } else {
                        parameters["reason"] = "helperFailure"
                    }
                case .closed: parameters["reason"] = "closed"
                }
            }
        }
        return (error, parameters)
    }

    private func checkBoard(_ info: HelperInfo) {
        logEvent(
            "emulator dylib: \(info.dylibPath) (built \(Date(timeIntervalSince1970: info.dylibModified)), build \(info.buildID ?? "unknown")) in helper \(info.pid)"
        )
        if info.deviceInfo == nil {
            logEvent("display: libqemu-arm.dylib has no machine for \(profile.rawValue)")
            AppReports.failed("Device.noMachine", nil, ["board": profile.rawValue])
        }
    }
}
