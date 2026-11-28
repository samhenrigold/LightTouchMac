import Foundation
import Testing

@testable import LightTouchCore

/// Error parameter extraction for failure reports: outermost domain and code plus the deepest `NSUnderlyingErrorKey`
/// leaf (such as `NSURLErrorDomain` inside two layers of Sparkle's `SUDownloadError`), bounded by depth and cycles.
struct AppReportsTests {
    @Test func unwrapsMultiLevelUnderlyingErrorsToTheLeaf() {
        let network = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let innerSparkle = NSError(
            domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: network]
        )
        let outerSparkle = NSError(
            domain: "SUSparkleErrorDomain", code: 2001, userInfo: [NSUnderlyingErrorKey: innerSparkle]
        )
        let parameters = AppReports.errorParameters(for: outerSparkle)
        #expect(parameters["errorDomain"] == "SUSparkleErrorDomain")
        #expect(parameters["errorCode"] == "2001")
        #expect(parameters["underlyingDomain"] == NSURLErrorDomain)
        #expect(parameters["underlyingCode"] == String(NSURLErrorNotConnectedToInternet))
    }

    @Test func omitsUnderlyingFieldsWhenThereIsNoUnderlyingError() {
        let error = NSError(domain: "SUSparkleErrorDomain", code: 1005)
        let parameters = AppReports.errorParameters(for: error)
        #expect(parameters == ["errorDomain": "SUSparkleErrorDomain", "errorCode": "1005"])
    }

    @Test func singleLevelUnderlyingErrorRecordsThatUnderlyingError() {
        let inner = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let outer = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [NSUnderlyingErrorKey: inner])
        let parameters = AppReports.errorParameters(for: outer)
        #expect(parameters["underlyingDomain"] == NSPOSIXErrorDomain)
        #expect(parameters["underlyingCode"] == String(ENOSPC))
    }

    @Test func stopsAtTheDepthLimitOnDeepChains() {
        var current = NSError(domain: "leaf", code: 99)
        for index in stride(from: 20, through: 1, by: -1) {
            current = NSError(domain: "layer", code: index, userInfo: [NSUnderlyingErrorKey: current])
        }
        let leaf = AppReports.leafUnderlyingError(of: current, maxDepth: 4)
        #expect(leaf?.domain == "layer")
        #expect(leaf?.code == 5)
    }

    @Test func stopsWithoutLoopingOnCyclicUnderlyingErrors() {
        let cyclic = CyclicError(domain: "cycle", code: 10)
        cyclic.next = NSError(domain: "cycle", code: 20, userInfo: [NSUnderlyingErrorKey: cyclic])
        defer { cyclic.next = nil }
        let leaf = AppReports.leafUnderlyingError(of: cyclic)
        #expect(leaf?.domain == "cycle")
        #expect(leaf?.code == 20)

        let selfCyclic = CyclicError(domain: "cycle", code: 30)
        selfCyclic.next = selfCyclic
        defer { selfCyclic.next = nil }
        #expect(AppReports.leafUnderlyingError(of: selfCyclic) == nil)
    }
}

private nonisolated final class CyclicError: NSError, @unchecked Sendable {
    var next: NSError?
    override var userInfo: [String: Any] {
        next.map { [NSUnderlyingErrorKey: $0] } ?? [:]
    }
}
