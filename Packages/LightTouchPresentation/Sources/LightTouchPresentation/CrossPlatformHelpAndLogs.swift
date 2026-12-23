// Shared Help topics, Open-Source Licenses & Credits, Multi-Source Console log reader,
// and Capture pixel transforms (rotation + finger-dot compositing + PNG encoding)
// used by both LightTouchWin and LightTouchGTK.

import Foundation
import LightTouchCore
import ZipArchive

// MARK: - Help & Licenses

public nonisolated struct CrossPlatformHelpItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { title }
    public var title: String
    public var body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }
}

public nonisolated struct CrossPlatformLicenseItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { directory }
    public var name: String
    public var directory: String
    public var text: String

    public init(name: String, directory: String, text: String) {
        self.name = name
        self.directory = directory
        self.text = text
    }
}

extension CrossPlatformHelp {
    public nonisolated static func resolveAsset(relativePath: String, searchRoots: [URL]) -> URL? {
        let fm = FileManager.default
        for root in searchRoots {
            for candidate in [
                root.appendingPathComponent(relativePath),
                root.appendingPathComponent("Assets/\(relativePath)"),
                root.appendingPathComponent("assets/\(relativePath)"),
                root.appendingPathComponent("LightTouchMac/\(relativePath)")
            ] where fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Loads `Help.txt` and adapts `[Device]` placeholders to `deviceName` using `LightTouchCore.HelpTopic`.
    public static func topics(
        deviceName: String = "iPod touch",
        query: String = "",
        searchRoots: [URL]
    ) -> [CrossPlatformHelpItem] {
        guard let url = resolveAsset(relativePath: "Help.txt", searchRoots: searchRoots),
            let raw = try? String(contentsOf: url, encoding: .utf8)
        else {
            return []
        }
        let all = HelpTopic.topics(raw).map { topic in
            let named = topic.naming(deviceName.isEmpty ? "device" : deviceName)
            return CrossPlatformHelpItem(title: named.title, body: named.body)
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.body.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Formats the About credits text (bundled component versions from `build-inputs.json`
    /// + all open-source projects & licenses from `LightTouchCore.AboutCredits`).
    public static func aboutCreditsText(searchRoots: [URL]) -> String {
        let buildInputs = resolveAsset(relativePath: "build-inputs.json", searchRoots: searchRoots)
            .flatMap { try? Data(contentsOf: $0) }
        let hasLicenses =
            resolveAsset(relativePath: "Licenses", searchRoots: searchRoots) != nil
            || resolveAsset(relativePath: "licenses", searchRoots: searchRoots) != nil
        let runs = AboutCredits.runs(buildInputs: buildInputs, licenses: hasLicenses)
        return runs.map(\.text).joined()
    }

    /// Loads all open-source license texts from `Assets/Licenses` using `LightTouchCore.AboutCredits`.
    public static func licenses(searchRoots: [URL]) -> [CrossPlatformLicenseItem] {
        guard
            let root =
                resolveAsset(relativePath: "Licenses", searchRoots: searchRoots)
                ?? resolveAsset(relativePath: "licenses", searchRoots: searchRoots)
        else {
            return []
        }
        return AboutCredits.licenses(in: root).map {
            CrossPlatformLicenseItem(name: $0.name, directory: $0.directory, text: $0.text)
        }
    }
}

// MARK: - Multi-Source Console Log Reader

public nonisolated enum ConsoleLogSource: Int, CaseIterable, Sendable, Codable {
    case deviceConsole = 0
    case lightTouch = 1
    case emulator = 2
    case usb = 3

    public var title: String {
        switch self {
        case .deviceConsole: "Device Console"
        case .lightTouch: "Light Touch"
        case .emulator: "Emulator"
        case .usb: "USB"
        }
    }
}

public nonisolated final class CrossPlatformConsole: @unchecked Sendable {
    private let lock = NSLock()
    private var clearOffsets: [String: UInt64] = [:]

    public init() {}

    public func logURL(
        source: ConsoleLogSource,
        overlayDir: URL?,
        instanceLogsDir: URL? = nil,
        stateRoot: URL
    ) -> URL? {
        let fm = FileManager.default
        switch source {
        case .deviceConsole:
            if let logs = instanceLogsDir {
                let p = logs.appendingPathComponent("serial.log")
                if fm.fileExists(atPath: p.path) { return p }
            }
            return overlayDir?.appendingPathComponent("serial.log")
        case .lightTouch:
            for name in ["app.log", "bridge.log", "Logs/app.log"] {
                let p = stateRoot.appendingPathComponent(name)
                if fm.fileExists(atPath: p.path) { return p }
            }
            return stateRoot.appendingPathComponent("app.log")
        case .emulator:
            if let logs = instanceLogsDir {
                let p = logs.appendingPathComponent("native.log")
                if fm.fileExists(atPath: p.path) { return p }
            }
            return overlayDir?.appendingPathComponent("native.log")
        case .usb:
            if let logs = instanceLogsDir {
                let p = logs.appendingPathComponent("usbmuxd.log")
                if fm.fileExists(atPath: p.path) { return p }
            }
            return overlayDir?.appendingPathComponent("usbmuxd.log")
        }
    }

    public func clear(url: URL?) {
        guard let url else { return }
        let sz =
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
            .uint64Value ?? 0
        lock.withLock { clearOffsets[url.path] = sz }
    }

    public func read(url: URL?, filter: String = "", maxBytes: Int = 65_536) -> String {
        guard let url, FileManager.default.fileExists(atPath: url.path),
            let fh = try? FileHandle(forReadingFrom: url)
        else {
            return ""
        }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        let clearedAt = lock.withLock { clearOffsets[url.path] ?? 0 }
        let effectiveStart: UInt64
        if clearedAt <= fileSize {
            effectiveStart = max(clearedAt, fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0)
        } else {
            effectiveStart = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        }
        guard effectiveStart < fileSize else { return "" }
        try? fh.seek(toOffset: effectiveStart)
        let data = (try? fh.readToEnd()) ?? Data()
        let raw = String(decoding: data, as: UTF8.self)
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return raw }
        return
            raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(q) }
            .joined(separator: "\n")
    }
}

// MARK: - Capture Transforms (Rotation, Finger Dots, PNG Encoding)

public nonisolated struct NormalizedTouchDot: Sendable, Equatable {
    public var x: Double  // 0...1 in current oriented display coordinates
    public var y: Double  // 0...1 in current oriented display coordinates

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public nonisolated enum CaptureTransform {
    /// Inverse-maps a touch in rotated view coordinates `(vx, vy)` (`0...1`) back into the
    /// unrotated portrait guest framebuffer `(0...1)` for `clockwiseQuarterTurns` (`0...3`).
    public static func unrotateTouch(
        vx: Double,
        vy: Double,
        clockwiseQuarterTurns: Int
    ) -> (x: Double, y: Double) {
        let steps = ((clockwiseQuarterTurns % 4) + 4) % 4
        let cx = max(0.0, min(1.0, vx))
        let cy = max(0.0, min(1.0, vy))
        switch steps {
        case 1:  // 90° CW view -> portrait guest
            return (cy, 1.0 - cx)
        case 2:  // 180°
            return (1.0 - cx, 1.0 - cy)
        case 3:  // 270° CW (90° CCW)
            return (1.0 - cy, cx)
        default:
            return (cx, cy)
        }
    }

    /// Rotates a 32-bit BGRA buffer by `0, 1, 2, 3` clockwise 90° steps.
    public static func rotateBGRA(
        _ bgra: Data,
        width: Int,
        height: Int,
        clockwiseQuarterTurns: Int
    ) -> (data: Data, width: Int, height: Int) {
        let steps = ((clockwiseQuarterTurns % 4) + 4) % 4
        guard steps != 0, width > 0, height > 0, bgra.count >= width * height * 4 else {
            return (bgra, width, height)
        }
        let dstW = (steps % 2 == 1) ? height : width
        let dstH = (steps % 2 == 1) ? width : height
        var out = Data(count: dstW * dstH * 4)
        out.withUnsafeMutableBytes { dstBuf in
            bgra.withUnsafeBytes { srcBuf in
                guard let dst = dstBuf.baseAddress?.assumingMemoryBound(to: UInt32.self),
                    let src = srcBuf.baseAddress?.assumingMemoryBound(to: UInt32.self)
                else { return }
                for sy in 0..<height {
                    for sx in 0..<width {
                        let px = src[sy * width + sx]
                        let dx: Int
                        let dy: Int
                        switch steps {
                        case 1:
                            dx = height - 1 - sy
                            dy = sx
                        case 2:
                            dx = width - 1 - sx
                            dy = height - 1 - sy
                        default:
                            dx = sy
                            dy = width - 1 - sx
                        }
                        dst[dy * dstW + dx] = px
                    }
                }
            }
        }
        return (out, dstW, dstH)
    }

    /// Composites translucent white/border touch circles ("Show Finger Dots") onto a BGRA frame.
    public static func drawFingerDotsBGRA(
        _ bgra: inout Data,
        width: Int,
        height: Int,
        dots: [NormalizedTouchDot]
    ) {
        guard !dots.isEmpty, width > 0, height > 0, bgra.count >= width * height * 4 else { return }
        let radius = max(10.0, Double(min(width, height)) * 0.045)
        let r2Outer = (radius + 1.5) * (radius + 1.5)
        let r2Inner = radius * radius

        bgra.withUnsafeMutableBytes { buf in
            guard let p = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for dot in dots {
                let cx = dot.x * Double(width)
                let cy = dot.y * Double(height)
                let minX = max(0, Int((cx - radius - 2).rounded(.down)))
                let maxX = min(width - 1, Int((cx + radius + 2).rounded(.up)))
                let minY = max(0, Int((cy - radius - 2).rounded(.down)))
                let maxY = min(height - 1, Int((cy + radius + 2).rounded(.up)))
                guard minX <= maxX, minY <= maxY else { continue }
                for y in minY...maxY {
                    let dy = Double(y) + 0.5 - cy
                    for x in minX...maxX {
                        let dx = Double(x) + 0.5 - cx
                        let d2 = dx * dx + dy * dy
                        guard d2 <= r2Outer else { continue }
                        let idx = (y * width + x) * 4
                        // Subtle dark ring outside, translucent white fill inside (matching Simulator / Mac)
                        let fill = d2 <= r2Inner
                        let srcR = fill ? 255 : 40
                        let srcG = fill ? 255 : 40
                        let srcB = fill ? 255 : 40
                        let alpha = fill ? 140 : 180
                        let inv = 255 - alpha
                        p[idx] = UInt8((srcB * alpha + Int(p[idx]) * inv) / 255)
                        p[idx + 1] = UInt8((srcG * alpha + Int(p[idx + 1]) * inv) / 255)
                        p[idx + 2] = UInt8((srcR * alpha + Int(p[idx + 2]) * inv) / 255)
                        p[idx + 3] = 255
                    }
                }
            }
        }
    }

    /// Encodes a 32-bit BGRA buffer to a standard RGBA PNG using `ZipArchive`'s zlib compressor.
    public static func encodeBGRAPNG(_ bgra: Data, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0, bgra.count >= width * height * 4 else { return nil }
        var filtered = Data(count: height * (1 + width * 4))
        filtered.withUnsafeMutableBytes { dstBuf in
            bgra.withUnsafeBytes { srcBuf in
                guard let dst = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    let src = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                for y in 0..<height {
                    let rowOut = y * (1 + width * 4)
                    dst[rowOut] = 0  // filter None
                    let rowIn = y * width * 4
                    for x in 0..<width {
                        let si = rowIn + x * 4
                        let di = rowOut + 1 + x * 4
                        dst[di] = src[si + 2]  // R
                        dst[di + 1] = src[si + 1]  // G
                        dst[di + 2] = src[si]  // B
                        dst[di + 3] = 255  // A
                    }
                }
            }
        }
        guard let compressed = try? filtered.zlibDeflated() else { return nil }
        var out = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func u32BE(_ v: UInt32, into d: inout Data) {
            d.append(contentsOf: [
                UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
                UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)
            ])
        }
        func chunk(_ type: String, _ payload: Data) {
            u32BE(UInt32(payload.count), into: &out)
            var tp = Data(type.utf8)
            tp.append(payload)
            out.append(tp)
            u32BE(tp.crc32(), into: &out)
        }
        var ihdr = Data()
        u32BE(UInt32(width), into: &ihdr)
        u32BE(UInt32(height), into: &ihdr)
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])  // 8-bit RGBA
        chunk("IHDR", ihdr)
        chunk("IDAT", compressed)
        chunk("IEND", Data())
        return out
    }
}
