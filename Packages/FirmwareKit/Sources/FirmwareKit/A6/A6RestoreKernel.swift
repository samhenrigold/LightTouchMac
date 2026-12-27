import Foundation

/// Compatibility needed only while formatting new A5/A6 media in the original
/// restore environment. Normal boot continues to use the original kernel.
public enum A6RestoreKernel {
    public static func prepare(
        _ original: Data, build: String,
        log: (String) -> Void = { _ in }
    ) throws -> Data {
        // 8.0 and 8.1's read_random answers no request over 512 bytes; the later 8.x's does, and takes these as well.
        guard A6RestoreCache.major(build: build) == 8 else { return original }
        func invalid(_ reason: String) -> FirmwareError {
            FirmwareError(.unsupported, "restore PRNG compatibility: " + reason)
        }
        guard let image = try? Image([UInt8](original)) else { throw invalid("not a kernel") }
        func word(_ position: Int) -> UInt32 { image.u32(position) }
        guard let random = readRandom(image) else { throw invalid("no read_random") }
        guard let load = image.kextLoadAddr(">com.apple.iokit.IOFlashStorage<"), let header = image.addrToOff(load),
            header + 28 <= original.count, word(header) == 0xfeed_face
        else { throw invalid("no IOFlashStorage") }
        // The kext, to the next one's header: its one pointer to read_random is its import.
        let end = stride(from: header + 4096, to: original.count - 4, by: 4096).first { word($0) == 0xfeed_face }
        let slots = stride(from: header, to: end ?? original.count - 4, by: 4).filter { word($0) == random | 1 }
        guard slots.count == 1, let slot = slots.first else { throw invalid("\(slots.count) read_random imports") }

        // Our Thumb wrapper, assembled from tools/a6/chunked-random.S. It
        // preserves r4-r7/LR and 8-byte stack alignment, makes <=512-byte
        // calls to the original read_random, and supports a short final call.
        // The final literal is taken from this firmware's original import.
        var wrapper = Data([
            0xf0, 0xb5, 0x81, 0xb0, 0x04, 0x46, 0x0d, 0x46,
            0x07, 0x4e, 0x00, 0x2d, 0x0a, 0xd0, 0x40, 0xf2,
            0x00, 0x27, 0xbd, 0x42, 0x38, 0xbf, 0x2f, 0x46,
            0x20, 0x46, 0x39, 0x46, 0xb0, 0x47, 0x3c, 0x44,
            0xed, 0x1b, 0xf2, 0xe7, 0x01, 0xb0, 0xf0, 0xbd
        ])
        wrapper.append(original.subdata(in: slot..<(slot + 4)))
        // In the zeros between the kext's load commands and its code.
        let cave = header + 0x600
        guard word(header + 20) + 28 <= 0x600, cave + wrapper.count <= original.count,
            original.subdata(in: cave..<(cave + wrapper.count)) == Data(count: wrapper.count)
        else { throw invalid("IOFlashStorage header padding is in use") }
        var result = original
        result.replaceSubrange(cave..<(cave + wrapper.count), with: wrapper)
        // Redirect only this kext's import, not the system PRNG entry point.
        result.replaceSubrange(slot..<(slot + 4), with: withUnsafeBytes(of: (load + 0x601).littleEndian) { Data($0) })
        log("temporary restore kernel: split IOFlashStorage random requests into native 512-byte calls")
        return result
    }

    /// The kernel's _read_random, from its symbol table.
    private static func readRandom(_ image: Image) -> UInt32? {
        let b = image.bytes
        var command = 28
        for _ in 0..<min(image.u32(16), 256) {
            guard command + 24 <= b.count else { return nil }
            if image.u32(command) == 2 {  // LC_SYMTAB
                let (symbols, count, strings) = (
                    Int(image.u32(command + 8)), Int(image.u32(command + 12)), Int(image.u32(command + 16))
                )
                guard symbols + 12 * count <= b.count else { return nil }
                let name = Array("_read_random\0".utf8)
                for at in stride(from: symbols, to: symbols + 12 * count, by: 12) {
                    let string = strings + Int(image.u32(at))
                    if string + name.count <= b.count, b[string..<(string + name.count)].elementsEqual(name) {
                        return image.u32(at + 8)
                    }
                }
                return nil
            }
            command += Int(image.u32(command + 4))
        }
        return nil
    }
}
