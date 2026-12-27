import CryptoKit
import Foundation
import Testing

@testable import FirmwareKit

struct SideloadInsertionTests {
    private func fixture(nonempty: Bool = false) -> Data {
        var b = ActivationTests.syntheticMachO()
        func word(_ offset: Int, _ value: UInt32) {
            for i in 0..<4 { b[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        func name(_ offset: Int, _ value: String) {
            let raw = Array(value.utf8)
            b.replaceSubrange(offset..<(offset + raw.count), with: raw)
        }
        word(4, 12)
        word(8, 9)
        word(16, 2)
        word(20, 140)
        word(44, 1)
        word(48, 124)
        name(52, "__RESTRICT")
        word(92, 1)
        name(100, "__restrict")
        name(116, "__RESTRICT")
        if nonempty { word(136, 1) }
        return Data(b)
    }

    @Test func removesOnlyTheEmptyMarkerAndKeepsSigningMetadata() throws {
        let before = fixture()
        let after = try SideloadTools.installationServiceAllowingHelper(before)
        #expect(before.count == after.count)
        #expect(String(decoding: after[100..<114], as: UTF8.self) == "__qemu_appsync")
        #expect(after[0..<100] == before[0..<100])
        #expect(after[116..<256] == before[116..<256])
        #expect(after[364..<380] == before[364..<380])  // original entitlement blob
        #expect(
            after[(ActivationTests.cd + 52)..<(ActivationTests.cd + 72)]
                == Data(Insecure.SHA1.hash(data: after[0..<256])))
        #expect(try SideloadTools.installationServiceAllowingHelper(after) == after)
    }

    @Test func preservesUnrestrictedServicesAndRejectsNonemptyMarkers() throws {
        var unrestricted = fixture()
        unrestricted[100] = Character("x").asciiValue!
        #expect(try SideloadTools.installationServiceAllowingHelper(unrestricted) == unrestricted)
        #expect(throws: FirmwareError.self) {
            try SideloadTools.installationServiceAllowingHelper(fixture(nonempty: true))
        }
        #expect(throws: FirmwareError.self) {
            try SideloadTools.installationServiceAllowingHelper(Data([0, 1, 2]))
        }
    }

    @Test func linksTheHelperInTheHeaderPaddingAndSignsAgain() throws {
        var bytes = ActivationTests.syntheticMachO()
        bytes[4] = 12  // CPU_TYPE_ARM
        let before = Data(bytes)
        let after = try SideloadTools.installationServiceLinking(before, library: "/usr/lib/libappsync.dylib")
        func word(_ offset: Int) -> Int { (0..<4).reduce(0) { $0 | Int(after[offset + $1]) << ($1 * 8) } }
        #expect(word(16) == 2 && word(20) == 16 + 52)
        #expect(word(44) == 0xC && word(48) == 52 && word(52) == 24)
        #expect(String(decoding: after[68..<93], as: UTF8.self) == "/usr/lib/libappsync.dylib" && after[93] == 0)
        #expect(after.count == before.count && after[256...] != before[256...])
        #expect(
            after[(ActivationTests.cd + 52)..<(ActivationTests.cd + 72)]
                == Data(Insecure.SHA1.hash(data: after[0..<256])))
        #expect(try SideloadTools.installationServiceLinking(after, library: "/usr/lib/libappsync.dylib") == after)
    }

    @Test func refusesToLinkOverHeaderBytesInUse() throws {
        var bytes = ActivationTests.syntheticMachO()
        bytes[4] = 12
        bytes[90] = 1
        #expect(throws: FirmwareError.self) {
            try SideloadTools.installationServiceLinking(Data(bytes), library: "/usr/lib/libappsync.dylib")
        }
    }
}
