import Foundation
import Testing

@testable import FirmwareKit

struct CachedLaunchdMetadataTests {
    @Test func nativePaddingRoundTripsAndRejectsOverflow() throws {
        let plist: [String: Any] = ["VersionNumber": 4, "LaunchDaemons": ["example": ["RunAtLoad": true]]]
        let padded = try LaunchdCache.paddedMetadata(plist, capacity: 4096)
        #expect(padded.count == 4096)
        let parsed = try PropertyListSerialization.propertyList(from: padded, format: nil) as? NSDictionary
        #expect(parsed == plist as NSDictionary)
        #expect(throws: FirmwareError.self) { try LaunchdCache.paddedMetadata(plist, capacity: 40) }
        #expect(throws: FirmwareError.self) {
            try LaunchdCache.updatingCached(Data(count: 112), jobs: [:], removing: [])
        }
    }

}
