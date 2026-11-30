// Shared cross-platform guest app, file, accessibility, tweak, and lifecycle operations
// used by both LightTouchWin (via LightTouchSwiftBridge) and LightTouchGTK (Linux).
// Mirrors the Mac app's semantics (e.g., User-only installed apps, auto-wake on sleep,
// native MobileInstallation install/uninstall via `itinstall`, DiagnosticsExport, etc.).

import DeviceRuntime
import Foundation
import LightTouchCore
import ZipArchive

public nonisolated struct GuestAppInfo: Sendable, Codable, Equatable, Identifiable {
    public var id: String { bundleID }
    public var bundleID: String
    public var name: String
    public var iconPath: String?

    public init(bundleID: String, name: String, iconPath: String? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.iconPath = iconPath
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

    /// Resolves a bundled guest helper binary (`itinstall` / `itinstall-armv7`) from candidate directories.
    public static func resolveGuestTool(named name: String, searchRoots: [URL]) -> URL? {
        let fm = FileManager.default
        for root in searchRoots {
            let direct = root.appendingPathComponent(name)
            if fm.fileExists(atPath: direct.path) { return direct }
            let nested = root.appendingPathComponent("assets/guest/\(name)")
            if fm.fileExists(atPath: nested.path) { return nested }
            let repoAssets = root.appendingPathComponent("Assets/GuestTools/\(name)")
            if fm.fileExists(atPath: repoAssets.path) { return repoAssets }
        }
        return nil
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

    /// Parses `com.apple.mobile.installation.plist` bytes and returns ONLY User-installed apps,
    /// matching the Mac app's Installed list (excluding Apple system apps).
    public static func parseInstalledUserApps(from plistData: Data) -> [GuestAppInfo] {
        parseInstalledUserAppRecords(from: plistData).map { GuestAppInfo(bundleID: $0.bundleID, name: $0.name) }
    }

    private struct UserAppRecord {
        let bundleID: String
        let name: String
        let appPath: String?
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
            apps.append(UserAppRecord(bundleID: bid, name: name, appPath: appPath, iconCandidates: icons))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Lists User-installed apps from the running iOS guest, optionally fetching and caching
    /// normalized standard PNG icons (decoding Apple CgBI PNGs) into `iconCacheDir`.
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
        guard let iconCacheDir else {
            return records.map { GuestAppInfo(bundleID: $0.bundleID, name: $0.name) }
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: iconCacheDir, withIntermediateDirectories: true)

        var result: [GuestAppInfo] = []
        result.reserveCapacity(records.count)
        for rec in records {
            let safeID = rec.bundleID.replacingOccurrences(of: "/", with: "_")
            let cachedURL = iconCacheDir.appendingPathComponent("\(safeID).png")
            if fm.fileExists(atPath: cachedURL.path) {
                result.append(GuestAppInfo(bundleID: rec.bundleID, name: rec.name, iconPath: cachedURL.path))
                continue
            }
            var iconPath: String? = nil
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
            result.append(GuestAppInfo(bundleID: rec.bundleID, name: rec.name, iconPath: iconPath))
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

    /// Imports a local photo, video, or media file into the guest's Photos/Media directory.
    public static func importMediaFile(agent: GuestAgent, localURL: URL) async throws -> String {
        let data = try Data(contentsOf: localURL)
        let ext = localURL.pathExtension.lowercased()
        let isPhoto = ["png", "jpg", "jpeg", "gif", "bmp", "heic"].contains(ext)
        let dir = isPhoto ? "/var/mobile/Media/DCIM/100APPLE" : "/var/mobile/Media/Downloads"
        let fileName =
            isPhoto
            ? String(format: "IMG_%04d.%@", Int.random(in: 1000...9999), ext.isEmpty ? "jpg" : ext)
            : localURL.lastPathComponent
        let remotePath = "\(dir)/\(fileName)"
        _ = try? await agent.spawn(["/bin/mkdir", "-p", dir])
        try await agent.put(remotePath, mode: 0o644, data)
        try? await agent.chown(501, 501, remotePath)
        return remotePath
    }

    /// Applies a stock iOS `Tweak` to a running guest using the same preference domains as Mac.
    public static func applyTweak(agent: GuestAgent, tweak: Tweak, enabled: Bool, iosVersion: String) async throws {
        let targetDomain: String
        let key: String
        let value: String
        switch tweak {
        case .signalNumbers:
            targetDomain = "com.apple.springboard"
            key = "SBShowRSSI"
            value = enabled ? "YES" : "NO"
        case .keynoteClock:
            targetDomain = "com.apple.springboard"
            key = "SBFakeTime"
            value = enabled ? "YES" : "NO"
        case .cleanStatusBar:
            targetDomain = "com.apple.springboard"
            key = "SBFakeCarrier"
            value = enabled ? "Carrier" : ""
        case .slowAnimations:
            targetDomain = "com.apple.UIKit"
            key = "UIAnimationDragCoefficient"
            value = enabled ? "5.0" : "1.0"
        case .coreAnimationColors:
            targetDomain = "com.apple.UIKit"
            key = "CA_COLOR_OPAQUE"
            value = enabled ? "YES" : "NO"
        case .emojiEverywhere:
            targetDomain = "com.apple.Preferences"
            key = "KeyboardEmojiEverywhere"
            value = enabled ? "YES" : "NO"
        case .safariDebug:
            targetDomain = "com.apple.mobilesafari"
            key = "ConsoleEnabled"
            value = enabled ? "YES" : "NO"
        case .developerSettings, .timeMachine:
            return
        }
        let plistPath = "/var/mobile/Library/Preferences/\(targetDomain).plist"
        var dict: [String: Any] = [:]
        if let existing = try? await agent.get(plistPath, limit: 1024 * 1024),
            let parsed = try? PropertyListSerialization.propertyList(from: existing, format: nil) as? [String: Any]
        {
            dict = parsed
        }
        if enabled {
            if value == "YES" {
                dict[key] = true
            } else if let dbl = Double(value) {
                dict[key] = dbl
            } else {
                dict[key] = value
            }
        } else {
            dict.removeValue(forKey: key)
        }
        let outData = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try await agent.put(plistPath, mode: 0o600, outData)
        try? await agent.chown(501, 501, plistPath)
    }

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
        try await agent.launch(bundleID)
    }

    /// Lists saved snapshot files inside a device's overlay directory.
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

    /// Deletes a named snapshot from a device's overlay directory.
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

    /// Erases a stopped device's user data (overlay disk, writable NOR, snapshots) while keeping its base firmware.
    public static func eraseUserData(in overlayDir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: overlayDir.path) else { return }
        let items = try fm.contentsOfDirectory(at: overlayDir, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    /// Formats a scrubbed bug-report info block matching the Mac app's Copy Bug Report Info.
    public static func bugReportText(
        deviceName: String? = nil,
        board: String? = nil,
        iosVersion: String? = nil,
        build: String? = nil
    ) -> String {
        var lines = [DiagnosticsExport.systemSummary()]
        if let deviceName, !deviceName.isEmpty {
            var dev = "Device: \(deviceName)"
            if let board, !board.isEmpty { dev += " (\(board))" }
            if let iosVersion, !iosVersion.isEmpty {
                dev += " — iOS \(iosVersion)"
                if let build, !build.isEmpty { dev += " (\(build))" }
            }
            lines.append(dev)
        }
        return DiagnosticsExport.scrub(lines.joined(separator: "\n"))
    }
}
