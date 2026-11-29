// N72Keybag: the iPod's 4.x data-protection one-shot (qemu-ios imgtools/ipod2g_keybag.py). Effaceable storage
// (in NOR, through nor-rw) and the system keybag (on disk0s1, in a NAND overlay), made the way a restore makes
// them: the IPSW's own Update ramdisk with it_keybag as restored_external, booted as md0.
//
// Everything iBoot loads is a signed img3, so the ramdisk cannot come through iBoot. iBoot boots the device
// normally, and at the kernel's entry (LC_UNIXTHREAD pc, MMU off) this
// stages what iBoot's restore path would have, over the helper's gdbstub: the ramdisk at topOfKernelData, a
// chosen/memory-map RAMDisk (pa, len) in a spare MemoryMapReserved slot, an empty chosen/root-matching, and
// topOfKernelData past the ramdisk and the one-shot command line. The 4.x DeviceTree's secure-root-prefix "md" makes md0 a SecureRoot.
// The guest writes nand/ in place (an image store; its pages land at their logical homes) and the written NOR
// replaces nor.bin. The boot uses the recipe's aes-uid, as the device's own boots do (the keybag's keys are
// UID-derived, and iBoot unwraps the NOR's SHSH with a UID-derived key).

import BinaryParsing
import Foundation
import HostRuntime

enum N72Keybag {
    /// The host stages these with the ramdisk at the paused kernel handoff.
    static let bootArgs = "rd=md0 serial=3 debug=0x8 -v amfi_allow_any_signature=1 cs_enforcement_disable=1"
    static let physBase: UInt32 = 0x0800_0000, cmdlineOffset = 0x38, cmdlineLength = 256

    /// `out` holds nand/, nor.bin, iBoot.bin and gid-blobs.bin (writable); `dec` the decrypt cache (the kernelcache);
    /// `ramdisk` the decrypted restore ramdisk to boot (this build's, or a sibling's: Recipe.keybagRamdisk).
    nonisolated(nonsending) static func run(
        out: URL,
        dec: URL,
        ramdisk: URL,
        itKeybag: URL,
        bootrom: URL,
        helper: URL,
        work: URL,
        log: (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let rd = try await Preparer.ramdiskWithHelper(ramdisk, helper: itKeybag, work: work)
        let nor = work.appendingPathComponent("nor.rw")
        let serial = work.appendingPathComponent("keybag.log")
        try fm.copyItem(at: out.appendingPathComponent("nor.bin"), to: nor)
        chmod(nor.path, 0o644)
        // The stub on a Unix socket only this user reaches (HostRuntime.DebugPort), named before QEMU binds it: no
        // free-port pick to race, nothing on TCP.
        let socket = DebugPort.socketPath("keybag")
        defer { unlink(socket) }
        // A sandboxed helper can't bind there: this process does, and QEMU accepts on the listener as fd 5.
        var listener: Int32?
        if HelperSandbox.isSandboxed(helper) {
            guard let fd = DebugPort.listen(at: socket) else {
                throw FirmwareError(.oneshotFailed, "can't listen at \(socket): \(String(cString: strerror(errno)))")
            }
            listener = fd
        }
        defer { listener.map { _ = close($0) } }
        let file = { (n: String) in Preparer.esc(out.appendingPathComponent(n)) }
        Machines.helper = helper
        guard let hardware = HostRuntime.Board.n72.hardware else {
            throw FirmwareError(.internal, "\(helper.lastPathComponent)'s emulator library has no machine for n72ap")
        }
        let machine =
            [
                "\(hardware.machine),bootrom=\(Preparer.esc(bootrom))", "nand=\(file("nand"))",
                "nor=\(file("nor.bin"))",
                "nor-rw=\(Preparer.esc(nor))", "direct-iboot=\(file("iBoot.bin"))",
                "gid-blobs=\(file("gid-blobs.bin"))", "boot-args="
            ]
            .joined(separator: ",") + BootRecipe.options(N72Board.machine)
        let argv =
            [
                "LightTouchDevice", "-M", machine, "-m", "128M", "-display", "none", "-audio", "driver=none",
                "-monitor",
                "none",
                "-serial", "file:\(serial.path)"
            ] + (listener == nil ? DebugPort.arguments(socket: socket) : DebugPort.listenerArguments(fd: 5)) + ["-S"]
        let kc = try Data(contentsOf: dec.appendingPathComponent("kernelcache.mach"))
        let image = try Data(contentsOf: rd)
        final class Note: @unchecked Sendable { var text = "" }
        let note = Note()
        let (r, text) = try Preparer.oneshot(
            helper,
            argv: argv,
            machine: hardware.machine,
            serial: serial,
            stop: "panic(",
            timeout: 300,
            work: work,
            // the base being built (its NAND is booted in place), and the SecureROM's folder
            grants: [.init(out, .readWrite), .init(bootrom.deletingLastPathComponent(), .read)],
            inherit: listener.map { [5: $0] } ?? [:],
            log: log
        ) {
            note.text = try handoff(GDBRemote(socket: socket), kernelcache: kc, ramdisk: image)
        }
        log(note.text)
        for line in text.split(separator: "\n") where line.contains("it_keybag:") {
            log(line.trimmingCharacters(in: .whitespaces))
        }
        guard text.contains(Preparer.keybagDone) else {
            let why =
                text.split(separator: "\n").first { $0.contains("panic(") }.map { String($0.prefix(160)) }
                ?? (r.exited ? "halted without the keybag" : "no halt")
            throw FirmwareError(.oneshotFailed, "keybag boot: \(why) after \(Int(r.seconds)) s")
        }
        let written = try Data(contentsOf: nor)
        guard written != (try Data(contentsOf: out.appendingPathComponent("nor.bin"))) else {
            throw FirmwareError(.oneshotFailed, "keybag boot: NOR unchanged, effaceable was not written")
        }
        try written.write(to: out.appendingPathComponent("nor.bin"))
        for u in [rd, nor, serial] { try? fm.removeItem(at: u) }
        log("keybag boot: effaceable in nor.bin, the system keybag in nand/")
    }

    /// (entry pc, link base): LC_UNIXTHREAD's pc and __TEXT's vmaddr top nibble.
    static func kernelEntry(_ d: Data) throws -> (pc: UInt32, base: UInt32) {
        let kernel = try MachO(d)
        guard let pc = kernel.load.entry, let text = kernel.segments.last(where: { $0.name == "__TEXT" }) else {
            throw FirmwareError(.unsupported, "no LC_UNIXTHREAD / __TEXT in the kernelcache")
        }
        return (pc, text.vmaddr & 0xF000_0000)
    }

    /// ipod2g_keybag.add_ramdisk: a RAMDisk memory-map entry in the first spare reserved slot, no root-matching.
    static func addRamdisk(_ blob: Data, pa: UInt32, length: UInt32) throws -> Data {
        var dt = try DeviceTree(blob)
        guard
            let spare = dt.props["chosen/memory-map"]?.keys.filter({ $0.hasPrefix("MemoryMapReserved-") }).sorted()
                .first
        else {
            throw FirmwareError(.unsupported, "no spare chosen/memory-map slot")
        }
        try dt.rename("chosen/memory-map", spare, "RAMDisk")
        try dt.set("chosen/memory-map", "RAMDisk", .words([pa, length]))
        try dt.set("chosen", "root-matching", .bytes(Data()))
        guard dt.data.count == blob.count else { throw FirmwareError(.internal, "DeviceTree changed size") }
        return dt.data
    }

    /// Where the ramdisk goes from the boot_args iBoot left in guest memory (revision, version, then virtBase,
    /// physBase, memSize, topOfKernelData, …, deviceTreeP at 0x30 and its length): the page after topOfKernelData,
    /// the new top past it, and the device tree's physical address. The guest's words are checked: a ramdisk that
    /// would run past memory, or a device tree below the kernel's base, is refused rather than wrapped.
    static func ramdiskPlace(bootArgs args: Data, at ba: UInt32, base: UInt32, ramdisk: Int) throws
        -> (rdPA: UInt32, newTop: UInt32, top: UInt32, dtPA: UInt32, dtLength: UInt32)
    {
        let (rev, virt, phys, mem, top, dtp, dtlen) = try parsing(args, "boot_args at 0x\(String(ba, radix: 16))") {
            s in
            let rev = try UInt16(parsingLittleEndian: &s)
            try s.seek(toAbsoluteOffset: 4)
            let words = try [UInt32](parsing: &s, count: 4) { try UInt32(parsingLittleEndian: &$0) }
            try s.seek(toAbsoluteOffset: 0x30)
            return (
                rev, words[0], words[1], words[2], words[3], try UInt32(parsingLittleEndian: &s),
                try UInt32(parsingLittleEndian: &s)
            )
        }
        guard rev == 1, phys == physBase, virt == base else {
            throw FirmwareError(.oneshotFailed, "unexpected boot_args at 0x\(String(ba, radix: 16))")
        }
        let rdPA = (UInt64(top) + 0xFFF) & ~0xFFF
        let newTop = (rdPA + UInt64(ramdisk) + 0x3FFF) & ~0x3FFF
        guard newTop < UInt64(phys) + UInt64(mem), let rd = UInt32(exactly: rdPA), let new = UInt32(exactly: newTop)
        else { throw FirmwareError(.oneshotFailed, "the ramdisk does not fit below memSize") }
        guard dtp >= virt, let dtPA = UInt32(exactly: UInt64(dtp - virt) + UInt64(phys)) else {
            throw FirmwareError(
                .oneshotFailed, "boot_args' device tree at 0x\(String(dtp, radix: 16)) is below the kernel")
        }
        return (rd, new, top, dtPA, dtlen)
    }

    /// Stop at the kernel's entry and give it the ramdisk the way iBoot's restore path does.
    static func handoff(_ gdb: GDBRemote, kernelcache: Data, ramdisk: Data) throws -> String {
        let (pc, base) = try kernelEntry(kernelcache)
        let entry = pc &- base &+ physBase
        guard try gdb.command(String(format: "Z0,%x,4", entry)) == "OK" else {
            throw FirmwareError(.oneshotFailed, "gdbstub refused the breakpoint")
        }
        let stop = try gdb.command("c")
        let regs = try gdb.registers()
        guard stop.hasPrefix("T"), regs[15] == entry else {
            throw FirmwareError(
                .oneshotFailed,
                "keybag boot did not stop at the kernel entry: \(stop) pc=\(String(regs[15], radix: 16))"
            )
        }
        _ = try gdb.command(String(format: "z0,%x,4", entry))
        let ba = regs[0]
        var args = try gdb.read(ba, 0x138)
        let (rdPA, newTop, top, dtPA, dtlen) = try Self.ramdiskPlace(
            bootArgs: args, at: ba, base: base, ramdisk: ramdisk.count)
        try gdb.write(dtPA, try addRamdisk(try gdb.read(dtPA, Int(dtlen)), pa: rdPA, length: UInt32(ramdisk.count)))
        try gdb.write(rdPA, ramdisk)
        var command = Data(bootArgs.utf8)
        guard command.count < cmdlineLength else {
            throw FirmwareError(.internal, "keybag command line exceeds boot_args capacity")
        }
        command.append(Data(repeating: 0, count: cmdlineLength - command.count))
        args.replaceSubrange(cmdlineOffset..<cmdlineOffset + cmdlineLength, with: command)
        withUnsafeBytes(of: newTop.littleEndian) { args.replaceSubrange(0x10..<0x14, with: $0) }
        try gdb.write(ba, args)
        try gdb.send("c")
        return String(
            format: "keybag boot: ramdisk %d bytes at 0x%08x, topOfKernelData 0x%08x -> 0x%08x, [%@]",
            ramdisk.count,
            rdPA,
            top,
            newTop,
            bootArgs
        )
    }
}

/// Just enough of the gdb remote protocol (QEMU's gdbstub): breakpoints, registers, memory, continue.
final class GDBRemote {
    let fd: Int32
    var buffer: [UInt8] = []

    /// Connects to the stub's Unix socket (in the user's own 0700 temporary directory, which no sandboxed helper
    /// reaches), retrying for up to 10 s while the helper starts QEMU.
    init(socket path: String) throws {
        #if os(Windows)
            throw FirmwareError(.oneshotFailed, "gdbstub Unix socket is not yet supported on Windows")
        #else
            var a = sockaddr_un()
            a.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else {
                throw FirmwareError(.internal, "gdbstub socket path too long: \(path)")
            }
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
            #if canImport(Darwin)
                a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            #endif
            for _ in 0..<100 {
                #if canImport(Darwin)
                    let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                #else
                    let s = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
                #endif
                let ok = withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                    }
                }
                if ok {
                    var tv = timeval(tv_sec: 120, tv_usec: 0)  // `c` waits for iBoot to reach the kernel
                    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    fd = s
                    return
                }
                close(s)
                usleep(100_000)
            }
            throw FirmwareError(.oneshotFailed, "no gdbstub at \(path)")
        #endif
    }

    deinit { close(fd) }

    func send(_ text: String) throws { try send(bytes: Array(text.utf8)) }

    func send(bytes body: [UInt8]) throws {
        #if os(Windows)
            throw FirmwareError(.oneshotFailed, "gdbstub send unsupported on Windows")
        #else
            let packet =
                Array("$".utf8) + body + Array(String(format: "#%02x", body.reduce(0) { ($0 + Int($1)) & 0xFF }).utf8)
            #if canImport(Darwin)
                let sent = packet.withUnsafeBytes({ Darwin.send(fd, $0.baseAddress, $0.count, 0) })
            #else
                let sent = packet.withUnsafeBytes({ Glibc.send(fd, $0.baseAddress, $0.count, 0) })
            #endif
            guard sent == packet.count else {
                throw FirmwareError(.oneshotFailed, "gdbstub send failed")
            }
        #endif
    }

    func receive() throws -> String {
        #if os(Windows)
            throw FirmwareError(.oneshotFailed, "gdbstub receive unsupported on Windows")
        #else
            while true {
                if let i = buffer.firstIndex(of: UInt8(ascii: "$")),
                    let j = buffer[i...].firstIndex(of: UInt8(ascii: "#")),
                    buffer.count >= j + 3
                {
                    let data = String(decoding: buffer[(i + 1)..<j], as: UTF8.self)
                    buffer.removeFirst(j + 3)
                    #if canImport(Darwin)
                        _ = Darwin.send(fd, "+", 1, 0)
                    #else
                        _ = Glibc.send(fd, "+", 1, 0)
                    #endif
                    return data
                }
                var chunk = [UInt8](repeating: 0, count: 65536)
                let n = recv(fd, &chunk, chunk.count, 0)
                guard n > 0 else { throw FirmwareError(.oneshotFailed, "gdbstub closed") }
                buffer += chunk.prefix(n)
            }
        #endif
    }

    func command(_ text: String) throws -> String {
        try send(text)
        return try receive()
    }
    func command(bytes: [UInt8]) throws -> String {
        try send(bytes: bytes)
        return try receive()
    }

    func registers() throws -> [UInt32] {
        let g = Array(try command("g").utf8)
        guard g.count >= 128 else { throw FirmwareError(.oneshotFailed, "short register reply") }
        return (0..<16).map { i in
            let bytes = Self.unhex(g[(i * 8)..<(i * 8 + 8)])
            return UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        }
    }

    func read(_ address: UInt32, _ count: Int) throws -> Data {
        var out = Data()
        while out.count < count {
            let k = min(0x800, count - out.count)
            let r = Array(try command(String(format: "m%x,%x", address + UInt32(out.count), k)).utf8)
            guard r.count == 2 * k else {
                throw FirmwareError(
                    .oneshotFailed,
                    "gdb read at 0x\(String(address, radix: 16)): \(String(decoding: r.prefix(8), as: UTF8.self))"
                )
            }
            out += Self.unhex(r[...])
        }
        return out
    }

    /// In 1 KiB packets: QEMU's packet buffer is 4 KiB of hex.
    func write(_ address: UInt32, _ data: Data) throws {
        let b = [UInt8](data)
        for off in stride(from: 0, to: b.count, by: 0x400) {
            let part = b[off..<min(off + 0x400, b.count)]
            var packet = Array(String(format: "M%x,%x:", address + UInt32(off), part.count).utf8)
            for x in part {
                packet.append(Self.digits[Int(x >> 4)])
                packet.append(Self.digits[Int(x & 15)])
            }
            let r = try command(bytes: packet)
            guard r == "OK" else {
                throw FirmwareError(.oneshotFailed, "gdb write at 0x\(String(address + UInt32(off), radix: 16)): \(r)")
            }
        }
    }

    static let digits = Array("0123456789abcdef".utf8)

    static func unhex(_ s: ArraySlice<UInt8>) -> [UInt8] {
        func v(_ c: UInt8) -> UInt8 { c >= 97 ? c - 87 : c >= 65 ? c - 55 : c - 48 }
        return stride(from: s.startIndex, to: s.endIndex - 1, by: 2).map { v(s[$0]) << 4 | v(s[$0 + 1]) }
    }
}
