import Foundation
import LightTouchPresentation
import Testing

@Suite struct GuestAppToolsTests {
    @Test func parseInstalledUserAppsExcludesSystemApps() throws {
        let plist: [String: Any] = [
            "System": [
                "com.apple.mobilesafari": [
                    "CFBundleIdentifier": "com.apple.mobilesafari",
                    "CFBundleDisplayName": "Safari"
                ],
                "com.apple.Preferences": [
                    "CFBundleIdentifier": "com.apple.Preferences",
                    "CFBundleDisplayName": "Settings"
                ]
            ],
            "User": [
                "com.roblox.robloxmobile": [
                    "CFBundleIdentifier": "com.roblox.robloxmobile",
                    "CFBundleDisplayName": "ROBLOX_Mobile"
                ],
                "com.facebook.Facebook": [
                    "CFBundleIdentifier": "com.facebook.Facebook",
                    "CFBundleName": "Facebook"
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let apps = GuestAppTools.parseInstalledUserApps(from: data)
        #expect(apps.map(\.name) == ["Facebook", "ROBLOX_Mobile"])
        #expect(apps.map(\.bundleID) == ["com.facebook.Facebook", "com.roblox.robloxmobile"])
    }

    @Test func installerToolNameMatchesArchitecture() {
        #expect(GuestAppTools.installerToolName(forBoardRaw: "n72ap") == "itinstall")
        #expect(GuestAppTools.installerToolName(forBoardRaw: "k48ap") == "itinstall")
        #expect(GuestAppTools.installerToolName(forBoardRaw: "n42ap") == "itinstall-armv7")
    }

    @Test func snapshotsAndEraseWorkInTempOverlay() throws {
        let fm = FileManager.default
        let overlay = fm.temporaryDirectory.appendingPathComponent("lt-test-\(UUID().uuidString)", isDirectory: true)
        let snaps = overlay.appendingPathComponent("snapshots", isDirectory: true)
        try fm.createDirectory(at: snaps, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: overlay) }

        try Data("a".utf8).write(to: snaps.appendingPathComponent("clean.snap"))
        try Data("b".utf8).write(to: snaps.appendingPathComponent("midgame.snap"))
        #expect(GuestAppTools.listSnapshots(in: overlay) == ["clean", "midgame"])

        try GuestAppTools.deleteSnapshot(named: "clean", in: overlay)
        #expect(GuestAppTools.listSnapshots(in: overlay) == ["midgame"])

        try GuestAppTools.eraseUserData(in: overlay)
        #expect(GuestAppTools.listSnapshots(in: overlay).isEmpty)
    }

    @Test func bugReportTextIncludesDeviceMetadata() {
        let report = GuestAppTools.bugReportText(
            deviceName: "iPod touch (2nd generation)",
            board: "n72ap",
            iosVersion: "3.1.3",
            build: "7E18"
        )
        #expect(report.contains("Light Touch"))
        #expect(report.contains("iPod touch (2nd generation) (n72ap)"))
        #expect(report.contains("iOS 3.1.3 (7E18)"))
    }
}
