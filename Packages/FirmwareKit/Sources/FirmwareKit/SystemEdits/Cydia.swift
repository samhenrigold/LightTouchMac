// Cydia on a jailbroken device (firmwarekit create --jailbreak): the bootstrap the jailbreaks of the time left on the
// system volume, extracted as they extracted it.
//
// The bootstrap is saurik's freeze.tar as Legacy iOS Kit ships it for the jailbroken restores it builds for iOS 3.1
// to 6.x (github.com/LukeZGD/Legacy-iOS-Kit, resources/jailbreak/freeze.tar.gz, pinned by commit): Cydia 1.1.30
// (armv6 + arm64, MinimumOSVersion 2.0), apt, dpkg, bash and the base packages, dpkg's status already listing them,
// and Cydia's com.saurik.Cydia.Startup job. Its executables are ldid-signed, which the boot-args every device boots
// with let run (FitCheck.amfiArgs). On the first boot the Startup job runs /usr/libexec/cydia/startup, which writes
// the firmware package and runs uicache, so SpringBoard lists Cydia.app; the bootstrap's own SpringBoard preference
// SBShowNonDefaultSystemApps shows it there.
//
// Substrate (MobileSubstrate 0.9.7114 and its Safe Mode extension, armv6 + arm64) comes as Legacy iOS Kit adds it:
// cydiasubstrate.tar puts its .debs in Cydia's AutoInstall folder, which the Startup job installs with dpkg on the
// first boot. Its install script starts Substrate in launchd at once and, below iOS 7, for every later boot through
// /etc/launchd.conf (bsexec .. cynject 1 SubstrateLauncher.dylib), so every job launchd starts, SpringBoard and the
// apps among them, loads Substrate. Legacy iOS Kit adds it for 3.x to 5.x; 6.x takes the same package (its restores
// leave Substrate to Cydia there). From 7.x on there is none: the script starts Substrate only from /etc/rc.d, which
// only a jailbreak's untether runs. Nor on 2.x, whose kernel kills a process at its first changed page and can't be
// patched where the iPod touch 2G's own boot chain checks it. On 3.x Cydia HTTPatch (cydiahttpatch.tar, a Substrate
// extension) points Cydia at http, as 3.x's TLS can't reach its repositories; 2.x's Cydia is edited (cydiaForIPhoneOS2).
// Patcyh, a Substrate extension for lsd and installd that freeze.tar carries for iOS 8.3 and later, comes out below
// 8.3, as Legacy iOS Kit takes it out.
//
// Cydia's default sources are seeded as its own migration reads them (/var/lib/cydia/metadata.plist, Version 1, so
// its first launch adds none of its own): BigBoss, and ModMyi and ZodTTD at the archives SaurikIT serves them from
// now (modmyi.saurik.com since 2024-11, zodttd.saurik.com), where Cydia 1.1.30 would add apt.modmyi.com (no DNS
// record since 2023-11), cydia.zodttd.com (a redirect to https that never answers) and repo666.ultrasn0w.com (410
// Gone), and each refresh would fail on them. Cydia/Telesphoreo (apt.saurik.com) Cydia always adds itself.
//
// freeze.tar's /private/var/Keychains (a TrustStore.sqlite3 of 32 present-day roots, ISRG and DigiCert G2 among them,
// _securityd's in the archive) stays out: iOS's trust store is the firmware's own and the web proxy's trust only
// (WebProxySetup). Extracted, it was root's and securityd couldn't open it, so every trust edit failed (-50).
//
//   let file = try SystemEdits.Cydia.bootstrap(in: caches.appendingPathComponent("Jailbreak"), log: log)
//   let (line, root, mobile) = try SystemEdits.installCydia(m, bootstrap: file)

import CryptoKit
import Foundation

extension SystemEdits {
    public enum Cydia {
        static let source =
            "https://raw.githubusercontent.com/LukeZGD/Legacy-iOS-Kit/4b0a582f4d53e105be373b495734c8ed639fd634/resources/jailbreak/"
        /// The bootstrap, then what Legacy iOS Kit adds beside it: Substrate (cydiasubstrate.tar) and Cydia HTTPatch
        /// (cydiahttpatch.tar), and launchctl (launchctl.tar).
        static let files = [
            (name: "freeze.tar.gz", sha1: "c943e5ece72b7b71da589c22663a8f9b3b3d1190"),
            (name: "cydiasubstrate.tar", sha1: "264f47938acc09e6cc2890a3cc7c7988a6822da3"),
            (name: "cydiahttpatch.tar", sha1: "3a1302c6294fe290c6d52186dd4fe56cda7fd661"),
            (name: "launchctl.tar", sha1: "ee4ebb7d2ce6c8c3f7aee8a9c0b8f90d6cf11a1b")
        ]
        static let name = files[0].name, noStash = ".cydia_no_stash"
        static let metadata = "private/var/lib/cydia/metadata.plist"
        /// What isn't extracted: the bootstrap's trust store.
        static let excluded = "private/var/Keychains"
        /// Cydia's default third-party sources as they are reachable today (its Sources dictionary, keyed as
        /// CydiaAddSource keys them).
        static let sources = [
            "http://apt.thebigboss.org/repofiles/cydia/", "http://modmyi.saurik.com/",
            "http://zodttd.saurik.com/repo/cydia/"
        ]
        static let substrateMajors = 3...6
        /// The Startup job as the bootstrap has it, and where iOS 8's and later launchd takes it from: its jobs come from
        /// xpcd's cache (LaunchdCache), which has System's only.
        static let startup = "Library/LaunchDaemons/com.saurik.Cydia.Startup.plist", systemStartup = "System/" + startup
        static let executable = "Applications/Cydia.app/Cydia"
        static let stagedVar = "usr/local/share/qemu/jailbreak-var"
        static let springBoardPrefs = "private/var/mobile/Library/Preferences/com.apple.springboard.plist"
        static let patcyh = [
            "Library/MobileSubstrate/DynamicLibraries/patcyh.dylib",
            "Library/MobileSubstrate/DynamicLibraries/patcyh.plist", "usr/lib/libpatcyh.dylib",
            "private/var/lib/dpkg/info/com.saurik.patcyh.list", "private/var/lib/dpkg/info/com.saurik.patcyh.postrm",
            "private/var/lib/dpkg/info/com.saurik.patcyh.extrainst_"
        ]

        /// The bootstrap in `dir`, with the packages beside it, each downloaded there first when it is missing or
        /// other bytes.
        public static func bootstrap(
            in dir: URL,
            download: (URL, URL) throws -> Void = SourceFetch.download,
            log: (String) -> Void = { _ in }
        ) throws -> URL {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)  // host file
            for (name, sha1) in files {
                let file = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path),  // host file
                    try Preparer.digest(file, Insecure.SHA1()) == sha1
                {
                    continue
                }
                guard let url = URL(string: source + name) else { throw FirmwareError(.internal, "Cydia: \(name)") }
                let part = dir.appendingPathComponent("." + name + ".download")
                defer { try? FileManager.default.removeItem(at: part) }  // host file
                log("Cydia: \(url.absoluteString)")
                try download(url, part)
                let got = try Preparer.digest(part, Insecure.SHA1())
                guard got == sha1 else { throw FirmwareError(.shaMismatch, "Cydia: \(name) SHA-1 \(got), not \(sha1)") }
                try? FileManager.default.removeItem(at: file)  // host file
                try FileManager.default.moveItem(at: part, to: file)  // host file
            }
            return dir.appendingPathComponent(name)
        }
    }

    /// The jailbreak's files under /private/var (`paths`), on the prepared System volume `system` of a device whose Data
    /// is in use and out of the Mac's reach (StoppedVolumeEdit.jailbreak's A5 and A6 route): a copy of them in System,
    /// which Cydia's first-boot script copies over Data before anything else it does. SpringBoard's preferences are the
    /// device's own, so the one key it needs is a managed preference instead, and a SpringBoard that read its preferences
    /// before the script ran (the iPad 4's does) starts again.
    static func stageJailbreakVar(_ paths: [String], in system: URL) throws {
        let prefs = Cydia.springBoardPrefs
        let managed = "Managed Preferences/mobile/com.apple.springboard.plist"
        let volume = try HFSPlusVolume(system)
        var wanted = Set<String>()
        for path in paths where path != prefs {
            var at = path
            while at.count > "private/var".count, wanted.insert(at).inserted {
                at = (at as NSString).deletingLastPathComponent
            }
        }
        let items = try wanted.sorted().map { path in
            let record = try volume.record(at: path)
            return (
                path: Cydia.stagedVar + path.dropFirst("private/var".count), record,
                data: record.kind == .folder ? nil : try volume.contents(record)
            )
        }
        let writer = try HFSPlusWriter(system)
        do {
            writer.owner = (0, 0)
            try writer.makeDirectory(Cydia.stagedVar, mode: 0o755)
            for (path, record, data) in items {
                writer.owner = (record.uid, record.gid)
                if let data, record.isSymlink {
                    try writer.makeSymlink(path, to: String(decoding: data, as: UTF8.self))
                } else if let data {
                    try writer.put(data, at: path, mode: record.mode & 0o7777)
                } else {
                    try writer.makeDirectory(path, mode: record.mode & 0o7777)
                }
            }
            writer.owner = (0, 0)
            let key = Cydia.stagedVar + "/" + managed
            try writer.makeDirectory((key as NSString).deletingLastPathComponent, mode: 0o755)
            try writer.put(
                PropertyListSerialization.data(
                    fromPropertyList: ["SBShowNonDefaultSystemApps": true], format: .binary, options: 0),
                at: key, mode: 0o644)
            let script = "usr/libexec/cydia/startup"
            let line = "export PATH=$PATH:/usr/sbin:/usr/bin:/sbin:/bin\n"
            var startup = try String(decoding: writer.contents(at: script), as: UTF8.self)
            guard let r = startup.range(of: line) else { throw FirmwareError(.unsupported, "Cydia: \(script) differs") }
            startup.replaceSubrange(
                r,
                with: line
                    + "v=/\(Cydia.stagedVar)\nif [[ -d ${v} ]]; then cp -a ${v}/. /var/; rm -rf ${v}; killall cfprefsd SpringBoard; fi\n"
            )
            try writer.put(Data(startup.utf8), at: script, mode: 0o755)
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
    }

    /// What the jailbreak option leaves on the mounted system volume `m` (its data volume, if any, on private/var):
    /// afc2 (installAFC2) and Cydia with Substrate (installCydia from `bootstrap`). A preparation and a jailbreak of
    /// an existing device (StoppedVolumeEdit.jailbreak) both make these edits. `typeinBySubstrate` (the iPod touch 2G's
    /// guest helpers): it_typein, where the volume has it, loads into SpringBoard as a Substrate extension instead of
    /// through SpringBoard's DYLD_INSERT_LIBRARIES: 3.x hands that variable on to the apps SpringBoard launches, and
    /// cydo (Cydia's root helper) refuses a parent whose job has any DYLD_ variable, so Cydia could neither install
    /// nor link its sources. 2.x hands it on too, where it_typein's thread, in every program Cydia runs, also stops them
    /// from running another (execve's ENOTSUP); there is no Substrate there, so SpringBoard itself links it. Returns
    /// the log lines and the owners and modes to set, as installCydia's.
    static func installJailbreak(_ v: any VolumeFiles, bootstrap: URL, typeinBySubstrate: Bool) throws -> (
        afc2: String, cydia: String, root: [String], mobile: [String], modes: [(path: String, mode: UInt16)]
    ) {
        let afc2 = try installAFC2(v)
        let cydia = try installCydia(v, bootstrap: bootstrap)
        var root = afc2.root + cydia.root
        let typein = "usr/lib/it_typein.dylib"
        let major = majorVersion(v)
        // the kernel lets a jailbroken device's launchd mount / read-write (RootMountPatch), which dpkg needs
        if major >= 7 {
            try v.put(Data(fstabRW.utf8), at: fstab)
            root.append(fstab)
        }
        if typeinBySubstrate, major == 2 || Cydia.substrateMajors.contains(major), v.exists(typein) {
            try editSpringBoardJob(v) { env, _ in
                let libs = (env["DYLD_INSERT_LIBRARIES"] as? String ?? "").split(separator: ":").map(String.init)
                    .filter { $0 != "/" + typein }
                env["DYLD_INSERT_LIBRARIES"] = libs.isEmpty ? nil : libs.joined(separator: ":")
            }
            if major == 2 {
                let springBoard = N72Board.springBoard
                try v.put(
                    SideloadTools.linking(v.contents(at: springBoard), library: "/" + typein), at: springBoard,
                    mode: 0o755)
                return (afc2.line, cydia.line, root + [springBoard], cydia.mobile, cydia.modes)
            }
            let dir = "Library/MobileSubstrate/DynamicLibraries"
            try v.makeDirectory(dir)
            try v.remove(dir + "/it_typein.dylib")
            try v.makeSymlink(dir + "/it_typein.dylib", to: "/" + typein)
            try v.put(
                Data(#"{ Filter = { Bundles = ( "com.apple.springboard" ); }; }"#.utf8),
                at: dir + "/it_typein.plist",
                mode: 0o644
            )
            root += ["Library/MobileSubstrate", dir, dir + "/it_typein.dylib", dir + "/it_typein.plist"]
        }
        return (afc2.line, cydia.line, root, cydia.mobile, cydia.modes)
    }

    /// The bootstrap extracted into the mounted system volume `m`, keeping every file the firmware already has (tar
    /// -k). Returns the log line and the volume paths to make root's and mobile's: what it added, mobile's under
    /// /private/var/mobile, root's elsewhere (its symbolic links too, which tar replaces). `modes`: the set-user-ID
    /// and set-group-ID files it added (cydo, su, login, passwd) with their archive modes, which tar, not run as root,
    /// doesn't restore; the catalog takes them with the root owner (HFSPlusVolume.setOwner).
    static func installCydia(_ v: any VolumeFiles, bootstrap: URL) throws -> (
        line: String, root: [String], mobile: [String], modes: [(path: String, mode: UInt16)]
    ) {
        let exists = { (rel: String) in v.exists(rel) }
        let link = { (rel: String) in v.isSymlink(rel) }
        // Substrate on 3.x to 6.x, HTTPatch on 3.x, and launchctl, which dpkg refuses to run without, on a firmware
        // that has none (iOS 9)
        let major = majorVersion(v)
        let packages = [
            (Cydia.files[0].name, true), (Cydia.files[1].name, Cydia.substrateMajors.contains(major)),
            (Cydia.files[2].name, major == 3), (Cydia.files[3].name, !exists("bin/launchctl"))
        ].filter(\.1).map { bootstrap.deletingLastPathComponent().appendingPathComponent($0.0) }
        var entries: [String] = []
        var special: [(path: String, mode: UInt16)] = []
        for p in packages {
            entries += try tar(["-tf", p.path]).split(separator: "\n").map(Self.entryPath).filter {
                $0 != Cydia.excluded && !$0.hasPrefix(Cydia.excluded + "/")
            }
            for line in try tar(["-tvf", p.path]).split(separator: "\n") {
                if let entry = Self.specialMode(String(line)) { special.append(entry) }
            }
        }
        entries = entries.filter { !$0.isEmpty }
        let added = Set(entries.filter { !exists($0) })
        for p in packages { try v.extract(tar: p, excluding: [Cydia.excluded]) }
        guard exists(Cydia.executable) else {
            throw FirmwareError(.internal, "Cydia bootstrap: no Applications/Cydia.app/Cydia after extracting")
        }
        // Patcyh (a Substrate extension for lsd and installd, for iOS 8.3 and later) out, as Legacy iOS Kit takes
        // it out below 8.3: with Substrate it would load into installd beside AppSync. From 8.3 on Cydia's uikittools
        // depends on it, and APT would take both out with the first package installed; nothing loads it there.
        let version = v.plist(at: "System/Library/CoreServices/SystemVersion.plist")?["ProductVersion"] as? String
        let patcyh = (version ?? "").compare("8.3", options: .numeric) != .orderedAscending
        if !patcyh { for rel in Cydia.patcyh { try? v.remove(rel) } }
        for rel in ["private/var/lib/dpkg/status", "private/var/lib/dpkg/available"] where !patcyh {
            guard let text = (try? v.contents(at: rel)).flatMap({ String(data: $0, encoding: .utf8) }) else { continue }
            let kept = text.components(separatedBy: "\n\n").filter { !$0.hasPrefix("Package: com.saurik.patcyh\n") }
            try v.put(Data(kept.joined(separator: "\n\n").utf8), at: rel)
        }
        if !patcyh { entries.removeAll { Cydia.patcyh.contains($0) } }
        if major == 2 {
            try v.put(
                Activation.signed(cydiaForIPhoneOS2(v.contents(at: Cydia.executable))), at: Cydia.executable,
                mode: 0o755)
        }
        // iOS 10 gives every app a container's sandbox, where Cydia can't write its own files and quits, unless it says not
        if major >= 10 {
            guard let slice = MachO32.slice(try v.contents(at: Cydia.executable), arch: "armv6")?.image.b else {
                throw FirmwareError(.unsupported, "Cydia: no armv6 code")
            }
            try v.put(
                SideloadTools.granting("com.apple.private.security.no-container", to: Data(slice)),
                at: Cydia.executable, mode: 0o755)
        }
        // SpringBoard lists a system app outside its own set only with this key (the bootstrap's copy of the file
        // gives it, unless the firmware has the file already).
        let hadPrefs = exists(Cydia.springBoardPrefs)
        try seedSettings(v, Cydia.springBoardPrefs) { $0["SBShowNonDefaultSystemApps"] = true }
        // Cydia's first launch would otherwise stash /Applications, /usr/share and the rest onto the data volume
        // ("Preparing Filesystem", then exit) to free a stock-sized root; this root is grown, so no stash, as Legacy
        // iOS Kit's own restores mark it.
        try v.put(Data(), at: Cydia.noStash, mode: 0o644)
        // Its sources: read once by Cydia (as mobile), which keeps them in its preferences and removes the file.
        var sources: [String: Any] = [:]
        for uri in Cydia.sources {
            sources["deb:\(uri):stable"] = ["Type": "deb", "URI": uri, "Distribution": "stable", "Sections": ["main"]]
        }
        try v.makeDirectory((Cydia.metadata as NSString).deletingLastPathComponent)
        try v.put(
            PropertyListSerialization.data(
                fromPropertyList: ["Version": 1, "Sources": sources] as [String: Any],
                format: .xml,
                options: 0
            ),
            at: Cydia.metadata,
            mode: 0o644
        )
        var root: [String] = [Cydia.noStash, Cydia.metadata]
        if major >= 8 {
            try v.put(v.contents(at: Cydia.startup), at: Cydia.systemStartup, mode: 0o644)
            root.append(Cydia.systemStartup)
        }
        var mobile: [String] = []
        for rel in entries where added.contains(rel) || link(rel) {
            if rel.hasPrefix("private/var/mobile/") { mobile.append(rel) } else { root.append(rel) }
        }
        if !hadPrefs, !mobile.contains(Cydia.springBoardPrefs) { mobile.append(Cydia.springBoardPrefs) }
        // Under /private/var the data volume's copy keeps its own modes (only /private/var/local, a setgid folder).
        let modes = special.filter { added.contains($0.path) && !$0.path.hasPrefix("private/var/") }
        return (
            "Cydia: \(bootstrap.lastPathComponent), \(added.count) of \(entries.count) entries added", root, mobile,
            modes
        )
    }

    /// Cydia for iPhone OS 2, whose armv6 slice is the only one it runs, with three changes of the same length. Its pages
    /// (cydia.saurik.com) come over http, as 2.x's TLS can't reach them and there is no Substrate for Cydia HTTPatch,
    /// which does that on 3.x: the address is in three places, in two of them cut in fours and shuffled, so its `s://`
    /// becomes `://@`, an address with an empty user. And its regular expressions match from the start of a string:
    /// 1.1.30 passes ICU -1 for that, which 2.x's ICU refuses, so Cydia quit as it opened. And its lists' cells
    /// ask isHighlighted, which 2.x's have only as isSelected, so it quit at its first list. Not signed again yet.
    static func cydiaForIPhoneOS2(_ data: Data) throws -> Data {
        guard var slice = MachO32.slice(data, arch: "armv6")?.image.b else {
            throw FirmwareError(.unsupported, "Cydia: no armv6 code")
        }
        let addresses = ["https://cydia.saurik.com", "httpa.sas://cydiurik", "httpcydis://a.sa"].map {
            ($0, "s://", "://@")
        }
        .map { (Array($0.utf8), Array($0.replacingOccurrences(of: $1, with: $2).utf8)) }
        // ldr r0, [r5]; add r2, sp, #12; mvn r1, #0, then the call of uregex_matches; it becomes mov r1, #0
        let load: [UInt8] = [0x00, 0x00, 0x95, 0xE5, 0x0C, 0x20, 0x8D, 0xE2]
        let start = (load + [0x00, 0x10, 0xE0, 0xE3], load + [0x00, 0x10, 0xA0, 0xE3])
        let cell = (Array("\0isHighlighted\0".utf8), Array("\0isSelected\0\0\0\0".utf8))
        for (old, new) in addresses + [start, cell] {
            guard let at = slice.firstRange(of: old) else {
                throw FirmwareError(.unsupported, "Cydia: not the program known for iPhone OS 2")
            }
            slice.replaceSubrange(at, with: new)
        }
        return Data(slice)
    }

    /// A tar listing's member name as a volume path: no leading ./, no trailing /.
    static func entryPath(_ name: Substring) -> String {
        String(name.hasPrefix("./") ? name.dropFirst(2) : name).trimmingCharacters(in: ["/"])
    }

    /// A `tar -tv` line of a regular file with the set-user-ID or set-group-ID bit: its path and full permission
    /// bits ("-rwsr-sr-x  0 root wheel 133808 Feb 15  2017 ./usr/libexec/cydia/cydo" is 0o6755).
    static func specialMode(_ line: String) -> (path: String, mode: UInt16)? {
        let fields = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
        guard fields.count == 9, fields[0].count == 10, fields[0].first == "-" else { return nil }
        let p = Array(fields[0].dropFirst())
        var mode: UInt16 = 0
        for (i, c) in p.enumerated() where c != "-" && c != "S" && c != "T" {
            mode |= 1 << UInt16(8 - i)
        }
        if p[2] == "s" || p[2] == "S" { mode |= 0o4000 }
        if p[5] == "s" || p[5] == "S" { mode |= 0o2000 }
        guard mode & 0o6000 != 0 else { return nil }
        return (entryPath(fields[8]), mode)
    }

    /// /usr/bin/tar `args`; its stdout, or an error with its stderr.
    private static func tar(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = args
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw FirmwareError(.internal, "tar \(args.first ?? ""): \(String(decoding: errors, as: UTF8.self))")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
