#if !os(macOS)
    import Dispatch
    import Foundation
    import HostRuntime
    import Testing

    @testable import DeviceRuntime

    struct CrossPlatformDeviceLinkTests {
        @Test func sharedMemoryStatusBlockAndFrameRing() throws {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("ltm-test-shm-\(UUID().uuidString).bin").path
            defer { try? FileManager.default.removeItem(atPath: path) }

            let region = try #require(SharedMemoryRegion(path: path, create: true))
            let status = StatusBlock.initialize(in: region)
            #expect(status.isValid)
            status.bumpHeartbeat()
            status[.uiReady] = 1
            let snap = status.snapshot()
            #expect(snap.heartbeat == 1)
            #expect(snap.uiReady)

            let writer = SharedFrameRingWriter(status: status)
            let reader = SharedFrameRingReader(status: status)
            #expect(reader.front() == nil)

            let pixels = [UInt32](repeating: 0x0012_3456, count: 16)
            let published = pixels.withUnsafeBytes { buf in
                writer.publish(pixels: buf.baseAddress!, width: 4, height: 4, opaque: false)
            }
            #expect(published)

            let frame1 = try #require(reader.front())
            #expect(frame1.isNew)
            #expect(frame1.width == 4)
            #expect(frame1.height == 4)
            #expect(frame1.serial == 1)
            let firstPixel = frame1.pixels.assumingMemoryBound(to: UInt32.self).pointee
            #expect(firstPixel == UInt32(0xFF12_3456).littleEndian)

            let frame2 = try #require(reader.front())
            #expect(!frame2.isNew)
            #expect(frame2.serial == 1)
            reader.release()
        }

        @Test func linkChannelRoundTripOverPipes() throws {
            let pipe = Pipe()
            let queue = DispatchQueue(label: "test.link.channel")
            let received = DispatchSemaphore(value: 0)
            let closed = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var got: HelperMessage?

            let channel = LinkChannel<HelperMessage, HelperMessage>(
                readHandle: pipe.fileHandleForReading,
                writeHandle: pipe.fileHandleForWriting,
                queue: queue,
                onMessage: { msg in
                    got = msg
                    received.signal()
                },
                onClose: { _ in
                    closed.signal()
                }
            )
            #expect(channel.send(.event(.qemuExited(42))))
            #expect(received.wait(timeout: .now() + 5) == .success)
            if case .event(.qemuExited(42)) = got {
                // ok
            } else {
                Issue.record("Unexpected message: \(String(describing: got))")
            }
            channel.close()
            #expect(closed.wait(timeout: .now() + 5) == .success)
        }

        @Test func deviceLinkSpawnsHelperBootsAndReceivesFrame() throws {
            let helperURL = findHelperExecutable()
            let helper = try #require(helperURL, "LightTouchDevice executable not found next to test bundle")

            var config = DeviceLink.Configuration(instance: UUID())
            config.helper = helper
            config.environment = ["LTM_HELPER_TEST_ECHO": "1"]
            let queue = DispatchQueue(label: "test.device.link")
            let link = DeviceLink(configuration: config, queue: queue)

            let started = DispatchSemaphore(value: 0)
            let booted = DispatchSemaphore(value: 0)
            let exitedEvent = DispatchSemaphore(value: 0)
            let terminated = DispatchSemaphore(value: 0)

            nonisolated(unsafe) var startResult: Result<HelperInfo, DeviceLinkError>?
            nonisolated(unsafe) var bootReply: Result<LinkReply, DeviceLinkError>?
            nonisolated(unsafe) var qemuExitCode: Int32?
            nonisolated(unsafe) var termStatus: DeviceTermination?

            link.onEvent = { event in
                if case .qemuExited(let code) = event {
                    qemuExitCode = code
                    exitedEvent.signal()
                }
            }
            link.onTerminated = { term in
                termStatus = term
                terminated.signal()
            }

            link.start { result in
                startResult = result
                started.signal()
            }
            #expect(started.wait(timeout: .now() + 10) == .success)
            guard case .success(let info) = startResult else {
                Issue.record("DeviceLink.start failed: \(String(describing: startResult))")
                return
            }
            #expect(info.protocolVersion == DeviceLinkWire.protocolVersion)
            #expect(info.dylibPath == "test-echo")
            #expect(link.pid > 0)

            let bootConfig = BootConfig(argv: ["qemu-arm"], environment: [:], machine: "n72ap")
            link.request(.boot(bootConfig), timeout: 10) { reply in
                bootReply = reply
                booted.signal()
            }
            #expect(booted.wait(timeout: .now() + 10) == .success)
            #expect(try bootReply?.get() == .ok(true))
            #expect(link.status?.uiReady == true)

            let frame = try #require(link.frontFrame())
            #expect(frame.isNew)
            #expect(frame.width == 4)
            #expect(frame.height == 4)
            #expect(frame.pixels.assumingMemoryBound(to: UInt32.self).pointee == UInt32(0xFF11_2233).littleEndian)
            #expect(link.frontFrame()?.isNew == false)

            link.send(.machine(.quit))
            #expect(exitedEvent.wait(timeout: .now() + 10) == .success)
            #expect(qemuExitCode == 0)
            #expect(terminated.wait(timeout: .now() + 10) == .success)
            #expect(termStatus == .exited(0))
        }

        private func findHelperExecutable() -> URL? {
            #if os(Windows)
                let names = ["LightTouchDeviceHelper.exe", "LightTouchDevice.exe"]
            #else
                let names = ["LightTouchDeviceHelper", "LightTouchDevice"]
            #endif
            let fm = FileManager.default
            var searchDirs: [URL] = []
            if let exe = Bundle.main.executableURL {
                let dir = exe.deletingLastPathComponent()
                searchDirs.append(dir)
                searchDirs.append(dir.deletingLastPathComponent())
            }
            let arg0 = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            searchDirs.append(arg0.deletingLastPathComponent())
            searchDirs.append(arg0.deletingLastPathComponent().deletingLastPathComponent())
            for dir in searchDirs {
                for name in names {
                    let candidate = dir.appendingPathComponent(name)
                    if fm.fileExists(atPath: candidate.path) {
                        return candidate
                    }
                }
            }
            return nil
        }
    }
#endif
