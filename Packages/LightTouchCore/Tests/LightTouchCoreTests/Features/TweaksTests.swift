import Foundation
import HostRuntime
import Testing

@testable import LightTouchCore

/// Tweaks: which firmware each switch works on (and why not elsewhere), the keys it means there, what turning one off
/// removes, the status bar override's per-version layout, the settings' persistence, and the apply against a fake
/// guest: the plist written as mobile's, SpringBoard restarted only for its domains, the agent's live ops.
@Suite(.serialized) struct TweaksTests {
    init() { TweakApplier.respringPause = .milliseconds(1) }

    @Test func turningOffRemovesOnlyWhatItWrote() {
        var s = TweakSettings()
        s.on = [.signalNumbers]
        s.written = [
            "com.apple.springboard SBShowRSSI", "com.apple.springboard SBShowGSMRSSI",
            "com.apple.springboard SBFakeTime"
        ]
        let changes = s.changes(version: "3.1.3")
        #expect(changes.filter { $0.value == nil }.map(\.key) == ["SBFakeTime"])
        #expect(changes.filter { $0.value != nil }.map(\.key) == ["SBShowRSSI", "SBShowGSMRSSI"])
        s.on = []
        s.written = []
        #expect(s.changes(version: "3.1.3").isEmpty, "a key the user set some other way is left alone")
    }

    /// getStatusBarData's raw data comes from the guest: each C string is read within its field (timeString's 64
    /// bytes, serviceString's 100) though the guest leaves it unterminated, and a short buffer reads as what it holds,
    /// the battery as -1.
    @Test func statusBarRawDataIsReadWithinItsFields() throws {
        let layout = try #require(StatusBarOverride.layout(version: "7.1.2"))
        var raw = Data(repeating: 0x42, count: layout.rawSize)  // no NUL anywhere
        raw.replaceSubrange(25..<89, with: Data(repeating: 0x41, count: 64))  // timeString, at 53 - 28
        let shown = layout.shown(raw)
        #expect(shown.time == String(repeating: "A", count: 64))
        #expect(shown.carrier == String(repeating: "B", count: 100))
        #expect(shown.battery == 0x4242_4242)
        let short = layout.shown(raw.prefix(60))
        #expect(short == (String(repeating: "A", count: 35), "", -1))
        #expect(layout.shown(Data()) == ("", "", -1))
    }

    @Test func applyWritesMobilesPlistAndRespringsOnlyForSpringBoard() async throws {
        let link = FakeGuestLink()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()))
        let sb = "/var/mobile/Library/Preferences/com.apple.springboard.plist"
        link.files[sb] = try PropertyListSerialization.data(
            fromPropertyList: ["SBHideACPower": true],
            format: .binary,
            options: 0
        )
        var s = TweakSettings()
        s.on = [.signalNumbers, .emojiEverywhere]
        let first = try await TweakApplier.apply(s, version: "4.2.1", guest: guest, again: false)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: link.files[sb]!, format: nil) as? [String: Bool]
        )
        #expect(plist == ["SBHideACPower": true, "SBShowRSSI": true, "SBShowGSMRSSI": true], "merged, not replaced")
        #expect(link.owners[sb] == "501:501" && link.modes[sb] == "600")
        #expect(first.resprung && link.spawns.contains(["/bin/launchctl", "stop", "com.apple.SpringBoard"]))
        #expect(first.written.count == 3)
        s.written = first.written
        link.spawns = []
        let again = try await TweakApplier.apply(s, version: "4.2.1", guest: guest, again: true)
        #expect(!again.resprung && link.spawns.isEmpty, "nothing changed: no respring")
        s.on = [.signalNumbers]
        let off = try await TweakApplier.apply(s, version: "4.2.1", guest: guest, again: true)
        #expect(!off.resprung, "Settings' domain: no respring")
        let prefs = try #require(link.files["/var/mobile/Library/Preferences/com.apple.Preferences.plist"])
        #expect(
            (try PropertyListSerialization.propertyList(from: prefs, format: nil) as? [String: Any])?.isEmpty == true
        )
    }

    private static let springBoard = "/var/mobile/Library/Preferences/com.apple.springboard.plist"

    /// Off is the way out of a setting that keeps SpringBoard from working: what was changed goes too, and SpringBoard
    /// starts again. 10.x has no launchctl, and a cfprefsd that a change to the file would miss.
    @Test(arguments: ["7.1.2", "10.3.3"]) func prototypeSettingsOffForgetsWhatTheyChanged(version: String) async throws
    {
        let link = FakeGuestLink()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()))
        link.signals = []
        let newer = version == "10.3.3"
        if newer {
            link.preferences = [:]
            link.spawnOutput["/bin/launchctl"] = (-2, "")
        }
        func keys() throws -> [String: Bool]? {
            if newer {
                let set = link.preferences?["com.apple.springboard SBPrototypeSettingsEnabled"]
                let value = try PropertyListSerialization.propertyList(from: set!, format: nil) as? [Bool]
                return value?.first.map { ["SBPrototypeSettingsEnabled": $0] } ?? [:]
            }
            return try PropertyListSerialization.propertyList(from: link.files[Self.springBoard]!, format: nil)
                as? [String: Bool]
        }
        var s = TweakSettings()
        s.on = [.prototypeSettings]
        s.written = try await TweakApplier.apply(s, version: version, guest: guest, again: false).written
        #expect(try keys() == ["SBPrototypeSettingsEnabled": true])
        #expect((link.files[Self.springBoard] == nil) == newer)
        link.files[TweakSettings.prototypeSettingsFile] = Data("changed".utf8)
        (link.spawns, link.signals) = ([], [])
        s.on = []
        let off = try await TweakApplier.apply(s, version: version, guest: guest, again: true)
        #expect(off.resprung && off.written.isEmpty)
        #expect(link.files[TweakSettings.prototypeSettingsFile] == nil)
        #expect(try keys() == [:])
        #expect(link.spawns == [["/bin/launchctl", "stop", "com.apple.SpringBoard"]])
        #expect(link.signals == (newer ? ["15 SpringBoard"] : []))
    }

    /// Who had SpringBoard's preferences open writes its own copy over the key as it quits: it is written again.
    @Test func aKeyWrittenOverIsWrittenAgain() async throws {
        let link = FakeGuestLink()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()))
        link.onStop = { [unowned link] in
            link.files[Self.springBoard] = nil
            link.onStop = nil
        }
        var s = TweakSettings()
        s.on = [.prototypeSettings]
        let applied = try await TweakApplier.apply(s, version: "7.1.2", guest: guest, again: false)
        #expect(applied.missing == [.prototypeSettings], "this agent is older than the library that opens them")
        let plist = try PropertyListSerialization.propertyList(from: link.files[Self.springBoard]!, format: nil)
        #expect((plist as? [String: Bool]) == ["SBPrototypeSettingsEnabled": true])
        #expect(link.spawns.count == 2, "SpringBoard restarted for each")
    }

    /// A device prepared with guest tools that can't open them is told to be prepared again, for this switch alone (and
    /// from iOS 8 for those that are a preference);
    /// one whose System volume a later jailbreak wrote again is not. An erase turns them off.
    @Test func prototypeSettingsNeedNewGuestTools() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = DeviceSettingsFile(directory: directory)
        func tweaks(_ lock: [String: Any], version: String = "7.1.2") throws -> DeviceTweaks {
            DeviceTweaks(
                settings: settings, version: version, guestTools: true, lock: try DeviceLock(json: lock), guestRoot: nil
            )
        }
        let old = try tweaks(["preparation": 28, "jailbroken": true])
        #expect(!old.isAvailable(.prototypeSettings))
        #expect(old.note(.prototypeSettings)?.contains("prepare it again") == true)
        #expect(old.isAvailable(.signalNumbers) && old.note(.signalNumbers) == nil)
        // From iOS 8 cfprefsd would write over what these older tools put in a preferences file.
        let newer = try tweaks(["preparation": 28], version: "8.4.1")
        #expect(!newer.isAvailable(.signalNumbers) && newer.isAvailable(.cleanStatusBar))
        #expect(newer.note(.signalNumbers)?.contains("prepare it again") == true)
        #expect(try tweaks(["preparation": 29], version: "8.4.1").isAvailable(.signalNumbers))
        #expect(try tweaks(["preparation": 28, "jailbroken": true, "board": "n90ap"]).isAvailable(.prototypeSettings))
        for lock in [
            ["preparation": 29, "jailbroken": true], ["preparation": 28, "system_preparation": 29, "jailbroken": true]
        ]
            as [[String: Any]]
        {
            #expect(try tweaks(lock).isAvailable(.prototypeSettings))
        }
        settings.change { $0.tweaks = TweakSettings() }
        settings.change { $0.tweaks?.on = [.prototypeSettings] }
        let stock = try tweaks(["preparation": 29])
        #expect(!stock.offered.contains(.prototypeSettings) && old.offered.contains(.prototypeSettings))
        #expect(!stock.isAvailable(.prototypeSettings) && stock.settings.on.isEmpty, "nor applied, whatever is saved")
        settings.change {
            $0.tweaks?.on = [.prototypeSettings, .signalNumbers]
            $0.tweaks?.written = [TweakSettings.prototypeSettings.id]
        }
        DeviceErase.erased(
            DeviceNotices(settings: settings, shortName: "", storageFailed: { false }), settings: settings)
        #expect(settings.value.tweaks?.on == [.signalNumbers])
        #expect(try !tweaks([:]).cannotWait, "nothing to take away: no respring in the erased device's Setup")
    }

    /// An apply that ends halfway has left its keys on the device. The next one still restarts SpringBoard for them;
    /// turning the tweak off still takes them away, with SpringBoard up or not.
    @Test func anUnfinishedApplyIsFinished() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = FakeGuestLink()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()))
        let tweaks = DeviceTweaks(
            settings: DeviceSettingsFile(directory: directory), version: "7.1.2", guestTools: true,
            lock: try DeviceLock(json: ["jailbroken": true]),
            guestRoot: nil)
        tweaks.change { $0.on = [.prototypeSettings] }
        link.spawnOutput["/bin/launchctl"] = (-54, "")
        try await tweaks.apply(guest: guest, isCurrent: { true })
        tweaks.change { $0.on = [] }
        #expect(tweaks.cannotWait)
        tweaks.change { $0.on = [.prototypeSettings] }
        (link.spawnOutput, link.spawns) = ([:], [])
        try await tweaks.apply(guest: guest, isCurrent: { true })
        #expect(link.spawns == [["/bin/launchctl", "stop", "com.apple.SpringBoard"]] && tweaks.failure == nil)
        try await tweaks.apply(guest: guest, isCurrent: { true })
        #expect(link.spawns.count == 1, "done: not again at every poll")
        #expect(!tweaks.cannotWait)
        tweaks.change { $0.on.insert(.signalNumbers) }
        #expect(tweaks.cannotWait, "a change is applied though the lock screen has gone to sleep")
    }

    /// The device is told its place once, again when it moves, and is given back its own only if it was told one.
    @Test func aSimulatedLocationIsSetMovedAndTakenBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = FakeGuestLink()
        let tool = "/usr/local/bin/ltm-itlocation"
        link.files[tool] = Data()
        let guest = GuestServices(agent: GuestAgent(link: link, cache: GuestAgentCache()))
        let tweaks = DeviceTweaks(
            settings: DeviceSettingsFile(directory: directory), version: "5.1.1", guestTools: true, lock: nil,
            guestRoot: nil)
        func said() async throws -> [[String]] {
            link.spawns = []
            try await tweaks.apply(guest: guest, isCurrent: { true })
            return link.spawns
        }
        #expect(try await said().isEmpty)
        tweaks.change {
            $0.location = GPSLocation(latitude: 48.8584, longitude: 2.2945)
            $0.on = [.location]
        }
        #expect(try await said() == [[tool, "48.8584", "2.2945"]])
        #expect(try await said().isEmpty, "not at every poll")
        tweaks.change { $0.location = GPSLocation(latitude: -33.8568, longitude: 151.2153) }
        #expect(try await said() == [[tool, "-33.8568", "151.2153"]])
        tweaks.change { $0.on = [] }
        #expect(try await said() == [[tool, "off"]])
        tweaks.change { $0.on = [.location] }
        tweaks.forgetBoot()
        #expect(try await said().count == 1, "locationd forgets it with a restart")
    }
}
