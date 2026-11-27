import Foundation
import HostServiceClient
import HostServiceWire
import Testing

@testable import LightTouchCore

/// WebProxySetup's iPhone OS 2.x handling: no MCInstall profile fallback where the service doesn't exist, and a
/// failing trust step through DeviceWebProxy.apply does not spin in a retry loop across foreground watch passes.
@Suite(.serialized) struct WebProxySetupTests {
    @Test func onlyIOS3AndLaterSupportConfigurationProfiles() {
        #expect(!WebProxySetup.supportsProfile(iosVersion: "1.1.4"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.1.1"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.2"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.2.1"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "3.0"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "3.1.3"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "4.2.1"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "7.1.2"))
    }

    @Test func ios2TrustFailureDoesNotOfferProfileOrRetryInALoop() async throws {
        let reported = LockedBox<[(String, [String: String])]>([])
        let previousSink = AppReports.sink
        AppReports.sink = { _, id, _, parameters, _ in
            guard parameters["firmware"] == "n72ap-5G77a" else { return }
            reported.withLock { $0.append((id, parameters)) }
        }
        defer { AppReports.sink = previousSink }

        try await withScratchDirectory { directory in
            let proxy = DeviceWebProxy(directory: { directory }, shortName: "iPod")
            _ = proxy.forward()

            let link = FakeGuestLink()
            link.files[GuestServices.proxyPAC] = Data("function FindProxyForURL() { return 'DIRECT'; }".utf8)
            let ittrust = "\(GuestServices.packageBin)/ittrust"
            link.files[ittrust] = Data()
            link.spawnOutput[ittrust] = (0, "Guest trust add: -50\n")

            let setup = WebProxySetup(
                services: DeviceServices(clientSocket: directory.appendingPathComponent("mux.sock").path),
                guest: GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()), packaged: true),
                proxyDirectory: directory,
                iosVersion: "2.2",
                reportParameters: ["board": "n72ap", "firmware": "n72ap-5G77a"]
            )

            // Five foreground watch passes: the first fails trust, the rest must not retry or offer a profile.
            var applied: Int?
            var thrownErrors: [String] = []
            for _ in 0..<5 {
                applied = try await proxy.apply(since: applied, isCurrent: { true }) { enabled in
                    do { return try await setup.configure(enabled: enabled) } catch {
                        thrownErrors.append(error.localizedDescription)
                        throw error
                    }
                }
            }

            let spawns = link.lock.withLock { link.spawns }
            let reports = reported.withLock { $0 }
            #expect(proxy.status == .failed)
            #expect(applied == 0, "the failed revision is marked attempted")
            #expect(spawns.count == 1, "ittrust ran once, not on every foreground watch pass (\(spawns.count))")
            #expect(
                thrownErrors.count == 1 && thrownErrors[0].contains("certificate"),
                "failed with the agent trust error, never falling back to lockdown-mcinstall: \(thrownErrors)"
            )
            #expect(reports.map(\.0) == ["Network.proxyTrustFailed"])
            #expect(reports.first?.1["step"] == "trust")
        }
    }
}

private nonisolated final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}
