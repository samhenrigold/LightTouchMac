// Shared cross-platform guest app, file, accessibility, tweak, guest-package, and
// lifecycle operations used by both LightTouchWin (via LightTouchSwiftBridge) and
// LightTouchGTK (Linux). Reuses LightTouchCore's GuestPackage, GuestServices,
// TweakApplier, HiddenApp, AccessibilityFeature, BugReportInfo, and DiagnosticsExport.

import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import LegacyStore
import LightTouchCore
import ZipArchive

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public nonisolated struct GuestAppInfo: Sendable, Codable, Equatable, Identifiable {
    public var id: String { bundleID }
    public var bundleID: String
    public var name: String
    public var version: String
    public var sizeBytes: Int64
    public var containerPath: String?
    public var iconPath: String?

    public var subtitle: String {
        GuestAppTools.formatAppSubtitle(version: version, sizeBytes: sizeBytes)
    }

    public init(
        bundleID: String,
        name: String,
        version: String = "",
        sizeBytes: Int64 = 0,
        containerPath: String? = nil,
        iconPath: String? = nil
    ) {
        self.bundleID = bundleID
        self.name = name
        self.version = version
        self.sizeBytes = sizeBytes
        self.containerPath = containerPath
        self.iconPath = iconPath
    }
}

public nonisolated struct GuestFileContainer: Sendable, Codable, Equatable, Identifiable {
    public var id: String { rootPath }
    public var title: String
    public var rootPath: String

    public init(title: String, rootPath: String) {
        self.title = title
        self.rootPath = rootPath
    }
}

public nonisolated struct GuestFileInfo: Sendable, Codable, Equatable, Identifiable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var isDir: Bool
    public var size: Int64

    public init(name: String, path: String, isDir: Bool, size: Int64) {
        self.name = name
        self.path = path
        self.isDir = isDir
        self.size = size
    }
}

public nonisolated struct IPAInspectResult: Sendable, Equatable {
    public var bundleID: String
    public var displayName: String

    public init(bundleID: String, displayName: String) {
        self.bundleID = bundleID
        self.displayName = displayName
    }
}

public nonisolated struct GuestInstallResult: Sendable, Equatable {
    public var bundleID: String
    public var displayName: String
    public var output: String

    public init(bundleID: String, displayName: String, output: String) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.output = output
    }
}

public nonisolated enum GuestAppToolsError: LocalizedError, Sendable {
    case agentUnavailable
    case missingGuestTool(String)
    case invalidIPA

    public var errorDescription: String? {
        switch self {
        case .agentUnavailable:
            return "Guest agent is not ready."
        case .missingGuestTool(let name):
            return "Missing guest helper binary (\(name))."
        case .invalidIPA:
            return "Invalid IPA archive (missing Payload/*.app/Info.plist)."
        }
    }
}

public nonisolated enum GuestAppTools {
    /// Returns the architecture-matched guest installer helper name for a board.
    public static func installerToolName(forBoardRaw boardRaw: String) -> String {
        boardRaw.hasPrefix("n42ap") ? "itinstall-armv7" : "itinstall"
    }

    /// Resolves a bundled guest helper or `.itpack` archive from candidate directories.
    public static func resolveGuestTool(named name: String, searchRoots: [URL]) -> URL? {
        let fm = FileManager.default
        for root in searchRoots {
            for candidate in [
                root.appendingPathComponent(name),
                root.appendingPathComponent("assets/guest/\(name)"),
                root.appendingPathComponent("assets/GuestTools/\(name)"),
                root.appendingPathComponent("Assets/GuestTools/\(name)"),
                root.appendingPathComponent("guest-tools/\(name)")
            ] where fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Loads a guest helper binary either from a standalone file in `searchRoots` or directly
    /// out of `<board.arch>.itpack` (`bin/<name>`), matching `WebProxySetup.bundledGuestTool`.
    public static func resolveGuestToolData(
        named name: String,
        board: Board,
        build: String = "",
        searchRoots: [URL]
    ) -> Data? {
        if let direct = resolveGuestTool(named: name, searchRoots: searchRoots),
            let data = try? Data(contentsOf: direct)
        {
            return data
        }
        if let packURL = resolveGuestTool(named: "\(board.arch).itpack", searchRoots: searchRoots),
            let packs = try? GuestPack.read(packURL)
        {
            if !build.isEmpty,
                let matched = (try? GuestPack.packages(packs, board: board.rawValue, build: build))?.first,
                let payload = matched.payloads["bin/\(name)"]
            {
                return payload
            }
            for entry in packs where entry.name.hasSuffix("/bin/\(name)") || entry.name == "bin/\(name)" {
                return entry.data
            }
        }
        return nil
    }

    /// Composes a per-boot `guest-offer` directory from `<board.arch>.itpack` using
    /// `LightTouchCore.GuestPackage.compose(...)`, returning the directory path to pass as
    /// `PreparedDeviceBoot.configuration(..., guestPackage:)`.
    public static func composeGuestOffer(
        board: Board,
        build: String,
        baseDirectoryURL: URL,
        workDirectoryURL: URL,
        guestPackageSupported: Bool,
        searchRoots: [URL]
    ) -> String? {
        let offerDir = workDirectoryURL.appendingPathComponent("guest-offer", isDirectory: true)
        guard guestPackageSupported,
            let packURL = resolveGuestTool(named: "\(board.arch).itpack", searchRoots: searchRoots)
        else {
            try? FileManager.default.removeItem(at: offerDir)
            return nil
        }
        let parsedLock = (try? DeviceLock.read(base: baseDirectoryURL)) ?? nil
        let resolvedBuild: String
        if !build.isEmpty {
            resolvedBuild = build
        } else if let lockBuild = parsedLock?.build, !lockBuild.isEmpty {
            resolvedBuild = lockBuild
        } else {
            // Infer build suffix from base directory name (e.g. "n72ap-7E18" -> "7E18")
            let dirName = baseDirectoryURL.lastPathComponent
            resolvedBuild = dirName.split(separator: "-").last.map(String.init) ?? ""
        }
        guard !resolvedBuild.isEmpty else { return nil }
        let lockRecord = GuestPackage.lockRecord(parsedLock)
        do {
            try FileManager.default.createDirectory(at: workDirectoryURL, withIntermediateDirectories: true)
            let offer = try GuestPackage.compose(
                itpack: packURL,
                board: board.rawValue,
                build: resolvedBuild,
                lock: lockRecord,
                guest: nil,
                into: offerDir
            )
            return offer == nil ? nil : offerDir.path
        } catch {
            return nil
        }
    }

    /// Ensures the guest agent is awake and responsive. If the device is asleep (`agentStatus == 2`
    /// or `displaySleeping == true`), taps the Home button to wake iOS before waiting.
    public static func ensureAwake(
        link: DeviceLink,
        agent: GuestAgent,
        seconds: Double = 15
    ) async -> Bool {
        if agent.isAlive { return true }
        if agent.status == 2 || link.status?.displaySleeping == true {
            link.send(.button(0, down: true))
            try? await Task.sleep(nanoseconds: 100_000_000)
            link.send(.button(0, down: false))
        }
        return await agent.waitAlive(seconds: seconds)
    }

    /// Formats compact app sizes for Installed and Legacy Store rows (`"2 MB"`, `"1.4 MB"`, `"512 KB"`).
    public static func formatCompactAppSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 0.95 {
            if mb >= 10.0 || abs(mb - mb.rounded()) < 0.15 {
                return "\(max(1, Int(mb.rounded()))) MB"
            }
            return String(format: "%.1f MB", mb)
        }
        let kb = max(1, Int((Double(bytes) / 1024.0).rounded()))
        return "\(kb) KB"
    }

    /// Formats `<version> (<size>)` (e.g. `"1.0 (2 MB)"`) matching the Installed & Legacy Store row spec.
    public static func formatAppSubtitle(
        version: String?,
        sizeBytes: Int64?,
        incompatibility: String? = nil
    ) -> String {
        if let incompatibility, !incompatibility.isEmpty {
            return incompatibility
        }
        let ver = (version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sz = (sizeBytes ?? 0) > 0 ? formatCompactAppSize(sizeBytes ?? 0) : ""
        if !ver.isEmpty && !sz.isEmpty {
            return "\(ver) (\(sz))"
        }
        if !ver.isEmpty {
            return ver
        }
        return sz
    }

    /// Returns the path of an already-cached normalized PNG icon for a Legacy Store `ipaID`, if present.
    public static func existingCachedStoreIconPath(ipaID: Int, cacheDir: URL) -> String? {
        guard ipaID > 0 else { return nil }
        let path = cacheDir.appendingPathComponent("store-\(ipaID).png").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Queries the Legacy Store catalog endpoint without hopping onto `@MainActor`, so hosts driven by
    /// non-dispatch main loops (such as GTK/GLib `g_application_run` on Linux) never deadlock awaiting
    /// `dispatch_main_queue`.
    public static func searchLegacyStore(
        query: String,
        device: String? = nil,
        os: String = "3.1.3"
    ) async throws -> [CatalogApp] {
        guard var components = URLComponents(string: "https://legacystore.app/api/emulator/apps") else {
            throw URLError(.badURL)
        }
        var items: [URLQueryItem] = [URLQueryItem(name: "limit", value: "50")]
        if !query.isEmpty {
            items.append(URLQueryItem(name: "q", value: query))
            items.append(URLQueryItem(name: "incompatible", value: "include"))
        }
        if let device, !device.isEmpty {
            items.append(URLQueryItem(name: "device", value: device))
            items.append(URLQueryItem(name: "os", value: os))
        }
        components.queryItems = items
        guard let url = components.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("LightTouchMac/dev (+https://legacystore.app)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 {
            throw CatalogError.status(code, body: data)
        }
        struct Envelope: Decodable { let apps: [CatalogApp] }
        return try JSONDecoder().decode(Envelope.self, from: data).apps
    }

    /// Asynchronously downloads and normalizes (decoding Apple CgBI PNGs) uncached Legacy Store icons
    /// into `cacheDir`, calling `onProgress` on completion so the UI refreshes with crisp icons.
    public static func cacheStoreIcons(
        for apps: [CatalogApp],
        cacheDir: URL,
        onProgress: @escaping @Sendable () -> Void
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let pending: [(ipaID: Int, url: URL)] = apps.compactMap { app in
            guard app.ipaID > 0, let url = app.iconURL else { return nil }
            let dest = cacheDir.appendingPathComponent("store-\(app.ipaID).png")
            return fm.fileExists(atPath: dest.path) ? nil : (app.ipaID, url)
        }
        guard !pending.isEmpty else { return }
        Task.detached {
            var fetchedSinceNotify = 0
            for item in pending.prefix(40) {
                if Task.isCancelled { return }
                var req = URLRequest(url: item.url)
                req.timeoutInterval = 12
                req.setValue("LightTouchMac/dev (+https://legacystore.app)", forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                    (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
                    data.count > 24
                {
                    let normalized = normalizeApplePNG(data)
                    let dest = cacheDir.appendingPathComponent("store-\(item.ipaID).png")
                    if (try? normalized.write(to: dest, options: .atomic)) != nil {
                        fetchedSinceNotify += 1
                        if fetchedSinceNotify >= 4 {
                            fetchedSinceNotify = 0
                            onProgress()
                        }
                    }
                }
            }
            if fetchedSinceNotify > 0 {
                onProgress()
            }
        }
    }

    /// Parses `com.apple.mobile.installation.plist` bytes and returns ONLY User-installed apps,
    /// matching the Mac app's Installed list (excluding Apple system apps).
    public static func parseInstalledUserApps(from plistData: Data) -> [GuestAppInfo] {
        parseInstalledUserAppRecords(from: plistData).map {
            GuestAppInfo(
                bundleID: $0.bundleID,
                name: $0.name,
                version: $0.version,
                sizeBytes: $0.sizeBytes,
                containerPath: $0.containerPath
            )
        }
    }

    private struct UserAppRecord {
        let bundleID: String
        let name: String
        let version: String
        let sizeBytes: Int64
        let appPath: String?
        let containerPath: String?
        let iconCandidates: [String]
    }

    private static func parseInstalledUserAppRecords(from plistData: Data) -> [UserAppRecord] {
        guard
            let root = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
                as? [String: Any],
            let userDict = root["User"] as? [String: Any]
        else {
            return []
        }
        var apps: [UserAppRecord] = []
        apps.reserveCapacity(userDict.count)
        for (key, val) in userDict {
            guard let info = val as? [String: Any] else { continue }
            let bid = (info["CFBundleIdentifier"] as? String) ?? key
            let appPath = info["Path"] as? String
            let container =
                (info["Container"] as? String)
                ?? appPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
            let version =
                (info["CFBundleShortVersionString"] as? String)
                ?? (info["CFBundleVersion"] as? String)
                ?? ""
            let staticBytes = (info["StaticDiskUsage"] as? NSNumber)?.int64Value ?? 0
            let dynamicBytes = (info["DynamicDiskUsage"] as? NSNumber)?.int64Value ?? 0
            let sizeBytes = staticBytes + dynamicBytes
            let name =
                (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String)
                ?? appPath.map {
                    URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                }
                ?? bid
            var icons: [String] = []
            if let f = info["CFBundleIconFile"] as? String, !f.isEmpty {
                icons.append(f.hasSuffix(".png") ? f : "\(f).png")
            }
            if let arr = info["CFBundleIconFiles"] as? [String] {
                for f in arr where !f.isEmpty {
                    icons.append(f.hasSuffix(".png") ? f : "\(f).png")
                }
            }
            icons.append(contentsOf: ["Icon@2x.png", "Icon.png", "icon.png", "Icon-72.png"])
            apps.append(
                UserAppRecord(
                    bundleID: bid,
                    name: name,
                    version: version,
                    sizeBytes: sizeBytes,
                    appPath: appPath,
                    containerPath: container,
                    iconCandidates: icons
                )
            )
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Lists User-installed apps from the running iOS guest, computing disk usage (`du -sk`) when
    /// `StaticDiskUsage` is absent on older iOS and caching normalized PNG icons into `iconCacheDir`.
    public static func listUserApps(agent: GuestAgent, iconCacheDir: URL? = nil) async throws -> [GuestAppInfo] {
        guard
            let plistData = try await agent.get(
                "/var/mobile/Library/Caches/com.apple.mobile.installation.plist",
                limit: 8 * 1024 * 1024
            )
        else {
            return []
        }
        let records = parseInstalledUserAppRecords(from: plistData)

        var measuredSizes: [String: Int64] = [:]
        let unmeasuredPaths = records.compactMap { rec -> String? in
            guard rec.sizeBytes <= 0 else { return nil }
            return rec.containerPath ?? rec.appPath
        }
        if !unmeasuredPaths.isEmpty,
            let duOut = try? await agent.spawn(["/usr/bin/du", "-sk"] + unmeasuredPaths)
        {
            for line in String(decoding: duOut, as: UTF8.self).split(separator: "\n") {
                let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                if parts.count == 2, let kb = Int64(parts[0]) {
                    measuredSizes[String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)] = kb * 1024
                }
            }
        }
        // Fallback for minimal iOS 1–3 guests where /usr/bin/du is absent: sum regular file sizes via /bin/ls -laR
        if measuredSizes.isEmpty {
            for rec in records where rec.sizeBytes <= 0 {
                guard let dir = rec.containerPath ?? rec.appPath,
                    let lsOut = try? await agent.spawn(["/bin/ls", "-laR", dir])
                else { continue }
                var sum: Int64 = 0
                for line in String(decoding: lsOut, as: UTF8.self).split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.first == "-" else { continue }
                    let cols = trimmed.split(whereSeparator: \.isWhitespace)
                    if cols.count >= 5, let bytes = Int64(cols[4]) {
                        sum += bytes
                    }
                }
                if sum > 0 {
                    measuredSizes[dir] = sum
                }
            }
        }
        func resolvedSize(for rec: UserAppRecord) -> Int64 {
            if rec.sizeBytes > 0 { return rec.sizeBytes }
            if let cp = rec.containerPath, let s = measuredSizes[cp] { return s }
            if let ap = rec.appPath, let s = measuredSizes[ap] { return s }
            return 0
        }

        guard let iconCacheDir else {
            return records.map {
                GuestAppInfo(
                    bundleID: $0.bundleID,
                    name: $0.name,
                    version: $0.version,
                    sizeBytes: resolvedSize(for: $0),
                    containerPath: $0.containerPath
                )
            }
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: iconCacheDir, withIntermediateDirectories: true)

        var result: [GuestAppInfo] = []
        result.reserveCapacity(records.count)
        for rec in records {
            let sz = resolvedSize(for: rec)
            let safeID = rec.bundleID.replacingOccurrences(of: "/", with: "_")
            let cachedURL = iconCacheDir.appendingPathComponent("\(safeID).png")
            if fm.fileExists(atPath: cachedURL.path) {
                result.append(
                    GuestAppInfo(
                        bundleID: rec.bundleID,
                        name: rec.name,
                        version: rec.version,
                        sizeBytes: sz,
                        containerPath: rec.containerPath,
                        iconPath: cachedURL.path
                    )
                )
                continue
            }
            var iconPath: String?
            if let appPath = rec.appPath {
                for cand in rec.iconCandidates {
                    let remote = "\(appPath)/\(cand)"
                    if let raw = try? await agent.get(remote, limit: 2 * 1024 * 1024), raw.count > 24 {
                        let normalized = normalizeApplePNG(raw)
                        if (try? normalized.write(to: cachedURL, options: .atomic)) != nil {
                            iconPath = cachedURL.path
                            break
                        }
                    }
                }
            }
            result.append(
                GuestAppInfo(
                    bundleID: rec.bundleID,
                    name: rec.name,
                    version: rec.version,
                    sizeBytes: sz,
                    containerPath: rec.containerPath,
                    iconPath: iconPath
                )
            )
        }
        return result
    }

    /// Converts an Apple `CgBI`-crushed PNG (raw deflate + premultiplied BGRA) into a standard
    /// RGBA PNG readable by WinUI/WIC and GTK/GdkPixbuf. Standard PNGs pass through unchanged.
    public static func normalizeApplePNG(_ data: Data) -> Data {
        let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count > 33, Array(data.prefix(8)) == pngSig else { return data }

        func readU32BE(_ offset: Int) -> UInt32 {
            (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
                | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        }
        func writeU32BE(_ v: UInt32, into out: inout Data) {
            out.append(contentsOf: [
                UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
                UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)
            ])
        }
        func appendChunk(type: [UInt8], payload: Data, into out: inout Data) {
            writeU32BE(UInt32(payload.count), into: &out)
            var typeAndPayload = Data(type)
            typeAndPayload.append(payload)
            out.append(typeAndPayload)
            writeU32BE(typeAndPayload.crc32(), into: &out)
        }

        var isCgBI = false
        var width = 0
        var height = 0
        var colorType: UInt8 = 6
        var idatRaw = Data()
        var otherChunks: [(type: [UInt8], payload: Data)] = []

        var pos = 8
        while pos + 12 <= data.count {
            let len = Int(readU32BE(pos))
            guard len >= 0, pos + 12 + len <= data.count else { return data }
            let typeBytes = Array(data[(pos + 4)..<(pos + 8)])
            let payload = data[(pos + 8)..<(pos + 8 + len)]
            let typeStr = String(bytes: typeBytes, encoding: .ascii) ?? ""
            pos += 12 + len

            if typeStr == "CgBI" {
                isCgBI = true
                continue
            }
            if typeStr == "IHDR", payload.count >= 13 {
                let b = Array(payload)
                width = Int((UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3]))
                height = Int((UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7]))
                colorType = b[9]
                otherChunks.append((typeBytes, Data(payload)))
            } else if typeStr == "IDAT" {
                idatRaw.append(payload)
            } else {
                otherChunks.append((typeBytes, Data(payload)))
                if typeStr == "IEND" { break }
            }
        }

        guard isCgBI, width > 0, height > 0, colorType == 6 || colorType == 2,
            let inflated = try? idatRaw.rawInflated()
        else {
            return data
        }

        let bpp = (colorType == 6) ? 4 : 3
        let stride = width * bpp
        guard inflated.count >= height * (1 + stride) else { return data }

        var pixels = Array(inflated)
        for y in 0..<height {
            let rowStart = y * (1 + stride) + 1
            for x in 0..<width {
                let i = rowStart + x * bpp
                let b = pixels[i]
                let g = pixels[i + 1]
                let r = pixels[i + 2]
                if bpp == 4 {
                    let a = pixels[i + 3]
                    if a > 0 && a < 255 {
                        pixels[i] = UInt8(min(255, (Int(r) * 255) / Int(a)))
                        pixels[i + 1] = UInt8(min(255, (Int(g) * 255) / Int(a)))
                        pixels[i + 2] = UInt8(min(255, (Int(b) * 255) / Int(a)))
                    } else {
                        pixels[i] = r
                        pixels[i + 1] = g
                        pixels[i + 2] = b
                    }
                } else {
                    pixels[i] = r
                    pixels[i + 1] = g
                    pixels[i + 2] = b
                }
            }
        }

        guard let recompressed = try? Data(pixels).zlibDeflated() else { return data }
        var out = Data(pngSig)
        for ch in otherChunks {
            let t = String(bytes: ch.type, encoding: .ascii) ?? ""
            if t == "IEND" {
                appendChunk(type: Array("IDAT".utf8), payload: recompressed, into: &out)
            }
            appendChunk(type: ch.type, payload: ch.payload, into: &out)
        }
        return out
    }

    // MARK: - Tweaks, Hidden Apps & Accessibility (Delegating to LightTouchCore)

    /// Applies full `TweakSettings` to the running guest via `LightTouchCore.TweakApplier.apply(...)`
    /// (writing exact integer/boolean defaults, respringing SpringBoard when needed, and invoking
    /// `statusbar` & `cadebug` live ops). Returns updated `TweakSettings` with `written` keys recorded.
    public static func applyTweakSettings(
        _ settings: TweakSettings,
        version: String,
        agent: GuestAgent,
        packaged: Bool = true,
        again: Bool = true
    ) async throws -> (settings: TweakSettings, resprung: Bool, missing: [Tweak]) {
        let guest = GuestServices(agent: agent, packaged: packaged)
        let applied = try await TweakApplier.apply(settings, version: version, guest: guest, again: again)
        var updated = settings
        updated.written = applied.written
        return (updated, applied.resprung, applied.missing)
    }

    /// Discovers hidden Apple apps (`Field Test`, `Demo`, `Diagnostics`, etc.) present on the guest.
    public static func listHiddenApps(agent: GuestAgent, packaged: Bool = true) async throws -> [HiddenApp] {
        try await HiddenApp.present(on: GuestServices(agent: agent, packaged: packaged))
    }

    /// Launches a hidden or user app via `GuestServices.launch(...)`.
    public static func openHiddenApp(
        bundleID: String,
        link: DeviceLink,
        agent: GuestAgent,
        packaged: Bool = true
    ) async throws {
        guard await ensureAwake(link: link, agent: agent, seconds: 12) else {
            throw GuestAppToolsError.agentUnavailable
        }
        try await GuestServices(agent: agent, packaged: packaged).launch(bundleID)
    }

    /// Reads currently active Accessibility features from the guest (`LightTouchCore.AccessibilityFeature`).
    public static func readAccessibility(agent: GuestAgent) async throws -> Set<AccessibilityFeature> {
        try await GuestServices(agent: agent, packaged: true).accessibility()
    }

    /// Toggles one of the 5 `AccessibilityFeature` switches (`voiceOver`, `zoom`, `invertColors`,
    /// `monoAudio`, `speakAutoText`) in mobile's `com.apple.Accessibility.plist` and reloads SpringBoard
    /// when needed so the guest reflects it immediately.
    public static func setAccessibility(
        _ feature: AccessibilityFeature,
        enabled: Bool,
        agent: GuestAgent,
        packaged: Bool = true
    ) async throws {
        let key: String =
            switch feature {
            case .voiceOver: "VoiceOverTouchEnabled"
            case .zoom: "ZoomTouchEnabled"
            case .invertColors: "InvertColorsEnabled"
            case .monoAudio: "MonoAudioEnabled"
            case .speakAutoText: "SpeakCorrectionsEnabled"
            }
        let path = "/var/mobile/Library/Preferences/com.apple.Accessibility.plist"
        var dict: [String: Any] = [:]
        if let raw = try? await agent.get(path, limit: 1 << 20),
            let parsed = try? PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any]
        {
            dict = parsed
        }
        dict[key] = enabled
        let encoded = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try await agent.put(path, mode: 0o600, encoded)
        try? await agent.chown(501, 501, path)
        if feature != .speakAutoText {
            try? await GuestServices(agent: agent, packaged: packaged).respring()
        }
    }

    // MARK: - Full Guest File Browser (Media, Root, App Containers, Free Space, Mkdir/Rename/Delete)

    /// Returns the selectable file-browser root containers matching the Mac app's Files source picker:
    /// `Media` (`/var/mobile/Media`), `File System` (`/`), and each installed User App's sandbox container.
    public static func listFileContainers(agent: GuestAgent) async -> [GuestFileContainer] {
        var containers: [GuestFileContainer] = [
            GuestFileContainer(title: "Media", rootPath: "/var/mobile/Media"),
            GuestFileContainer(title: "File System", rootPath: "/")
        ]
        if let apps = try? await listUserApps(agent: agent, iconCacheDir: nil) {
            for app in apps {
                if let cp = app.containerPath, !cp.isEmpty {
                    containers.append(GuestFileContainer(title: app.name, rootPath: cp))
                }
            }
        }
        return containers
    }

    /// Lists entries in `path` on the guest, stripping symlink `" -> target"` suffixes, hiding
    /// `.`/`..`, respecting `showHidden`, and sorting directories first.
    public static func listFiles(
        agent: GuestAgent,
        path: String,
        showHidden: Bool = false
    ) async throws -> [GuestFileInfo] {
        let out = try await agent.spawn(["/bin/ls", "-la", path])
        let text = String(decoding: out, as: UTF8.self)
        var entries: [GuestFileInfo] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("total ") { continue }
            let tokens = trimmed.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 9, let firstChar = tokens[0].first else { continue }
            let isDir = firstChar == "d"
            let isSymlink = firstChar == "l"
            let size = Int64(tokens[4]) ?? 0
            // Rejoin name tokens from column 8 onward; strip symlink target ("name -> target")
            var rawName = tokens[8...].joined(separator: " ")
            if isSymlink, let arrow = rawName.range(of: " -> ") {
                rawName = String(rawName[..<arrow.lowerBound])
            }
            if rawName == "." || rawName == ".." || rawName.isEmpty { continue }
            if !showHidden && rawName.hasPrefix(".") { continue }
            let full = path == "/" ? "/\(rawName)" : "\(path)/\(rawName)"
            // Treat symlinks to directories (e.g. /var -> private/var) as navigable if size < 128 and common root link
            let treatAsDir = isDir || (isSymlink && ["var", "etc", "tmp", "User", "Applications"].contains(rawName))
            entries.append(GuestFileInfo(name: rawName, path: full, isDir: treatAsDir, size: size))
        }
        return entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir && !b.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Returns free disk space in bytes on the volume holding `path` (`df -k`).
    public static func freeSpaceBytes(agent: GuestAgent, path: String = "/var/mobile") async -> Int64? {
        guard let out = try? await agent.spawn(["/bin/df", "-k", path]) else { return nil }
        let lines = String(decoding: out, as: UTF8.self).split(separator: "\n")
        guard lines.count >= 2 else { return nil }
        let cols = lines.last?.split(whereSeparator: \.isWhitespace) ?? []
        guard cols.count >= 4, let availKB = Int64(cols[3]) else { return nil }
        return availKB * 1024
    }

    public static func makeFolder(agent: GuestAgent, path: String) async throws {
        _ = try await agent.spawn(["/bin/mkdir", "-p", path])
        if path.hasPrefix("/var/mobile") {
            try? await agent.chown(501, 501, path)
        }
    }

    public static func renameFile(agent: GuestAgent, from oldPath: String, to newPath: String) async throws {
        _ = try await agent.spawn(["/bin/mv", "-f", oldPath, newPath])
    }

    public static func deleteFile(agent: GuestAgent, path: String) async throws {
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized != "/", normalized != "/var", normalized != "/var/mobile" else {
            throw NSError(
                domain: "LightTouch.Files",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to delete a protected root directory."]
            )
        }
        _ = try await agent.spawn(["/bin/rm", "-rf", normalized])
    }

    public static func fileExists(agent: GuestAgent, path: String) async -> Bool {
        (try? await agent.spawn(["/bin/ls", "-d", path])) != nil
    }

    // MARK: - IPA Inspection, Install & Uninstall

    /// Inspects an `.ipa` archive's `Payload/*.app/Info.plist` for its bundle ID and display name.
    public static func inspectIPA(at ipaURL: URL, fallbackName: String = "") throws -> IPAInspectResult {
        let archive = try Archive(url: ipaURL, accessMode: .read)
        var infoPlistData: Data?
        for entry in archive {
            let p = entry.path
            if p.hasPrefix("Payload/"), p.hasSuffix(".app/Info.plist") {
                let comps = p.split(separator: "/")
                if comps.count == 3 {
                    var buf = Data()
                    _ = try archive.extract(entry) { buf.append($0) }
                    infoPlistData = buf
                    break
                }
            }
        }
        guard let infoData = infoPlistData,
            let info = try? PropertyListSerialization.propertyList(from: infoData, format: nil)
                as? [String: Any],
            let bundleID = info["CFBundleIdentifier"] as? String
        else {
            throw GuestAppToolsError.invalidIPA
        }
        let fallback = fallbackName.isEmpty ? ipaURL.deletingPathExtension().lastPathComponent : fallbackName
        let displayName =
            (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? fallback
        return IPAInspectResult(bundleID: bundleID, displayName: displayName)
    }

    /// Installs an `.ipa` onto the running iOS guest using the native `itinstall` MobileInstallation helper.
    public static func installIPA(
        at ipaURL: URL,
        appName: String = "",
        boardRaw: String,
        link: DeviceLink,
        agent: GuestAgent,
        toolSearchRoots: [URL],
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> GuestInstallResult {
        guard await ensureAwake(link: link, agent: agent, seconds: 15) else {
            throw GuestAppToolsError.agentUnavailable
        }
        let toolName = installerToolName(forBoardRaw: boardRaw)
        guard let toolURL = resolveGuestTool(named: toolName, searchRoots: toolSearchRoots),
            let toolData = try? Data(contentsOf: toolURL)
        else {
            throw GuestAppToolsError.missingGuestTool(toolName)
        }

        let label = appName.isEmpty ? ipaURL.deletingPathExtension().lastPathComponent : appName
        onStatus?("Inspecting \(label)…")
        let inspected = try inspectIPA(at: ipaURL, fallbackName: label)

        _ = try? await agent.placeholder("add", id: inspected.bundleID, bundleID: inspected.bundleID)
        defer {
            let bid = inspected.bundleID
            Task.detached { _ = try? await agent.placeholder("remove", id: bid, bundleID: nil) }
        }

        let tag = UUID().uuidString.prefix(8)
        let remoteTool = "/tmp/ltm-itinstall-\(tag)"
        let remoteIpa = "/tmp/ltm-app-\(tag).ipa"

        onStatus?("Uploading \(inspected.displayName) to device…")
        try await agent.put(remoteTool, mode: 0o755, toolData)
        let ipaData = try Data(contentsOf: ipaURL)
        try await agent.put(remoteIpa, mode: 0o644, ipaData)
        try? await agent.chown(501, 501, remoteIpa)

        onStatus?("Installing \(inspected.displayName)…")
        do {
            let out = try await agent.spawn([remoteTool, "install", remoteIpa])
            try? await agent.unlink(remoteIpa)
            try? await agent.unlink(remoteTool)
            _ = try? await agent.placeholder("remove", id: inspected.bundleID, bundleID: nil)
            let outStr = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return GuestInstallResult(bundleID: inspected.bundleID, displayName: inspected.displayName, output: outStr)
        } catch {
            try? await agent.unlink(remoteIpa)
            try? await agent.unlink(remoteTool)
            throw error
        }
    }

    /// Uninstalls a User app from the running iOS guest via `itinstall uninstall <bundleID>`.
    public static func uninstallApp(
        bundleID: String,
        boardRaw: String,
        link: DeviceLink,
        agent: GuestAgent,
        toolSearchRoots: [URL]
    ) async throws -> String {
        guard await ensureAwake(link: link, agent: agent, seconds: 15) else {
            throw GuestAppToolsError.agentUnavailable
        }
        let toolName = installerToolName(forBoardRaw: boardRaw)
        guard let toolURL = resolveGuestTool(named: toolName, searchRoots: toolSearchRoots),
            let toolData = try? Data(contentsOf: toolURL)
        else {
            throw GuestAppToolsError.missingGuestTool(toolName)
        }
        let remoteTool = "/tmp/ltm-itinstall-\(UUID().uuidString.prefix(8))"
        try await agent.put(remoteTool, mode: 0o755, toolData)
        do {
            let out = try await agent.spawn([remoteTool, "uninstall", bundleID])
            try? await agent.unlink(remoteTool)
            return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            try? await agent.unlink(remoteTool)
            throw error
        }
    }

    /// Launches an installed app on the running iOS guest (auto-waking if asleep).
    public static func launchApp(bundleID: String, link: DeviceLink, agent: GuestAgent) async throws {
        guard await ensureAwake(link: link, agent: agent, seconds: 12) else {
            throw GuestAppToolsError.agentUnavailable
        }
        try await GuestServices(agent: agent, packaged: true).launch(bundleID)
    }

    // MARK: - Snapshots & Erase

    public static func listSnapshots(in overlayDir: URL) -> [String] {
        let snapDir = overlayDir.appendingPathComponent("snapshots", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: snapDir.path) else {
            return []
        }
        return
            items
            .filter { $0.hasSuffix(".snap") || $0.hasSuffix(".vmstate") }
            .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            .sorted()
    }

    public static func deleteSnapshot(named name: String, in overlayDir: URL) throws {
        let fm = FileManager.default
        let snapDir = overlayDir.appendingPathComponent("snapshots", isDirectory: true)
        for ext in ["snap", "vmstate"] {
            let url = snapDir.appendingPathComponent("\(name).\(ext)")
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
        }
    }

    public static func eraseUserData(in overlayDir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: overlayDir.path) else { return }
        let items = try fm.contentsOfDirectory(at: overlayDir, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    // MARK: - Scrubbed Bug Report Info (Delegating to LightTouchCore.BugReportInfo)

    /// Collects sensitive per-device hardware identifiers (`udid`, `serial`, `imei`, `iccid`, `ecid`,
    /// `die_id`, `seed`, `wifi_mac`, `bt_mac`, `uid`) from `identity.json` so `DiagnosticsExport.scrub`
    /// redacts them from clipboard bug reports and diagnostic archives.
    public static func collectSecrets(baseDirectoryURL: URL?) -> [String] {
        guard let base = baseDirectoryURL,
            let data = try? Data(contentsOf: base.appendingPathComponent("identity.json")),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return []
        }
        var secrets: [String] = []
        for (_, val) in obj {
            if let s = val as? String, s.count >= 6 {
                secrets.append(s)
            } else if let n = val as? NSNumber {
                let s = n.stringValue
                if s.count >= 6 { secrets.append(s) }
            }
        }
        return secrets
    }

    /// Formats a scrubbed bug-report info block using `LightTouchCore.BugReportInfo.text(...)`.
    public static func bugReportText(
        deviceName: String? = nil,
        board: String? = nil,
        iosVersion: String? = nil,
        build: String? = nil,
        entryID: String? = nil,
        state: String = "Running",
        internet: Bool? = nil,
        localNetwork: Bool = false,
        webProxyMode: String? = nil,
        activeTweaks: [String] = [],
        activeAccessibility: [String] = [],
        carrier: CarrierSettings? = nil,
        baseDirectoryURL: URL? = nil,
        appLogURL: URL? = nil
    ) -> String {
        var devices: [BugReportInfo.Device] = []
        if let deviceName, !deviceName.isEmpty {
            let b = board ?? "unknown"
            let v = iosVersion ?? ""
            let bld = build ?? ""
            var dev = BugReportInfo.Device(
                marketingName: deviceName,
                board: b,
                iosVersion: v,
                iosBuild: bld,
                entryID: entryID ?? "\(b)-\(bld)",
                state: state,
                localNetwork: localNetwork
            )
            dev.internet = internet
            dev.webProxy = webProxyMode
            dev.tweaks = activeTweaks
            dev.accessibility = activeAccessibility
            dev.carrier = carrier
            if let base = baseDirectoryURL, let lock = (try? DeviceLock.read(base: base)) ?? nil {
                dev.readPreparation(lock)
            }
            devices.append(dev)
        }
        let errors = appLogURL.map { BugReportInfo.recentErrors(log: $0) } ?? []
        let secrets = collectSecrets(baseDirectoryURL: baseDirectoryURL)
        return BugReportInfo.text(
            system: DiagnosticsExport.systemSummary(),
            devices: devices,
            recentErrors: errors,
            secrets: secrets
        )
    }
}
