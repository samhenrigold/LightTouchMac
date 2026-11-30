import FirmwareSchema
import Foundation
import HostRuntime
import LegacyStore
import LightTouchCore
import LightTouchPresentation
import Observation
import Testing

private func loadShippedCatalog() throws -> FirmwareCatalog {
    let here = URL(fileURLWithPath: #filePath)
    let repoRoot =
        here
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let catalogURL = repoRoot.appendingPathComponent("LightTouchMac/Resources/firmware-catalog.json")
    return try FirmwareCatalog.load(from: catalogURL)
}

@MainActor
struct PresentationModelsTests {
    @Test func deviceCreationFiltersExperimentalAndPicked() throws {
        let catalog = try loadShippedCatalog()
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
        let catalog = try loadShippedCatalog()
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

    @Test func deviceLibraryModelAddsRenamesAndRemovesEntries() throws {
        let catalog = try loadShippedCatalog()
        guard let entry = catalog.entries.first(where: DeviceCreationModel.isStable) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ltm-library-model-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.lighttouch.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = DeviceLibrary(state: root)
        let host = DeviceSessionHost(library: library, catalog: catalog)
        let jobs = FirmwareJobs(
            catalog: catalog,
            library: library,
            presentError: { _ in }
        )
        let model = DeviceLibraryModel(host: host, jobs: jobs, defaults: defaults)
        defer { model.invalidate() }

        model.add([entry.id])
        #expect(model.entries.map(\.id).contains(entry.id))
        #expect(model.selectedEntryIDs == [entry.id])

        model.rename(entry, to: "Lab Device")
        #expect(model.customName(for: entry) == "Lab Device")
        #expect(model.displayName(for: entry) == "“Lab Device”")

        let batch = model.deletionBatch(for: [entry], canDelete: { _ in true })
        #expect(batch.remove.map(\.id) == [entry.id])
        #expect(batch.delete.isEmpty)

        model.removeFromList(entry)
        #expect(!model.entries.map(\.id).contains(entry.id))
    }
}
