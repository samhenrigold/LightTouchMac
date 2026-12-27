// Siri's server for one device, in its helper (qemu-ios's contrib/it-siri/ace_server.py, here in the app: its README
// has what each iOS sends). Preparation points the guest's Siri at 10.0.2.102:80 (FirmwareKit's siriPreferences), and
// slirp hands each connection there to this process (BootRecipe.addingSiri), so nothing listens on the Mac. Apple's
// servers have no part in it: the guest's own preference turns its authentication off, and nothing here asks for,
// reads or keeps what it would authenticate with.
//
// A session is ACE: an HTTP-like head each way, then one zlib stream each way whose packets are a property list (type
// 2), a ping (3, answered by 4) or, from iOS 8, speech (7). It goes by what the client sends, not by a version: iOS 5
// and 6 write objects as class, group and properties and speech as Speex in property lists; from 7 on $class and
// $group with the properties beside them; from 8 on Opus in packets of its own.
//
// The guest is not trusted: what it sends is bounded (a packet, a question's length, the connections served at once)
// before it is kept, and anything malformed ends its session.

import Compression
import DeviceRuntime
import Foundation
import HostRuntime

/// One question's sound: the guest's packets as they came.
struct SiriSpeech: Sendable {
    /// A minute of 16 kHz sound: what comes after is not kept, and a question that long is answered.
    static let maxSamples = 60 * 16000
    static let maxBytes = 1 << 20
    let id: String
    var codec = ""
    /// The keyboard's microphone key: its words are all it wants.
    var dictation = false
    private(set) var packets: [Data] = []
    private var bytes = 0

    init(id: String) { self.id = id }

    var isOpus: Bool { codec.contains("OPUS") }
    var rate: Int { codec.contains("_NB_") ? 8000 : 16000 }
    /// A 20 ms frame in an Opus packet, ten of them in a Speex one.
    var seconds: Double { Double(packets.count) * (isOpus ? 0.02 : 0.2) }
    var isFull: Bool { bytes >= Self.maxBytes || seconds * 16000 >= Double(Self.maxSamples) }

    mutating func add(_ packet: Data) {
        guard !isFull, !packet.isEmpty, packet.count <= Int(UInt16.max) else { return }
        packets.append(packet)
        bytes += packet.count
    }
}

final class SiriServer: Sendable {
    /// What was said, in the session's language ("en-US"); it throws what Siri says when the Mac can't tell.
    typealias Recognizer = @Sendable (SiriSpeech, String) throws -> String
    private let recognize: Recognizer

    init(recognize: @escaping Recognizer) { self.recognize = recognize }

    /// Serves each connection QEMU passes over `fd` (guestfwd fdpass:). assistantd keeps one, two while it reconnects.
    func serve(passedOver fd: Int32) {
        ConnectionLimit(capacity: 8).serve(passedOver: fd, name: "siri") { self.serve($0) }
    }

    func serve(_ fd: Int32) {
        // assistantd closes an idle session itself; one a restarted guest left behind ends here
        var timeout = timeval(tv_sec: 600, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        timeout.tv_sec = 30
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let guest = Guest(fd: fd)
        defer { guest.finish() }
        guard let (method, _, _) = try? WebProxy.readHead(guest) else { return }
        guard method == "ACE" else {  // assistantd's plain GET, which it makes after a connection was lost
            _ = guest.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        SiriSession(guest: guest, recognize: recognize).run()
    }

    /// shortcut: a few canned answers in English, by the Mac's clock; add a source of answers when one is wanted.
    static func answer(_ text: String, zone: TimeZone, now: Date = Date()) -> String {
        let said = text.lowercased()
        let words = Set(said.split { !$0.isLetter }.map(String.init))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        if words.contains("time") {
            formatter.dateFormat = "h:mm a"
            return "It’s \(formatter.string(from: now))."
        }
        if !words.isDisjoint(with: ["date", "day", "today"]) {
            formatter.dateFormat = "EEEE, MMMM d, yyyy"
            return "It’s \(formatter.string(from: now))."
        }
        if said.contains("your name") || said.contains("who are you") {
            return "I’m Siri, running right here on your Mac."
        }
        if !words.isDisjoint(with: ["hello", "hi", "hey"]) { return "Hello!" }
        // without the period the recognizer ends a sentence with: Siri would read it out
        return "You said “\(text.trimmingCharacters(in: ["."]))”. I don’t know how to help with that yet."
    }
}

/// One session, on its connection's thread.
private final class SiriSession {
    private static let magic = Data([0xaa, 0xcc, 0xee, 0x02])
    private static let maxPacket = 8 << 20
    private static let system = "com.apple.ace.system", speechGroup = "com.apple.ace.speech"
    private static let assistant = "com.apple.ace.assistant"

    private let guest: Guest
    private let recognize: SiriServer.Recognizer
    /// Bytes inflated and not yet taken as packets.
    private var buffer = Data()
    /// Whether this client writes objects as iOS 7 and later do; it is answered in its own shape.
    private var flat = false
    private var language = "en-US"
    private var zone = TimeZone.current
    /// The question being asked, how far it was recognized and what that said (`endsHere`).
    private var speech: SiriSpeech?
    private var serverEnds = false, checked = 0.0, said = ""

    init(guest: Guest, recognize: @escaping SiriServer.Recognizer) {
        self.guest = guest
        self.recognize = recognize
    }

    func run() {
        // Our zlib stream's header follows the magic at once; its packets go out in stored blocks (send).
        let head = "HTTP/1.1 200 OK\r\nServer: Light Touch\r\nConnection: close\r\n\r\n"
        guard guest.write(Data(head.utf8) + Self.magic + [0x78, 0x01]), read(4) == Self.magic,
            read(2)?.first.map({ $0 & 0x0f }) == 8, let inflater = Inflater()
        else { return }
        while true {
            let data = guest.read(max: 65536)
            guard !data.isEmpty, inflater.inflate(data, { self.take($0) }) else { return }
        }
    }

    private func read(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            let part = guest.read(max: count - data.count)
            guard !part.isEmpty else { return nil }
            data += part
        }
        return data
    }

    // MARK: - Packets

    /// Every whole packet in what has come; false ends the session.
    private func take(_ inflated: Data) -> Bool {
        buffer += inflated
        while buffer.count >= 5 {
            let kind = buffer[buffer.startIndex]
            let value = Data(buffer.dropFirst().prefix(4))
            guard kind == 2 || kind == 7 else {
                // a ping's number comes back in the pong; other kinds carry nothing past theirs
                if kind == 3, !send(4, value) { return false }
                buffer = Data(buffer.dropFirst(5))
                continue
            }
            let size = value.reduce(0) { $0 << 8 | Int($1) }
            guard size <= Self.maxPacket else { return false }
            guard buffer.count >= 5 + size else { return true }
            let body = Data(buffer.dropFirst(5).prefix(size))
            buffer = Data(buffer.dropFirst(5 + size))
            guard kind == 7 ? listen(toBinary: body) : object(body) else { return false }
        }
        return true
    }

    private func object(_ body: Data) -> Bool {
        guard let object = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any]
        else { return false }
        flat = object["$class"] != nil
        guard let name = object[flat ? "$class" : "class"] as? String else { return false }
        return command(
            name,
            id: object["aceId"] as? String ?? "",
            to: object["refId"] as? String,
            flat ? object : object["properties"] as? [String: Any] ?? [:]
        )
    }

    /// iOS 8's speech packet: the question's id, a sequence number, a count and the frames, each with its length.
    private func listen(toBinary body: Data) -> Bool {
        var rest = body
        func take(_ count: Int) -> Data? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }
        func number() -> Int? { take(2).map { Int($0[0]) << 8 | Int($0[1]) } }
        guard let length = take(1)?.first, let id = take(Int(length)), number() != nil, let count = number() else {
            return false
        }
        var frames: [Data] = []
        for _ in 0..<count {
            guard let size = number(), let frame = take(size) else { return false }
            frames.append(frame)
        }
        return listen(to: String(decoding: id, as: UTF8.self), frames)
    }

    private func send(_ kind: UInt8, _ rest: Data) -> Bool {
        // deflate's stored blocks: at most 65535 bytes, each with its length and the length's complement
        var rest = Data([kind]) + rest
        var out = Data()
        while !rest.isEmpty {
            let block = rest.prefix(65535)
            let size = UInt16(block.count)
            out += [0, UInt8(size & 0xff), UInt8(size >> 8), UInt8(~size & 0xff), UInt8(~size >> 8)]
            out += block
            rest = rest.dropFirst(block.count)
        }
        return guest.write(out)
    }

    // MARK: - Objects

    /// An object in the client's own shape.
    private func ace(_ group: String, _ name: String, _ properties: [String: Any] = [:]) -> [String: Any] {
        flat
            ? properties.merging(["$class": name, "$group": group]) { $1 }
            : ["class": name, "group": group, "properties": properties]
    }

    private func reply(_ to: String, _ object: [String: Any]) -> Bool {
        let object = object.merging(["aceId": UUID().uuidString, "refId": to]) { $1 }
        guard let body = try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        else { return false }
        return send(2, withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body)
    }

    private func command(_ name: String, id: String, to: String?, _ properties: [String: Any]) -> Bool {
        switch name {
        case "CreateAssistant", "LoadAssistant":
            if let asked = properties["language"] as? String { language = asked }
            if name == "CreateAssistant" {
                let ids = ["assistantId": UUID().uuidString, "speechId": UUID().uuidString]
                guard reply(id, ace(Self.system, "AssistantCreated", ids)) else { return false }
            }
            let loaded: [String: Any] = ["version": "light-touch", "requestSync": false, "dataAnchor": "removed"]
            return reply(id, ace(Self.system, "AssistantLoaded", loaded))
        case "SetAssistantData":
            zone = (properties["timeZoneId"] as? String).flatMap(TimeZone.init(identifier:)) ?? zone
        case "StartSpeechRequest", "StartSpeechDictation":
            var next = SiriSpeech(id: id)
            next.codec = properties["codec"] as? String ?? ""
            next.dictation = name == "StartSpeechDictation"
            (speech, serverEnds, checked, said) = (next, false, 0, "")
        case "SpeechPacket":
            return listen(to: to, properties["packets"] as? [Data] ?? [])
        case "EnableServerEndpointer" where to == speech?.id:
            serverEnds = true
        case "FinishSpeech" where to == speech?.id:
            return answerSpeech()
        case "StartRequest":
            return say(SiriServer.answer(properties["utterance"] as? String ?? "", zone: zone), id)
        case "CancelRequest", "CancelSpeech":
            if to == speech?.id { speech = nil }
            return reply(id, ace(Self.system, "CancelSucceeded"))
        case "GetSessionCertificate", "CreateSessionInfoRequest":
            // Apple's own authentication: nothing here can or should answer it, and the guest goes on without.
            let refusal: [String: Any] = ["reason": "not supported", "errorCode": 0, "callbacks": [String]()]
            return reply(id, ace(Self.system, "CommandFailed", refusal))
        default: break
        }
        return true
    }

    // MARK: - Speech

    private func listen(to id: String?, _ packets: [Data]) -> Bool {
        guard let id, id == speech?.id else { return true }
        for packet in packets { speech?.add(packet) }
        return endsHere() ? answerSpeech() : true
    }

    /// Whether the question has ended, where the guest leaves that to its server: a second of it brought no new words.
    private func endsHere() -> Bool {
        guard let speech else { return false }
        if speech.isFull { return true }
        guard serverEnds, speech.seconds - checked >= 1 else { return false }
        guard let heard = try? recognize(speech, language) else { return true }
        defer { (checked, said) = (speech.seconds, heard) }
        return !heard.isEmpty && heard == said
    }

    private func answerSpeech() -> Bool {
        guard let speech else { return true }
        self.speech = nil
        var words = ""
        var answer: String
        do {
            words = speech.packets.isEmpty ? "" : try recognize(speech, language)
            answer = words.isEmpty ? "Sorry, I didn’t catch that." : SiriServer.answer(words, zone: zone)
        } catch { answer = error.localizedDescription }
        // how much, not what: this log goes with a bug report
        let seconds = String(format: "%.1f", speech.seconds)
        helperLog("siri: \(seconds) s of \(speech.isOpus ? "Opus" : "Speex"), \(words.count) characters")
        if !words.isEmpty, !recognized(words, speech.id) { return false }
        guard speech.dictation else { return say(answer, speech.id) }
        // the keyboard waits on until it has words or is told there are none
        let failure: [String: Any] = ["reason": "Error", "reasonDescription": answer]
        return !words.isEmpty || reply(speech.id, ace(Self.speechGroup, "SpeechFailure", failure))
    }

    private func recognized(_ text: String, _ to: String) -> Bool {
        let tokens = text.split(separator: " ").enumerated().map { i, word in
            let token: [String: Any] = [
                "text": String(word), "startTime": 300 * i, "endTime": 300 * (i + 1), "confidenceScore": 1000,
                "removeSpaceBefore": false, "removeSpaceAfter": false
            ]
            return ace(Self.speechGroup, "Token", token)
        }
        let interpretation = ace(Self.speechGroup, "Interpretation", ["tokens": tokens])
        let phrase = ace(Self.speechGroup, "Phrase", ["lowConfidence": false, "interpretations": [interpretation]])
        let recognition = ace(Self.speechGroup, "Recognition", ["phrases": [phrase]])
        let properties: [String: Any] = ["sessionId": UUID().uuidString, "recognition": recognition]
        return reply(to, ace(Self.speechGroup, "SpeechRecognized", properties))
    }

    private func say(_ text: String, _ to: String) -> Bool {
        let utterance = ["dialogIdentifier": "Misc#ident", "text": text, "speakableText": text]
        let views: [String: Any] = [
            "dialogPhase": "Completion", "scrollToTop": false, "temporary": false,
            "views": [ace(Self.assistant, "AssistantUtteranceView", utterance)]
        ]
        return reply(to, ace(Self.assistant, "AddViews", views))
            && reply(to, ace(Self.system, "RequestCompleted", ["callbacks": [String]()]))
    }
}

/// The guest's deflate stream, given on as it inflates, at most 64 KiB at a time.
private final class Inflater {
    private var stream: compression_stream
    private let output = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)

    init?() {
        stream = compression_stream(
            dst_ptr: output, dst_size: 0, src_ptr: UnsafePointer(output), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else {
            output.deallocate()
            return nil
        }
    }
    deinit {
        compression_stream_destroy(&stream)
        output.deallocate()
    }

    /// False when `data` isn't deflate, ends the stream, or `take` refused some of what it inflates to.
    func inflate(_ data: Data, _ take: (Data) -> Bool) -> Bool {
        data.withUnsafeBytes { input in
            guard let base = input.bindMemory(to: UInt8.self).baseAddress else { return true }
            stream.src_ptr = base
            stream.src_size = input.count
            repeat {
                stream.dst_ptr = output
                stream.dst_size = 65536
                let status = compression_stream_process(&stream, 0)
                guard take(Data(bytes: output, count: 65536 - stream.dst_size)), status == COMPRESSION_STATUS_OK else {
                    return false
                }
            } while stream.src_size > 0 || stream.dst_size == 0
            return true
        }
    }
}
