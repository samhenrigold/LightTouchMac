import Foundation
import Testing

@testable import FirmwareKit

/// The n45 (iPod touch 1G) pieces against devos50's public n45ap_v1 set, which is built from the 3A101a IPSW
/// (~/Developer/qemu-ios-files/ipod1g: nor_n45ap.bin, iboot_204_n45ap.bin, the IPSW). Skips when absent.
@Suite(.detachesItsImages) struct N45Tests {
    static let files = Oracle.path("Developer/qemu-ios-files/ipod1g")
    static let ipsw = files.appendingPathComponent("iPod1,1_1.1_3A101a_Restore.ipsw")
    static var available: Bool { Oracle.exists(ipsw) && Oracle.exists(files.appendingPathComponent("nor_n45ap.bin")) }
    static let prefix = "Firmware/all_flash/all_flash.n45ap.production/"

    /// generate_nor.c's SysCfg values, so the whole 1 MiB compares.
    static let devos50 = UnitIdentity(fields: [
        ("model-number", .string("MA623")), ("region-info", .string("B/LL")),
        ("serial-number", .string("ABCDEFG")), ("battery-serial", .string("690476146348"))
    ])

    /// iBoot-204 fills arm-io/sdio's local-mac-address only from nvram wifiaddr (its SysCfg fallback returns 0):
    /// the NOR's nvram carries the identity's Wi-Fi MAC, and none when the identity has none (devos50's set).
    @Test func nvramCarriesTheWiFiMAC() throws {
        var body = Data(count: IMG2.headerSize + 16)
        body[0x10] = 16
        let images = Dictionary(uniqueKeysWithValues: N45NOR.order.map { ($0, body) })
        let id = try UnitIdentity.synthesizeIPod(
            seed: "n45-nvram",
            modelNumber: "MA623",
            regionInfo: "LL/A",
            bluetooth: false
        )
        let nvram = { (nor: Data) in String(decoding: nor[N45NOR.nvram + 0x30..<N45NOR.nvram + 0x830], as: UTF8.self) }
        let text = nvram(try N45NOR.build(identity: id, images: images))
        #expect(text.contains("\0wifiaddr=\(id["wifi-mac"]!.uppercased())\0") && !text.contains("btaddr"))
        #expect(!nvram(try N45NOR.build(identity: Self.devos50, images: images)).contains("wifiaddr"))
    }

    @Test func theModemIsTheOneLockdowndAsksFor() {
        let text = Data(("\0Zero length IMSI\0" + "04.02.13_G\0lookup_baseband_info\0").utf8)
        #expect(N45Board.requiredModem(lockdownd: Data([0xff, 0xfe]) + text) == "04.02.13_G")
        #expect(N45Board.requiredModem(lockdownd: Data("\0A 04.02.13_G modem\0".utf8)) == nil)
    }

    /// From 2.0 the iBoot keeps only 'C00\0' and ORs in its security epoch: C004, then C005. A C00N literal still wins.
    @Test func nandSignatureOfTheImg3IBoot() throws {
        var b = [UInt8](repeating: 0, count: 64)
        b.replaceSubrange(16..<20, with: [0x00, 0x30, 0x30, 0x43])
        #expect(try N45NAND.filID(iBoot: Data(b), epoch: 4) == 0x4330_3034)
        #expect(try N45NAND.filID(iBoot: Data(b), epoch: 5) == 0x4330_3035)
        #expect(throws: FirmwareError.self) { try N45NAND.filID(iBoot: Data(b)) }
        b.replaceSubrange(32..<36, with: [0x33, 0x30, 0x30, 0x43])
        #expect(try N45NAND.filID(iBoot: Data(b), epoch: 4) == 0x4330_3033)
    }

    @Test func nandSignatureMetadataAndRejection() throws {
        #expect(throws: FirmwareError.self) { try N45NAND.filID(iBoot: Data(count: 64)) }
        let c2 = N45NAND.metadataPages(fsPages: 100, filID: 0x4330_3032)
        let c3 = N45NAND.metadataPages(fsPages: 100, filID: 0x4330_3033)
        let page0 = N45NAND.Page(bank: 0, page: 0)
        #expect(c2.keys == c3.keys && c2.filter { $0.key != page0 }.allSatisfy { c3[$0.key] == $0.value })
        #expect(
            Array(c2[page0]![0..<4]) == [0x32, 0x30, 0x30, 0x43]
                && Array(c3[page0]![0..<4]) == [0x33, 0x30, 0x30, 0x43]
        )
    }

    /// The 1.x root's journal is placed before the mount, so what the host writes on the mount and removes before
    /// unmounting doesn't move it: here a block of fseventsd's event log, which fseventsd writes before the recipe's
    /// edits on some hosts and runs and not on others. Journaled by `diskutil enableJournal` on the mount, the journal
    /// came after that block and moved with it.
    @Test func theRootJournalStaysWhereItIsWhateverTheHostWritesOnTheMount() async throws {
        try await Oracle.withTemp { dir in
            var journals: [Int?] = []
            for junk in [false, true] {
                let image = dir.appendingPathComponent("root-\(junk).img")
                try HFSPlusWriter.makeHFS(image, size: 64 << 20, name: "Root", journaled: false)
                try await N45Board.withJournaledRoot(image, at: dir.appendingPathComponent("mnt"), date: 0) { v in
                    if junk {
                        try v.makeDirectory(".fseventsd")
                        try v.put(Data(count: 4096), at: ".fseventsd/0000000000000001")
                    }
                    try v.put(Data(count: 3 * 4096), at: "a")
                }
                let journal = try HFSPlusVolume(image).journal()
                #expect(journal?.needsInit == true, "left for the device's first mount")
                journals.append(journal?.offset)
            }
            #expect(journals[0] != nil && journals[0] == journals[1], "journal offsets \(journals)")
        }
    }
}
