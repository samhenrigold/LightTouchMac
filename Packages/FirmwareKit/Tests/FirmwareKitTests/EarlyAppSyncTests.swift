import Foundation
import Testing

@testable import FirmwareKit

struct EarlyAppSyncTests {
    @Test func refusesModernLoaderCommands() throws {
        try Oracle.withTemp { root in
            var bytes = Data(count: 28 + 48)
            func put(_ offset: Int, _ value: UInt32) {
                for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
            }
            put(0, 0xfeed_face)
            put(4, 12)
            put(8, 6)
            put(12, 6)
            put(16, 1)
            put(20, 48)
            put(28, 0x8000_0022)
            put(32, 48)
            let target = root.appendingPathComponent("modern.dylib")
            try bytes.write(to: target)
            #expect(MachOSignature.earlyARMProblem(target)?.contains("newer dyld") == true)
        }
    }
}
