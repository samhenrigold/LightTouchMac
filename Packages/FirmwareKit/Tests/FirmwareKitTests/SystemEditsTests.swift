import Foundation
import Testing

@testable import FirmwareKit

/// The fixtures' inputs: the decrypt cache's rootfs.dmg, the qemu-ios helper build outputs (contrib/*/build.sh)
/// and the GL name table. Everything is read in place; outputs go to temp dirs.
enum K48Oracle {
    static let qemu = Oracle.qemuIOS
    /// helpers-dir name -> qemu-ios file.
    static var sources: [String: URL] {
        let guest = qemu.appendingPathComponent("build/ipad1-guest")
        let contrib = qemu.appendingPathComponent("contrib")
        var m: [String: URL] = [:]
        for t in SystemEdits.Helpers.tools.map(\.name) + ["it_seal", "it_gltest"] {
            m[t] = guest.appendingPathComponent(t)
        }
        for (j, d) in [
            ("com.qemu.it-pbd.plist", "it-pasteboard"), ("com.qemu.it-prefs.plist", "it-prefs"),
            ("com.qemu.it-seal.plist", "it-seal"),
            ("com.qemu.it-gltest.plist", "it-gltest")
        ] {
            m[j] = contrib.appendingPathComponent("\(d)/\(j)")
        }
        m["libappsync.dylib"] = qemu.appendingPathComponent("build/appsync/libappsync.dylib")
        m["OpenGLES"] = contrib.appendingPathComponent("gles-public/OpenGLES")
        m["gles-names.h"] = qemu.appendingPathComponent("include/hw/arm/guest-services/gles-names.h")
        m[SystemEdits.Helpers.itpack] = Oracle.guestPackages.appendingPathComponent("armv7.itpack")
        return m
    }

    static var available: Bool { sources.values.allSatisfy(Oracle.exists) }

    /// FIRMWAREKIT_GUEST_TOOLS: a flat guest-tools directory (qemu-ios export-guest-artifacts.sh's ipad-guest-tools, or the app's
    /// Resources/guest-tools) that stands in for the qemu-ios build outputs where those aren't built.
    static let guestTools = ProcessInfo.processInfo.environment["FIRMWAREKIT_GUEST_TOOLS"].map {
        URL(fileURLWithPath: $0)
    }

    /// A helpers directory of symlinks to the qemu-ios build outputs.
    static func helpers(in dir: URL) throws -> URL {
        let h = dir.appendingPathComponent("helpers")
        try FileManager.default.createDirectory(at: h, withIntermediateDirectories: true)
        for (n, u) in sources {
            try FileManager.default.createSymbolicLink(at: h.appendingPathComponent(n), withDestinationURL: u)
        }
        return h
    }

    static func sh(_ args: [String], cwd: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        p.standardError = err
        try p.run()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw FirmwareError(.internal, "\(args.prefix(3)): \(String(decoding: e.suffix(2000), as: UTF8.self))")
        }
    }
}

@Suite(.serialized, .detachesItsImages) struct SystemEditsTests {
    /// it_typein reaches the apps by their launcher's guard-malloc default, which must never be on without the file
    /// it loads: every app would fail to launch.
    @Test(arguments: [false, true]) func typeInByTheLaunchersDefault(installed: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-typein-\(UUID().uuidString)")
        defer { TemporaryTrees.remove(root) }
        let v = MountedVolume(root: root)
        try v.makeDirectory("usr/lib")
        try SystemEdits.seedPlist(v, SystemEdits.springBoardJob) { $0["Label"] = "com.apple.SpringBoard" }
        if installed {
            try SystemEdits.insertTypeIn(v)
            try SystemEdits.insertTypeIn(v)  // again, as an update would: still once
        }
        try SystemEdits.seedData(root, SystemEdits.Options(), productMajor: 7, typeIn: installed, dataArk: nil) { _ in }
        let job = v.plist(at: SystemEdits.springBoardJob)
        let library = (job?["EnvironmentVariables"] as? [String: String])?["DYLD_INSERT_LIBRARIES"]
        #expect(library == (installed ? "/usr/lib/it_typein.dylib" : nil))
        let link = try? FileManager.default.destinationOfSymbolicLink(
            atPath: root.appendingPathComponent("usr/lib/libgmalloc.dylib").path)
        #expect(link == (installed ? "/usr/lib/it_typein.dylib" : nil))
        for (domain, key) in [
            ("springboard", "SBGuardMallocAlways"), ("backboardd", "BKGuardMallocAlways"),
            ("frontboard", "FBGuardMallocAlways")
        ] {
            let set = v.plist(at: "mobile/Library/Preferences/com.apple.\(domain).plist")?[key] as? Bool
            #expect(set == (installed ? true : nil), "\(key)")
        }
    }

    /// A guest's Siri asks Apple's server when its preferences name no other: on every iOS of a board that has Siri,
    /// Skip Setup or not, both files are there, with the server in both of its forms wherever Siri is on, the
    /// authentication off, and the keys the firmware had; on the other boards neither is.
    @Test(arguments: [5, 6, 7, 8, 9, 10], [false, true]) func siriAsksTheHelperAlone(major: Int, skipSetup: Bool) throws
    {
        let skeleton = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-siri-\(UUID().uuidString)")
        defer { TemporaryTrees.remove(skeleton) }
        let v = MountedVolume(root: skeleton)
        try SystemEdits.seedPlist(v, SystemEdits.assistant) { $0["Kept"] = 1 }
        var o = SystemEdits.Options()
        o.skipSetup = skipSetup
        try SystemEdits.seedData(skeleton, o, productMajor: major, dataArk: nil) { _ in }
        #expect(v.plist(at: SystemEdits.assistant) == ["Kept": 1] && !v.exists(SystemEdits.assistantSupport))

        try SystemEdits.seedData(skeleton, o, productMajor: major, a6: true, dataArk: nil) { _ in }
        #expect(
            v.plist(at: SystemEdits.assistant) == [
                "Kept": 1, "Authentication Disabled": true, "Session Language": "en-US",
                "Server Override": "http://apple.com:@10.0.2.102", "Active Account": "light-touch",
                "Accounts": ["light-touch": ["Hostname": "http://10.0.2.102"]]
            ])
        #expect(v.plist(at: SystemEdits.assistantSupport) == ["Assistant Enabled": true, "Dictation Enabled": true])
        for path in [SystemEdits.assistant, SystemEdits.assistantSupport] {
            #expect((try v.item(at: path)?.mode ?? 0) & 0o7777 == 0o600, "\(path)")
        }
    }

    /// Siri speaks the device's language where its iOS and the Mac's recognizer do.
    @Test func siriSpeaksTheDevicesLanguage() {
        func pick(_ language: String?, _ locale: String?, _ major: Int = 6) -> String {
            SystemEdits.siriLanguage(language, locale: locale, major: major)
        }
        #expect(pick("en", "en_US") == "en-US" && pick("en-GB", "en_GB") == "en-GB" && pick(nil, nil) == "en-US")
        #expect(pick("de", "de_AT") == "de-DE" && pick("de", "de_CH") == "de-CH" && pick("de", "de_CH", 5) == "de-DE")
        #expect(
            pick("zh-Hant", "zh_TW") == "zh-TW" && pick("zh-Hans", "zh_US") == "zh-CN" && pick("ja", "ja_JP") == "ja-JP"
        )
        #expect(pick("uk", "uk_UA") == "en-US" && pick("it", "it_IT", 5) == "en-US")
    }

    /// 8.0 beta 1's activation daemon reads the last build it activated from its own ark, not lockdownd's.
    @Test func lastActivatedIsTheDaemonsOwn() throws {
        let skeleton = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-last-\(UUID().uuidString)")
        defer { TemporaryTrees.remove(skeleton) }
        let ark = skeleton.appendingPathComponent("mobile/Library/mad/data_ark.plist")
        try SystemEdits.seedData(skeleton, SystemEdits.Options(), productMajor: 8, dataArk: nil) { _ in }
        #expect(!FileManager.default.fileExists(atPath: ark.path))
        try SystemEdits.seedData(
            skeleton, SystemEdits.Options(), productMajor: 8, dataArk: nil, lastActivated: "12A4265u"
        ) { _ in }
        let seeded = try PropertyListSerialization.propertyList(from: Data(contentsOf: ark), format: nil)
        #expect((seeded as? [String: String]) == ["-LastActivated": "12A4265u"])
    }

    @Test func plistEdits() throws {
        let real = NSMutableDictionary(dictionary: [
            "CurrentSet": "/Sets/S", "NetworkServices": ["W": ["Interface": ["DeviceName": "en0"]]],
            "Sets": ["S": ["Network": ["Global": ["IPv4": ["ServiceOrder": ["W"]]], "Service": ["W": [:]]]]]
        ])
        let d =
            try PropertyListSerialization.propertyList(
                from: PropertyListSerialization.data(fromPropertyList: real, format: .xml, options: 0),
                options: .mutableContainersAndLeaves,
                format: nil
            ) as! NSMutableDictionary
        SystemEdits.wifiProxyPrefs(d)
        SystemEdits.wifiProxyPrefs(d)
        let net = ((d["Sets"] as! NSDictionary)["S"] as! NSDictionary)["Network"] as! NSDictionary
        #expect(
            ((net["Global"] as! NSDictionary)["IPv4"] as! NSDictionary)["ServiceOrder"] as! [String]
                == [SystemEdits.wifiService, "W"]
        )
        let fresh = NSMutableDictionary()
        SystemEdits.wifiProxyPrefs(fresh)
        #expect(
            ((fresh["Sets"] as! NSDictionary)[SystemEdits.netSet] as? NSDictionary)?["UserDefinedName"] as? String
                == "Automatic"
        )
        let env = NSMutableDictionary(dictionary: [
            "EnvironmentVariables": NSMutableDictionary(dictionary: ["DYLD_INSERT_LIBRARIES": "/a.dylib"])
        ])
        SystemEdits.dyldInsert(env, "/b.dylib")
        SystemEdits.dyldInsert(env, "/b.dylib")
        #expect(
            (env["EnvironmentVariables"] as! NSDictionary)["DYLD_INSERT_LIBRARIES"] as? String == "/a.dylib:/b.dylib"
        )
    }

    @Test func activationRejectsInvalidInputWithoutChangingIt() throws {
        try Oracle.withTemp { dir in
            let target = dir.appendingPathComponent("t")
            let original = Data("not a mach-o".utf8)
            try original.write(to: target)
            #expect(throws: ActivationFailure.self) { try Activation.run(on: MountedVolume(root: dir), "t") }
            #expect(try Data(contentsOf: target) == original)
        }
    }

    @Test func configureGraphicsJobSkipsMissingSpringBoardOnNonUISwitchBoard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-nonui-\(UUID().uuidString)")
        defer { TemporaryTrees.remove(root) }
        let v = MountedVolume(root: root)

        // Neither SpringBoard nor SwitchBoard present: still fails.
        #expect(throws: Error.self) { try SystemEdits.configureGraphicsJob(v, accelerated: true) }

        // SwitchBoard present without SpringBoard (NonUI build): succeeds without creating SpringBoard.
        let switchBoardJob = "System/Library/LaunchDaemons/com.apple.SwitchBoard.plist"
        try SystemEdits.seedPlist(v, switchBoardJob) { $0["Label"] = "com.apple.SwitchBoard" }
        try SystemEdits.configureGraphicsJob(v, accelerated: true)
        #expect(!v.exists(SystemEdits.springBoardJob))
        #expect(v.plist(at: switchBoardJob)?["Label"] as? String == "com.apple.SwitchBoard")

        // When SpringBoard is present, configureGraphicsJob still edits it.
        try SystemEdits.seedPlist(v, SystemEdits.springBoardJob) { $0["Label"] = "com.apple.SpringBoard" }
        try SystemEdits.configureGraphicsJob(v, accelerated: true)
        let sb = v.plist(at: SystemEdits.springBoardJob)
        #expect((sb?["EnvironmentVariables"] as? [String: String])?["MBX2D_PAGE_FLIP"] == "0")
        #expect(sb?["StandardOutPath"] as? String == "/dev/console")
    }

}
