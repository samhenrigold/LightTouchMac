import Foundation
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

}
