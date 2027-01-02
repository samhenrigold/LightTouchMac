import Foundation
import Testing

@testable import HostRuntime

struct CarrierSettingsTests {
    /// A phone's first place is the Mac's city, so that iOS, which sets its zone by where it is, keeps the Mac's.
    @Test func aZonesCityIsReadFromTheSystemsTable() throws {
        func near(_ zone: String, _ latitude: Double, _ longitude: Double) throws -> Bool {
            let city = try #require(GPSLocation.city(of: zone))
            return abs(city.latitude - latitude) < 0.01 && abs(city.longitude - longitude) < 0.01
        }
        #expect(try near("America/New_York", 40.714, -74.006))
        #expect(try near("Australia/Sydney", -33.867, 151.217))
        #expect(try near("Asia/Calcutta", 22.533, 88.367), "an older name, which the table doesn't have")
    }

    /// Builds before 2027 saved Apple Park with any other change; a place someone chose stays, Apple Park too.
    @Test func onlyAChosenPlaceIsKept() throws {
        func read(_ json: String) throws -> CarrierSettings {
            try JSONDecoder().decode(CarrierSettings.self, from: Data(json.utf8))
        }
        let old = #"{"carrier":"A","mccMNC":"00101","registered":true,"simPresent":true,"bars":3,"location":"#
        #expect(try read(old + #"{"latitude":37.3349,"longitude":-122.009}}"#).location == .mac)
        #expect(try read(old + #"{"latitude":48.8584,"longitude":2.2945}}"#).location.latitude == 48.8584)
        var settings = CarrierSettings()
        settings.location = .applePark
        let back = try JSONDecoder().decode(CarrierSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.location == .applePark)
    }
}
