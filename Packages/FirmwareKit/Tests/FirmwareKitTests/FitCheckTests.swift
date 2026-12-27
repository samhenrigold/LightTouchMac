import Foundation
import Testing
import ZipArchive

import enum HostRuntime.GuestPack

@testable import FirmwareKit

@Suite(.serialized, .detachesItsImages) struct FitCheckTests {
    @Test func trieReexports() {
        // (one byte before the trie) root: no info, children "_A" -> 10 and "_B" -> 15;
        // _A: flags 8 (re-export), ordinal 2, same name; _B: flags 0, address 4
        let b: [UInt8] =
            [0xEE] + [0x00, 0x02] + Array("_A".utf8) + [0, 10] + Array("_B".utf8) + [0, 15]
            + [0x03, 0x08, 0x02, 0x00, 0x00] + [0x02, 0x00, 0x04, 0x00]
        #expect(MachO32.trieReexports(b, at: 1, size: b.count - 1) == ["_A"])
        #expect(MachO32.trieReexports(b, at: 1, size: 3) == [])  // truncated: nothing, no crash
    }

    // MARK: AppSync

}
