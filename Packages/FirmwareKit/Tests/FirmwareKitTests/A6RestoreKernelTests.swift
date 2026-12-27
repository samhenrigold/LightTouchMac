import Foundation
import Testing

@testable import FirmwareKit

struct A6RestoreKernelTests {
    @Test func rejectsWhatIsNoKernel() {
        #expect(throws: FirmwareError.self) { try A6RestoreKernel.prepare(Data(), build: "12B411") }
    }
    @Test func leavesOtherBuildsUnchanged() throws {
        let input = Data([1, 2, 3])
        #expect(try A6RestoreKernel.prepare(input, build: "10A405") == input)
        #expect(try A6RestoreKernel.prepare(input, build: "13A344") == input)
    }
}
