// What's counted across every Mac that shares usage and error reports (Settings ▸ General): a failure, or a feature
// used, by a stable name (Area.whatHappened) with parameters that say nothing about the user, and an error as its
// domain and code only. The packages have no TelemetryDeck; the app's Analytics sets `sink` at launch, and without it
// (tests, the command-line tools) a report goes nowhere and its parameters are never worked out. Each call sits beside
// the logEvent that says it in full.

import Foundation

public nonisolated enum AppReports {
    public enum Kind: Sendable { case failure, use }
    /// Set once, at launch, before any report.
    nonisolated(unsafe) public static var sink:
        (@Sendable (Kind, String, (any Error)?, [String: String], Double?) -> Void)?

    /// Something failed: `id` names what ("Media.importFailed").
    public static func failed(
        _ id: String,
        _ error: (any Error)? = nil,
        _ parameters: @autoclosure () -> [String: String] = [:]
    ) {
        sink?(.failure, id, error, parameters(), nil)
    }

    /// A feature was used ("Capture.screenshot"); `value` is a measure of it, such as seconds.
    public static func used(
        _ name: String, _ parameters: @autoclosure () -> [String: String] = [:], value: Double? = nil
    ) {
        sink?(.use, name, nil, parameters(), value)
    }

    /// The outermost error's domain and code, plus the deepest `NSUnderlyingErrorKey` leaf's when present: Sparkle's
    /// download error wraps `NSURLErrorDomain` inside two layers of `SUSparkleErrorDomain 2001`, so walking to the leaf
    /// records the network or disk cause instead of the inner wrapper.
    public static func errorParameters(for error: any Error, maxDepth: Int = 16) -> [String: String] {
        let root = error as NSError
        var parameters = ["errorDomain": root.domain, "errorCode": String(root.code)]
        if let leaf = leafUnderlyingError(of: root, maxDepth: maxDepth) {
            parameters["underlyingDomain"] = leaf.domain
            parameters["underlyingCode"] = String(leaf.code)
        }
        return parameters
    }

    /// Walks `NSUnderlyingErrorKey` from `error` to the deepest underlying `NSError`, stopping at `maxDepth` hops or
    /// a cycle. Returns `nil` when `error` has no distinct underlying error.
    public static func leafUnderlyingError(of error: NSError, maxDepth: Int = 16) -> NSError? {
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(error)]
        var leaf: NSError?
        var cursor = error
        for _ in 0..<max(0, maxDepth) {
            guard let next = cursor.userInfo[NSUnderlyingErrorKey] as? NSError,
                seen.insert(ObjectIdentifier(next)).inserted
            else { break }
            leaf = next
            cursor = next
        }
        return leaf
    }
}
