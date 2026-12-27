import CryptoKit
import Foundation
import Testing

@testable import LightTouchCore

/// A copy record's checks: the minimum OS against the device's own version, architecture, encryption, family and
/// the downloaded file's size and checksum (CatalogCopy).
struct CatalogCopyTests {
    static let good: [String: Any] = [
        "ipa_id": "123", "size": 3, "md5": "900150983cd24fb0d6963f7d28e17f72", "available": true,
        "binary": ["install_status": "installable", "architectures": ["armv6"], "macho_min_os": "3.0"]
    ]
    static func copy(_ changes: [String: Any] = [:]) throws -> CatalogCopy {
        try JSONDecoder().decode(
            CatalogCopy.self,
            from: JSONSerialization.data(withJSONObject: good.merging(changes) { _, new in new })
        )
    }

    @Test func downloadIntegrity() async throws {
        try await withTemporaryState { directory in
            let file = directory.appendingPathComponent("abc")
            try Data("abc".utf8).write(to: file)
            try await Self.copy().verifyDownload(file)
            for changes: [String: Any] in [["size": 4], ["md5": String(repeating: "0", count: 32)], ["md5": "bad"]] {
                await #expect(throws: CatalogError.self) { try await Self.copy(changes).verifyDownload(file) }
            }
        }
    }

    /// Copy record 2.1: armv7_code refuses an armv6 device only; a 2.0 record has none and passes on armv6.
    @Test func armv7CodeInAnArmv6Slice() throws {
        let copy = try JSONDecoder().decode(
            CatalogCopy.self,
            from: Data(contentsOf: fixture("store-compat/new-copy-195588.json"))
        )
        #expect(copy.unavailableReason(minimumOS: "3.0") == "This copy needs a newer processor than this device has.")
        #expect(copy.unavailableReason(minimumOS: "3.0", deviceOS: "3.2", arch: "armv7") == nil)
        let old = try JSONDecoder().decode(
            CatalogCopy.self,
            from: Data(contentsOf: fixture("store-compat/old-copy-195588.json"))
        )
        #expect(old.binary?.armv7Code == nil && old.unavailableReason(minimumOS: "3.0") == nil)
    }
}

/// The words a Legacy Store failure and an excluded app reach the user in (CatalogError, CatalogApp).
struct CatalogWordsTests {
    @Test(arguments: [
        ("no_armv6_or_armv7_slice", "Needs a newer processor"),
        ("unsupported_device_family", "Not made for this device"),
        ("capability:telephony", "Needs hardware this device doesn’t have"),
        ("capability:!armv6", "Not made for this device"),
        ("encrypted", "Encrypted — can’t open in Light Touch"), ("something_new", "Not compatible with this device")
    ])
    func incompatibilityReasons(_ code: String, _ words: String) {
        let app = CatalogApp(
            name: "",
            ipaID: 1,
            downloadURL: URL(string: "https://example.invalid")!,
            compat: .init(compatible: false, reasons: [code])
        )
        #expect(app.incompatibility == words)
        #expect(app.subtitle == words)
    }
}
