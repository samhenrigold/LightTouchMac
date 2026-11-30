import Cocoa
import FirmwareSchema
import LightTouchCore
import LightTouchPresentation
import SwiftUI
import UniformTypeIdentifiers

/// Settings ▸ Storage: what each device and the app's stores take on disk
/// (allocated bytes: bases and overlays are sparse), with the actions that
/// give it back. Laid out as Xcode's Settings ▸ Components: a device, an IPSW or
/// an app shows its details in an info sheet and its actions in a context menu.
struct StorageSettingsView: View {
    let model: StorageUsage
    @State private var info: StorageInfo?
    /// Add IPSW… or Add App…'s open panel, for files of `addingType`.
    @State private var isAdding = false
    @State private var addingType = Self.ipsw
    /// A deletion that can't be undone, asked first.
    @State private var confirmation: Confirmation?
    @State private var isConfirming = false
    private static let ipsw = UTType(filenameExtension: "ipsw") ?? .data
    private static let ipa = UTType(filenameExtension: "ipa") ?? .data

    var body: some View {
        let usage = model.usage
        // Every name below is read again after a rename or a Device Name Style change.
        let _ = model.nameRevision
        Form {
            Section("Devices") {
                if usage.measured, usage.devices.isEmpty {
                    Text("No devices")
                        .foregroundStyle(.secondary)
                }

                // Every record, also one no sidebar row shows (its entry left the catalog, or a newer record for the
                // same entry is the row's): each deletes itself.
                ForEach(usage.devices, id: \.instance.id) { device in
                    infoRow(deviceInfo(device))
                }
            }

            Section("Firmware") {
                if usage.measured, usage.ipsws.isEmpty, usage.builtIn.isEmpty {
                    Text("No downloaded or imported IPSWs")
                        .foregroundStyle(.secondary)
                }

                let inUse = model.jobs.ipswsInUse

                ForEach(usage.builtIn, id: \.url) { builtIn in
                    infoRow(builtInInfo(builtIn))
                }

                ForEach(usage.ipsws, id: \.url) { ipsw in
                    infoRow(ipswInfo(ipsw, busy: inUse.contains(ipsw.url.deletingPathExtension().lastPathComponent)))
                }

                Button("Add IPSW…", systemImage: "plus") {
                    add(Self.ipsw)
                }
                .buttonStyle(.borderless)
                .tint(.blue)
            }

            Section("Apps") {
                if usage.measured, usage.apps.isEmpty {
                    Text("No apps")
                        .foregroundStyle(.secondary)
                }

                ForEach(usage.apps) { app in
                    infoRow(appInfo(app, devices: usage.appDevices[app.sha256] ?? 0))
                }

                if !usage.unusedApps.isEmpty {
                    Button("Remove Unused Apps…", systemImage: "trash", role: .destructive) {
                        confirm(
                            Confirmation(
                                title: "Remove Unused Apps?",
                                message: "\(usage.unusedApps.count) apps no device has, \(size(usage.unusedBytes)). "
                                    + "You’ll need their .ipa files to install them again.",
                                action: "Remove",
                                perform: model.removeUnusedIPAs
                            )
                        )
                    }
                    .buttonStyle(.borderless)
                    .tint(.red)
                }

                Button("Add App…", systemImage: "plus") {
                    add(Self.ipa)
                }
                .buttonStyle(.borderless)
                .tint(.blue)
            }

            Section {
                LabeledContent("Decrypted firmware", value: size(usage.decrypted))
                    .contextMenu {
                        showInFinder(IPSWStore.cachesDirectory.appendingPathComponent("Decrypted", isDirectory: true))
                    }

                LabeledContent("Logs", value: size(usage.logs))
                    .contextMenu {
                        showInFinder(Bundled.logsDirectory)
                    }
            } header: {
                Text("Caches and Logs")
            } footer: {
                Text("Decrypted firmware is cleared after a device is prepared and when Light Touch opens.")
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: $info) { item in
            StorageInfoSheet(info: item)
        }
        .confirming(confirmation, isPresented: $isConfirming)
        .fileImporter(isPresented: $isAdding, allowedContentTypes: [addingType], allowsMultipleSelection: true) {
            result in
            guard let urls = try? result.get() else {
                return
            }
            _ = model.add(urls)
        }
        .onAppear(perform: model.reload)
    }

    private func add(_ type: UTType) {
        addingType = type
        isAdding = true
    }

    private func confirm(_ confirmation: Confirmation) {
        self.confirmation = confirmation
        isConfirming = true
    }

    /// A row's Delete: asked first when it can't be undone.
    private func delete(_ item: StorageInfo) {
        if let confirmation = item.confirmation {
            confirm(confirmation)
        } else {
            item.perform()
        }
    }

    private func showInFinder(_ url: URL) -> some View {
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// A device's, an IPSW's or an app's row: its name, its size, its info button, and its actions in a context menu.
    private func infoRow(_ item: StorageInfo) -> some View {
        LabeledContent {
            Text(item.size)
                .textSelection(.disabled)

            Button("Info", systemImage: "info.circle") {
                info = item
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
        } label: {
            Label {
                Text(item.title)

                if let subtitle = item.subtitle {
                    Text(subtitle)
                }
            } icon: {
                if let icon = item.rowIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                }
            }
        }
        .help(item.help ?? "")
        .contextMenu {
            Button("Get Info") {
                info = item
            }

            if let file = item.file {
                showInFinder(file)
            }

            if let extra = item.extra {
                Button(extra.title) {
                    extra.perform()
                }
                .disabled(!item.enabled)
            }

            if let action = item.action {
                Divider()

                Button(action, role: .destructive) {
                    delete(item)
                }
                .disabled(!item.enabled)
            }
        }
    }

    private func deviceInfo(_ device: StorageUsage.DeviceUsage) -> StorageInfo {
        let instance = device.instance
        let entry = model.catalog.entry(id: instance.firmware)
        let version = entry.map { entry in
            "\(entry.version) (\(entry.build))"
        }
        // As its sidebar row reads; a record no row runs (its entry left the catalog, or the row runs a newer record)
        // says so.
        let row = model.label(instance)
        let label =
            row
            ?? entry.map { entry in
                SidebarList.label(for: entry, name: nil)
            }
        return StorageInfo(
            id: instance.id.uuidString,
            title: label?.title ?? instance.firmware,
            subtitle: row?.subtitle ?? label.map { "\($0.subtitle), not in the sidebar" } ?? "Not in the sidebar",
            size: size(device.base + device.data + device.snapshot),
            icon: {
                instance.profile?.icon
            },
            facts: [
                ("Version", version ?? instance.firmware),
                ("Base OS", size(device.base)),
                ("User Data", size(device.data + device.snapshot)),
                ("Added", instance.created.formatted(date: .abbreviated, time: .omitted))
            ],
            file: instance.paths.directory,
            action: "Delete…",
            enabled: model.canDelete(instance),
            perform: {
                model.delete(instance)
            }
        )
    }

    private func ipswInfo(
        _ ipsw: (entry: String, url: URL, bytes: Int64, referenced: URL?),
        busy: Bool
    ) -> StorageInfo {
        let entry = model.catalog.entry(id: ipsw.entry)
        let kind = ipsw.url.path.hasPrefix(IPSWStore.shared.imports.path) ? "Imported" : "Downloaded"
        // A referenced IPSW takes no space here, and removing it leaves the user's file.
        let path = ipsw.referenced.map { url in
            (url.path as NSString).abbreviatingWithTildeInPath
        }
        return StorageInfo(
            id: ipsw.url.path,
            title: firmwareTitle(entry) ?? ipsw.entry,
            size: path == nil ? size(ipsw.bytes) : "Not copied",
            help: firmwareHelp(entry),
            icon: {
                entry?.profile?.icon
            },
            facts: [("Device", entry?.preferredName ?? ipsw.entry), ("Source", kind)]
                + (path.map { [("File", $0)] } ?? []),
            file: ipsw.referenced ?? ipsw.url,
            action: path == nil ? "Delete" : "Remove",
            enabled: !busy,
            perform: {
                model.removeIPSW(ipsw.url)
            },
            extra: path == nil ? nil : ("Copy into Light Touch", { model.copyIn(ipsw.url) })
        )
    }

    /// The firmware this app ships prepared: always here, so it has no Delete.
    private func builtInInfo(_ builtIn: (entry: String, url: URL, bytes: Int64)) -> StorageInfo {
        let entry = model.catalog.entry(id: builtIn.entry)
        return StorageInfo(
            id: builtIn.url.path,
            title: firmwareTitle(entry) ?? builtIn.entry,
            size: size(builtIn.bytes),
            help: firmwareHelp(entry),
            icon: {
                entry?.profile?.icon
            },
            facts: [("Device", entry?.preferredName ?? builtIn.entry), ("Source", "Built in")],
            file: builtIn.url
        )
    }

    /// "iPhone3,1 7.0 (24A435)".
    private func firmwareTitle(_ entry: FirmwareCatalog.Entry?) -> String? {
        entry.map { entry in
            "\(entry.productType) \(entry.version) (\(entry.build))"
        }
    }

    /// "iPhone 4, iOS 7.0".
    private func firmwareHelp(_ entry: FirmwareCatalog.Entry?) -> String? {
        entry.map { entry in
            "\(entry.preferredName), iOS \(entry.version)"
        }
    }

    /// An app in the library: one a device has stays (the device's copy is a clone of it).
    private func appInfo(_ app: StorageUsage.LibraryApp, devices: Int) -> StorageInfo {
        let name = app.name ?? app.bundleID
        let remove = {
            model.removeApps([app.sha256])
        }
        return StorageInfo(
            id: app.sha256,
            title: name,
            subtitle: app.version,
            size: size(app.size),
            rowIcon: AppMetadataCache.shared.icon(for: app.bundleID),
            icon: {
                guard AppMetadataCache.shared.hasIcon(app.bundleID) else {
                    return nil
                }
                return NSImage(contentsOf: AppMetadataCache.shared.iconURL(app.bundleID))
            },
            facts: [
                ("Version", app.version ?? "Unknown"), ("Bundle ID", app.bundleID),
                ("On Devices", devices == 0 ? "None" : "\(devices)")
            ] + (app.minOS.map { [("Requires", "iOS \($0)")] } ?? []),
            file: IPALibrary.blob(app.sha256),
            action: "Delete…",
            enabled: devices == 0,
            perform: remove,
            confirmation: Confirmation(
                title: "Delete “\(name)”?",
                message: "You’ll need its .ipa file to install it again.",
                action: "Delete",
                perform: remove
            )
        )
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// A row's details for its info sheet and context menu: what it is, Show in Finder, and the Delete that gives its space
/// back.
private struct StorageInfo: Identifiable {
    let id: String
    let title: String
    /// Under the title (an app's version, which tells two copies of one app apart).
    var subtitle: String?
    let size: String
    /// Beside the title (an app's icon).
    var rowIcon: NSImage?
    /// The row's tooltip.
    var help: String?
    /// The sheet's icon, made only when it opens: macOS's device artwork is slow to load.
    var icon: () -> NSImage? = {
        nil
    }
    let facts: [(String, String)]
    /// What Show in Finder selects.
    var file: URL?
    /// Delete (or Remove): none for what can't be deleted, such as the firmware built into the app.
    var action: String?
    var enabled = true
    var perform: () -> Void = {
    }
    /// A second action beside Delete (Copy into Light Touch, for an IPSW that isn't copied in).
    var extra: (title: String, perform: () -> Void)?
    /// Asked before `perform`, when the deletion can't be undone.
    var confirmation: Confirmation?
}

/// A deletion that can't be undone: its question, what it means, and its button.
private struct Confirmation {
    let title: String
    let message: String
    let action: String
    let perform: () -> Void
}

extension View {
    /// Asks `confirmation` while `isPresented`; its button runs it after `first`.
    fileprivate func confirming(
        _ confirmation: Confirmation?,
        isPresented: Binding<Bool>,
        first: @escaping () -> Void = {
        }
    ) -> some View {
        confirmationDialog(confirmation?.title ?? "", isPresented: isPresented, presenting: confirmation) {
            confirmation in
            Button(confirmation.action, role: .destructive) {
                first()
                confirmation.perform()
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }
}

private struct StorageInfoSheet: View {
    let info: StorageInfo
    @State private var isConfirming = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent {
                        Text(info.size)
                    } label: {
                        Label {
                            Text(info.title)
                                .bold()
                        } icon: {
                            if let icon = info.icon() {
                                Image(nsImage: icon)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 32, height: 32)
                            }
                        }
                    }
                }

                Section {
                    ForEach(info.facts.indices, id: \.self) { index in
                        LabeledContent(info.facts[index].0, value: info.facts[index].1)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            Button("Copy Information") {
                let lines =
                    ["\(info.title), \(info.size)"]
                    + info.facts.map { fact in
                        "\(fact.0): \(fact.1)"
                    }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding([.horizontal, .bottom], 20)

            Divider()

            HStack {
                HStack {
                    if let action = info.action {
                        Button(action) {
                            if info.confirmation == nil {
                                dismiss()
                                info.perform()
                            } else {
                                isConfirming = true
                            }
                        }
                        .disabled(!info.enabled)
                    }

                    if let extra = info.extra {
                        Button(extra.title) {
                            dismiss()
                            extra.perform()
                        }
                        .disabled(!info.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 440)
        .confirming(info.confirmation, isPresented: $isConfirming) {
            dismiss()
        }
    }
}

extension StorageUsage {
    /// Settings ▸ Storage with a row of each kind, for the Settings preview: two devices (one running, so it can't be
    /// deleted), the built-in firmware, a downloaded, an imported and a referenced IPSW, the caches, and a library of apps on devices, kept and
    /// unused.
    static var preview: StorageUsage {
        let catalog = FirmwareCatalog.bundled
        let store = IPSWStore.shared
        let gb: Int64 = 1_000_000_000
        func device(_ firmware: String, base: Int64, data: Int64) -> DeviceUsage {
            let id = UUID()
            let path = "Devices/\(id.uuidString)"
            let instance = DeviceInstance(
                id: id,
                name: "",
                board: String(
                    firmware.prefix { character in
                        character != "-"
                    }
                ),
                firmware: firmware,
                created: Date(timeIntervalSinceNow: -12 * 86_400),
                base: .init(kind: .prepared, path: "\(path)/base"),
                storage: .init(
                    key: "",
                    overlay: "\(path)/overlay",
                    snapshot: "\(path)/snapshot",
                    usbmuxConf: "\(path)/usbmuxd-conf"
                )
            )
            return DeviceUsage(instance: instance, base: base, data: data, snapshot: 0)
        }
        func app(_ sha256: String, _ bundleID: String, _ name: String?, _ version: String?, _ size: Int64) -> LibraryApp
        {
            LibraryApp(sha256: sha256, bundleID: bundleID, name: name, version: version, minOS: "3.0", size: size)
        }
        func sha1(_ id: String) -> String {
            catalog.entry(id: id)?.source.sha1 ?? id
        }
        let usage = Usage(
            devices: [
                device("n72ap-7E18", base: 2 * gb, data: 340_000_000), device("k48ap-7B500", base: 3 * gb, data: gb)
            ],
            ipsws: [
                ("n45ap-4A102", store.download(sha1("n45ap-4A102")), 280_000_000, nil),
                ("k48ap-7B500", store.imported(sha1("k48ap-7B500")), 560_000_000, nil),
                (
                    "n88ap-10B500", store.imported(sha1("n88ap-10B500")), 0,
                    URL(fileURLWithPath: "/Volumes/Archive/iPhone2,1_6.1.3_10B500_Restore.ipsw")
                )
            ],
            builtIn: [
                (
                    "n72ap-7E18",
                    URL(fileURLWithPath: "/Applications/Light Touch.app/Contents/Resources/Device/n72ap-7E18.itbase"),
                    420_000_000
                )
            ],
            decrypted: 1_400_000_000,
            logs: 48_000_000,
            apps: [
                app("a1", "com.lima.doodlejump", "Doodle Jump", "1.8", 31_200_000),
                app("a2", "com.atebits.Tweetie2", "Twitter", "3.3", 2_900_000),
                app("a3", "com.burbn.instagram", "Instagram", "1.0.2", 17_700_000),
                app("a4", "com.spotify.client", "Spotify Music", "0.4", 12_200_000),
                app("a5", "com.wattpad.Wattpad", nil, nil, 734_000)
            ],
            appDevices: ["a1": 2, "a3": 1],
            unusedApps: ["a2", "a5"],
            unusedBytes: 3_634_000,
            measured: true
        )
        return StorageUsage(
            preview: usage,
            jobs: .shared,
            canDelete: { instance in
                instance.firmware != "k48ap-7B500"
            },
            label: { instance in
                catalog.entry(id: instance.firmware).map { entry in
                    SidebarList.label(for: entry, name: entry.id == "k48ap-7B500" ? "Sam’s iPad" : nil)
                }
            }
        )
    }
}

#Preview("Device details") {
    StorageInfoSheet(
        info: StorageInfo(
            id: "device",
            title: "iPod touch (2nd generation) iOS 3.1.3",
            size: "2.34 GB",
            facts: [
                ("Version", "3.1.3 (7E18)"), ("Base OS", "2 GB"), ("User Data", "340 MB"), ("Added", "Oct 30, 2026")
            ],
            action: "Delete…",
            enabled: true,
            perform: {}
        )
    )
}

#Preview("IPSW details, not copied") {
    StorageInfoSheet(
        info: StorageInfo(
            id: "ipsw",
            title: "iPhone 3GS iOS 6.1.3",
            size: "Not copied",
            facts: [
                ("Version", "6.1.3 (10B500)"),
                ("Source", "Imported"),
                ("File", "/Volumes/Archive/iPhone2,1_6.1.3_10B500_Restore.ipsw")
            ],
            action: "Remove",
            enabled: true,
            perform: {},
            extra: ("Copy into Light Touch", {})
        )
    )
}
