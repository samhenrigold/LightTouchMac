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

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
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
        guard
            let root = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
                as? [String: Any],
            let userDict = root["User"] as? [String: Any]
        else {
            return []
        }
        var apps: [GuestAppInfo] = []
        apps.reserveCapacity(userDict.count)
        for (key, val) in userDict {
            guard let info = val as? [String: Any] else { continue }
            let bid = (info["CFBundleIdentifier"] as? String) ?? key
            let name =
                (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String)
                ?? (info["Path"] as? String).map {
                    URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                }
                ?? bid
            apps.append(GuestAppInfo(bundleID: bid, name: name))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Lists User-installed apps from the running iOS guest.
    public static func listUserApps(agent: GuestAgent) async throws -> [GuestAppInfo] {
        guard
            let plistData = try await agent.get(
                "/var/mobile/Library/Caches/com.apple.mobile.installation.plist",
                limit: 8 * 1024 * 1024
            )
        else {
            return []
        }
        return parseInstalledUserApps(from: plistData)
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
