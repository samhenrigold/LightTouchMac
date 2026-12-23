// Cross-platform BGRA screen recorder for Linux (and fallback).
// Uses `ffmpeg` (H.264 MP4) when available on PATH, with a zero-dependency pure-Swift
// uncompressed BGRA AVI fallback so recording works on every Linux machine out-of-the-box.

import Foundation

public nonisolated final class CrossPlatformScreenRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recording = false
    private var outputURL: URL?
    private var width = 0
    private var height = 0
    private var fps = 30
    private var startTime = Date()
    private var ffmpegProc: Process?
    private var ffmpegStdin: FileHandle?
    private var aviFile: FileHandle?
    private var aviFrameCount: UInt32 = 0

    public init() {}

    deinit {
        _ = stop()
    }

    public var isRecording: Bool { lock.withLock { recording } }

    public var elapsedSeconds: Double {
        lock.withLock { recording ? Date().timeIntervalSince(startTime) : 0 }
    }

    @discardableResult
    public func start(to destination: URL, width: Int, height: Int, fps: Int = 30) -> URL? {
        _ = stop()
        let evenW = (width + 1) & ~1
        let evenH = (height + 1) & ~1
        guard evenW >= 16, evenH >= 16 else { return nil }

        // Prefer ffmpeg -> H.264 MP4 if available
        if let ffmpeg = Self.findExecutable("ffmpeg") {
            let mp4URL =
                destination.pathExtension.lowercased() == "mp4"
                ? destination
                : destination.deletingPathExtension().appendingPathExtension("mp4")
            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = [
                "-y", "-f", "rawvideo", "-pix_fmt", "bgra",
                "-s", "\(evenW)x\(evenH)", "-r", "\(fps)",
                "-i", "pipe:0",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "ultrafast",
                mp4URL.path
            ]
            let inPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                lock.withLock {
                    self.ffmpegProc = proc
                    self.ffmpegStdin = inPipe.fileHandleForWriting
                    self.outputURL = mp4URL
                    self.width = evenW
                    self.height = evenH
                    self.fps = fps
                    self.startTime = Date()
                    self.recording = true
                }
                return mp4URL
            }
        }

        // Pure-Swift zero-dependency AVI (BI_RGB 32-bit BGRA) fallback
        let aviURL = destination.deletingPathExtension().appendingPathExtension("avi")
        _ = FileManager.default.createFile(atPath: aviURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: aviURL) else { return nil }
        // Reserve 224-byte header (filled on stop())
        try? fh.write(contentsOf: Data(repeating: 0, count: 224))
        lock.withLock {
            self.aviFile = fh
            self.aviFrameCount = 0
            self.outputURL = aviURL
            self.width = evenW
            self.height = evenH
            self.fps = fps
            self.startTime = Date()
            self.recording = true
        }
        return aviURL
    }

    public func writeFrameBGRA(_ bgra: Data, srcWidth: Int, srcHeight: Int) {
        lock.withLock {
            guard recording, srcWidth > 0, srcHeight > 0 else { return }
            let frameBytes = width * height * 4
            var padded: Data
            if srcWidth == width && srcHeight == height && bgra.count >= frameBytes {
                padded = bgra.prefix(frameBytes)
            } else {
                padded = Data(repeating: 0, count: frameBytes)
                let copyW = min(srcWidth, width) * 4
                let copyH = min(srcHeight, height)
                padded.withUnsafeMutableBytes { dst in
                    bgra.withUnsafeBytes { src in
                        guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                        for y in 0..<copyH {
                            memcpy(d.advanced(by: y * width * 4), s.advanced(by: y * srcWidth * 4), copyW)
                        }
                    }
                }
            }
            if let fh = ffmpegStdin {
                try? fh.write(contentsOf: padded)
            } else if let fh = aviFile {
                // Flip vertically for AVI BI_RGB bottom-up
                var flipped = Data(count: frameBytes)
                let rowBytes = width * 4
                flipped.withUnsafeMutableBytes { dst in
                    padded.withUnsafeBytes { src in
                        guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                        for y in 0..<height {
                            memcpy(d.advanced(by: (height - 1 - y) * rowBytes), s.advanced(by: y * rowBytes), rowBytes)
                        }
                    }
                }
                var chunkHdr = Data("00db".utf8)
                var sz = UInt32(frameBytes).littleEndian
                withUnsafeBytes(of: &sz) { chunkHdr.append(contentsOf: $0) }
                try? fh.write(contentsOf: chunkHdr)
                try? fh.write(contentsOf: flipped)
                aviFrameCount &+= 1
            }
        }
    }

    public func stop() -> URL? {
        let (url, proc, stdin, avi, frames, w, h, fps) = lock.withLock {
            () -> (URL?, Process?, FileHandle?, FileHandle?, UInt32, Int, Int, Int) in
            let was = recording
            recording = false
            let r = (
                was ? outputURL : nil, ffmpegProc, ffmpegStdin, aviFile, aviFrameCount, width, height, self.fps
            )
            ffmpegProc = nil
            ffmpegStdin = nil
            aviFile = nil
            outputURL = nil
            return r
        }
        if let stdin { try? stdin.close() }
        if let proc { proc.waitUntilExit() }
        if let avi {
            let moviDataSize = UInt32(frames) * UInt32(8 + w * h * 4)
            let hdr = Self.makeAVIHeader(width: w, height: h, fps: fps, frames: frames, moviDataSize: moviDataSize)
            try? avi.seek(toOffset: 0)
            try? avi.write(contentsOf: hdr)
            try? avi.close()
        }
        return url
    }

    /// Cancels an active recording and deletes its partial output file (`Escape` / `Discard Recording`).
    public func discard() {
        if let url = stop() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func findExecutable(_ name: String) -> URL? {
        #if os(Windows)
            return nil
        #else
            let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/usr/local/bin").split(separator: ":")
            for dir in paths {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
            return nil
        #endif
    }

    private static func makeAVIHeader(width: Int, height: Int, fps: Int, frames: UInt32, moviDataSize: UInt32) -> Data {
        var d = Data()
        func u32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func cc(_ s: String) { d.append(contentsOf: s.utf8.prefix(4)) }

        let frameSize = UInt32(width * height * 4)
        let totalFileSize = UInt32(224 - 8) + moviDataSize
        cc("RIFF")
        u32(totalFileSize)
        cc("AVI ")
        cc("LIST")
        u32(192)
        cc("hdrl")
        cc("avih")
        u32(56)
        u32(UInt32(1_000_000 / max(1, fps)))  // dwMicroSecPerFrame
        u32(frameSize * UInt32(fps))  // dwMaxBytesPerSec
        u32(0)
        u32(0)
        u32(frames)
        u32(0)
        u32(1)
        u32(frameSize)
        u32(UInt32(width))
        u32(UInt32(height))
        u32(0)
        u32(0)
        u32(0)
        u32(0)

        cc("LIST")
        u32(116)
        cc("strl")
        cc("strh")
        u32(56)
        cc("vids")
        cc("DIB ")
        u32(0)
        u16(0)
        u16(0)
        u32(0)
        u32(1)
        u32(UInt32(fps))
        u32(0)
        u32(frames)
        u32(frameSize)
        u32(0)
        u32(0)
        u16(0)
        u16(0)
        u16(UInt16(width))
        u16(UInt16(height))

        cc("strf")
        u32(40)
        u32(40)
        u32(UInt32(width))
        u32(UInt32(height))
        u16(1)
        u16(32)
        u32(0)
        u32(frameSize)
        u32(0)
        u32(0)
        u32(0)
        u32(0)

        cc("LIST")
        u32(moviDataSize + 4)
        cc("movi")
        return d
    }
}
