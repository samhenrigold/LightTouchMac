import Foundation
import Testing

@testable import FirmwareKit

struct A6RestoreCacheTests {
    private func plan(_ build: String = "12A365", value: Any = true) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["Build": build, "Overrides": ["test-policy": value]], format: .binary, options: 0)
    }

    @Test func rejectsUnqualifiedBuildAndNonBooleanPolicy() throws {
        #expect(throws: FirmwareError.self) {
            try A6RestoreCache.validate(plan: plan("13A000"), originalLibrary: Data(), helper: Data())
        }
        #expect(throws: FirmwareError.self) {
            try A6RestoreCache.validate(plan: plan(value: "true"), originalLibrary: Data(), helper: Data())
        }
    }

    @Test func rejectsUnknownRestoreLibrary() throws {
        #expect(throws: FirmwareError.self) {
            try A6RestoreCache.validate(plan: plan(), originalLibrary: Data(), helper: Data())
        }
    }

}
