#if os(macOS)
    // The web proxy on one running device: the host side's CA (WebProxyCA,
    // served by the helper's WebProxy), then, through the agent, the route (a legacy image without the
    // PAC) and the trust; lockdown's MCInstall profile only for a guest without an
    // agent (LockdownTools).

    import Crypto
    import DeviceRuntime
    import FirmwareSchema
    import Foundation
    import HostRuntime
    import HostServiceWire
    import Security

    public struct WebProxySetup: Sendable {
        public init(
            services: DeviceServices,
            guest: GuestServices,
            proxyDirectory: URL,
            stoppedTrust: (device: URL, storageKey: String)? = nil,
            iosVersion: String? = nil,
            reportParameters: [String: String] = [:]
        ) {
            self.services = services
            self.guest = guest
            self.proxyDirectory = proxyDirectory
            self.stoppedTrust = stoppedTrust
            self.iosVersion = iosVersion
            self.reportParameters = reportParameters
        }
        public let services: DeviceServices
        public let guest: GuestServices
        /// This device's web-proxy files (WebProxyConfiguration.directory).
        public let proxyDirectory: URL
        /// iPhone OS 1.x (no agent, no MCInstall): the device directory and storage key the stopped trust is judged
        /// against (FirmwareWire.trustAnchorFile, written when the stopped device took the certificate).
        public var stoppedTrust: (device: URL, storageKey: String)? = nil
        /// The guest's iOS version ("2.2", "3.1.3"), when known: iPhone OS 2.x has no MCInstall profile service.
        public var iosVersion: String? = nil
        /// The device's report parameters (its board and firmware), for a failure's report.
        public var reportParameters: [String: String] = [:]

        /// Configuration profiles over lockdown (`com.apple.mobile.MCInstall`) arrived in iPhone OS 3.0 (2.x has no such
        /// service) and fail for unsupervised root-CA installation on iOS 10+, so offering a profile outside 3.0–9.x
        /// always fails.
        public static func supportsProfile(iosVersion: String) -> Bool {
            iosVersion.compare("3.0", options: .numeric) != .orderedAscending
                && iosVersion.compare("10.0", options: .numeric) == .orderedAscending
        }

        private var proxyFile: String { WebProxyConfiguration.file(in: proxyDirectory).path }

        /// Both boards, no guest helper: routing is the image's PAC (always the proxy, DIRECT as fallback), or
        /// itproxy's configd setting on an image without one (GuestServices.routeThroughProxy), and the helper's
        /// proxy mode. Turning the proxy on trusts this
        /// device's CA in the guest silently through the agent (GuestServices.trustCertificate, the store
        /// keeps it); only a guest without an agent gets the configuration profile through lockdown's stock
        /// MCInstall service (lockdown-mcinstall, a child process like lockdown-tz), once: an installed
        /// profile is never offered again, and the UI says to tap Install (`.needsTap`).
        public func configure(enabled: Bool) async throws -> WebProxyStatus {
            await nameAssetServer()
            guard enabled else { return .ready }
            let config = URL(fileURLWithPath: proxyFile)
            let der: Data
            do {
                der =
                    SecCertificateCopyData(
                        try await Task.detached { try WebProxyCA.prepare(config: config) }.value.certificate
                    ) as Data
            } catch {
                logEvent("proxy: certificate preparation failed: \(error)")
                AppReports.failed("Network.proxyCertificateFailed", error)
                throw DeviceToolsError.failed("Couldn’t prepare the proxy certificate.")
            }
            if let stopped = stoppedTrust {
                return Self.trusted(der, device: stopped.device, storageKey: stopped.storageKey)
                    ? .ready : .needsRestart
            }
            let canOfferProfile = iosVersion.map(Self.supportsProfile) ?? true
            // The agent claims its channel shortly after lockdown answers; give it a moment before falling back.
            if await guest.agent.waitAlive(seconds: 15) {
                var step = "route"
                do {
                    try await guest.routeThroughProxy(localTool: Self.bundledGuestTool)
                    step = "trust"
                    try await guest.trustCertificate(der, localTool: Self.bundledGuestTool)
                    logEvent("proxy: certificate trusted through the guest agent")
                    return .ready
                } catch is CancellationError { throw CancellationError() } catch {
                    let fallback = canOfferProfile ? ", offering the profile instead" : ""
                    logEvent("proxy: agent trust failed\(fallback): \(error.localizedDescription)")
                    AppReports.failed(
                        "Network.proxyTrustFailed", error, reportParameters.merging(["step": step]) { $1 })
                    guard canOfferProfile else { throw error }
                }
            }
            guard canOfferProfile else {
                throw DeviceToolsError.failed("Couldn’t trust the proxy certificate.")
            }
            return try await services.offerProfile(proxyFile + ".ca.der", report: reportParameters) ? .needsTap : .ready
        }

        /// The guest asks the helper for its asset catalogs (AssetServer), whatever the proxy's mode: a device prepared
        /// before preparation wrote this, or one whose settings were reset. mobileassetd reads it as it starts, so one
        /// that runs already is stopped (launchd starts it again on demand; iOS 9 and 10 have no launchctl, and take it
        /// at its next start).
        private func nameAssetServer() async {
            guard let iosVersion,
                iosVersion.compare("\(AssetServer.firstMajor)", options: .numeric) != .orderedAscending,
                await guest.agent.waitAlive(seconds: 15)
            else { return }
            do {
                let server = GuestDefault(AssetServer.domain, AssetServer.key, .string(AssetServer.url))
                guard try await !guest.writeDefaults([server]).isEmpty else { return }
                _ = try? await guest.agent.spawn([GuestServices.launchctl, "stop", "com.apple.mobileassetd"])
            } catch { logEvent("proxy: couldn't name the asset server: \(error.localizedDescription)") }
        }

        /// A guest binary out of the package for the catalog's built-in device (the iPod's armv6; ittrust runs on the
        /// iPad too), for a guest whose package lacks it.
        public static func bundledGuestTool(_ name: String) throws -> Data {
            let catalog = FirmwareCatalog.bundled
            guard let builtIn = catalog.bundled?.keys.sorted().first.flatMap(catalog.entry(id:)),
                let arch = Board(rawValue: builtIn.board)?.arch,
                let pack = GuestPackage.bundledPack(
                    arch: arch, filesRoot: Bundled.filesRoot, guestRoot: Bundled.guestRoot),
                let tool = try GuestPackage.package(in: pack, board: builtIn.board, build: builtIn.build)?.1[
                    "bin/\(name)"]
            else {
                throw DeviceToolsError.toolMissing(name)
            }
            return tool
        }

        /// Whether the stopped device took `der` as an anchor in its current storage (FirmwareWire.trustAnchorFile).
        public static func trusted(_ der: Data, device: URL, storageKey: String) -> Bool {
            guard let data = try? Data(contentsOf: device.appendingPathComponent(FirmwareWire.trustAnchorFile)),
                let marker = try? JSONSerialization.jsonObject(with: data) as? [String: String]
            else { return false }
            let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
            return marker["sha1"] == sha1 && marker["key"] == storageKey
        }

        /// iPhone OS 1.x: writes the proxy CA into a stopped device before boot. A stopped edit refuses an FTL the guest
        /// did not shut down cleanly (for example after Stop), so a non-cancellation failure logs, reports
        /// `Network.proxyTrustFailed` (`step: "stopped"`), and lets the device start so a clean Shut Down can leave the
        /// FTL ready for the next start.
        public static func trustStoppedAnchor(
            reportParameters: [String: String] = [:],
            write: () async throws -> Bool
        ) async throws -> Bool {
            do {
                let written = try await write()
                if written { logEvent("proxy: certificate written into the stopped device's trust store") }
                return written
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logEvent("proxy: couldn't write certificate into the stopped device's trust store: \(error)")
                AppReports.failed(
                    "Network.proxyTrustFailed", error, reportParameters.merging(["step": "stopped"]) { $1 })
                return false
            }
        }
    }

#endif
