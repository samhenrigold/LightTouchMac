import Foundation
import Testing

@testable import LightTouchCore

/// The sidebar's list (SidebarList) over the shipped catalog: which entries it shows, in what order, what each row
/// says, what persists, and which rows may leave it.
struct SidebarListTests {
    let catalog = ShippedResources.catalog
    func entry(_ id: String) -> FirmwareCatalog.Entry { catalog.entry(id: id)! }

    func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "ltm-sidebar-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    /// No saved list: a fresh install gets first_run, an updating user the entries they own; once saved (even empty)
    /// the list rules, and ids the catalog dropped or marks coming_soon are skipped.
    @Test func migrationAndPersistence() {
        withDefaults { defaults in
            var list = SidebarList.load(defaults, catalog: catalog) { _ in false }
            #expect(list.ids == ["k48ap-7B500"], "fresh install")
            #expect(defaults.stringArray(forKey: SidebarList.entriesKey) == ["k48ap-7B500"], "fresh install not saved")
            defaults.removeObject(forKey: SidebarList.entriesKey)
            let owned: Set = ["n72ap-7E18", "n72ap-8B117", "k48ap-8C148"]
            list = SidebarList.load(defaults, catalog: catalog) { owned.contains($0.id) }
            #expect(
                list.entries(in: catalog).map(\.id) == ["k48ap-8C148", "n72ap-7E18", "n72ap-8B117"],
                "migration keeps what the user owns"
            )
            list.remove("n72ap-7E18")
            list.save(defaults)
            list = SidebarList.load(defaults, catalog: catalog) { owned.contains($0.id) }
            #expect(Set(list.ids) == ["k48ap-8C148", "n72ap-8B117"], "a removed owned entry came back")
            SidebarList(ids: []).save(defaults)
            #expect(SidebarList.load(defaults, catalog: catalog) { _ in true }.ids.isEmpty, "empty list refilled")
            let soon = "n72ap-5F138"  // no catalog entry is coming_soon today
            var catalog = catalog
            catalog.entries[catalog.entries.firstIndex { $0.id == soon }!].status = .comingSoon
            SidebarList(ids: ["n72ap-gone", "n72ap-8C148", soon], names: ["n72ap-gone": "Old", soon: "Soon"]).save(
                defaults
            )
            list = SidebarList.load(defaults, catalog: catalog) { _ in false }
            #expect(list.ids == ["n72ap-8C148"] && list.names.isEmpty, "stale or coming_soon ids")
        }
    }

    /// A prepared device's row says Delete Device… (asks, through delete); others say Remove Device; nothing running
    /// or in flight can leave; a deleting row offers nothing.
    @Test func removal() {
        let e = entry("n72ap-8B117")
        func row(_ instance: UUID?, session: SessionPhase? = nil, job: FirmwareJob? = nil, downloaded: Bool = false)
            -> DeviceRow
        {
            DeviceRow(entry: e, instanceID: instance, session: session, job: job, downloaded: downloaded)
        }
        let prepared = row(UUID())
        #expect(prepared.removeTitle == "Delete Device…" && prepared.canRemoveFromSidebar)
        #expect(
            row(nil).removeTitle == "Remove Device" && row(nil).canRemoveFromSidebar
                && row(nil, downloaded: true).canRemoveFromSidebar
        )
        #expect(!row(UUID(), session: .running).canRemoveFromSidebar, "a running device left the sidebar")
        #expect(
            !row(nil, job: .downloading(fraction: 0.3)).canRemoveFromSidebar,
            "a download in flight left the sidebar"
        )
        #expect(
            !row(nil, job: .preparing(Preparation(name: "x"))).canRemoveFromSidebar,
            "a preparation in flight left the sidebar"
        )
        let deleting = DeviceRow(entry: e, instanceID: UUID(), session: nil, job: nil, busy: .deleting)
        #expect(
            deleting.state == .deleting && deleting.accessory == .stopping && deleting.stateDescription == "Deleting"
        )
        #expect(
            DeviceAction.allCases.allSatisfy { !deleting.allows($0, canDownload: true) }
                && deleting.primaryAction == nil
                && !deleting.canRemoveFromSidebar,
            "a deleting row offers an action"
        )
        // A device with no session being erased (state audit A-9): the row says so and offers nothing that touches
        // its storage (Start, Erase, Delete) until the erase ends; it can still be shown in Finder.
        let erasing = DeviceRow(entry: e, instanceID: UUID(), session: nil, job: nil, busy: .erasing)
        #expect(
            erasing.state == .erasing && erasing.accessory == .stopping && erasing.stateDescription == "Erasing"
                && erasing.primaryAction == nil && !erasing.canRemoveFromSidebar
        )
        #expect(DeviceAction.allCases.filter { erasing.allows($0, canDownload: true) } == [.showInFinder])
    }
}
