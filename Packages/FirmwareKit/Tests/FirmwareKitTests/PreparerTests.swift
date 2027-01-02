import CryptoKit
import Darwin
import Foundation
import Testing

@testable import FirmwareKit

/// The preparer contract's stream and cancel, through the built `firmwarekit` (skipped when it isn't built).
@Suite(.detachesItsImages) struct PreparerTests {
    static let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/debug/firmwarekit")

    static func object(_ line: some StringProtocol) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    }

    @Test func errorCodes() {
        func code(_ e: Error) -> String? {
            if case .error(let c, _, _) = Preparer.errorEvent(e) { return c }
            return nil
        }
        #expect(code(FirmwareError(.activationFailed, "x")) == "activation_failed")
        #expect(code(ActivationFailure("x")) == "activation_failed")
        #expect(code(FirmwareError(.oneshotFailed, "x")) == "oneshot_failed")
        #expect(code(FirmwareError(.internal, "write: No space left on device")) == "disk_full")
        #expect(code(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))) == "disk_full")
        #expect(code(CocoaError(.fileWriteOutOfSpace)) == "disk_full")
        #expect(code(CocoaError(.fileNoSuchFile)) == "internal")
        // A required piece that doesn't fit names itself in the event, for the app's plain words.
        let log = FitCheck.Log()
        #expect(throws: FirmwareError.self) {
            try log.check(FitCheck.Fit("OpenGLES front end (contrib/gles-public)", fits: false, "x"), required: true)
        }
        do {
            try log.check(FitCheck.Fit("OpenGLES front end (contrib/gles-public)", fits: false, "x"), required: true)
        } catch {
            let line = Self.object(Preparer.errorEvent(error).json)
            #expect(
                line?["code"] as? String == "unsupported"
                    && line?["piece"] as? String == "OpenGLES front end (contrib/gles-public)"
            )
        }
        #expect(Self.object(Preparer.errorEvent(FirmwareError(.unsupported, "x")).json)?["piece"] == nil)
    }

    /// Cancel's process sweep: a grandchild is found and stopped.
    @Test func terminatesDescendants() async throws {
        // Spawned and reaped here rather than through Process, whose waitUntilExit once missed the exit under load and hung the plan.
        var sh: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] =
            ["/bin/sh", "-c", "sleep 600 & wait"].map { (s: String) in strdup(s) } + [nil]
        defer { for arg in argv { free(arg) } }
        try #require(posix_spawn(&sh, "/bin/sh", nil, nil, argv, environ) == 0)
        var reaped = false
        defer {
            if !reaped {
                kill(sh, SIGKILL)
                waitpid(sh, nil, 0)
            }
        }
        var kids: [pid_t] = []
        for _ in 0..<100 where kids.isEmpty {
            usleep(20_000)
            kids = Preparer.descendants(of: sh)
        }
        #expect(kids.count == 1)
        let t0 = Date()
        await Preparer.terminateDescendants(of: sh, grace: 1)
        // Its `wait` returns once sleep is gone: 60 s is well short of sleep's 600, and at load 100 or more a shell
        // has taken over 10 s to be scheduled and exit.
        while !reaped, Date().timeIntervalSince(t0) < 60 {
            reaped = waitpid(sh, nil, WNOHANG) == sh
            if !reaped { usleep(20_000) }
        }
        #expect(reaped)
        #expect(kids.allSatisfy { kill($0, 0) != 0 })
    }

    /// A CLOEXEC descriptor whose parent number already equals its child number (e.g. N72Keybag's gdbstub listener on
    /// fd 5) must stay open in the child under POSIX_SPAWN_CLOEXEC_DEFAULT.
    @Test func spawnInheritsCloexecDescriptorAtItsOwnNumber() throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0)
        let out = Pipe()
        let pid = try Preparer.spawn(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "ls /dev/fd/\(fd) >/dev/null 2>&1"],
            stdin: nil,
            stdout: out.fileHandleForWriting.fileDescriptor,
            inherit: [fd: fd]
        )
        try? out.fileHandleForWriting.close()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        #expect(status == 0)
    }

    struct Run {
        var lines: [[String: Any]]
        var status: Int32
        var staging: URL
    }

    /// The emulator's machines as LightTouchDevice lists them.
    static let machines = URL(fileURLWithPath: #filePath)
        .appendingPathComponent("../../../../../tests/fixtures/machines.json").standardized

    /// Runs `firmwarekit create` on `ipsw` with the 7B500 entry; `whileRunning` gets the process after the first stdout bytes.
    /// The helper is a stand-in that only lists the machines (machines.json): the K48 board's check asks the helper for
    /// the iPad's machine before the plan begins, and nothing here gets as far as booting it.
    static func create(_ dir: URL, ipsw: URL, extra: [String] = [], whileRunning: ((Process) -> Void)? = nil) throws
        -> Run
    {
        let entry = dir.appendingPathComponent("entry.json")
        let staging = dir.appendingPathComponent("staging")
        let helper = dir.appendingPathComponent("LightTouchDevice")
        try JSONEncoder().encode(try Oracle.entry("k48ap-7B500")).write(to: entry)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '{\"machines\":'\ncat '\(machines.path)'\nprintf '}'\n".write(
            to: helper,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let p = Process()
        let out = Pipe()
        p.executableURL = cli
        p.arguments =
            [
                "create", "--entry", entry.path, "--ipsw", ipsw.path, "--out", staging.path, "--helper", helper.path,
                "--guest-tools", dir.path
            ] + extra
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        var data = Data()
        if let whileRunning {
            while !String(decoding: data, as: UTF8.self).contains("\"index\":1") {
                let d = out.fileHandleForReading.availableData
                if d.isEmpty { break }
                data += d
            }
            whileRunning(p)
        }
        data += out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\n").map { Self.object($0) }
        #expect(lines.allSatisfy { $0 != nil }, "stdout is JSON Lines only: \(text)")
        return Run(lines: lines.compactMap { $0 }, status: p.terminationStatus, staging: staging)
    }

    /// Hashing sparse NAND banks concurrently keeps resident memory bounded instead of accumulating autoreleased
    /// FileHandle chunks (which OOM-killed firmwarekit on 8 GB Macs during n42ap's 17.9 GB PPN store hashing).
    @Test func nandListingStaysBoundedInMemory() throws {
        func residentBytes() -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? info.resident_size : 0
        }
        try Oracle.withTemp { dir in
            let fileBytes = 512 << 20
            let names = ["bus0-ce0.pages", "bus1-ce0.pages"]
            for name in names {
                let url = dir.appendingPathComponent(name)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                #expect(truncate(url.path, off_t(fileBytes)) == 0)
            }
            var expected = SHA256()
            let zeros = Data(count: 1 << 20)
            for _ in 0..<(fileBytes / zeros.count) { expected.update(data: zeros) }
            let zeroHash = expected.finalize().hexString
            // Measure across three back-to-back passes and take the minimum growth so unrelated parallel test suites
            // allocating in the same process cannot cause a false failure, while an autorelease leak grows every pass.
            var minGrowth = UInt64.max
            for _ in 0..<3 {
                let total = ByteCount(total: fileBytes * names.count)
                let before = residentBytes()
                let result = try Preparer.nandListing(dir, files: names, count: total.add)
                let after = residentBytes()
                #expect(result.files["bus0-ce0.pages"] == zeroHash)
                #expect(result.files["bus1-ce0.pages"] == zeroHash)
                #expect(total.fraction == 1)
                minGrowth = min(minGrowth, after > before ? after - before : 0)
            }
            #expect(minGrowth < 256 << 20, "RSS grew by at least \(minGrowth / (1 << 20)) MiB per 1 GiB hash pass")
        }
    }

}
