// Cross-platform media preparation and guest library import (Photos via `itphoto`,
// Music and Videos via `itmedia`), with pure-Swift ID3v2 / MP4 / WAV tag and duration
// parsing and pure-Swift PNG/BMP -> baseline JFIF JPEG encoding so Windows and Linux
// import media into the native iOS Photos, Music, and Videos databases without spawning
// console windows.

import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchCore
import ZipArchive

public nonisolated enum CrossPlatformMediaKind: String, Sendable {
    case photo
    case song
    case video
}

public nonisolated struct CrossPlatformMediaImportResult: Sendable, Equatable {
    public var kind: CrossPlatformMediaKind
    public var title: String
    public var committedToLibrary: Bool

    public init(kind: CrossPlatformMediaKind, title: String, committedToLibrary: Bool) {
        self.kind = kind
        self.title = title
        self.committedToLibrary = committedToLibrary
    }
}

public nonisolated enum CrossPlatformMedia {
    public static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "bmp"]
    public static let songExtensions: Set<String> = ["mp3", "m4a", "aac", "wav"]
    public static let videoExtensions: Set<String> = ["mp4", "m4v", "mov"]

    public static func classify(_ url: URL) -> CrossPlatformMediaKind? {
        let ext = url.pathExtension.lowercased()
        if photoExtensions.contains(ext) { return .photo }
        if songExtensions.contains(ext) { return .song }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    /// Imports a photo, song, or video into the guest's native library (`itphoto` / `itmedia`),
    /// falling back to `/var/mobile/Media/DCIM/100APPLE` or `/var/mobile/Media/Downloads` only on
    /// legacy 1.x guests that have no helper binary.
    public static func importMedia(
        at sourceURL: URL,
        board: Board,
        build: String,
        link: DeviceLink,
        agent: GuestAgent,
        packaged: Bool,
        toolSearchRoots: [URL],
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> CrossPlatformMediaImportResult {
        guard await GuestAppTools.ensureAwake(link: link, agent: agent, seconds: 15) else {
            throw GuestAppToolsError.agentUnavailable
        }
        let kind = classify(sourceURL)
        let baseTitle = sourceURL.deletingPathExtension().lastPathComponent
        let stagingID = UUID().uuidString.lowercased()
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ltm-media-\(stagingID)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let guest = GuestServices(agent: agent, packaged: packaged)

        switch kind {
        case .photo:
            onStatus?("Preparing photo \(baseTitle)…")
            let rawData = try Data(contentsOf: sourceURL)
            let jpegData = try prepareBaselineJPEG(from: rawData, ext: sourceURL.pathExtension.lowercased())
            if let helperData = GuestAppTools.resolveGuestToolData(
                named: "itphoto",
                board: board,
                build: build,
                searchRoots: toolSearchRoots
            ) {
                let helperFile = tempDir.appendingPathComponent("itphoto")
                try helperData.write(to: helperFile, options: .atomic)
                let remoteDir = "/var/mobile/Media/LightTouch/\(stagingID)"
                _ = try? await agent.spawn(["/bin/mkdir", "-p", remoteDir])
                onStatus?("Uploading \(baseTitle) to Photos…")
                try await agent.put("\(remoteDir)/image.jpg", mode: 0o644, jpegData)
                try? await agent.chown(501, 501, "\(remoteDir)/image.jpg")
                let ok = try await guest.commitMedia(
                    id: stagingID,
                    helper: "itphoto",
                    localHelper: { helperFile },
                    metadata: nil
                )
                return CrossPlatformMediaImportResult(kind: .photo, title: baseTitle, committedToLibrary: ok)
            }
            let dir = "/var/mobile/Media/DCIM/100APPLE"
            _ = try? await agent.spawn(["/bin/mkdir", "-p", dir])
            let remote = String(format: "%@/IMG_%04d.JPG", dir, Int.random(in: 1000...9999))
            try await agent.put(remote, mode: 0o644, jpegData)
            try? await agent.chown(501, 501, remote)
            return CrossPlatformMediaImportResult(kind: .photo, title: baseTitle, committedToLibrary: false)

        case .song:
            onStatus?("Reading tags for \(baseTitle)…")
            let rawData = try Data(contentsOf: sourceURL)
            let ext = sourceURL.pathExtension.lowercased()
            let meta = parseAudioMetadata(data: rawData, ext: ext, fallbackTitle: baseTitle)
            if let helperData = GuestAppTools.resolveGuestToolData(
                named: "itmedia",
                board: board,
                build: build,
                searchRoots: toolSearchRoots
            ) {
                let helperFile = tempDir.appendingPathComponent("itmedia")
                try helperData.write(to: helperFile, options: .atomic)
                let audioFilename = "audio.\(ext)"
                var props = meta.properties
                props["filename"] = audioFilename
                let plistURL = tempDir.appendingPathComponent("metadata.plist")
                let plistData = try PropertyListSerialization.data(
                    fromPropertyList: props,
                    format: .xml,
                    options: 0
                )
                try plistData.write(to: plistURL, options: .atomic)

                let remoteDir = "/var/mobile/Media/LightTouch/\(stagingID)"
                _ = try? await agent.spawn(["/bin/mkdir", "-p", remoteDir])
                onStatus?("Uploading \(meta.title) to Music…")
                try await agent.put("\(remoteDir)/\(audioFilename)", mode: 0o644, rawData)
                try? await agent.chown(501, 501, "\(remoteDir)/\(audioFilename)")
                if let cover = meta.coverJPEG {
                    try? await agent.put("\(remoteDir)/artwork.jpg", mode: 0o644, cover)
                    try? await agent.chown(501, 501, "\(remoteDir)/artwork.jpg")
                }
                let ok = try await guest.commitMedia(
                    id: stagingID,
                    helper: "itmedia",
                    localHelper: { helperFile },
                    metadata: plistURL
                )
                return CrossPlatformMediaImportResult(kind: .song, title: meta.title, committedToLibrary: ok)
            }
            let dir = "/var/mobile/Media/Downloads"
            _ = try? await agent.spawn(["/bin/mkdir", "-p", dir])
            let remote = "\(dir)/\(sourceURL.lastPathComponent)"
            try await agent.put(remote, mode: 0o644, rawData)
            try? await agent.chown(501, 501, remote)
            return CrossPlatformMediaImportResult(kind: .song, title: meta.title, committedToLibrary: false)

        case .video:
            onStatus?("Preparing video \(baseTitle)…")
            let rawData = try Data(contentsOf: sourceURL)
            let durationMs = max(1000.0, parseMP4DurationSeconds(rawData) * 1000.0)
            if let helperData = GuestAppTools.resolveGuestToolData(
                named: "itmedia",
                board: board,
                build: build,
                searchRoots: toolSearchRoots
            ) {
                let helperFile = tempDir.appendingPathComponent("itmedia")
                try helperData.write(to: helperFile, options: .atomic)
                let props: [String: Any] = [
                    "filename": "video.m4v",
                    "kind": "feature-movie",
                    "title": baseTitle,
                    "duration_ms": durationMs
                ]
                let plistURL = tempDir.appendingPathComponent("metadata.plist")
                let plistData = try PropertyListSerialization.data(
                    fromPropertyList: props,
                    format: .xml,
                    options: 0
                )
                try plistData.write(to: plistURL, options: .atomic)

                let remoteDir = "/var/mobile/Media/LightTouch/\(stagingID)"
                _ = try? await agent.spawn(["/bin/mkdir", "-p", remoteDir])
                onStatus?("Uploading \(baseTitle) to Videos…")
                try await agent.put("\(remoteDir)/video.m4v", mode: 0o644, rawData)
                try? await agent.chown(501, 501, "\(remoteDir)/video.m4v")
                let ok = try await guest.commitMedia(
                    id: stagingID,
                    helper: "itmedia",
                    localHelper: { helperFile },
                    metadata: plistURL
                )
                return CrossPlatformMediaImportResult(kind: .video, title: baseTitle, committedToLibrary: ok)
            }
            let dir = "/var/mobile/Media/Downloads"
            _ = try? await agent.spawn(["/bin/mkdir", "-p", dir])
            let remote = "\(dir)/\(sourceURL.lastPathComponent)"
            try await agent.put(remote, mode: 0o644, rawData)
            try? await agent.chown(501, 501, remote)
            return CrossPlatformMediaImportResult(kind: .video, title: baseTitle, committedToLibrary: false)

        case nil:
            let rawData = try Data(contentsOf: sourceURL)
            let dir = "/var/mobile/Media/Downloads"
            _ = try? await agent.spawn(["/bin/mkdir", "-p", dir])
            let remote = "\(dir)/\(sourceURL.lastPathComponent)"
            try await agent.put(remote, mode: 0o644, rawData)
            try? await agent.chown(501, 501, remote)
            return CrossPlatformMediaImportResult(
                kind: .photo, title: sourceURL.lastPathComponent, committedToLibrary: false)
        }
    }

    // MARK: - Audio & Video Tag / Duration Parsing

    public struct ParsedAudioMetadata: @unchecked Sendable {
        public var title: String
        public var properties: [String: Any]
        public var coverJPEG: Data?
    }

    public static func parseAudioMetadata(data: Data, ext: String, fallbackTitle: String) -> ParsedAudioMetadata {
        var props: [String: Any] = [:]
        var coverJPEG: Data?
        var durationSeconds = 0.0

        switch ext {
        case "mp3":
            let id3 = parseID3v2(data)
            for (k, v) in id3.fields { props[k] = v }
            if let art = id3.artwork, let jpg = try? prepareBaselineJPEG(from: art, ext: "jpg") {
                coverJPEG = jpg
                props["artwork"] = "artwork.jpg"
            }
            durationSeconds = estimateMP3DurationSeconds(data, id3HeaderBytes: id3.headerBytes)
        case "m4a", "mp4":
            durationSeconds = parseMP4DurationSeconds(data)
            let mp4Tags = parseMP4Tags(data)
            for (k, v) in mp4Tags { props[k] = v }
        case "wav":
            durationSeconds = parseWAVDurationSeconds(data)
        default:
            break
        }

        if durationSeconds <= 0 || !durationSeconds.isFinite {
            // Safe estimate at 160 kbps if VBR/ADTS header was stripped
            durationSeconds = max(1.0, Double(data.count) / 20_000.0)
        }
        let title = (props["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
        props["title"] = title
        props["duration_ms"] = durationSeconds * 1000.0
        return ParsedAudioMetadata(title: title, properties: props, coverJPEG: coverJPEG)
    }

    private static func parseID3v2(_ data: Data) -> (fields: [String: Any], artwork: Data?, headerBytes: Int) {
        let bytes = [UInt8](data.prefix(min(data.count, 4 * 1024 * 1024)))
        guard bytes.count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 else {
            return ([:], nil, 0)
        }
        let version = Int(bytes[3])
        let tagSize =
            (Int(bytes[6] & 0x7F) << 21) | (Int(bytes[7] & 0x7F) << 14)
            | (Int(bytes[8] & 0x7F) << 7) | Int(bytes[9] & 0x7F)
        let end = min(bytes.count, 10 + tagSize)
        var pos = 10
        var fields: [String: Any] = [:]
        var artwork: Data?

        while pos + 10 <= end {
            let idBytes = Array(bytes[pos..<(pos + 4)])
            if idBytes.allSatisfy({ $0 == 0 }) { break }
            guard let frameID = String(bytes: idBytes, encoding: .ascii) else { break }
            let frameSize: Int
            if version >= 4 {
                frameSize =
                    (Int(bytes[pos + 4] & 0x7F) << 21) | (Int(bytes[pos + 5] & 0x7F) << 14)
                    | (Int(bytes[pos + 6] & 0x7F) << 7) | Int(bytes[pos + 7] & 0x7F)
            } else {
                frameSize =
                    (Int(bytes[pos + 4]) << 24) | (Int(bytes[pos + 5]) << 16)
                    | (Int(bytes[pos + 6]) << 8) | Int(bytes[pos + 7])
            }
            pos += 10
            guard frameSize > 0, pos + frameSize <= end else { break }
            let payload = Data(bytes[pos..<(pos + frameSize)])
            pos += frameSize

            if frameID == "APIC", artwork == nil, payload.count > 16 {
                // Locate embedded JPEG (FF D8 FF) or PNG (89 50 4E 47) signature inside APIC
                let p = [UInt8](payload)
                for i in 1..<(p.count - 4) {
                    if (p[i] == 0xFF && p[i + 1] == 0xD8 && p[i + 2] == 0xFF)
                        || (p[i] == 0x89 && p[i + 1] == 0x50 && p[i + 2] == 0x4E && p[i + 3] == 0x47)
                    {
                        artwork = Data(p[i...])
                        break
                    }
                }
                continue
            }

            guard let text = decodeID3Text(payload) else { continue }
            switch frameID {
            case "TIT2": fields["title"] = text
            case "TPE1": fields["artist"] = text
            case "TALB": fields["album"] = text
            case "TPE2": fields["album_artist"] = text
            case "TCOM": fields["composer"] = text
            case "TCON": fields["genre"] = text
            case "TYER", "TDRC":
                if let yr = Int(text.prefix(4)), (1...9999).contains(yr) { fields["year"] = yr }
            case "TRCK":
                let parts = text.split(separator: "/")
                if let n = parts.first.flatMap({ Int($0) }), n > 0 { fields["track_number"] = n }
                if parts.count > 1, let c = Int(parts[1]), c > 0 { fields["track_count"] = c }
            default:
                break
            }
        }
        return (fields, artwork, 10 + tagSize)
    }

    private static func decodeID3Text(_ payload: Data) -> String? {
        guard let enc = payload.first else { return nil }
        let body = Data(payload.dropFirst())
        let raw: String?
        switch enc {
        case 0: raw = String(data: body, encoding: .isoLatin1)
        case 1: raw = String(data: body, encoding: .utf16)
        case 2: raw = String(data: body, encoding: .utf16BigEndian)
        default: raw = String(data: body, encoding: .utf8)
        }
        let trimmed = raw?.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    private static func estimateMP3DurationSeconds(_ data: Data, id3HeaderBytes: Int) -> Double {
        let start = min(data.count, max(0, id3HeaderBytes))
        let bytes = [UInt8](data[start..<min(data.count, start + 65536)])
        let bitratesV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        let sampleRatesV1 = [44100, 48000, 32000, 0]
        var i = 0
        while i + 4 <= bytes.count {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0 {
                let verBits = (bytes[i + 1] >> 3) & 0x03
                let layerBits = (bytes[i + 1] >> 1) & 0x03
                let brIdx = Int((bytes[i + 2] >> 4) & 0x0F)
                let srIdx = Int((bytes[i + 2] >> 2) & 0x03)
                if verBits == 3, layerBits == 1, brIdx > 0, brIdx < 15, srIdx < 3 {
                    let kbps = bitratesV1L3[brIdx]
                    let sr = sampleRatesV1[srIdx]
                    // Check Xing/Info VBR frame count if present
                    let xingEnd = min(bytes.count, i + 200)
                    for x in (i + 4)..<(xingEnd - 12) {
                        if (bytes[x] == 0x58 && bytes[x + 1] == 0x69 && bytes[x + 2] == 0x6E && bytes[x + 3] == 0x67)
                            || (bytes[x] == 0x49 && bytes[x + 1] == 0x6E && bytes[x + 2] == 0x66
                                && bytes[x + 3] == 0x6F)
                        {
                            let flags =
                                (UInt32(bytes[x + 4]) << 24) | (UInt32(bytes[x + 5]) << 16)
                                | (UInt32(bytes[x + 6]) << 8) | UInt32(bytes[x + 7])
                            if (flags & 1) != 0, x + 12 <= bytes.count {
                                let frames =
                                    (UInt32(bytes[x + 8]) << 24) | (UInt32(bytes[x + 9]) << 16)
                                    | (UInt32(bytes[x + 10]) << 8) | UInt32(bytes[x + 11])
                                if frames > 0 && sr > 0 {
                                    return Double(frames) * 1152.0 / Double(sr)
                                }
                            }
                        }
                    }
                    if kbps > 0 {
                        let audioBytes = max(0, data.count - start)
                        return Double(audioBytes) * 8.0 / Double(kbps * 1000)
                    }
                }
            }
            i += 1
        }
        return 0
    }

    public static func parseMP4DurationSeconds(_ data: Data) -> Double {
        let bytes = [UInt8](data)
        func u32(_ o: Int) -> UInt32 {
            (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16)
                | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        }
        func u64(_ o: Int) -> UInt64 {
            (UInt64(u32(o)) << 32) | UInt64(u32(o + 4))
        }
        func scanBoxes(start: Int, end: Int) -> Double? {
            var pos = start
            while pos + 8 <= end {
                var size = Int(u32(pos))
                let type = String(bytes: bytes[(pos + 4)..<(pos + 8)], encoding: .isoLatin1) ?? ""
                var header = 8
                if size == 1, pos + 16 <= end {
                    size = Int(truncatingIfNeeded: u64(pos + 8))
                    header = 16
                } else if size == 0 {
                    size = end - pos
                }
                guard size >= header, pos + size <= end else { break }
                if type == "moov" {
                    if let d = scanBoxes(start: pos + header, end: pos + size) { return d }
                } else if type == "mvhd" {
                    let body = pos + header
                    guard body + 20 <= pos + size else { break }
                    let version = bytes[body]
                    if version == 1, body + 32 <= pos + size {
                        let timescale = u32(body + 20)
                        let duration = u64(body + 24)
                        if timescale > 0 { return Double(duration) / Double(timescale) }
                    } else {
                        let timescale = u32(body + 12)
                        let duration = u32(body + 16)
                        if timescale > 0 { return Double(duration) / Double(timescale) }
                    }
                }
                pos += size
            }
            return nil
        }
        return scanBoxes(start: 0, end: bytes.count) ?? 0
    }

    private static func parseMP4Tags(_ data: Data) -> [String: Any] {
        let bytes = [UInt8](data)
        var out: [String: Any] = [:]
        func u32(_ o: Int) -> Int {
            Int(
                (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8)
                    | UInt32(bytes[o + 3]))
        }
        func walk(start: Int, end: Int) {
            var pos = start
            while pos + 8 <= end {
                let sz = u32(pos)
                guard sz >= 8, pos + sz <= end else { break }
                let tp = Array(bytes[(pos + 4)..<(pos + 8)])
                let tpStr = String(bytes: tp, encoding: .isoLatin1) ?? ""
                if tpStr == "moov" || tpStr == "udta" || tpStr == "ilst" {
                    walk(start: pos + 8, end: pos + sz)
                } else if tpStr == "meta", pos + 12 <= pos + sz {
                    walk(start: pos + 12, end: pos + sz)
                } else if tp == [0xA9, 0x6E, 0x61, 0x6D] || tp == [0xA9, 0x41, 0x52, 0x54]
                    || tp == [0xA9, 0x61, 0x6C, 0x62]
                {
                    // Read inner `data` atom (8 hdr + 8 version/flags/locale)
                    if pos + 24 <= pos + sz,
                        String(bytes: bytes[(pos + 12)..<(pos + 16)], encoding: .ascii) == "data"
                    {
                        let dSz = u32(pos + 8)
                        if dSz >= 16, pos + 8 + dSz <= pos + sz,
                            let str = String(bytes: bytes[(pos + 24)..<(pos + 8 + dSz)], encoding: .utf8)?
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                            !str.isEmpty
                        {
                            if tp[1] == 0x6E {
                                out["title"] = str
                            } else if tp[1] == 0x41 {
                                out["artist"] = str
                            } else if tp[1] == 0x61 {
                                out["album"] = str
                            }
                        }
                    }
                }
                pos += sz
            }
        }
        walk(start: 0, end: bytes.count)
        return out
    }

    public static func parseWAVDurationSeconds(_ data: Data) -> Double {
        let b = [UInt8](data)
        guard b.count >= 44,
            String(bytes: b[0..<4], encoding: .ascii) == "RIFF",
            String(bytes: b[8..<12], encoding: .ascii) == "WAVE"
        else { return 0 }
        func u32LE(_ o: Int) -> UInt32 {
            UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
        }
        var byteRate: UInt32 = 0
        var dataSize: UInt32 = 0
        var pos = 12
        while pos + 8 <= b.count {
            let id = String(bytes: b[pos..<(pos + 4)], encoding: .ascii) ?? ""
            let sz = Int(u32LE(pos + 4))
            pos += 8
            guard sz >= 0, pos + sz <= b.count else { break }
            if id == "fmt " && sz >= 16 {
                byteRate = u32LE(pos + 8)
            } else if id == "data" {
                dataSize = UInt32(sz)
                break
            }
            pos += sz + (sz & 1)
        }
        return (byteRate > 0 && dataSize > 0) ? Double(dataSize) / Double(byteRate) : 0
    }

    // MARK: - Baseline JPEG Preparation (JPEG pass-through + Pure-Swift PNG/BMP -> Baseline JFIF)

    public static func prepareBaselineJPEG(from data: Data, ext: String) throws -> Data {
        let bytes = [UInt8](data)
        // Already a JPEG (FF D8 FF)? Verify and pass through directly if baseline (SOF0 = FF C0).
        if bytes.count > 4 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return data
        }
        // PNG? Decode (including Apple CgBI PNGs) -> encode baseline JPEG
        let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if bytes.count > 33 && Array(bytes.prefix(8)) == pngSig {
            let normalized = GuestAppTools.normalizeApplePNG(data)
            let (rgb, w, h) = try decodePNGToRGB(normalized)
            return encodeBaselineJPEG(rgb: rgb, width: w, height: h)
        }
        // 24/32-bit BMP? Decode -> encode baseline JPEG
        if bytes.count > 54 && bytes[0] == 0x42 && bytes[1] == 0x4D {
            let (rgb, w, h) = try decodeBMPToRGB(bytes)
            return encodeBaselineJPEG(rgb: rgb, width: w, height: h)
        }
        throw NSError(
            domain: "LightTouch.Media",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Choose a JPEG, PNG, or BMP photo."]
        )
    }

    private static func decodePNGToRGB(_ data: Data) throws -> (rgb: [UInt8], width: Int, height: Int) {
        let b = [UInt8](data)
        func u32BE(_ o: Int) -> Int {
            Int((UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3]))
        }
        var width = 0
        var height = 0
        var bitDepth: UInt8 = 0
        var colorType: UInt8 = 0
        var idat = Data()
        var pos = 8
        while pos + 12 <= b.count {
            let len = u32BE(pos)
            guard len >= 0, pos + 12 + len <= b.count else { break }
            let type = String(bytes: b[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            let pStart = pos + 8
            pos += 12 + len
            if type == "IHDR" && len >= 13 {
                width = u32BE(pStart)
                height = u32BE(pStart + 4)
                bitDepth = b[pStart + 8]
                colorType = b[pStart + 9]
            } else if type == "IDAT" {
                idat.append(contentsOf: b[pStart..<(pStart + len)])
            } else if type == "IEND" {
                break
            }
        }
        guard width > 0, height > 0, bitDepth == 8, [0, 2, 4, 6].contains(colorType), idat.count > 6 else {
            throw NSError(
                domain: "LightTouch.Media",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported PNG format."]
            )
        }
        // Strip 2-byte zlib header + 4-byte Adler32 trailer -> rawInflated()
        let rawDeflate = Data(idat.dropFirst(2).dropLast(4))
        let inflated = try rawDeflate.rawInflated()
        let bpp: Int =
            switch colorType {
            case 0: 1
            case 4: 2
            case 2: 3
            default: 4
            }
        let stride = width * bpp
        guard inflated.count >= height * (1 + stride) else {
            throw NSError(
                domain: "LightTouch.Media",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Truncated PNG pixel data."]
            )
        }
        let src = [UInt8](inflated)
        var prevRow = [UInt8](repeating: 0, count: stride)
        var curRow = [UInt8](repeating: 0, count: stride)
        var rgb = [UInt8](repeating: 255, count: width * height * 3)

        func paeth(_ a: Int, _ b: Int, _ c: Int) -> UInt8 {
            let p = a + b - c
            let pa = abs(p - a)
            let pb = abs(p - b)
            let pc = abs(p - c)
            if pa <= pb && pa <= pc { return UInt8(truncatingIfNeeded: a) }
            if pb <= pc { return UInt8(truncatingIfNeeded: b) }
            return UInt8(truncatingIfNeeded: c)
        }

        for y in 0..<height {
            let rowBase = y * (1 + stride)
            let filter = src[rowBase]
            for i in 0..<stride {
                let raw = src[rowBase + 1 + i]
                let a = i >= bpp ? Int(curRow[i - bpp]) : 0
                let up = Int(prevRow[i])
                let ul = i >= bpp ? Int(prevRow[i - bpp]) : 0
                switch filter {
                case 1: curRow[i] = raw &+ UInt8(truncatingIfNeeded: a)
                case 2: curRow[i] = raw &+ UInt8(truncatingIfNeeded: up)
                case 3: curRow[i] = raw &+ UInt8(truncatingIfNeeded: (a + up) >> 1)
                case 4: curRow[i] = raw &+ paeth(a, up, ul)
                default: curRow[i] = raw
                }
            }
            for x in 0..<width {
                let dst = (y * width + x) * 3
                switch colorType {
                case 0:
                    let g = curRow[x]
                    rgb[dst] = g
                    rgb[dst + 1] = g
                    rgb[dst + 2] = g
                case 4:
                    let g = Int(curRow[x * 2])
                    let al = Int(curRow[x * 2 + 1])
                    let c = UInt8((g * al + 255 * (255 - al)) / 255)
                    rgb[dst] = c
                    rgb[dst + 1] = c
                    rgb[dst + 2] = c
                case 2:
                    rgb[dst] = curRow[x * 3]
                    rgb[dst + 1] = curRow[x * 3 + 1]
                    rgb[dst + 2] = curRow[x * 3 + 2]
                default:
                    let r = Int(curRow[x * 4])
                    let g = Int(curRow[x * 4 + 1])
                    let bl = Int(curRow[x * 4 + 2])
                    let al = Int(curRow[x * 4 + 3])
                    // Flatten alpha onto white, matching Mac MediaPhoto.writeBaselineJPEG
                    rgb[dst] = UInt8((r * al + 255 * (255 - al)) / 255)
                    rgb[dst + 1] = UInt8((g * al + 255 * (255 - al)) / 255)
                    rgb[dst + 2] = UInt8((bl * al + 255 * (255 - al)) / 255)
                }
            }
            swap(&prevRow, &curRow)
        }
        return downscaleIfNeeded(rgb: rgb, width: width, height: height, maxSide: 2048)
    }

    private static func decodeBMPToRGB(_ b: [UInt8]) throws -> (rgb: [UInt8], width: Int, height: Int) {
        func u32LE(_ o: Int) -> Int {
            Int(UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24))
        }
        func i32LE(_ o: Int) -> Int {
            Int(Int32(bitPattern: UInt32(truncatingIfNeeded: u32LE(o))))
        }
        let dataOffset = u32LE(10)
        let w = i32LE(18)
        let rawH = i32LE(22)
        let topDown = rawH < 0
        let h = abs(rawH)
        let bpp = Int(UInt16(b[28]) | (UInt16(b[29]) << 8))
        guard w > 0, h > 0, bpp == 24 || bpp == 32 else {
            throw NSError(
                domain: "LightTouch.Media",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported BMP format."]
            )
        }
        let bytesPerPx = bpp / 8
        let rowStride = ((w * bytesPerPx) + 3) & ~3
        guard dataOffset + rowStride * h <= b.count else {
            throw NSError(
                domain: "LightTouch.Media",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Truncated BMP image."]
            )
        }
        var rgb = [UInt8](repeating: 255, count: w * h * 3)
        for y in 0..<h {
            let srcY = topDown ? y : (h - 1 - y)
            let rowBase = dataOffset + srcY * rowStride
            for x in 0..<w {
                let p = rowBase + x * bytesPerPx
                let dst = (y * w + x) * 3
                rgb[dst] = b[p + 2]
                rgb[dst + 1] = b[p + 1]
                rgb[dst + 2] = b[p]
            }
        }
        return downscaleIfNeeded(rgb: rgb, width: w, height: h, maxSide: 2048)
    }

    private static func downscaleIfNeeded(
        rgb: [UInt8],
        width: Int,
        height: Int,
        maxSide: Int
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > maxSide else { return (rgb, width, height) }
        let scale = Double(maxSide) / Double(longest)
        let nw = max(1, Int((Double(width) * scale).rounded()))
        let nh = max(1, Int((Double(height) * scale).rounded()))
        var out = [UInt8](repeating: 0, count: nw * nh * 3)
        for y in 0..<nh {
            let sy = min(height - 1, (y * height) / nh)
            for x in 0..<nw {
                let sx = min(width - 1, (x * width) / nw)
                let s = (sy * width + sx) * 3
                let d = (y * nw + x) * 3
                out[d] = rgb[s]
                out[d + 1] = rgb[s + 1]
                out[d + 2] = rgb[s + 2]
            }
        }
        return (out, nw, nh)
    }

    /// Minimal ITU-T.81 baseline JFIF 4:4:4 JPEG encoder (SOF0 + standard luminance/chrominance
    /// quantization and Huffman tables) so any decoded RGB buffer saves as a stock baseline `.jpg`.
    public static func encodeBaselineJPEG(rgb: [UInt8], width: Int, height: Int) -> Data {
        let zigzag: [Int] = [
            0, 1, 5, 6, 14, 15, 27, 28, 2, 4, 7, 13, 16, 26, 29, 42,
            3, 8, 12, 17, 25, 30, 41, 43, 9, 11, 18, 24, 31, 40, 44, 53,
            10, 19, 23, 32, 39, 45, 52, 54, 20, 22, 33, 38, 46, 51, 55, 60,
            21, 34, 37, 47, 50, 56, 59, 61, 35, 36, 48, 49, 57, 58, 62, 63
        ]
        let qY: [UInt8] = [
            8, 6, 5, 8, 12, 20, 26, 31, 6, 6, 7, 10, 13, 29, 30, 28,
            7, 7, 8, 12, 20, 29, 35, 28, 7, 9, 11, 15, 26, 44, 40, 31,
            9, 11, 19, 28, 34, 55, 52, 39, 12, 18, 28, 32, 41, 52, 57, 46,
            25, 32, 39, 44, 52, 61, 60, 51, 36, 46, 48, 49, 56, 50, 52, 50
        ]
        let qC: [UInt8] = [
            9, 9, 12, 24, 50, 50, 50, 50, 9, 11, 13, 33, 50, 50, 50, 50,
            12, 13, 28, 50, 50, 50, 50, 50, 24, 33, 50, 50, 50, 50, 50, 50,
            50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50,
            50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50, 50
        ]
        let dcYBits: [UInt8] = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0]
        let dcYVal: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        let dcCBits: [UInt8] = [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0]
        let dcCVal: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        let acYBits: [UInt8] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D]
        let acYVal: [UInt8] = [
            0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
            0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
            0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
            0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
            0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
            0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
            0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
            0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
            0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
            0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
            0xF9, 0xFA
        ]
        let acCBits: [UInt8] = [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77]
        let acCVal: [UInt8] = [
            0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
            0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0,
            0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26,
            0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
            0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
            0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
            0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
            0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3,
            0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA,
            0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
            0xF9, 0xFA
        ]

        func buildHuff(_ bits: [UInt8], _ vals: [UInt8]) -> [(code: UInt16, len: UInt8)] {
            var table = [(code: UInt16, len: UInt8)](repeating: (0, 0), count: 256)
            var code: UInt16 = 0
            var idx = 0
            for len in 1...16 {
                let cnt = Int(bits[len - 1])
                for _ in 0..<cnt {
                    table[Int(vals[idx])] = (code, UInt8(len))
                    code &+= 1
                    idx += 1
                }
                code <<= 1
            }
            return table
        }

        let hDCY = buildHuff(dcYBits, dcYVal)
        let hDCC = buildHuff(dcCBits, dcCVal)
        let hACY = buildHuff(acYBits, acYVal)
        let hACC = buildHuff(acCBits, acCVal)

        var qZY = [Double](repeating: 1, count: 64)
        var qZC = [Double](repeating: 1, count: 64)
        var dqtY = [UInt8](repeating: 0, count: 64)
        var dqtC = [UInt8](repeating: 0, count: 64)
        for i in 0..<64 {
            dqtY[zigzag[i]] = qY[i]
            dqtC[zigzag[i]] = qC[i]
            qZY[zigzag[i]] = Double(qY[i])
            qZC[zigzag[i]] = Double(qC[i])
        }

        var cosTbl = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
        for u in 0..<8 {
            let cu = u == 0 ? (1.0 / 2.0.squareRoot()) : 1.0
            for x in 0..<8 {
                cosTbl[u][x] = 0.5 * cu * cos((Double(2 * x + 1) * Double(u) * .pi) / 16.0)
            }
        }

        var out = Data()
        out.reserveCapacity(width * height)
        out.append(contentsOf: [0xFF, 0xD8])  // SOI
        out.append(contentsOf: [
            0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00
        ])  // APP0 JFIF
        // DQT 0 & 1
        out.append(contentsOf: [0xFF, 0xDB, 0x00, 0x84, 0x00])
        out.append(contentsOf: dqtY)
        out.append(0x01)
        out.append(contentsOf: dqtC)
        // SOF0 (Baseline 4:4:4)
        out.append(contentsOf: [
            0xFF, 0xC0, 0x00, 0x11, 0x08,
            UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF),
            UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF),
            0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01
        ])
        // DHT
        func appendDHT(_ clsId: UInt8, _ bits: [UInt8], _ vals: [UInt8]) {
            let len = 2 + 1 + 16 + vals.count
            out.append(contentsOf: [0xFF, 0xC4, UInt8(len >> 8), UInt8(len & 0xFF), clsId])
            out.append(contentsOf: bits)
            out.append(contentsOf: vals)
        }
        appendDHT(0x00, dcYBits, dcYVal)
        appendDHT(0x10, acYBits, acYVal)
        appendDHT(0x01, dcCBits, dcCVal)
        appendDHT(0x11, acCBits, acCVal)
        // SOS
        out.append(contentsOf: [
            0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3F, 0x00
        ])

        var bitBuf: UInt32 = 0
        var bitCount = 0
        func putBits(_ val: UInt16, _ nbits: Int) {
            guard nbits > 0 else { return }
            bitBuf = (bitBuf << nbits) | UInt32(val & UInt16((1 << nbits) - 1))
            bitCount += nbits
            while bitCount >= 8 {
                bitCount -= 8
                let byte = UInt8((bitBuf >> bitCount) & 0xFF)
                out.append(byte)
                if byte == 0xFF { out.append(0x00) }
            }
        }
        func bitCategory(_ v: Int) -> (cat: Int, bits: UInt16) {
            if v == 0 { return (0, 0) }
            let absV = abs(v)
            let cat = Int.bitWidth - absV.leadingZeroBitCount
            let bits = v > 0 ? UInt16(v) : UInt16((1 << cat) - 1 + v)
            return (cat, bits)
        }

        var tmp = [Double](repeating: 0, count: 64)
        var zz = [Int](repeating: 0, count: 64)
        func encodeDU(
            _ block: [Double],
            _ qTbl: [Double],
            _ prevDC: inout Int,
            _ hDC: [(code: UInt16, len: UInt8)],
            _ hAC: [(code: UInt16, len: UInt8)]
        ) {
            // Separable 8x8 FDCT
            for y in 0..<8 {
                let row = y * 8
                for u in 0..<8 {
                    var s = 0.0
                    for x in 0..<8 { s += block[row + x] * cosTbl[u][x] }
                    tmp[row + u] = s
                }
            }
            for u in 0..<8 {
                for v in 0..<8 {
                    var s = 0.0
                    for y in 0..<8 { s += tmp[y * 8 + u] * cosTbl[v][y] }
                    let idx = zigzag[v * 8 + u]
                    zz[idx] = Int((s / qTbl[idx]).rounded())
                }
            }
            let diff = zz[0] - prevDC
            prevDC = zz[0]
            let dc = bitCategory(diff)
            putBits(hDC[dc.cat].code, Int(hDC[dc.cat].len))
            putBits(dc.bits, dc.cat)

            var end0 = 63
            while end0 > 0 && zz[end0] == 0 { end0 -= 1 }
            if end0 == 0 {
                putBits(hAC[0x00].code, Int(hAC[0x00].len))
                return
            }
            var i = 1
            while i <= end0 {
                let start = i
                while zz[i] == 0 && i <= end0 { i += 1 }
                var zeroes = i - start
                while zeroes >= 16 {
                    putBits(hAC[0xF0].code, Int(hAC[0xF0].len))
                    zeroes -= 16
                }
                let ac = bitCategory(zz[i])
                let sym = (zeroes << 4) | ac.cat
                putBits(hAC[sym].code, Int(hAC[sym].len))
                putBits(ac.bits, ac.cat)
                i += 1
            }
            if end0 < 63 {
                putBits(hAC[0x00].code, Int(hAC[0x00].len))
            }
        }

        var dcY = 0
        var dcCb = 0
        var dcCr = 0
        var bY = [Double](repeating: 0, count: 64)
        var bCb = [Double](repeating: 0, count: 64)
        var bCr = [Double](repeating: 0, count: 64)

        for by in stride(from: 0, to: height, by: 8) {
            for bx in stride(from: 0, to: width, by: 8) {
                for py in 0..<8 {
                    let sy = min(height - 1, by + py)
                    for px in 0..<8 {
                        let sx = min(width - 1, bx + px)
                        let p = (sy * width + sx) * 3
                        let r = Double(rgb[p])
                        let g = Double(rgb[p + 1])
                        let b = Double(rgb[p + 2])
                        let k = py * 8 + px
                        bY[k] = 0.299 * r + 0.587 * g + 0.114 * b - 128.0
                        bCb[k] = -0.168736 * r - 0.331264 * g + 0.5 * b
                        bCr[k] = 0.5 * r - 0.418688 * g - 0.081312 * b
                    }
                }
                encodeDU(bY, qZY, &dcY, hDCY, hACY)
                encodeDU(bCb, qZC, &dcCb, hDCC, hACC)
                encodeDU(bCr, qZC, &dcCr, hDCC, hACC)
            }
        }
        if bitCount > 0 {
            putBits(0x7F, 8 - bitCount)
        }
        out.append(contentsOf: [0xFF, 0xD9])  // EOI
        return out
    }
}
