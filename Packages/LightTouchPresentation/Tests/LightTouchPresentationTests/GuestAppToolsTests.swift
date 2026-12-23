import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchPresentation
import Testing
import ZipArchive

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
                    "CFBundleName": "Facebook",
                    "CFBundleShortVersionString": "1.0",
                    "StaticDiskUsage": 2_097_152
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let apps = GuestAppTools.parseInstalledUserApps(from: data)
        #expect(apps.map(\.name) == ["Facebook", "ROBLOX_Mobile"])
        #expect(apps.map(\.bundleID) == ["com.facebook.Facebook", "com.roblox.robloxmobile"])
        #expect(apps.first?.sizeBytes == 2_097_152)
        #expect(apps.first?.subtitle == "1.0 (2 MB)")
        #expect(GuestAppTools.formatAppSubtitle(version: "3.1.2", sizeBytes: 1_572_864) == "3.1.2 (1.5 MB)")
        #expect(
            GuestAppTools.formatAppSubtitle(
                version: "1.0", sizeBytes: 2_097_152, incompatibility: "Requires iOS 4.0")
                == "Requires iOS 4.0")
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

    @Test func crossPlatformSettingsRoundTripAndStorageScan() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lt-settings-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var s = CrossPlatformSettings.defaults
        s.verboseBoot = true
        s.debugPortEnabled = true
        s.debugPort = 5555
        s.clipboardSyncMode = "automatic"
        s.save(to: root)

        let loaded = CrossPlatformSettings.load(from: root)
        #expect(loaded == s)
        #expect(loaded.lldbCommand == #"lldb -o "gdb-remote 127.0.0.1:5555""#)

        let appsDir = root.appendingPathComponent("Downloads/Apps", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 2048).write(to: appsDir.appendingPathComponent("Sample.ipa"))

        let scan1 = CrossPlatformStorageActions.scan(stateRoot: root)
        #expect(scan1.appsBytes == 2048)
        #expect(scan1.items.contains { $0.name == "Sample.ipa" && $0.category == "app" })

        // Refuse deletion outside stateRoot
        #expect(!CrossPlatformStorageActions.deleteItem(at: "/tmp/nonexistent-outside-root", within: root))
        // Remove cached apps inside stateRoot
        #expect(CrossPlatformStorageActions.removeCachedApps(in: root) == 1)
        let scan2 = CrossPlatformStorageActions.scan(stateRoot: root)
        #expect(scan2.appsBytes == 0)

        let pt = CrossPlatformHelp.walkStep(centerLat: 37.3349, centerLon: -122.0090, angleRadians: 0)
        #expect(pt.lat > 37.3349)
        #expect(!CrossPlatformHelp.sections.isEmpty)
        #expect(CrossPlatformHelp.aboutText.contains("Light Touch"))
    }

    @Test func webProxyAndScreenRecorderWork() throws {
        let proxy = CrossPlatformWebProxy()
        let port = proxy.start()
        defer { proxy.stop() }
        #expect(port > 0)
        #expect(proxy.guestForward == ",guestfwd=tcp:10.0.2.100:3128-tcp:127.0.0.1:\(port)")
        let netdev = BootRecipe.wifiNetdev(guestForward: proxy.guestForward, restricted: false)
        #expect(netdev == "user,id=wifi0,guestfwd=tcp:10.0.2.100:3128-tcp:127.0.0.1:\(port),lan=off")
        let wb = CrossPlatformWebProxy.waybackURL(for: "http://example.com/", date: "2009-06-15")
        #expect(wb?.absoluteString == "https://web.archive.org/web/20090615id_/http://example.com/")
        let html = CrossPlatformWebProxy.rewriteArchivedHTML(
            Data("<a href=\"https://apple.com\">Apple</a>".utf8), contentType: "text/html; charset=utf-8")
        #expect(String(decoding: html, as: UTF8.self).contains("http://apple.com"))

        let fm = FileManager.default
        let dest = fm.temporaryDirectory.appendingPathComponent("lt-rec-\(UUID().uuidString).mp4")
        let rec = CrossPlatformScreenRecorder()
        let actual = rec.start(to: dest, width: 32, height: 32, fps: 15)
        #expect(actual != nil)
        #expect(rec.isRecording)
        rec.writeFrameBGRA(Data(repeating: 0x80, count: 32 * 32 * 4), srcWidth: 32, srcHeight: 32)
        let saved = rec.stop()
        #expect(saved != nil)
        if let saved {
            #expect(fm.fileExists(atPath: saved.path))
            try? fm.removeItem(at: saved)
        }
    }

    @Test func normalizeApplePNGConvertsSyntheticCgBI() throws {
        func u32be(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func chunk(_ type: String, _ payload: Data) -> Data {
            var out = Data(u32be(UInt32(payload.count)))
            var tp = Data(type.utf8)
            tp.append(payload)
            out.append(tp)
            out.append(contentsOf: u32be(tp.crc32()))
            return out
        }
        var cgbi = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        cgbi.append(chunk("CgBI", Data([0x30, 0x00, 0x20, 0x02])))
        var ihdr = Data(u32be(1))
        ihdr.append(contentsOf: u32be(1))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        cgbi.append(chunk("IHDR", ihdr))
        let rawPixels = Data([0, 0x10, 0x20, 0x40, 0xFF])
        cgbi.append(chunk("IDAT", try rawPixels.rawDeflated()))
        cgbi.append(chunk("IEND", Data()))

        let standard = GuestAppTools.normalizeApplePNG(cgbi)
        #expect(standard != cgbi)
        #expect(standard.range(of: Data("CgBI".utf8)) == nil)
        #expect(standard.range(of: Data("IHDR".utf8)) != nil)
        #expect(standard.range(of: Data("IDAT".utf8)) != nil)
        #expect(standard.range(of: Data("IEND".utf8)) != nil)
    }

    @Test func guestOfferAndHelpAndMediaAndCaptureTransformsWork() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fm = FileManager.default
        let tempWork = fm.temporaryDirectory.appendingPathComponent("lt-offer-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempWork) }

        if fm.fileExists(atPath: repoRoot.appendingPathComponent("Assets/GuestTools/armv6.itpack").path) {
            let offerPath = GuestAppTools.composeGuestOffer(
                board: .n72,
                build: "7E18",
                baseDirectoryURL: tempWork,
                workDirectoryURL: tempWork,
                guestPackageSupported: true,
                searchRoots: [repoRoot]
            )
            #expect(offerPath != nil)
            if let offerPath {
                #expect(fm.fileExists(atPath: "\(offerPath)/offer"))
            }
            let ittrustData = GuestAppTools.resolveGuestToolData(
                named: "ittrust",
                board: .n72,
                build: "7E18",
                searchRoots: [repoRoot]
            )
            #expect((ittrustData?.count ?? 0) > 1000)
        }

        if fm.fileExists(atPath: repoRoot.appendingPathComponent("Assets/Help.txt").path) {
            let topics = CrossPlatformHelp.topics(deviceName: "iPad", searchRoots: [repoRoot])
            #expect(!topics.isEmpty)
            #expect(topics.allSatisfy { !$0.title.contains("[Device]") })
            let filtered = CrossPlatformHelp.topics(deviceName: "iPad", query: "screenshot", searchRoots: [repoRoot])
            #expect(!filtered.isEmpty)
            let credits = CrossPlatformHelp.aboutCreditsText(searchRoots: [repoRoot])
            #expect(credits.contains("QEMU"))
            let licenses = CrossPlatformHelp.licenses(searchRoots: [repoRoot])
            #expect(!licenses.isEmpty)
        }

        // CaptureTransform: unrotateTouch, rotateBGRA, drawFingerDotsBGRA, encodeBGRAPNG -> prepareBaselineJPEG
        let unrot = CaptureTransform.unrotateTouch(vx: 0.8, vy: 0.2, clockwiseQuarterTurns: 1)
        #expect(abs(unrot.x - 0.2) < 1e-6)
        #expect(abs(unrot.y - 0.2) < 1e-6)

        var bgra = Data(repeating: 200, count: 16 * 8 * 4)
        CaptureTransform.drawFingerDotsBGRA(&bgra, width: 16, height: 8, dots: [NormalizedTouchDot(x: 0.5, y: 0.5)])
        let rotated = CaptureTransform.rotateBGRA(bgra, width: 16, height: 8, clockwiseQuarterTurns: 1)
        #expect(rotated.width == 8 && rotated.height == 16)
        let png = try #require(
            CaptureTransform.encodeBGRAPNG(rotated.data, width: rotated.width, height: rotated.height))
        let jpg = try CrossPlatformMedia.prepareBaselineJPEG(from: png, ext: "png")
        #expect(jpg.count > 64)
        #expect(jpg[0] == 0xFF && jpg[1] == 0xD8 && jpg[jpg.count - 2] == 0xFF && jpg[jpg.count - 1] == 0xD9)

        // Console clear & filter
        try fm.createDirectory(at: tempWork, withIntermediateDirectories: true)
        let logFile = tempWork.appendingPathComponent("serial.log")
        try Data("boot line 1\nkernel ready\n".utf8).write(to: logFile)
        let console = CrossPlatformConsole()
        #expect(console.read(url: logFile, filter: "KERNEL") == "kernel ready")
        console.clear(url: logFile)
        #expect(console.read(url: logFile).isEmpty)
    }
}
