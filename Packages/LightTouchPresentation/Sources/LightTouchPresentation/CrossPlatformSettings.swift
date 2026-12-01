// Shared cross-platform settings, storage management, help topics, about credits,
// hidden-app discovery, and GPS walk-circle math used by both LightTouchWin and LightTouchGTK.

import Foundation
import LightTouchCore

public nonisolated struct CrossPlatformSettings: Codable, Sendable, Equatable {
    public var deviceNameStyle: String  // "modelAndOS" | "modelOnly"
    public var internetAccessPolicy: String  // "always" | "ask" | "never"
    public var clipboardSyncMode: String  // "off" | "onPaste" | "automatic"
    public var useANGLE: Bool
    public var refresh120Hz: Bool
    public var vibrationSounds: Bool
    public var verboseBoot: Bool
    public var showFingerDots: Bool
    public var hardwareKeyboard: Bool
    public var includeBezelInCapture: Bool
    public var captureSound: Bool
    public var openAfterCapture: Bool
    public var screenshotFolder: String
    public var debugPortEnabled: Bool
    public var debugPort: Int

    public init(
        deviceNameStyle: String = "modelAndOS",
        internetAccessPolicy: String = "always",
        clipboardSyncMode: String = "onPaste",
        useANGLE: Bool = true,
        refresh120Hz: Bool = false,
        vibrationSounds: Bool = true,
        verboseBoot: Bool = false,
        showFingerDots: Bool = false,
        hardwareKeyboard: Bool = false,
        includeBezelInCapture: Bool = true,
        captureSound: Bool = true,
        openAfterCapture: Bool = false,
        screenshotFolder: String = "",
        debugPortEnabled: Bool = false,
        debugPort: Int = 1234
    ) {
        self.deviceNameStyle = deviceNameStyle
        self.internetAccessPolicy = internetAccessPolicy
        self.clipboardSyncMode = clipboardSyncMode
        self.useANGLE = useANGLE
        self.refresh120Hz = refresh120Hz
        self.vibrationSounds = vibrationSounds
        self.verboseBoot = verboseBoot
        self.showFingerDots = showFingerDots
        self.hardwareKeyboard = hardwareKeyboard
        self.includeBezelInCapture = includeBezelInCapture
        self.captureSound = captureSound
        self.openAfterCapture = openAfterCapture
        self.screenshotFolder = screenshotFolder
        self.debugPortEnabled = debugPortEnabled
        self.debugPort = debugPort
    }

    public static var defaults: CrossPlatformSettings { CrossPlatformSettings() }

    public var lldbCommand: String {
        "lldb -o \"gdb-remote 127.0.0.1:\(max(1024, debugPort))\""
    }

    public static func load(from stateRoot: URL) -> CrossPlatformSettings {
        let url = stateRoot.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode(CrossPlatformSettings.self, from: data)
        else {
            return .defaults
        }
        return decoded
    }

    public func save(to stateRoot: URL) {
        let url = stateRoot.appendingPathComponent("settings.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Storage Inventory & Real Cleanup

public nonisolated struct CrossPlatformStorageItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public var name: String
    public var category: String  // "device" | "ipsw" | "app" | "logs"
    public var path: String
    public var bytes: Int64
    public var formattedSize: String

    public init(name: String, category: String, path: String, bytes: Int64) {
        self.name = name
        self.category = category
        self.path = path
        self.bytes = bytes
        self.formattedSize = CrossPlatformStorageActions.formatBytes(bytes)
    }
}

public nonisolated struct CrossPlatformStorageReport: Codable, Sendable, Equatable {
    public var devicesBytes: Int64
    public var ipswsBytes: Int64
    public var appsBytes: Int64
    public var logsBytes: Int64
    public var totalBytes: Int64
    public var items: [CrossPlatformStorageItem]

    public init(
        devicesBytes: Int64,
        ipswsBytes: Int64,
        appsBytes: Int64,
        logsBytes: Int64,
        items: [CrossPlatformStorageItem]
    ) {
        self.devicesBytes = devicesBytes
        self.ipswsBytes = ipswsBytes
        self.appsBytes = appsBytes
        self.logsBytes = logsBytes
        self.totalBytes = devicesBytes + ipswsBytes + appsBytes + logsBytes
        self.items = items
    }
}

public nonisolated enum CrossPlatformStorageActions {
    public static func formatBytes(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b >= 1_000_000_000 { return String(format: "%.2f GB", b / 1_000_000_000) }
        if b >= 1_000_000 { return String(format: "%.1f MB", b / 1_000_000) }
        if b >= 1_000 { return String(format: "%.1f KB", b / 1_000) }
        return "\(max(0, bytes)) B"
    }

    public static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            while let item = en.nextObject() as? URL {
                guard let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                    vals.isRegularFile == true
                else { continue }
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    public static func scan(stateRoot: URL) -> CrossPlatformStorageReport {
        let fm = FileManager.default
        var items: [CrossPlatformStorageItem] = []
        var devBytes: Int64 = 0
        var ipswBytes: Int64 = 0
        var appBytes: Int64 = 0
        var logBytes: Int64 = 0

        for sub in ["Devices", "Bases"] {
            let dir = stateRoot.appendingPathComponent(sub, isDirectory: true)
            if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                for n in names where !n.hasPrefix(".") {
                    let u = dir.appendingPathComponent(n)
                    let sz = directorySize(at: u)
                    devBytes += sz
                    items.append(
                        CrossPlatformStorageItem(name: "\(sub)/\(n)", category: "device", path: u.path, bytes: sz))
                }
            }
        }

        var seenIPSWPaths = Set<String>()
        for sub in ["IPSW", "Caches/IPSW", "IPSWs", "Downloads/IPSWs", "Library/IPSWs"] {
            let dir = stateRoot.appendingPathComponent(sub, isDirectory: true)
            if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                for n in names where n.lowercased().hasSuffix(".ipsw") {
                    let u = dir.appendingPathComponent(n)
                    let std = u.standardizedFileURL.path
                    guard seenIPSWPaths.insert(std).inserted else { continue }
                    let sz = directorySize(at: u)
                    ipswBytes += sz
                    items.append(CrossPlatformStorageItem(name: n, category: "ipsw", path: u.path, bytes: sz))
                }
            }
        }

        for sub in ["Downloads/Apps", "Library/Downloads/Apps", "Apps"] {
            let dir = stateRoot.appendingPathComponent(sub, isDirectory: true)
            if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                for n in names where n.lowercased().hasSuffix(".ipa") {
                    let u = dir.appendingPathComponent(n)
                    let sz = directorySize(at: u)
                    appBytes += sz
                    items.append(CrossPlatformStorageItem(name: n, category: "app", path: u.path, bytes: sz))
                }
            }
        }

        let logsDir = stateRoot.appendingPathComponent("Logs", isDirectory: true)
        if fm.fileExists(atPath: logsDir.path) {
            let sz = directorySize(at: logsDir)
            logBytes += sz
            items.append(CrossPlatformStorageItem(name: "Logs", category: "logs", path: logsDir.path, bytes: sz))
        }

        items.sort { $0.bytes > $1.bytes }
        return CrossPlatformStorageReport(
            devicesBytes: devBytes,
            ipswsBytes: ipswBytes,
            appsBytes: appBytes,
            logsBytes: logBytes,
            items: items
        )
    }

    /// Safely deletes an item inside `stateRoot` (refuses paths outside `stateRoot`).
    @discardableResult
    public static func deleteItem(at path: String, within stateRoot: URL) -> Bool {
        let rootStd = stateRoot.standardizedFileURL.path
        let targetURL = URL(fileURLWithPath: path).standardizedFileURL
        guard targetURL.path.hasPrefix(rootStd + "/") || targetURL.path.hasPrefix(rootStd + "\\") else {
            return false
        }
        do {
            try FileManager.default.removeItem(at: targetURL)
            return true
        } catch {
            return false
        }
    }

    /// Removes all cached `.ipa` downloads inside `stateRoot`.
    @discardableResult
    public static func removeCachedApps(in stateRoot: URL) -> Int {
        let fm = FileManager.default
        var removed = 0
        for sub in ["Downloads/Apps", "Library/Downloads/Apps", "Apps"] {
            let dir = stateRoot.appendingPathComponent(sub, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for n in names where n.lowercased().hasSuffix(".ipa") {
                if (try? fm.removeItem(at: dir.appendingPathComponent(n))) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }
}

// MARK: - Shared Help, About & GPS Walk Math

public nonisolated struct CrossPlatformHelpSection: Codable, Sendable, Equatable {
    public var title: String
    public var body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }
}

public nonisolated enum CrossPlatformHelp {
    public static let sections: [CrossPlatformHelpSection] = [
        CrossPlatformHelpSection(
            title: "Getting Started",
            body:
                "Add a virtual iOS device from the left sidebar (+ Add device…), prepare its firmware, and click Boot. "
                + "Drag and drop .ipa files onto a running device to install apps, or browse compatible apps in Apps ▸ Legacy Store."
        ),
        CrossPlatformHelpSection(
            title: "Keyboard Shortcuts & Input",
            body:
                "Home: Ctrl+Shift+H  •  Lock/Wake: Ctrl+L  •  Rotate Left/Right: Ctrl+Left / Ctrl+Right (Shift+Click Rotate reverses)  •  "
                + "Screenshot: Ctrl+Shift+S  •  Paste Clipboard: Ctrl+V  •  Toggle Tools: Ctrl+I  •  Full Screen: F11  •  "
                + "Pinch: Alt+Drag  •  Tilt: Alt+Scroll."
        ),
        CrossPlatformHelpSection(
            title: "Carrier, Tweaks & Debugging",
            body:
                "Use Controls to simulate incoming calls, SMS, carrier name/MCC/MNC, GPS locations (including Walk Circle), "
                + "tilt/compass, battery/USB, SpringBoard tweaks (Clean Status Bar 9:41, Macworld 2007), and Accessibility toggles. "
                + "Enable GDB Debug Port in Settings or Advanced to attach LLDB to the running kernel/device."
        )
    ]

    @MainActor public static var aboutText: String {
        let credits = AboutCredits.projects.map { "• \($0.name) (\($0.license)) — \($0.site.absoluteString)" }
            .joined(separator: "\n")
        return """
            Light Touch
            Virtual iPhone, iPod touch, and iPad emulator.

            Open-source components:
            \(credits)
            """
    }

    /// Computes the next GPS coordinate along a circular walk around `(centerLat, centerLon)`.
    public static func walkStep(
        centerLat: Double,
        centerLon: Double,
        angleRadians: Double,
        radiusMeters: Double = 50.0
    ) -> (lat: Double, lon: Double) {
        let dLat = (radiusMeters * cos(angleRadians)) / 111_111.0
        let cosLat = max(0.01, cos(centerLat * .pi / 180.0))
        let dLon = (radiusMeters * sin(angleRadians)) / (111_111.0 * cosLat)
        return (centerLat + dLat, centerLon + dLon)
    }
}
