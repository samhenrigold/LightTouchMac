import Foundation
import HostServiceClient
import HostServiceWire
import Testing

@testable import LightTouchCore

/// WebProxySetup's guest-agent and MCInstall profile handling: no MCInstall profile fallback where the service doesn't
/// exist (iPhone OS 2.x) or fails for unsupervised root CAs (iOS 10+), baked system-volume tools on iOS 10+, and a
/// failing trust step through DeviceWebProxy.apply does not spin in a retry loop across foreground watch passes.
@Suite(.serialized) struct WebProxySetupTests {
    @Test func onlyIOS3Through9SupportConfigurationProfiles() {
        #expect(!WebProxySetup.supportsProfile(iosVersion: "1.1.4"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.1.1"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.2"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "2.2.1"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "3.0"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "3.1.3"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "4.2.1"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "7.1.2"))
        #expect(WebProxySetup.supportsProfile(iosVersion: "9.3.5"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "10.0"))
        #expect(!WebProxySetup.supportsProfile(iosVersion: "10.3.4"))
    }

    @Test func ios10UsesBakedProxyAndTrustToolsWithoutUploadingExecutablesToTmp() async throws {
        let reported = LockedBox<[(String, [String: String])]>([])
        let previousSink = AppReports.sink
        AppReports.sink = { _, id, _, parameters, _ in
            guard parameters["firmware"] == "n42ap-14G61" else { return }
            reported.withLock { $0.append((id, parameters)) }
        }
        defer { AppReports.sink = previousSink }

        try await withScratchDirectory { directory in
            let link = FakeGuestLink()
            let bakedProxy = "\(GuestServices.bakedBin)/ltm-itproxy"
            let bakedTrust = "\(GuestServices.bakedBin)/ltm-ittrust"
            link.files[bakedProxy] = Data()
            link.files[bakedTrust] = Data()
            link.spawnOutput[bakedProxy] = (0, "Proxy enabled\n")
            link.spawnOutput[bakedTrust] = (0, "Guest trust add: 0\n")

            let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()), packaged: false)
            let localCalled = LockedBox(false)
            let localTool: (String) throws -> Data = { name in
                localCalled.withLock { $0 = true }
                throw DeviceToolsError.toolMissing(name)
            }
            try await guest.routeThroughProxy(localTool: localTool)
            try await guest.trustCertificate(Data([0x30, 0x82]), localTool: localTool)

            let spawns = link.lock.withLock { link.spawns }
            #expect(!localCalled.withLock { $0 }, "baked tools ran without falling back to localTool")
            #expect(spawns.count == 2)
            #expect(spawns[0] == [bakedProxy, "on"])
            #expect(spawns[1].count == 3 && spawns[1][0] == bakedTrust && spawns[1][1] == "add")
            #expect(reported.withLock { $0 }.isEmpty)
        }
    }

    @Test func unbakedLegacyGuestFallsBackToUploadingToolToTmp() async throws {
        let link = FakeGuestLink()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()), packaged: false)
        // FakeGuestLink returns empty stdout for random /tmp paths, so routeThroughProxy throws after spawning /tmp.
        _ = try? await guest.routeThroughProxy { name in
            #expect(name == "itproxy")
            return Data("fake-itproxy".utf8)
        }
        let spawns = link.lock.withLock { link.spawns }
        #expect(spawns.count == 2)
        #expect(spawns[0] == ["\(GuestServices.bakedBin)/ltm-itproxy", "on"])
        #expect(spawns[1].first?.hasPrefix("/tmp/ltm-itproxy-") == true)
    }

    @Test func ios10RouteFailureDoesNotOfferProfile() async throws {
        let reported = LockedBox<[(String, [String: String])]>([])
        let previousSink = AppReports.sink
        AppReports.sink = { _, id, _, parameters, _ in
            guard parameters["firmware"] == "n42ap-14G61-old" else { return }
            reported.withLock { $0.append((id, parameters)) }
        }
        defer { AppReports.sink = previousSink }

        try await withScratchDirectory { directory in
            let link = FakeGuestLink()
            let bakedProxy = "\(GuestServices.bakedBin)/ltm-itproxy"
            link.files[bakedProxy] = Data()
            link.spawnOutput[bakedProxy] = (-85, "")
            let setup = WebProxySetup(
                services: DeviceServices(clientSocket: directory.appendingPathComponent("mux.sock").path),
                guest: GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()), packaged: false),
                proxyDirectory: directory,
                iosVersion: "10.3.4",
                reportParameters: ["board": "n42ap", "firmware": "n42ap-14G61-old"]
            )

            await #expect(throws: Error.self) {
                _ = try await setup.configure(enabled: true)
            }
            let reports = reported.withLock { $0 }
            #expect(reports.map(\.0) == ["Network.proxyTrustFailed"])
            #expect(reports.first?.1["step"] == "route")
        }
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

    /// A device prepared before AssetServer existed would be offered Apple's updates: whatever its proxy's mode, a guest
    /// that updates over the air (iOS 5 on) is told the helper's server, its running daemon with it, once.
    @Test(arguments: ["4.3.5", "5.0", "10.3.4"]) func aGuestThatUpdatesOverTheAirAsksTheHelper(version: String)
        async throws
    {
        try await withScratchDirectory { directory in
            let link = FakeGuestLink()
            let setup = WebProxySetup(
                services: DeviceServices(clientSocket: directory.appendingPathComponent("mux.sock").path),
                guest: GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache())),
                proxyDirectory: directory,
                iosVersion: version
            )
            for _ in 0..<2 { #expect(try await setup.configure(enabled: false) == .ready) }

            let path = "/var/mobile/Library/Preferences/com.apple.MobileAsset.plist"
            let written = try link.lock.withLock { link.files[path] }.map {
                try PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: String]
            }
            let updates = version != "4.3.5"
            #expect(written == (updates ? ["MobileAssetServerURL": "http://10.0.2.100:3128/assets"] : nil))
            #expect(
                link.lock.withLock { link.spawns }
                    == (updates ? [["/bin/launchctl", "stop", "com.apple.mobileassetd"]] : [])
            )
        }
    }

    @Test func stoppedTrustAnchorFailureDoesNotBlockBootAndStillPropagatesCancellation() async throws {
        let reported = LockedBox<[(String, [String: String])]>([])
        let previousSink = AppReports.sink
        AppReports.sink = { _, id, _, parameters, _ in
            guard parameters["firmware"] == "m68ap-1A543a" else { return }
            reported.withLock { $0.append((id, parameters)) }
        }
        defer { AppReports.sink = previousSink }

        let written = try await WebProxySetup.trustStoppedAnchor(
            reportParameters: ["board": "m68ap", "firmware": "m68ap-1A543a"]
        ) {
            throw DeviceToolsError.failed("FTL was not shut down cleanly")
        }
        #expect(!written)
        let reports = reported.withLock { $0 }
        #expect(reports.map(\.0) == ["Network.proxyTrustFailed"])
        #expect(reports.first?.1["step"] == "stopped")

        await #expect(throws: CancellationError.self) {
            _ = try await WebProxySetup.trustStoppedAnchor(
                reportParameters: ["board": "m68ap", "firmware": "m68ap-1A543a"]
            ) {
                throw CancellationError()
            }
        }
    }
}

private nonisolated final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}
