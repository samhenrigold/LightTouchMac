// What a guest's Siri heard, as text, by macOS's own recognizer (SpeechTranscriber, macOS 26), which runs on this Mac:
// the sound never leaves it, and macOS asks for no permission. A language macOS has no model for yet is downloaded
// the first time someone speaks it.

import AVFAudio
import Foundation
import Speech
import os

struct SpeechRecognizer: Sendable {
    /// libqemu-arm's qemu_ios_speex_decode: rate, packets each after its size, their length, samples, their capacity.
    typealias SpeexDecode =
        @convention(c) (Int32, UnsafePointer<UInt8>?, Int32, UnsafeMutablePointer<Int16>, Int32) -> Int32
    /// Speex (iOS 5 to 7) is the emulator library's to decode; macOS decodes Opus.
    var speexDecode: SpeexDecode?

    /// Siri says these to whoever asked.
    enum Failure: LocalizedError {
        case system, mac, language, downloading
        var errorDescription: String? {
            switch self {
            case .system: "This Mac can’t recognize speech. It needs macOS 26 or later."
            case .mac: "This Mac can’t recognize speech."
            case .language: "This Mac can’t recognize speech in this language."
            case .downloading:
                "Your Mac is downloading what it needs to recognize speech. Try again in a few minutes."
            }
        }
    }

    /// Blocks: for a session's own thread.
    func text(_ speech: SiriSpeech, language: String) throws -> String {
        guard #available(macOS 26, *) else { throw Failure.system }
        guard let sound = speech.isOpus ? Self.opus(speech.packets) : speex(speech) else { return "" }
        let result = OSAllocatedUnfairLock<Result<String, any Error>>(initialState: .failure(Failure.mac))
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let input = sound  // the task's alone from here
        let task = Task.detached {
            do {
                let text = try await Self.transcribe(input, language: language)
                result.withLock { $0 = .success(text) }
            } catch { result.withLock { $0 = .failure(error) } }
            done.signal()
        }
        if done.wait(timeout: .now() + 30) == .timedOut { task.cancel() }
        return try result.withLock { $0 }.get()
    }

    private static let downloads = OSAllocatedUnfairLock(initialState: Set<String>())

    @available(macOS 26, *)
    private static func transcribe(_ sound: AVAudioPCMBuffer, language: String) async throws -> String {
        guard SpeechTranscriber.isAvailable else { throw Failure.mac }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            throw Failure.language
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        guard await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }) else {
            if downloads.withLock({ $0.insert(locale.identifier).inserted }) {
                Task.detached {
                    do {
                        try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?
                            .downloadAndInstall()
                    } catch { helperLog("siri: the speech model for \(locale.identifier): \(error)") }
                    _ = downloads.withLock { $0.remove(locale.identifier) }
                }
            }
            throw Failure.downloading
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        async let text = transcriber.results.reduce(into: "") { $0 += String($1.text.characters) }
        let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        feed.yield(AnalyzerInput(buffer: sound))
        feed.finish()
        if let end = try await analyzer.analyzeSequence(input) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Sound (16 kHz, 16-bit, one channel: what the recognizer takes)

    private static func buffer(_ capacity: Int) -> AVAudioPCMBuffer? {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)
            .flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: AVAudioFrameCount(capacity)) }
    }

    /// Bare 20 ms Opus packets; nil when they are something else.
    static func opus(_ packets: [Data]) -> AVAudioPCMBuffer? {
        var description = AudioStreamBasicDescription(
            mSampleRate: 16000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 320,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let sound = buffer(max(1, packets.count) * 320),
            let format = AVAudioFormat(streamDescription: &description),
            let converter = AVAudioConverter(from: format, to: sound.format)
        else { return nil }
        nonisolated(unsafe) var rest = packets[...]  // the converter calls back before convert returns
        converter.convert(to: sound, error: nil) { _, status in
            guard let packet = rest.popFirst() else {
                status.pointee = .endOfStream
                return nil
            }
            let input = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: packet.count)
            packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
            input.byteLength = UInt32(packet.count)
            input.packetCount = 1
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(packet.count)
            )
            status.pointee = .haveData
            return input
        }
        return sound.frameLength > 0 ? sound : nil
    }

    func speex(_ speech: SiriSpeech) -> AVAudioPCMBuffer? {
        var packets = Data()
        for packet in speech.packets {
            packets += [UInt8(packet.count >> 8), UInt8(packet.count & 0xff)]
            packets += packet
        }
        guard let speexDecode, let sound = Self.buffer(SiriSpeech.maxSamples), let samples = sound.int16ChannelData?[0]
        else { return nil }
        let copies = 16000 / speech.rate
        let room = Int32(SiriSpeech.maxSamples / copies)
        let count = packets.withUnsafeBytes {
            speexDecode(
                Int32(speech.rate),
                $0.bindMemory(to: UInt8.self).baseAddress,
                Int32($0.count),
                samples,
                room
            )
        }
        guard count > 0 else { return nil }
        if copies == 2 {  // 8 kHz, over a slow network: each sample twice, as 16 kHz is all the recognizer takes
            for i in stride(from: Int(count) - 1, through: 0, by: -1) {
                (samples[2 * i], samples[2 * i + 1]) = (samples[i], samples[i])
            }
        }
        sound.frameLength = AVAudioFrameCount(Int(count) * copies)
        return sound
    }
}
