import FirmwareSchema
import Foundation
import HostRuntime
import Testing

@testable import LightTouchCore

/// FirmwareCatalog: listing order, the flat wire it shares with preparation (FirmwareWire), and the GUI's own policy.
struct FirmwareCatalogTests {
    // MARK: Order

    static func entry(
        _ board: (String, String),
        _ version: String,
        _ build: String,
        _ prerelease: String? = nil,
        _ number: Int? = nil,
        released: String? = nil
    ) -> [String: Any] {
        var e: [String: Any] = [
            "id": "\(board.0)-\(build)", "board": board.0, "product_type": board.1, "version": version, "build": build,
            "status": "available", "source": ["kind": "ipsw"], "keys": [:] as [String: Any],
            "emulator": ["min_protocol": 1], "estimates": ["seconds": 1, "prepared_bytes": 1, "peak_bytes": 1]
        ]
        if let prerelease { e["prerelease"] = prerelease }
        if let number { e["prerelease_number"] = number }
        if let released { e["released"] = released }
        return e
    }

    /// Shuffled: per board, versions and a version's betas/GMs out of order; dated iPad entries where 5.0 beta 1
    /// came out between 4.3.3 and 4.3.4, and an undated 4.2.1 that keeps its version slot.
    static let shuffled: [[String: Any]] = {
        let ipod = ("n72ap", "iPod2,1")
        let ipad = ("k48ap", "iPad1,1")
        return [
            entry(ipod, "3.1.3", "7E18b"), entry(ipod, "4.1", "8B117"), entry(ipod, "3.1.3", "7E18"),
            entry(ipod, "4.1", "8B5091b", "beta", 2), entry(ipod, "4.2.1", "8C148"), entry(ipad, "3.2.2", "7B500"),
            entry(ipod, "4.2", "8C134b", "gm", 2), entry(ipod, "4.2", "8C134", "gm"),
            entry(ipod, "4.2", "8C5115c", "beta", 3),
            entry(ipod, "4.1", "8B5080c", "beta"), entry(ipod, "2.1.1", "5F138"), entry(ipad, "3.2", "7B367"),
            entry(ipad, "4.2.1", "8C148"),
            entry(ipad, "5.0", "9A334", released: "2011-10-12"), entry(ipad, "4.3.5", "8L1", released: "2011-07-25"),
            entry(ipad, "5.0", "9A5220p", "beta", 1, released: "2011-06-07"),
            entry(ipad, "4.3.4", "8K2", released: "2011-07-15"),
            entry(ipad, "4.3.3", "8J3", released: "2011-05-04")
        ]
    }()

    // MARK: Schema

    static let raw =
        #"{"id":"k48ap-test","board":"k48ap","product_type":"iPad1,1","version":"5.0","build":"test","released":"2011-06-07","status":"user_ipsw","status_note":"probe","prerelease":"beta","prerelease_number":3,"source":{"kind":"ipsw","url":"https://example.com/firmware.ipsw","sha1":"abc","bytes":123,"resource":"embedded.ipsw"},"keys":{"iBoot":{"file":"iBoot.img3","iv":"iv","key":"key"},"OS":{"file":"rootfs.dmg","key":"vf"}},"recipe":{"name":"k48","version":1,"storage":"nand","system_mib":100,"data_size":"1G","options":{"appsync":true},"guest":{"arch":"armv7","gl_engine":"native"},"boot":"iboot","keybag_ramdisk_from":"k48ap-sibling"},"emulator":{"min_protocol":9},"estimates":{"prepared_bytes":1234,"peak_bytes":5678,"seconds":90}}"#

    @Test func wireAndGUIProjectionKeepTheWholeFlatEntry() throws {
        let input = Data(Self.raw.utf8)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let expected = try JSONSerialization.jsonObject(with: input) as! NSDictionary
        let wire = try decoder.decode(FirmwareWire.Entry.self, from: input)
        var gui = try decoder.decode(FirmwareCatalog.Entry.self, from: input)
        for data in [try encoder.encode(wire), try encoder.encode(gui)] {
            #expect(
                try JSONSerialization.jsonObject(with: data) as! NSDictionary == expected,
                "a flat wire field was lost"
            )
        }
        #expect(gui.profile == .k48 && gui.prereleaseBadge == "beta 3" && gui.status == .userIPSW)
        gui.recipe?.boot = "kboot"
        gui.source.resource = "other.ipsw"
        gui.status = .available
        let changed = try decoder.decode(FirmwareWire.Entry.self, from: encoder.encode(gui))
        #expect(
            changed.recipe?.boot == "kboot" && changed.source.resource == "other.ipsw" && changed.status == "available"
        )
    }

    /// Preparation accepts future status and source tags; the GUI keeps its stricter presentation policy.
    @Test(arguments: [("user_ipsw", "future"), ("\"kind\":\"ipsw\"", "\"kind\":\"future\"")])
    func futureTagsDecodeOnTheWireOnly(_ old: String, _ new: String) throws {
        let future = Data(Self.raw.replacingOccurrences(of: old, with: new).utf8)
        _ = try JSONDecoder().decode(FirmwareWire.Entry.self, from: future)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(FirmwareCatalog.Entry.self, from: future) }
    }

    /// The A5 and A6 devices are always prepared past Setup: the checkbox would do nothing.
    @Test(arguments: ["n94ap-12F70": false, "p101ap-10B329": false, "n90ap-11D257": true, "k48ap-8L1": false])
    func skipSetupIsOfferedWhereItActs(_ id: String, _ offered: Bool) throws {
        #expect(FirmwareJobs.offersSkipSetup(try #require(ShippedResources.catalog.entry(id: id))) == offered)
    }

    @Test func shippedEntriesRoundTripThroughBothProjections() throws {
        for entry in ShippedResources.catalog.entries {
            let exported = try JSONEncoder().encode(entry)
            #expect(try JSONDecoder().decode(FirmwareCatalog.Entry.self, from: exported) == entry, "\(entry.id)")
            _ = try JSONDecoder().decode(FirmwareWire.Entry.self, from: exported)
        }
    }
}
