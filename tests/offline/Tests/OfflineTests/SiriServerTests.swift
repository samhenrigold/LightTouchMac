import CZlib
import Foundation
import Speech
import Testing

@testable import HelperProxy

extension SharedState {
    /// The helper's Siri server by a client of its own, as iOS 5 and 6 write their objects and speech and as 7 on do
    /// (qemu-ios tests/it-siri/ace-server-test.sh's cases), and what a hostile guest might send.
    @Suite struct SiriServerTests {
        /// A session is made; a spoken question gets its words, an answer and an end, in the client's own shape; a
        /// ping gets its pong; the keyboard's dictation gets its words alone.
        @Test(arguments: [false, true]) func aQuestionIsAnsweredInTheClientsOwnShape(flat: Bool) throws {
            let client = try Client(flat: flat) { speech, language in
                #expect(speech.packets == Self.frames && language == "en-GB" && speech.isOpus == flat)
                return "Who are you"
            }
            try client.command("CreateAssistant", "A", ["language": "en-GB"])
            let created = try client.object()
            let loaded = try client.object()
            #expect(created.name == "AssistantCreated" && created.properties["assistantId"] is String)
            #expect(loaded.name == "AssistantLoaded" && loaded.to == "A")
            try client.ping(7)

            try client.command("StartSpeechRequest", "B", ["codec": flat ? "OPUS_Mono_16000Hz" : "Speex_WB_Quality8"])
            if flat {  // as iOS 8 sends it: two packets, of one frame and of two
                try client.speech("B", Array(Self.frames[..<1]))
                try client.speech("B", Array(Self.frames[1...]))
            } else {
                try client.command("SpeechPacket", "C", to: "B", ["packets": Self.frames])
            }
            try client.command("FinishSpeech", "D", to: "B")
            let (heard, view, done) = (try client.object(), try client.object(), try client.object())
            #expect([heard.to, view.to, done.to] == ["B", "B", "B"])
            #expect(heard.name == "SpeechRecognized" && words(heard) == ["Who", "are", "you"])
            let utterance = try #require((view.properties["views"] as? [[String: Any]])?.first)
            #expect((client.properties(utterance)["speakableText"] as? String)?.contains("Siri") == true)
            #expect(done.name == "RequestCompleted")

            try client.command("StartSpeechDictation", "H", ["codec": flat ? "OPUS_Mono_16000Hz" : "Speex_WB_Quality8"])
            try client.command("SpeechPacket", "I", to: "H", ["packets": Self.frames])
            try client.command("FinishSpeech", "J", to: "H")
            #expect(try client.object().name == "SpeechRecognized")
            try client.ping(8)
            #expect(client.shapes == [flat ? "$class" : "class"])
        }

        /// iOS 9 leaves the end of a question to its server: it comes with the second that brings no new words, and
        /// the client's own, late, is nothing.
        @Test func aQuestionEndsWhenASecondBringsNoNewWords() throws {
            let client = try Client(flat: true) { _, _ in "What day is it" }
            try client.command("StartSpeechRequest", "E", ["codec": "OPUS_Mono_16000Hz"])
            try client.command("EnableServerEndpointer", "F", to: "E")
            for n: UInt8 in 0..<2 {
                try client.ping(n)  // not yet
                try client.speech("E", Array(repeating: Self.frames[0], count: 50))
            }
            let names = try (0..<3).map { _ in try client.object().name }
            #expect(names == ["SpeechRecognized", "AddViews", "RequestCompleted"])
            try client.command("FinishSpeech", "G", to: "E")
            try client.ping(9)
        }

        /// What the recognizer can't do is what Siri says; nothing is made up for what was asked.
        @Test func siriSaysWhyTheMacCannotTell() throws {
            let client = try Client(flat: true) { _, _ in throw SpeechRecognizer.Failure.downloading }
            try client.command("StartSpeechRequest", "B", ["codec": "OPUS_Mono_16000Hz"])
            try client.speech("B", Self.frames)
            try client.command("FinishSpeech", "D", to: "B")
            let view = try client.object()
            let utterance = try #require((view.properties["views"] as? [[String: Any]])?.first)
            #expect((client.properties(utterance)["text"] as? String)?.contains("downloading") == true)
            #expect(try client.object().name == "RequestCompleted")
            // and the keyboard is told, rather than left waiting
            try client.command("StartSpeechDictation", "H", ["codec": "OPUS_Mono_16000Hz"])
            try client.speech("H", Self.frames)
            try client.command("FinishSpeech", "I", to: "H")
            let failure = try client.object()
            #expect(failure.name == "SpeechFailure" && failure.to == "H")
            try client.ping(1)
        }

        @Test func aPlainGetGetsAnAnswerThatIsNotACE() throws {
            let guest = try Client.connection { _, _ in "" }
            defer { close(guest) }
            #expect(Guest.writeAll(guest, Data("GET /ace HTTP/1.1\r\n\r\n".utf8)))
            #expect(
                String(decoding: try FileHandle(fileDescriptor: guest).readToEnd() ?? Data(), as: UTF8.self)
                    .contains("Content-Length: 0"))
        }

        @Test func answers() throws {
            let zone = try #require(TimeZone(identifier: "America/New_York"))
            let now = Date(timeIntervalSince1970: 1_350_000_000)  // Thursday, October 11, 2012, 20:00 there
            func answer(_ text: String) -> String { SiriServer.answer(text, zone: zone, now: now) }
            #expect(answer("What time is it?") == "It’s 8:00 PM.")
            #expect(answer("What’s today’s date?") == "It’s Thursday, October 11, 2012.")
            #expect(answer("Hello") == "Hello!")
            #expect(answer("Who are you?").contains("Siri"))
            #expect(
                answer("This is sometimes.") == "You said “This is sometimes”. I don’t know how to help with that yet.")
        }

        // MARK: - A hostile guest

        /// Each ends its own session, and only it.
        @Test func whatIsMalformedEndsTheSession() throws {
            let big = UInt32(8 << 20) + 1
            for (what, raw) in [
                ("not a property list", [2, 0, 0, 0, 3, 1, 2, 3]),
                ("a property list of another kind", [2, 0, 0, 0, 42] + Self.plist(["a"]).prefix(42)),
                ("an object with no class", Self.packet(2, Self.plist(["aceId": "A"]))),
                ("a packet past the limit", [2] + withUnsafeBytes(of: big.bigEndian, Array.init)),
                ("no speech", [7, 0, 0, 0, 0]),
                ("an id past the end", [7, 0, 0, 0, 3, 200, 1, 2]),
                ("a frame past the end", [7, 0, 0, 0, 8, 1, 65, 0, 0, 0, 1, 255, 255]),
                ("frames that never come", [7, 0, 0, 0, 6, 1, 65, 0, 0, 255, 255])
            ] as [(String, [UInt8])] {
                let client = try Client(flat: true) { _, _ in "" }
                try client.send(Data(raw))
                #expect(client.ended, "\(what)")
            }
            let garbage = try Client(flat: true) { _, _ in "" }
            #expect(Guest.writeAll(garbage.fd, Data(repeating: 0xff, count: 4096)))
            #expect(garbage.ended, "not zlib")
        }

        /// Properties of the wrong type, speech nobody asked for and names nobody knows are passed over.
        @Test func whatIsOddIsPassedOver() throws {
            let client = try Client(flat: true) { speech, _ in speech.packets.isEmpty ? "wrong" : "right" }
            try client.command("SetAssistantData", "A", ["timeZoneId": 7])
            try client.command("StartSpeechRequest", "B", ["codec": Data([1])])
            try client.command("SpeechPacket", "C", to: "B", ["packets": ["a", 1]])
            try client.command("SpeechPacket", "D", to: "someone", ["packets": Self.frames])
            try client.command("SpeechPacket", "D", ["packets": Self.frames])
            try client.command("FinishSpeech", "E", to: "B")
            #expect(try client.object().name == "AddViews")  // "didn't catch that": nothing came
            #expect(try client.object().name == "RequestCompleted")
            try client.speech("B", Self.frames)
            try client.command("FinishSpeech", "F")
            try client.command("Whatever", "G", ["a": ["b": ["c"]]])
            try client.ping(3)
        }

        /// A question is a minute at most: what goes past it is answered as it is.
        @Test(arguments: [false, true]) func speechIsBounded(flat: Bool) throws {
            let most = flat ? 3000 : 300
            let client = try Client(flat: flat) { speech, _ in
                #expect(speech.packets.count == most)
                return "long"
            }
            try client.command("StartSpeechRequest", "B", ["codec": flat ? "OPUS_Mono_16000Hz" : "Speex_WB_Quality8"])
            for _ in 0..<2 {
                try client.command(
                    "SpeechPacket", "C", to: "B", ["packets": Array(repeating: Self.frames[0], count: most * 2 / 3)])
            }
            #expect(try client.object().name == "SpeechRecognized")

            var speech = SiriSpeech(id: "")
            for _ in 0..<100 { speech.add(Data(count: 65535)) }
            #expect(speech.packets.count == 17)  // a mebibyte, and the packet it ended in
        }

        /// 100 KB of packets that deflate to a few hundred bytes, in one write: past the 64 KiB inflated at a time.
        @Test func manyPacketsInOnePieceAreEachAnswered() throws {
            let client = try Client(flat: true) { _, _ in "" }
            try client.send(Data((0..<20000).flatMap { _ in [4, 0, 0, 0, 0] as [UInt8] }))
            try client.ping(1)
        }

        // MARK: - Sound

        /// Speech iOS 8.4.1 sent, in Opus, and iOS 7.1.2, in Speex, decoded, and with macOS's recognizer installed,
        /// recognized. Noise in place of either is no sound, or some, and nothing worse.
        @Test func whatIOSSendsIsHeard() throws {
            let dylib = Self.root.appendingPathComponent("build/vendor/Frameworks/libqemu-arm.dylib").path
            let library = try #require(dlopen(dylib, RTLD_NOW | RTLD_LOCAL), "\(String(cString: dlerror()))")
            let recognizer = SpeechRecognizer(
                speexDecode: unsafeBitCast(
                    try #require(dlsym(library, "qemu_ios_speex_decode")), to: SpeechRecognizer.SpeexDecode.self))
            for (name, codec, said) in [
                ("what-time-is-it.opus", "OPUS_Mono_16000Hz", "time"), ("who-are-you.speex", "Speex_WB_Quality8", "who")
            ] {
                var speech = SiriSpeech(id: "")
                speech.codec = codec
                var rest = try Data(contentsOf: Self.root.appendingPathComponent("tests/fixtures/siri/\(name)"))[...]
                while rest.count >= 2 {
                    let size = Int(rest.removeFirst()) << 8 | Int(rest.removeFirst())
                    speech.add(Data(rest.prefix(size)))
                    rest = rest.dropFirst(size)
                }
                let sound = try #require(
                    speech.isOpus ? SpeechRecognizer.opus(speech.packets) : recognizer.speex(speech), "\(name)")
                #expect(abs(Double(sound.frameLength) / 16000 - speech.seconds) < 0.1, "\(name)")
                let samples = try #require(sound.int16ChannelData?[0])
                #expect((0..<Int(sound.frameLength)).contains { abs(Int(samples[$0])) > 1000 }, "\(name): silence")
                if #available(macOS 26, *), Self.hasEnglish() {
                    #expect(try recognizer.text(speech, language: "en-US").lowercased().contains(said), "\(name)")
                }
                var random = SystemRandomNumberGenerator()
                for _ in 0..<50 {
                    var noise = SiriSpeech(id: "")
                    noise.codec = codec
                    for packet in speech.packets {
                        noise.add(Data((0..<packet.count).map { _ in UInt8.random(in: 0...255, using: &random) }))
                    }
                    _ = noise.isOpus ? SpeechRecognizer.opus(noise.packets) : recognizer.speex(noise)
                }
            }
        }

        @available(macOS 26, *) private static func hasEnglish() -> Bool {
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var has = false
            Task.detached {
                let locales = await SpeechTranscriber.installedLocales
                has = SpeechTranscriber.isAvailable && locales.contains { $0.identifier == "en_US" }
                done.signal()
            }
            done.wait()
            return has
        }

        // MARK: - The client

        nonisolated static let frames = ["first", "second frame", "third"].map { Data($0.utf8) }
        static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        private func words(_ heard: Client.Object) -> [String]? {
            var at = heard.properties["recognition"] as? [String: Any]
            for key in ["phrases", "interpretations"] {
                at = at.flatMap { (heard.client.properties($0)[key] as? [[String: Any]])?.first }
            }
            let tokens = at.flatMap { heard.client.properties($0)["tokens"] as? [[String: Any]] }
            return tokens?.compactMap { heard.client.properties($0)["text"] as? String }
        }

        static func plist(_ object: Any) -> Data {
            try! PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        }
        static func packet(_ kind: UInt8, _ body: Data) -> [UInt8] {
            [kind] + withUnsafeBytes(of: UInt32(body.count).bigEndian, Array.init) + body
        }

        /// assistantd's end of a session, with zlib as it has it: each packet flushed, the stream never ended.
        final class Client {
            struct Object {
                let client: Client
                let name: String
                let to: String?
                let properties: [String: Any]
            }
            let fd: Int32, flat: Bool
            private(set) var shapes: Set<String> = []
            private var deflater = z_stream(), inflater = z_stream()
            private var received = Data()

            static func connection(_ recognize: @escaping SiriServer.Recognizer) throws -> Int32 {
                var pair: [Int32] = [-1, -1]
                try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
                var timeout = timeval(tv_sec: 20, tv_usec: 0)
                setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var on: Int32 = 1
                setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let server = pair[1]
                Thread.detachNewThread { SiriServer(recognize: recognize).serve(server) }
                return pair[0]
            }

            init(flat: Bool, recognize: @escaping SiriServer.Recognizer) throws {
                self.flat = flat
                fd = try Self.connection(recognize)
                deflateInit_(&deflater, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                inflateInit_(&inflater, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                let magic = Data([0xaa, 0xcc, 0xee, 0x02])
                #expect(Guest.writeAll(fd, Data("ACE /ace HTTP/1.0\r\nHost: x\r\n\r\n".utf8) + magic))
                var head = Data()
                var byte: UInt8 = 0
                while !head.suffix(4).elementsEqual(magic), read(fd, &byte, 1) == 1 { head.append(byte) }
                #expect(String(decoding: head, as: UTF8.self).hasPrefix("HTTP/1.1 200 "))
            }
            deinit {
                deflateEnd(&deflater)
                inflateEnd(&inflater)
                close(fd)
            }

            /// Whether the server closes: what comes before is thrown away.
            var ended: Bool {
                var bytes = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(fd, &bytes, bytes.count)
                    if count <= 0 { return count == 0 }
                }
            }

            func send(_ raw: Data) throws {
                var raw = [UInt8](raw)
                var out = [UInt8](repeating: 0, count: raw.count + 4096)
                let count = raw.withUnsafeMutableBufferPointer { input in
                    out.withUnsafeMutableBufferPointer { output in
                        deflater.next_in = input.baseAddress
                        deflater.avail_in = UInt32(input.count)
                        deflater.next_out = output.baseAddress
                        deflater.avail_out = UInt32(output.count)
                        #expect(deflate(&deflater, Z_SYNC_FLUSH) == Z_OK)
                        return output.count - Int(deflater.avail_out)
                    }
                }
                #expect(Guest.writeAll(fd, Data(out[..<count])))
            }

            func command(_ name: String, _ id: String, to: String? = nil, _ properties: [String: Any] = [:]) throws {
                var object: [String: Any] =
                    flat ? properties : ["class": name, "group": "", "properties": properties]
                if flat { object.merge(["$class": name, "$group": ""]) { $1 } }
                object["aceId"] = id
                object["refId"] = to
                try send(Data(packet(2, plist(object))))
            }

            func speech(_ to: String, _ frames: [Data]) throws {
                var body = Data([UInt8(to.utf8.count)]) + Data(to.utf8) + Data([0, 0, 0, UInt8(frames.count)])
                for frame in frames { body += Data([0, UInt8(frame.count)]) + frame }
                try send(Data(packet(7, body)))
            }

            /// A ping gets its pong next: the server took all that came before, and answered none of it.
            func ping(_ number: UInt8) throws {
                try send(Data([3, 0, 0, 0, number]))
                #expect(try [UInt8](next(5)) == [4, 0, 0, 0, number])
            }

            func object() throws -> Object {
                let head = try [UInt8](next(5))
                try #require(head[0] == 2, "\(head)")
                let size = head[1...].reduce(0) { $0 << 8 | Int($1) }
                let object = try #require(
                    try PropertyListSerialization.propertyList(from: next(size), format: nil) as? [String: Any])
                shapes.formUnion(["class", "$class"].filter { object[$0] != nil })
                return Object(
                    client: self, name: (object["$class"] ?? object["class"]) as? String ?? "",
                    to: object["refId"] as? String, properties: properties(object))
            }
            func properties(_ object: [String: Any]) -> [String: Any] {
                shapes.formUnion(["class", "$class"].filter { object[$0] != nil })
                return flat ? object : object["properties"] as? [String: Any] ?? [:]
            }

            private func next(_ count: Int) throws -> Data {
                while received.count < count {
                    var bytes = [UInt8](repeating: 0, count: 65536)
                    let size = read(fd, &bytes, bytes.count)
                    try #require(size > 0, "the session ended")
                    var out = [UInt8](repeating: 0, count: 1 << 20)
                    let made = bytes.withUnsafeMutableBufferPointer { input in
                        out.withUnsafeMutableBufferPointer { output in
                            inflater.next_in = input.baseAddress
                            inflater.avail_in = UInt32(size)
                            inflater.next_out = output.baseAddress
                            inflater.avail_out = UInt32(output.count)
                            #expect(CZlib.inflate(&inflater, Z_SYNC_FLUSH) == Z_OK)
                            return output.count - Int(inflater.avail_out)
                        }
                    }
                    received += out[..<made]
                }
                defer { received = Data(received.dropFirst(count)) }
                return Data(received.prefix(count))
            }
        }
    }
}
