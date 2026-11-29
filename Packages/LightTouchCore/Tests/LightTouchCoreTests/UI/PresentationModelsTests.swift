import FirmwareSchema
import Foundation
import HostRuntime
import LegacyStore
import LightTouchCore
import Testing

@MainActor
struct PresentationModelsTests {
    @Test func deviceCreationFiltersExperimentalAndPicked() throws {
        let catalog = try FirmwareCatalog.load(from: LibraryFixtures.shippedCatalog)
        let model = DeviceCreationModel(
            catalog: catalog,
            added: [],
            downloaded: [],
            showsExperimental: false
        )
        #expect(!model.groups.isEmpty)
        #expect(model.shownGroups.allSatisfy { group in group.entries.allSatisfy(DeviceCreationModel.isStable) })
        #expect(!model.canAdd)

        if let first = model.shownGroups.first?.entries.first {
            model.selection = [first.id]
            #expect(model.picked == [first.id])
            #expect(model.canAdd)
            #expect(model.pickedCount(in: model.shownGroups[0]) == 1)
        }
    }

    @Test func deviceCreationExcludesAddedFromPicked() throws {
        let catalog = try FirmwareCatalog.load(from: LibraryFixtures.shippedCatalog)
        guard let first = catalog.entries.first(where: DeviceCreationModel.isStable) else { return }
        let model = DeviceCreationModel(
            catalog: catalog,
            added: [first.id],
            downloaded: [],
            selection: [first.id],
            showsExperimental: false
        )
        #expect(model.picked.isEmpty)
        #expect(!model.canAdd)
    }

    @Test func legacyStoreModelSearchesAndFilters() async {
        let sample = CatalogApp(
            bundleID: "com.example.sample",
            name: "Sample App",
            developer: "Example",
            version: "1.0",
            minOS: "3.0",
            size: 1024,
            ipaID: 42,
            iconURL: nil,
            downloadURL: URL(string: "https://example.com/sample.ipa")!
        )
        let model = LegacyStoreModel(
            productType: "iPod2,1",
            iosVersion: "3.1.3",
            marketingName: "iPod touch (2nd generation)",
            isIPad: false,
            search: { _, _, _ in [sample] }
        )
        model.query = "Sample"
        model.scheduleSearch(debounce: .zero)
        for _ in 0..<50 where model.isSearching {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isSearching)
        #expect(!model.failed)
        #expect(model.results.count == 1)
        #expect(model.results.first?.bundleID == "com.example.sample")
    }

    @Observable final class CounterBox {
        var value = 0
    }

    @Test func observationLoopUsesCustomScheduler() {
        let box = CounterBox()
        var scheduled: [@MainActor () -> Void] = []
        var observed: [Int] = []
        let loop = ObservationLoop(
            schedule: { work in
                MainActor.assumeIsolated {
                    scheduled.append(work)
                }
            },
            read: {
                observed.append(box.value)
            }
        )
        #expect(observed == [0])
        box.value = 1
        #expect(scheduled.count == 1)
        scheduled.removeFirst()()
        #expect(observed == [0, 1])
        loop.cancel()
    }
}
