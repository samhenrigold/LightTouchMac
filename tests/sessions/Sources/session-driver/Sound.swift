// The lock sound as the guest's WAV recorded it, against the guest's own file (`single` and `features`).
import AVFoundation
import Foundation
import SessionKit

@testable import LightTouchCore

@MainActor extension Device {
    /// The first of `paths` (volume-relative) the guest has, copied into `dir`: through the agent, or read from the
    /// base's system volume, rebuilt from its NAND store (VolumeRebuild), where there is no agent.
    func systemFile(_ paths: [String], agent: GuestAgent?) async -> URL? {
        var found: (path: String, data: Data)?
        if let agent {
            for path in paths where found == nil {
                if let data = try? await agent.get("/" + path, limit: 64 << 20) { found = (path, data) }
            }
        } else {
            found = baseSystemFile(base: base, paths: paths, work: dir.appendingPathComponent("system-volume"))
        }
        guard let found else { return nil }
        let url = dir.appendingPathComponent((found.path as NSString).lastPathComponent)
        try? found.data.write(to: url)
        return url
    }

    /// Hold pressed and the WAV's next 3 s against each of `references` in turn: the scale, match and support
    /// (SoundScale) and which file (-1 and "" without a sound or a file), and the loud samples. The device is left
    /// locked.
    func lockSound(references: [URL], wav: String, label: String) async -> (
        scale: Double, match: Double, reference: String, support: Int, loud: Int
    ) {
        // The WAV's samples are stereo S16 after its 44-byte header (unwritten until QEMU closes it).
        let size = max(44, FileManager.default.contents(atPath: wav)?.count ?? 0)
        let start = size - (size - 44) % 4
        process.link.send(.button(1, down: true))
        try? await Task.sleep(for: .milliseconds(150))
        process.link.send(.button(1, down: false))
        try? await Task.sleep(for: .seconds(3))
        let tail = FileManager.default.contents(atPath: wav)?.dropFirst(start) ?? Data()
        try? tail.write(to: dir.appendingPathComponent("\(label).raw"))
        let recording = tail.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count / 4 * 2, by: 2).map {
                Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32768
            }
        }
        // The first file at least two stretches of the recording agree on (SoundScale), else the best match.
        var best: (scale: Double, match: Double, reference: String, support: Int) = (-1, -1, "", 0)
        for reference in references where best.support < 2 {
            guard let file = try? AVAudioFile(forReading: reference),
                let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(file.length)
                ),
                (try? file.read(into: buffer)) != nil, let channel = buffer.floatChannelData?[0],
                let found = SoundScale.scale(
                    reference: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))),
                    referenceRate: file.processingFormat.sampleRate,
                    recording: recording,
                    recordingRate: 44100
                ), found.support >= 2 || found.match > best.match
            else { continue }
            best = (found.factor, found.match, reference.lastPathComponent, found.support)
        }
        let loud = recording.reduce(0) { $0 + (abs($1) > 1000.0 / 32768 ? 1 : 0) }
        return (best.scale, best.match, best.reference, best.support, loud)
    }
}
