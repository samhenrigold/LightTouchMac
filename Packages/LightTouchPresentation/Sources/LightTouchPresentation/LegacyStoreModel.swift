// Shared observable presentation model for browsing, searching, and filtering the Legacy Store
// for a target virtual device.

import Foundation
import LegacyStore
import LightTouchCore
import Observation

@MainActor @Observable public final class LegacyStoreModel {
    public typealias SearchHandler =
        @Sendable (_ query: String, _ device: String, _ os: String) async throws -> [CatalogApp]

    @ObservationIgnored public let productType: String
    @ObservationIgnored public let iosVersion: String
    @ObservationIgnored public let marketingName: String
    @ObservationIgnored public let isIPad: Bool
    @ObservationIgnored private let performSearch: SearchHandler
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    public var query: String = ""
    public var filter: CatalogFilter {
        didSet {
            guard filter != oldValue else { return }
            updatePlaceholderAfterFilterChange()
        }
    }
    public private(set) var fetched: [CatalogApp] = []
    public private(set) var failed = false
    public private(set) var isSearching = false
    public private(set) var placeholderText: String?

    public var results: [CatalogApp] {
        filter.apply(fetched, iPad: isIPad)
    }

    public init(
        productType: String,
        iosVersion: String,
        marketingName: String,
        isIPad: Bool,
        filter: CatalogFilter = CatalogFilter(),
        search: @escaping SearchHandler = { query, device, os in
            try await CatalogClient.search(query, device: device, os: os)
        }
    ) {
        self.productType = productType
        self.iosVersion = iosVersion
        self.marketingName = marketingName
        self.isIPad = isIPad
        self.filter = filter
        self.performSearch = search
    }

    public func cancel() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    /// Fetch what the Store view should show for the current `query` — results for a non-empty query,
    /// or the suggested (most-archived compatible) list for an empty one.
    public func scheduleSearch(debounce: Duration = .milliseconds(300)) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        failed = false
        fetched = []
        placeholderText = AppsInspector.searchStarting(
            query: trimmed,
            iosVersion: iosVersion,
            haveResults: !results.isEmpty
        )
        guard AppsInspector.searchRuns(query: trimmed, iosVersion: iosVersion) else {
            isSearching = false
            return
        }
        isSearching = true
        let productType = productType
        let iosVersion = iosVersion
        let marketingName = marketingName
        let performSearch = performSearch
        searchTask = Task { [weak self] in
            if !trimmed.isEmpty, debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard let self, !Task.isCancelled else { return }
            let isCurrent = {
                self.query.trimmingCharacters(in: .whitespaces) == trimmed
            }
            do {
                let apps = try await performSearch(trimmed, productType, iosVersion)
                guard !Task.isCancelled, isCurrent() else { return }
                self.fetched = apps
                self.isSearching = false
                self.placeholderText = AppsInspector.searchFinished(
                    query: trimmed,
                    fetched: apps.count,
                    shown: self.results.count
                )
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                self.fetched = []
                self.failed = true
                self.isSearching = false
                self.placeholderText = AppsInspector.searchFailed(error, marketingName: marketingName)
            }
        }
    }

    private func updatePlaceholderAfterFilterChange() {
        guard !fetched.isEmpty else { return }
        placeholderText = AppsInspector.searchFinished(
            query: query.trimmingCharacters(in: .whitespaces),
            fetched: fetched.count,
            shown: results.count
        )
    }
}
