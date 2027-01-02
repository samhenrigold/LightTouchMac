import Foundation
import HostRuntime
import HostServiceWire
import Testing

@testable import LightTouchCore

/// Help ▸ Copy Bug Report Info's block: what it says with no device, a stopped one and a running one with apps, the
/// recent errors it picks from app.log, and that no identity survives it.
struct BugReportInfoTests {
    let system = "Light Touch 1.2 (345)\nmacOS Version 27.0 (Build 27A100)\narm64 on Mac16,10, Apple M4"
    let identity = DiagnosticsExport.HostIdentity(home: "/Users/jappleseed", names: ["jappleseed", "Johnny Appleseed"])

    func iPhone(_ state: String) -> BugReportInfo.Device {
        BugReportInfo.Device(
            marketingName: "iPhone 4",
            board: "n90ap",
            iosVersion: "7.1.2",
            iosBuild: "11D257",
            entryID: "n90ap-11D257",
            state: state,
            localNetwork: false
        )
    }

    /// Every kind of identity the block could pick up (from the app's log, a device's name or its record) is gone;
    /// what a report needs (build IDs, iOS builds, the Mac model, dates) stays.
    @Test func noIdentityLeaks() {
        let leaks = [
            "/Users/jappleseed", "jappleseed", "Johnny Appleseed", "Johnny-Appleseeds-MacBook-Pro",
            "johnny@icloud.com", "00:1e:c2:aa:bb:cc", "00-1E-C2-AA-BB-CC",
            "6f1ed002ab5595859014ebf0951522d9a1b2c3d4", "00008020-001A2B3C4D5E6F70",
            "8874EC96-6945-4F6F-AD3D-96DDEBB6F52B", "012345678901237", "89014103211118510720", "C02XK1ZQJGH5",
            "seed-4f8a2c"
        ]
        var device = iPhone("Running — Couldn’t connect to 00:1e:c2:aa:bb:cc")
        device.marketingName = "Johnny Appleseed’s iPhone"
        device.guestTools = "UDID 6f1ed002ab5595859014ebf0951522d9a1b2c3d4, seed seed-4f8a2c"
        device.apps = [InstalledApp(id: "com.example.mail", name: "Mail for johnny@icloud.com", version: "1.0")]
        let errors = [
            "2026-10-08T04:23:40Z Couldn’t open /Users/jappleseed/Library/Application Support/x/Devices/"
                + "8874EC96-6945-4F6F-AD3D-96DDEBB6F52B/base on Johnny-Appleseeds-MacBook-Pro",
            "2026-10-08T04:23:41Z modem failed: imei 012345678901237 iccid 89014103211118510720",
            "2026-10-08T04:23:42Z lockdown failed: 00008020-001A2B3C4D5E6F70 serial C02XK1ZQJGH5 "
                + "mac 00-1E-C2-AA-BB-CC user jappleseed"
        ]
        let host = DiagnosticsExport.HostIdentity(
            home: identity.home,
            names: identity.names + ["Johnny-Appleseeds-MacBook-Pro"]
        )
        let text = BugReportInfo.text(
            system: system,
            devices: [device],
            recentErrors: errors,
            secrets: ["seed-4f8a2c"],
            identity: host
        )
        for leak in leaks { #expect(!text.localizedCaseInsensitiveContains(leak), "\(leak)") }
        for kept in ["~/Library/Application Support", "Mac16,10", "11D257", "2026-10-08T04:23:41Z", "com.example.mail"]
        {
            #expect(text.contains(kept), "\(kept)")
        }
    }

    @Test func reportsActiveGraphicsRendererAndAngleCrashSkip() {
        let onANGLE = BugReportInfo.text(system: system, angle: true, devices: [], recentErrors: [], identity: identity)
        #expect(onANGLE.contains("Graphics renderer: ANGLE (Metal)"))
        let onOpenGL = BugReportInfo.text(
            system: system,
            angle: false,
            skippedAfterCrash: [CrashGuard.Step.angleRenderer.title],
            devices: [],
            recentErrors: [],
            identity: identity
        )
        #expect(onOpenGL.contains("Graphics renderer: Legacy OpenGL"))
        #expect(onOpenGL.contains("Skipped after a crash: ANGLE renderer"))
    }

}
