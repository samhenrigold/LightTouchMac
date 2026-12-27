import Foundation
import Testing

@testable import FirmwareKit

struct A6GraphicsCacheTests {
    @Test func rejectsWhatIsNoCache() {
        #expect(throws: FirmwareError.self) { try A6GraphicsCache.prepare(Data(repeating: 1, count: 112)) }
    }

}
