import Foundation
import Testing

@testable import FirmwareKit

struct BasebandFirmwareTests {
    @Test func selectsManifestVersionAndRejectsOtherFamilies() throws {
        #expect(
            try BasebandFirmware.mav5Members(
                components: ["BasebandFirmware": "Firmware/Mav5-1.00.16.Release.bbfw"], board: "n42ap") == [
                    "Firmware/Mav5-1.00.16.Release.bbfw", "Firmware/Mav5-1.00.16.Release.plist"
                ])
        for path in [
            "Firmware/Mav7-1.Release.bbfw", "Firmware/Mav5-../bad.Release.bbfw",
            "Firmware/Mav5-\\bad.Release.bbfw", "/Firmware/Mav5-1.Release.bbfw"
        ] {
            #expect(throws: FirmwareError.self) {
                try BasebandFirmware.mav5Members(components: ["BasebandFirmware": path], board: "n42ap")
            }
        }
        #expect(throws: FirmwareError.self) {
            try BasebandFirmware.mav5Members(components: [:], board: "n90ap")
        }
    }

}
