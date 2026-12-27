import Foundation
import Testing

@testable import FirmwareKit

struct StandaloneLaunchdCacheTests {
    @Test func rejectsMalformedContainers() {
        #expect(throws: (any Error).self) {
            try LaunchdCache.updatingStandalone(Data(repeating: 0, count: 64), jobs: [:], removing: [])
        }
    }

}
