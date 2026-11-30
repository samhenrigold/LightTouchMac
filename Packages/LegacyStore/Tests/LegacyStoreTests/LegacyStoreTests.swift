import Foundation
import Testing

@testable import LegacyStore

@Suite("LegacyStore") struct LegacyStoreTests {
    @Test func osIssueChecksVersionBounds() {
        #expect(CatalogCopy.osIssue("3.1.3", deviceOS: "3.1.3") == nil)
        #expect(CatalogCopy.osIssue("2.2.1", deviceOS: "3.1.3") == nil)
        #expect(CatalogCopy.osIssue("3.2", deviceOS: "3.1.3") != nil)
        #expect(CatalogCopy.osIssue("3.x", deviceOS: "3.1.3") != nil)
    }

    @Test func filterDropsUnavailableAndNonIPadApps() {
        let baseURL = URL(string: "https://legacystore.app/download/1")!
        let compatibleIPad = CatalogApp(
            bundleID: "com.example.ipad",
            name: "Pad App",
            ipaID: 1,
            downloadURL: baseURL,
            compat: CatalogApp.Compat(compatible: true, reasons: [], deviceFamily: ["2"])
        )
        let compatibleIPhone = CatalogApp(
            bundleID: "com.example.iphone",
            name: "Phone App",
            ipaID: 2,
            downloadURL: baseURL,
            compat: CatalogApp.Compat(compatible: true, reasons: [], deviceFamily: ["1"])
        )
        let unavailable = CatalogApp(
            bundleID: "com.example.bad",
            name: "Bad App",
            ipaID: 3,
            downloadURL: baseURL,
            compat: CatalogApp.Compat(compatible: false, reasons: ["requires_newer_os"], deviceFamily: ["1", "2"])
        )

        let all = [compatibleIPad, compatibleIPhone, unavailable]
        let filter = CatalogFilter(iPadOnly: true, showUnavailable: false)
        let kept = filter.apply(all, iPad: true)
        #expect(kept.map(\.name) == ["Pad App"])
        #expect(filter.isActive(iPad: true))
    }

    @Test func acceptsDownloadAllowsOnlyStoreOriginAndArchiveHTTPS() {
        #expect(CatalogClient.acceptsDownload(URL(string: "https://legacystore.app/api/v1/copies/1/download")!))
        #expect(CatalogClient.acceptsDownload(URL(string: "https://ia800.us.archive.org/1/items/app/app.ipa")!))
        #expect(!CatalogClient.acceptsDownload(URL(string: "http://ia800.us.archive.org/1/items/app/app.ipa")!))
        #expect(!CatalogClient.acceptsDownload(URL(string: "https://evil.example/app.ipa")!))
    }
}
