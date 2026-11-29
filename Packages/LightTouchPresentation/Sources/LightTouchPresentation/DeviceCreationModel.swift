// Shared observable presentation model for the Add Device workflow: groups the firmware catalog by device,
// filters stable vs. experimental builds, tracks multi-device selection, and computes download/status metadata.

import FirmwareSchema
import Foundation
import HostRuntime
import LightTouchCore
import Observation

@MainActor @Observable public final class DeviceCreationModel {
    public nonisolated struct Group: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let productType: String
        public let entries: [FirmwareCatalog.Entry]

        public init(id: String, name: String, productType: String, entries: [FirmwareCatalog.Entry]) {
            self.id = id
            self.name = name
            self.productType = productType
            self.entries = entries
        }
    }

    @ObservationIgnored public let groups: [Group]
    @ObservationIgnored public let added: Set<String>
    @ObservationIgnored public let downloaded: Set<String>
    /// Entries the bundled guest tools have a package for (`GuestPackage.packaged`).
    @ObservationIgnored public let guestPackaged: Set<String>

    public var selection: Set<String>
    public var selectedDeviceID: String?
    public var showsExperimental: Bool

    public init(
        catalog: FirmwareCatalog,
        added: Set<String>,
        downloaded: Set<String>,
        guestPackaged: Set<String> = [],
        selection: Set<String> = [],
        device: String? = nil,
        showsExperimental: Bool = false
    ) {
        var boards: [String] = []
        for entry in catalog.entries where !boards.contains(entry.board) { boards.append(entry.board) }
        groups = boards.map { board in
            let entries = catalog.entries.filter { $0.board == board }
            let profile = entries[0].profile
            return Group(
                id: board,
                name: profile?.preferredName ?? entries[0].productType,
                productType: entries[0].productType,
                entries: entries
            )
        }
        self.added = added
        self.downloaded = downloaded
        self.guestPackaged = guestPackaged
        self.selection = selection
        self.selectedDeviceID = device ?? catalog.entries.first { selection.contains($0.id) }?.board
        self.showsExperimental = showsExperimental
    }

    /// Stable: supported (`available`), or a release supported from the user's own IPSW (not a beta or GM).
    public nonisolated static func isStable(_ entry: FirmwareCatalog.Entry) -> Bool {
        entry.status == .available || (entry.status == .userIPSW && entry.prerelease == nil)
    }

    /// `groups` with only their stable builds unless `experimental`; a device left with none goes.
    public nonisolated static func shown(_ groups: [Group], experimental: Bool) -> [Group] {
        experimental
            ? groups
            : groups.compactMap { group in
                let entries = group.entries.filter(isStable)
                return entries.isEmpty
                    ? nil
                    : Group(id: group.id, name: group.name, productType: group.productType, entries: entries)
            }
    }

    /// What Add adds: the selected entries still shown, not already added and not coming soon, in catalog order,
    /// whichever device they're under. Every row can be selected; Add dims when none of the selection can be added.
    public nonisolated static func picked(
        _ groups: [Group],
        selection: Set<String>,
        added: Set<String>
    ) -> [String] {
        groups.flatMap(\.entries).filter { $0.status != .comingSoon }.map(\.id)
            .filter { selection.contains($0) && !added.contains($0) }
    }

    /// Nothing for a supported build; only what sets a build apart.
    public nonisolated static func statusText(_ status: FirmwareCatalog.Entry.Status) -> String? {
        switch status {
        case .available: nil
        case .experimental: "Experimental"
        case .untested: "Untested"
        case .comingSoon: "Coming Soon"
        case .userIPSW: "Requires an IPSW"
        }
    }

    /// The bytes a download fetches: a developer beta's RAR archive, else the IPSW.
    public nonisolated static func downloadBytes(_ entry: FirmwareCatalog.Entry) -> Int64 {
        entry.source.archiveBytes ?? entry.source.bytes ?? 0
    }

    /// What Add will download: the picked IPSWs that aren't here and don't ship with the app.
    public nonisolated static func downloadBytes(
        _ entries: [FirmwareCatalog.Entry],
        downloaded: Set<String>
    ) -> Int64 {
        entries.filter { $0.bundled == nil && !downloaded.contains($0.id) }.map(downloadBytes).reduce(0, +)
    }

    /// Where the IPSW comes from: Apple, or the mirror's host (archive.org).
    public nonisolated static func sourceName(_ entry: FirmwareCatalog.Entry) -> String? {
        guard entry.bundled == nil, let host = entry.source.url?.host() else { return nil }
        return host.hasSuffix("apple.com") ? "Apple" : host
    }

    public var shownGroups: [Group] { Self.shown(groups, experimental: showsExperimental) }

    public var picked: [String] { Self.picked(shownGroups, selection: selection, added: added) }

    public var pickedEntries: [FirmwareCatalog.Entry] {
        let pickedSet = Set(picked)
        return shownGroups.flatMap(\.entries).filter { pickedSet.contains($0.id) }
    }

    public var canAdd: Bool { !picked.isEmpty }

    /// The device on the right: the chosen one while it's shown, else the first.
    public var shownGroup: Group? { shownGroups.first { $0.id == selectedDeviceID } ?? shownGroups.first }

    public func pickedCount(in group: Group) -> Int {
        let pickedSet = Set(picked)
        return group.entries.count { pickedSet.contains($0.id) }
    }
}
