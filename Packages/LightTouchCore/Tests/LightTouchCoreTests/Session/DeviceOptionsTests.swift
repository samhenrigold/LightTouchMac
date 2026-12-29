import DeviceRuntime
import Foundation
import HostRuntime
import Testing

@testable import LightTouchCore

/// Attach to Local Network and the debug port: per device, off by default, saved; turning Local Network on asks
/// macOS and opens the running device in place; a debug port only for a boot that is built, and only when on.
struct DeviceOptionsTests {
    @Test func localNetworkIsPerDeviceAndOpensTheRunningDevice() throws {
        try withTemporaryDirectory { directory in
            let link = RecordingLink()
            var asked = 0
            let options = DeviceOptions(
                settings: DeviceSettingsFile(directory: directory),
                board: "n72",
                link: { link },
                requestLocalNetworkAccess: { asked += 1 }
            )
            #expect(!options.localNetworkEnabled)
            #expect(observes({ _ = options.localNetworkEnabled }) { options.toggleLocalNetwork() })
            #expect(options.localNetworkEnabled && asked == 1 && link.commands == [.netLocalNetwork(true)])
            #expect(DeviceSettings.load(directory).localNetwork == true)
            options.toggleLocalNetwork()
            #expect(!options.localNetworkEnabled && asked == 1, "turning it off asks nothing")
            #expect(link.commands == [.netLocalNetwork(true), .netLocalNetwork(false)])
        }
    }

    /// The microphone: the guest's own is on until turned off; the headset an iPod records through takes the sound from
    /// its speaker, so it is out until asked for; the first iPod touch has neither. A boot starts with it off.
    @Test(arguments: [("n94ap", true), ("n72ap", false), ("n45ap", false)])
    func theMicrophoneIsPerDeviceAndSentToEachBoot(board: String, enabled: Bool) throws {
        try withTemporaryDirectory { directory in
            let link = RecordingLink()
            let options = DeviceOptions(
                settings: DeviceSettingsFile(directory: directory),
                board: board,
                link: { link }
            )
            #expect(options.microphoneEnabled == enabled)
            options.applyMicrophone()
            #expect(link.commands == (enabled ? [.microphone(true)] : []))
            options.toggleMicrophone()
            #expect(options.microphoneEnabled == !enabled && link.commands.last == .microphone(!enabled))
            #expect(DeviceSettings.load(directory).microphone == !enabled)
        }
    }

    /// The Mac's camera goes to each boot of a device whose cameras work, until turned off, and to no other.
    @Test(arguments: [("n42ap", true), ("k48ap", false)])
    func theCameraIsSentToEachBootThatHasOne(board: String, has: Bool) throws {
        try withTemporaryDirectory { directory in
            let link = RecordingLink()
            let options = DeviceOptions(
                settings: DeviceSettingsFile(directory: directory),
                board: board,
                link: { link }
            )
            options.applyCamera()
            #expect(link.commands == (has ? [.camera(true)] : []))
            options.toggleCamera()
            #expect(link.commands.last == .camera(false) && DeviceSettings.load(directory).camera == false)
            let sent = link.commands.count
            options.applyCamera()
            #expect(link.commands.count == sent)
        }
    }

    @Test func aDebugPortOnlyWhenOnAndBooting() throws {
        try withTemporaryDirectory { directory in
            let options = DeviceOptions(
                settings: DeviceSettingsFile(directory: directory),
                board: "n72",
                link: { nil },
                requestLocalNetworkAccess: {}
            )
            #expect(
                options.chooseDebugSocket(booting: true) == nil && options.lldbAttachCommand == nil,
                "off by default"
            )
            options.toggleDebugPort()
            #expect(options.debugPortEnabled && DeviceSettings.load(directory).debugPort == true)
            #expect(options.chooseDebugSocket(booting: false) == nil, "no boot, no socket")
            let socket = try #require(options.chooseDebugSocket(booting: true))
            #expect(socket.hasPrefix(NSTemporaryDirectory()) && socket.hasSuffix(".sock"), "the user's own TMPDIR")
            #expect(
                options.debugSocket == socket
                    && options.lldbAttachCommand == DebugPort.lldbCommand(board: "n72", socket: socket)
            )
            options.toggleDebugPort()
            #expect(options.debugSocket == socket, "read at each start: this boot keeps its socket")
            // The next start's socket replaces the last one's file.
            FileManager.default.createFile(atPath: socket, contents: nil)
            #expect(options.chooseDebugSocket(booting: true) == nil)
            #expect(!FileManager.default.fileExists(atPath: socket))
        }
    }

    @Test func bootArgumentsFollowTheAppSettings() throws {
        let suite = "ltm-tests-boot-args-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DeviceOptions.bootArgs(defaults) == "amfi_allow_any_signature=1 cs_enforcement_disable=1")
        defaults.set(true, forKey: DeviceOptions.verboseBootDefaultsKey)
        #expect(DeviceOptions.bootArgs(defaults) == "amfi_allow_any_signature=1 cs_enforcement_disable=1 -v")
        defaults.set(true, forKey: DeviceOptions.kernelConsoleDefaultsKey)
        #expect(
            DeviceOptions.bootArgs(defaults)
                == "amfi_allow_any_signature=1 cs_enforcement_disable=1 -v serial=3 debug=0x8"
        )
    }
}
