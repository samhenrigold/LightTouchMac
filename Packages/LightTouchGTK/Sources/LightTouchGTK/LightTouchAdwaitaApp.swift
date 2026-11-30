#if os(Linux)
    import Adwaita
    import CAdw
    import FirmwareSchema
    import Foundation
    import HostRuntime
    import LegacyStore
    import LightTouchCore
    import LightTouchPresentation

    @main
    struct LightTouchAdwaitaApp: App {
        let app = AdwaitaApp(id: "dev.lighttouch.LightTouch")

        var scene: Scene {
            Window(id: "main") { window in
                MainContentView(window: window, app: app)
            }
            .defaultSize(width: 1260, height: 800)
            .title("Light Touch")
        }
    }

    // MARK: - Navigation & Inspector Enums

    enum MainPage: String, Identifiable, Equatable {
        case device
        case storage
        case settings
        case addDevice
        case help
        case licenses

        var id: String { rawValue }
    }

    enum InspectorTab: String, CaseIterable, Identifiable, CustomStringConvertible {
        case apps = "Apps"
        case files = "Files"
        case controls = "Controls"
        case network = "Network"
        case advanced = "Advanced"

        var id: String { rawValue }
        var description: String { rawValue }
    }

    enum ThemeOption: Int, CaseIterable, Identifiable, CustomStringConvertible {
        case system = 0
        case light = 1
        case dark = 2

        var id: Int { rawValue }
        var description: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
    }

    enum ClipboardOption: Int, CaseIterable, Identifiable, CustomStringConvertible {
        case manual = 0
        case hostToGuest = 1
        case bidirectional = 2

        var id: Int { rawValue }
        var description: String {
            switch self {
            case .manual: "Off"
            case .hostToGuest: "Host → Device"
            case .bidirectional: "Two-way sync"
            }
        }
    }

    enum NetworkOption: Int, CaseIterable, Identifiable, CustomStringConvertible {
        case direct = 0
        case wayback = 1
        case offline = 2

        var id: Int { rawValue }
        var description: String {
            switch self {
            case .direct: "Direct Internet"
            case .wayback: "Wayback Machine"
            case .offline: "Offline"
            }
        }
    }

    enum ConsoleSourceOption: Int, CaseIterable, Identifiable, CustomStringConvertible {
        case deviceConsole = 0
        case lightTouch = 1
        case emulator = 2
        case usb = 3

        var id: Int { rawValue }
        var description: String {
            ConsoleLogSource(rawValue: rawValue)?.title ?? "Device Console"
        }
    }

    enum CAColorOption: Int, CaseIterable, Identifiable, CustomStringConvertible {
        case off = 0
        case blended = 1
        case copied = 2
        case misaligned = 3
        case offscreen = 4
        case flash = 5

        var id: Int { rawValue }
        var colorValue: CoreAnimationColor? {
            switch self {
            case .off: nil
            case .blended: .blendedLayers
            case .copied: .copiedImages
            case .misaligned: .misalignedImages
            case .offscreen: .offscreenRendered
            case .flash: .flashUpdatedRegions
            }
        }
        var description: String {
            colorValue?.title ?? "Off"
        }
    }

    // MARK: - Main Window View (Aparoksha Adwaita)

    struct MainContentView: View {
        var window: AdwaitaWindow
        var app: AdwaitaApp

        @State private var sidebarVisible = true
        @State private var inspectorVisible = true
        @State private var activePage: MainPage = .device
        @State private var inspectorTab: InspectorTab = .apps
        @State private var appsSubtabIsInstalled = true

        @State private var storeQuery = ""
        @State private var storeCompatibleOnly = false
        @State private var pendingUninstallBundleID = ""

        // Files inspector state
        @State private var newFolderName = ""
        @State private var renameTargetPath = ""
        @State private var renameNewName = ""
        @State private var pendingDeleteFilePath = ""

        // Controls inspector state
        @State private var smsSender = "+1 (555) 014-2009"
        @State private var smsBody = ""
        @State private var carrierName = "Carrier"
        @State private var carrierMccMnc = "310260"
        @State private var carrierSignal = 5
        @State private var carrierRegistered = true
        @State private var carrierSimPresent = true
        @State private var latText = "37.3318"
        @State private var lonText = "-122.0312"
        @State private var isCharging = true
        @State private var usbConnected = true

        // Network inspector state
        @State private var waybackDate = "2009-06-29"
        @State private var networkMode = 0
        @State private var lanIsolated = false

        // Advanced inspector state
        @State private var customDeviceName = ""
        @State private var snapshotName = ""
        @State private var debugPortText = ""
        @State private var verboseBoot = false
        @State private var confirmErase = false
        @State private var confirmRemoveDevice = false
        @State private var caColorIndex = 0
        @State private var consoleSourceIndex = 0
        @State private var consoleFilterText = ""

        // Settings, Help & Licenses state
        @State private var themeMode = 0
        @State private var clipboardPolicy = 2
        @State private var includeBezel = true
        @State private var screenshotFolderText = ""
        @State private var showExperimental = false
        @State private var helpQuery = ""
        @State private var selectedLicenseIndex = 0

        @State private var toastTitle = ""
        @State private var toastSignal = Signal()
        @State private var revision = 0
        @State private var liveRunning = false
        @State private var liveSleeping = false
        @State private var liveAgentAlive = false
        @State private var liveStateSummary = ""

        private var model: LinuxAppModel { LinuxAppModel.shared }

        var view: Body {
            let _ = bindModelCallbacks()
            let _ = revision
            let _ = liveStateSummary
            ToastOverlay(toastTitle, signal: $toastSignal)
                .child {
                    OverlaySplitView(visible: $sidebarVisible) {
                        sidebarView
                    } content: {
                        detailAreaView
                    }
                }
        }

        private func bindModelCallbacks() {
            model.onChange = { [self] in
                if liveRunning != model.isRunning { liveRunning = model.isRunning }
                if liveSleeping != model.isSleeping { liveSleeping = model.isSleeping }
                if liveAgentAlive != model.isAgentAlive { liveAgentAlive = model.isAgentAlive }
                let summary =
                    "\(model.selectedDeviceID)|\(model.isRunning)|\(model.isSleeping)|\(model.installedApps.count)|\(model.guestFiles.count)|\(model.isRecording ? model.recordingElapsedText : "")"
                if liveStateSummary != summary {
                    liveStateSummary = summary
                }
            }
            model.onToast = { [self] msg in
                toastTitle = msg
                toastSignal.signal()
            }
            model.onOpenHelp = { [self] in
                activePage = .help
            }
        }

        // MARK: - Left Sidebar (No "Devices" Header — Parity with Mac & Windows)

        @ViewBuilder var sidebarView: Body {
            ToolbarView()
                .topToolbar {
                    HeaderBar.end {
                        Button(icon: .default(icon: .listAdd)) {
                            activePage = .addDevice
                        }
                        .tooltip("Add Device")
                    }
                    .headerBarTitle {
                        WindowTitle(subtitle: "", title: "Light Touch")
                    }
                }
                .content {
                    VStack(spacing: 8) {
                        ScrollView {
                            VStack(spacing: 12) {
                                Form {
                                    ForEach(model.libraryModel.entries) { entry in
                                        ActionRow(model.displayName(for: entry))
                                            .subtitle(sidebarSubtitle(for: entry))
                                            .suffix {
                                                Button(
                                                    entry.id == model.selectedDeviceID && activePage == .device
                                                        ? "Active" : "Select"
                                                ) {
                                                    model.selectDevice(entry.id, autoBoot: false)
                                                    customDeviceName = model.libraryModel.customName(for: entry) ?? ""
                                                    activePage = .device
                                                }
                                                .valign(.center)
                                            }
                                    }
                                }
                                FormSection("Library") {
                                    Form {
                                        ActionRow("Storage")
                                            .subtitle("Disk usage, IPSWs and cached apps")
                                            .suffix {
                                                Button("Open") { activePage = .storage }
                                                    .valign(.center)
                                            }
                                        ActionRow("Settings")
                                            .subtitle("Appearance, capture and clipboard")
                                            .suffix {
                                                Button("Open") {
                                                    themeMode = Int(model.themeMode)
                                                    clipboardPolicy =
                                                        model.settings.clipboardSyncMode == "automatic"
                                                        ? 2 : (model.settings.clipboardSyncMode == "onPaste" ? 1 : 0)
                                                    includeBezel = model.settings.includeBezelInCapture
                                                    screenshotFolderText = model.resolvedScreenshotFolder
                                                    activePage = .settings
                                                }
                                                .valign(.center)
                                            }
                                        ActionRow("Light Touch Help")
                                            .subtitle("Guides, controls and shortcuts")
                                            .suffix {
                                                Button("Open") { activePage = .help }
                                                    .valign(.center)
                                            }
                                        ActionRow("Open-Source Licenses")
                                            .subtitle("Bundled software notices")
                                            .suffix {
                                                Button("Open") { activePage = .licenses }
                                                    .valign(.center)
                                            }
                                    }
                                }
                            }
                            .padding(12)
                        }
                        .vexpand()
                    }
                }
        }

        private func sidebarSubtitle(for entry: FirmwareCatalog.Entry) -> String {
            if model.hasActiveJob(for: entry) {
                return "iOS \(entry.version) · Preparing…"
            }
            if entry.id == model.selectedDeviceID && model.isRunning {
                return "iOS \(entry.version) · \(model.isSleeping ? "Asleep" : "Running")"
            }
            if !model.isBasePrepared(for: entry) {
                return "iOS \(entry.version) · Needs firmware"
            }
            return "iOS \(entry.version) · Shut down"
        }

        // MARK: - Main Detail Area

        @ViewBuilder var detailAreaView: Body {
            ToolbarView()
                .topToolbar {
                    HeaderBar {
                        HStack(spacing: 4) {
                            Button(icon: .default(icon: .sidebarShow)) {
                                sidebarVisible.toggle()
                            }
                            .tooltip("Toggle Sidebar")
                            if activePage == .device {
                                Button(model.showBezel ? "Frame: On" : "Frame: Off") {
                                    model.showBezel.toggle()
                                    model.syncStageOptions()
                                    revision += 1
                                }
                                .style("flat")
                                Button(zoomTitle) {
                                    model.zoomMode = (model.zoomMode + 1) % 3
                                    model.syncStageOptions()
                                    revision += 1
                                }
                                .style("flat")
                            }
                        }
                    } end: {
                        HStack(spacing: 4) {
                            if activePage == .device {
                                Button("Home") { model.pressHome() }
                                Button("Lock") { model.pressLock() }
                                Button(icon: .default(icon: .objectRotateLeft)) { model.rotate(delta: -1) }
                                    .tooltip("Rotate Left (Ctrl+Left)")
                                Button(icon: .default(icon: .objectRotateRight)) { model.rotate(delta: 1) }
                                    .tooltip("Rotate Right (Ctrl+Right)")
                                Button(icon: .default(icon: .cameraPhoto)) { model.takeScreenshot() }
                                    .tooltip("Save Screenshot (Ctrl+S)")
                                Button("Copy") { model.copyScreenshot() }
                                    .style("flat")
                                    .tooltip("Copy Screenshot (Ctrl+Shift+C)")
                                Button("Save As…") { model.saveScreenshotAs() }
                                    .style("flat")
                                Button(
                                    model.isRecording
                                        ? "Stop (\(model.recordingElapsedText))"
                                        : "Record"
                                ) {
                                    model.toggleRecording()
                                }
                                .style(model.isRecording ? "destructive-action" : "flat")
                                if model.isRecording {
                                    Button("Discard") { model.discardRecording() }
                                        .style("flat")
                                }
                                Button("Help") { activePage = .help }
                                    .style("flat")
                                Button(icon: .default(icon: .sidebarShowRight)) {
                                    inspectorVisible.toggle()
                                }
                                .tooltip("Toggle Inspector")
                            } else {
                                Button("Back to Device") { activePage = .device }
                                    .style("suggested-action")
                            }
                        }
                    }
                    .headerBarTitle {
                        WindowTitle(
                            subtitle: headerSubtitle,
                            title: headerTitle
                        )
                    }
                }
                .content {
                    switch activePage {
                    case .device:
                        deviceWorkspaceView
                    case .storage:
                        storagePageView
                    case .settings:
                        settingsPageView
                    case .addDevice:
                        addDevicePageView
                    case .help:
                        helpPageView
                    case .licenses:
                        licensesPageView
                    }
                }
        }

        private var zoomTitle: String {
            switch model.zoomMode {
            case 1: "1:1"
            case 2: "2x"
            default: "Fit"
            }
        }

        private var headerTitle: String {
            switch activePage {
            case .device: model.selectedEntry.map { model.displayName(for: $0) } ?? "Light Touch"
            case .storage: "Storage"
            case .settings: "Settings"
            case .addDevice: "Add Device"
            case .help: "Light Touch Help"
            case .licenses: "Open-Source Licenses"
            }
        }

        private var headerSubtitle: String {
            switch activePage {
            case .device:
                guard let e = model.selectedEntry else { return "No device selected" }
                if model.hasActiveJob(for: e) {
                    return "iOS \(e.version) · Preparing firmware…"
                }
                return "iOS \(e.version) · \(model.isRunning ? (model.isSleeping ? "Asleep" : "Running") : "Shut down")"
            case .storage:
                return "Library disk usage"
            case .settings:
                return "Preferences & About"
            case .addDevice:
                return "Choose model & firmware"
            case .help:
                return "Searchable user guide"
            case .licenses:
                return "Third-party software notices"
            }
        }

        // MARK: - Device Workspace (Gradient Stage + Status Strip + Trailing Inspector)

        @ViewBuilder var deviceWorkspaceView: Body {
            OverlaySplitView(visible: $inspectorVisible) {
                inspectorView
            } content: {
                VStack(spacing: 0) {
                    DeviceViewportWidget(controller: model)
                        .hexpand()
                        .vexpand()
                    if model.isSleeping {
                        HStack(spacing: 12) {
                            Text("Z z z — Device is asleep")
                            Button("Wake") { model.pressLock() }
                                .style("suggested-action")
                        }
                        .padding(10)
                    } else if let entry = model.selectedEntry, model.hasActiveJob(for: entry) {
                        HStack(spacing: 12) {
                            Text("Preparing \(model.displayName(for: entry))…")
                            Button("Cancel") { model.cancelPreparation(entry) }
                                .style("destructive-action")
                        }
                        .padding(10)
                    } else if let entry = model.selectedEntry, !model.isRunning {
                        HStack(spacing: 8) {
                            if model.isBasePrepared(for: entry) {
                                Text("\(model.displayName(for: entry)) is shut down")
                                Button("Start") { model.bootSelectedDevice() }
                                    .style("suggested-action")
                            } else {
                                Text("Firmware needed for \(model.displayName(for: entry))")
                                Button("Download and Prepare") { model.prepareFirmware(entry) }
                                    .style("suggested-action")
                                Button("Import IPSW…") { model.pickAndImportIPSW(for: entry) }
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .trailingSidebar()
        }

        // MARK: - Trailing Inspector (Apps, Files, Controls, Network, Advanced)

        @ViewBuilder var inspectorView: Body {
            VStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(InspectorTab.allCases) { tab in
                        Button(tab.rawValue) {
                            inspectorTab = tab
                            if tab == .apps { model.refreshGuestApps() }
                            if tab == .files { model.listGuestFiles() }
                            if tab == .advanced {
                                model.refreshSnapshots()
                                model.refreshHiddenApps()
                            }
                        }
                        .style(inspectorTab == tab ? "suggested-action" : "flat")
                    }
                }
                .padding(8)

                ScrollView {
                    VStack(spacing: 12) {
                        switch inspectorTab {
                        case .apps: appsInspectorView
                        case .files: filesInspectorView
                        case .controls: controlsInspectorView
                        case .network: networkInspectorView
                        case .advanced: advancedInspectorView
                        }
                    }
                    .padding(12)
                }
                .vexpand()
            }
        }

        // MARK: - Inspector: Apps (Installed First, Store Second — Mac AppRowCells Parity)

        @ViewBuilder var appsInspectorView: Body {
            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    Button("Installed") {
                        appsSubtabIsInstalled = true
                        model.refreshGuestApps()
                    }
                    .style(appsSubtabIsInstalled ? "suggested-action" : "flat")
                    Button("Store") {
                        appsSubtabIsInstalled = false
                        if model.storeApps.isEmpty { model.searchStore(query: storeQuery) }
                    }
                    .style(!appsSubtabIsInstalled ? "suggested-action" : "flat")
                    Button("Refresh") {
                        if appsSubtabIsInstalled {
                            model.refreshGuestApps()
                        } else {
                            model.searchStore(query: storeQuery)
                        }
                    }
                }

                if appsSubtabIsInstalled {
                    FormSection("Install or Import") {
                        Form {
                            ActionRow("Install local .ipa")
                                .subtitle("Or drag .ipa / media onto the device")
                                .suffix {
                                    HStack(spacing: 4) {
                                        Button("Choose .ipa…") { model.pickAndInstallIPA() }
                                            .style("suggested-action")
                                        Button("Import Media…") { model.pickAndImportMedia() }
                                    }
                                    .valign(.center)
                                }
                        }
                    }

                    FormSection(
                        model.isAgentAlive
                            ? "Installed Apps (\(model.installedApps.count))"
                            : model.appsStatus
                    ) {
                        Form {
                            ForEach(model.installedApps) { app in
                                ActionRow(app.name)
                                    .subtitle(
                                        app.version.isEmpty
                                            ? app.bundleID
                                            : "\(app.bundleID) · v\(app.version)"
                                    )
                                    .suffix {
                                        HStack(spacing: 6) {
                                            Button("Open") { model.launchGuestApp(app.bundleID) }
                                            if pendingUninstallBundleID == app.bundleID {
                                                Button("Confirm") {
                                                    pendingUninstallBundleID = ""
                                                    model.uninstallGuestApp(app.bundleID)
                                                }
                                                .style("destructive-action")
                                                Button("Cancel") {
                                                    pendingUninstallBundleID = ""
                                                }
                                            } else {
                                                Button(icon: .default(icon: .userTrash)) {
                                                    pendingUninstallBundleID = app.bundleID
                                                }
                                                .tooltip("Uninstall \(app.name)")
                                            }
                                        }
                                        .valign(.center)
                                    }
                            }
                        }
                    }
                } else {
                    FormSection("Legacy Store") {
                        Form {
                            EntryRow("Search apps", text: $storeQuery)
                                .onSubmit { model.searchStore(query: storeQuery) }
                            SwitchRow("Compatible apps only", isOn: $storeCompatibleOnly)
                            ActionRow(model.storeStatus)
                                .suffix {
                                    Button("Search") { model.searchStore(query: storeQuery) }
                                        .style("suggested-action")
                                        .valign(.center)
                                }
                        }
                    }

                    FormSection("Results") {
                        Form {
                            ForEach(
                                model.storeApps
                                    .filter { !storeCompatibleOnly || ($0.compat?.compatible ?? true) }
                                    .map { StoreAppRowItem(app: $0) }
                            ) { item in
                                let existing = model.isAppInstalled(
                                    bundleID: item.app.bundleID,
                                    name: item.app.name
                                )
                                let compatNote =
                                    (item.app.compat?.compatible == false)
                                    ? " · \(item.app.compat?.reasons.first ?? "Incompatible")"
                                    : ""
                                ActionRow(item.app.name)
                                    .subtitle(
                                        "\(item.app.developer ?? "Unknown") · v\(item.app.version ?? "1.0")\(compatNote)"
                                    )
                                    .suffix {
                                        if let existing {
                                            Button("Open") { model.launchGuestApp(existing.bundleID) }
                                                .valign(.center)
                                        } else {
                                            Button("Get") { model.installStoreApp(item.app) }
                                                .style("suggested-action")
                                                .valign(.center)
                                        }
                                    }
                            }
                        }
                    }
                }
            }
        }

        // MARK: - Inspector: Files (Containers, Free Space, Upload, Save As, Mkdir, Rename, Delete)

        @ViewBuilder var filesInspectorView: Body {
            VStack(spacing: 12) {
                FormSection("Location") {
                    Form {
                        ForEach(
                            Array(model.fileContainers.enumerated()).map {
                                ContainerRowItem(index: $0.offset, container: $0.element)
                            }
                        ) { item in
                            ActionRow(item.container.title)
                                .subtitle(item.container.rootPath)
                                .suffix {
                                    Button(model.selectedContainerIndex == item.index ? "Active" : "Open") {
                                        model.selectFileContainer(item.index)
                                    }
                                    .style(
                                        model.selectedContainerIndex == item.index
                                            ? "suggested-action" : "flat"
                                    )
                                    .valign(.center)
                                }
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button("Up") { model.navigateFilesUp() }
                    Button("Refresh") { model.listGuestFiles() }
                    Button("Upload…") { model.uploadFileToCurrentGuestFolder() }
                        .style("suggested-action")
                    Button("Show Hidden: \(model.showHiddenFiles ? "On" : "Off")") {
                        model.setShowHiddenFiles(!model.showHiddenFiles)
                    }
                }

                FormSection("New Folder") {
                    Form {
                        EntryRow("Folder name", text: $newFolderName)
                            .onSubmit {
                                model.makeGuestFolder(named: newFolderName)
                                newFolderName = ""
                            }
                        ActionRow(model.guestFilesPath)
                            .suffix {
                                Button("Create") {
                                    model.makeGuestFolder(named: newFolderName)
                                    newFolderName = ""
                                }
                                .valign(.center)
                            }
                    }
                }

                if !renameTargetPath.isEmpty,
                    let target = model.guestFiles.first(where: { $0.path == renameTargetPath })
                {
                    FormSection("Rename \(target.name)") {
                        Form {
                            EntryRow("New name", text: $renameNewName)
                                .onSubmit {
                                    model.renameGuestFile(target, to: renameNewName)
                                    renameTargetPath = ""
                                }
                            ActionRow("Apply new name")
                                .suffix {
                                    HStack(spacing: 4) {
                                        Button("Rename") {
                                            model.renameGuestFile(target, to: renameNewName)
                                            renameTargetPath = ""
                                        }
                                        .style("suggested-action")
                                        Button("Cancel") { renameTargetPath = "" }
                                    }
                                    .valign(.center)
                                }
                        }
                    }
                }

                FormSection(model.guestFilesStatus) {
                    Form {
                        ForEach(model.guestFiles) { entry in
                            ActionRow(entry.name)
                                .subtitle(
                                    entry.isDir
                                        ? "Folder"
                                        : CrossPlatformStorageActions.formatBytes(entry.size)
                                )
                                .suffix {
                                    HStack(spacing: 4) {
                                        Button(entry.isDir ? "Open" : "Save…") {
                                            if entry.isDir {
                                                model.listGuestFiles(path: entry.path)
                                            } else {
                                                model.pullGuestFile(entry)
                                            }
                                        }
                                        Button("Rename") {
                                            renameTargetPath = entry.path
                                            renameNewName = entry.name
                                        }
                                        if pendingDeleteFilePath == entry.path {
                                            Button("Confirm") {
                                                pendingDeleteFilePath = ""
                                                model.deleteGuestFile(entry)
                                            }
                                            .style("destructive-action")
                                        } else {
                                            Button(icon: .default(icon: .userTrash)) {
                                                pendingDeleteFilePath = entry.path
                                            }
                                            .tooltip("Delete \(entry.name)")
                                        }
                                    }
                                    .valign(.center)
                                }
                        }
                    }
                }
            }
        }

        // MARK: - Inspector: Controls (Hardware, Audio, Keyboard, Finger Dots, Battery, GPS Walk, Carrier, Accessibility)

        @ViewBuilder var controlsInspectorView: Body {
            let iosVer = model.selectedEntry?.version ?? "3.1.3"
            VStack(spacing: 12) {
                FormSection("Hardware & Input") {
                    Form {
                        ActionRow("Device buttons")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Home") { model.pressHome() }
                                    Button("Lock") { model.pressLock() }
                                    Button("Shake") { model.shakeDevice() }
                                }
                                .valign(.center)
                            }
                        ActionRow("Volume & Ringer")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Vol −") { model.pressVolDown() }
                                    Button("Vol +") { model.pressVolUp() }
                                    Button("Ringer") { model.toggleRingerSwitch() }
                                }
                                .valign(.center)
                            }
                        ActionRow("Host Audio Output")
                            .subtitle(model.audioMuted ? "Muted" : "Streaming guest audio")
                            .suffix {
                                Button(model.audioMuted ? "Unmute" : "Mute") {
                                    model.setAudioMuted(!model.audioMuted)
                                }
                                .valign(.center)
                            }
                        ActionRow("Hardware Keyboard")
                            .subtitle(model.hardwareKeyboard ? "Connected to guest" : "On-screen keyboard")
                            .suffix {
                                Button(model.hardwareKeyboard ? "Disconnect" : "Connect") {
                                    model.setHardwareKeyboardConnected(!model.hardwareKeyboard)
                                }
                                .valign(.center)
                            }
                        ActionRow("Touch Indicator")
                            .subtitle("Draw translucent finger dots")
                            .suffix {
                                Button(model.showFingerDots ? "On" : "Off") {
                                    model.showFingerDots.toggle()
                                    model.syncStageOptions()
                                    revision += 1
                                }
                                .valign(.center)
                            }
                    }
                }

                FormSection("Battery & Power") {
                    Form {
                        ActionRow("Charge level: \(model.batteryPercent)%")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("−10%") {
                                        model.setBattery(
                                            percent: max(0, model.batteryPercent - 10),
                                            charging: isCharging,
                                            usb: usbConnected
                                        )
                                    }
                                    Button("+10%") {
                                        model.setBattery(
                                            percent: min(100, model.batteryPercent + 10),
                                            charging: isCharging,
                                            usb: usbConnected
                                        )
                                    }
                                }
                                .valign(.center)
                            }
                        SwitchRow("Charging", isOn: $isCharging)
                        SwitchRow("USB Connected", isOn: $usbConnected)
                        ActionRow("Apply power state")
                            .suffix {
                                Button("Apply") {
                                    model.setBattery(
                                        percent: model.batteryPercent,
                                        charging: isCharging,
                                        usb: usbConnected
                                    )
                                }
                                .valign(.center)
                            }
                    }
                }

                FormSection("GPS Location") {
                    Form {
                        EntryRow("Latitude", text: $latText)
                        EntryRow("Longitude", text: $lonText)
                        ActionRow(model.isWalkingGPS ? "Walking 50m circle (1 Hz)" : "Static GPS fix")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Set") {
                                        if let la = Double(latText), let lo = Double(lonText) {
                                            model.setGPS(lat: la, lon: lo)
                                        }
                                    }
                                    Button(model.isWalkingGPS ? "Stop Walk" : "Walk Circle") {
                                        if let la = Double(latText), let lo = Double(lonText) {
                                            model.gpsLat = la
                                            model.gpsLon = lo
                                        }
                                        model.toggleGPSWalk()
                                    }
                                    .style(model.isWalkingGPS ? "destructive-action" : "suggested-action")
                                    Button("Cupertino") {
                                        latText = "37.3318"
                                        lonText = "-122.0312"
                                        model.setGPS(lat: 37.3318, lon: -122.0312)
                                    }
                                }
                                .valign(.center)
                            }
                    }
                }

                FormSection("Carrier and Phone") {
                    Form {
                        EntryRow("Carrier name", text: $carrierName)
                        EntryRow("MCC / MNC (PLMN)", text: $carrierMccMnc)
                        SwitchRow("Network Registered", isOn: $carrierRegistered)
                        SwitchRow("SIM Card Present", isOn: $carrierSimPresent)
                        ActionRow("Signal: \(carrierSignal)/5 bars")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("−") { carrierSignal = max(0, carrierSignal - 1) }
                                    Button("+") { carrierSignal = min(5, carrierSignal + 1) }
                                    Button("Apply") {
                                        model.applyCarrierNetwork(
                                            name: carrierName,
                                            mccMNC: carrierMccMnc,
                                            signal: carrierSignal,
                                            registered: carrierRegistered,
                                            simPresent: carrierSimPresent
                                        )
                                    }
                                    .style("suggested-action")
                                }
                                .valign(.center)
                            }
                        ActionRow("Call state: \(model.modemStatus?.callState ?? "idle")")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Ring") { model.simulateCall(action: "incoming", number: smsSender) }
                                    Button("Answer") { model.simulateCall(action: "answer") }
                                    Button("Hang up") { model.simulateCall(action: "hangup") }
                                }
                                .valign(.center)
                            }
                    }
                }

                FormSection("SMS") {
                    Form {
                        EntryRow("From", text: $smsSender)
                        EntryRow("Message", text: $smsBody)
                            .onSubmit {
                                model.sendSMS(sender: smsSender, body: smsBody)
                                smsBody = ""
                            }
                        ActionRow("Deliver incoming SMS")
                            .suffix {
                                Button("Send") {
                                    model.sendSMS(sender: smsSender, body: smsBody)
                                    smsBody = ""
                                }
                                .style("suggested-action")
                                .valign(.center)
                            }
                        ForEach(model.sentSMS) { msg in
                            ActionRow("To \(msg.number)")
                                .subtitle(msg.text)
                        }
                    }
                }

                FormSection("Accessibility") {
                    Form {
                        ForEach(
                            AccessibilityFeature.allCases.map {
                                AccessibilityRowItem(feature: $0, version: iosVer)
                            }
                        ) { item in
                            let isOn = model.activeAccessibility.contains(item.feature)
                            ActionRow(item.feature.title(version: item.version))
                                .suffix {
                                    Button(isOn ? "On" : "Off") {
                                        model.setAccessibility(item.feature, enabled: !isOn)
                                    }
                                    .style(isOn ? "suggested-action" : "flat")
                                    .valign(.center)
                                }
                        }
                    }
                }
            }
        }

        // MARK: - Inspector: Network & Wayback Machine (HTTP + TLS 1.0 MITM HTTPS Proxy)

        @ViewBuilder var networkInspectorView: Body {
            VStack(spacing: 12) {
                FormSection("Web Access & Wayback Machine") {
                    Form {
                        ComboRow("Mode", selection: $networkMode, values: NetworkOption.allCases)
                        EntryRow("Wayback Date (YYYY-MM-DD)", text: $waybackDate)
                        ActionRow("Era presets")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("2007") { waybackDate = "2007-06-29" }
                                    Button("2009") { waybackDate = "2009-06-17" }
                                    Button("2010") { waybackDate = "2010-06-21" }
                                    Button("2012") { waybackDate = "2012-09-19" }
                                }
                                .valign(.center)
                            }
                        SwitchRow("Isolate from local network (LAN)", isOn: $lanIsolated)
                        ActionRow("Apply network configuration")
                            .subtitle(
                                model.activeProxyPort > 0
                                    ? "HTTP + TLS 1.0 HTTPS proxy active on port \(model.activeProxyPort)"
                                    : "Applies on device start"
                            )
                            .suffix {
                                Button("Apply") {
                                    model.applyNetworkMode(
                                        mode: networkMode,
                                        date: waybackDate,
                                        lanIsolated: lanIsolated
                                    )
                                }
                                .style("suggested-action")
                                .valign(.center)
                            }
                    }
                }
            }
        }

        // MARK: - Inspector: Advanced (Machine, Snapshots, Tweaks, Hidden Apps, 4-Source Console)

        @ViewBuilder var advancedInspectorView: Body {
            let iosVer = model.selectedEntry?.version ?? "3.1.3"
            VStack(spacing: 12) {
                FormSection("Machine") {
                    Form {
                        ActionRow("Execution")
                            .suffix {
                                HStack(spacing: 4) {
                                    if model.isRunning {
                                        Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }
                                        Button("Restart") { model.restartSelectedDevice() }
                                        Button("Shut Down") { model.stopSelectedDevice() }
                                            .style("destructive-action")
                                    } else {
                                        Button("Start") { model.bootSelectedDevice() }
                                            .style("suggested-action")
                                    }
                                }
                                .valign(.center)
                            }
                        EntryRow("Custom device name", text: $customDeviceName)
                            .onSubmit { model.renameSelectedDevice(to: customDeviceName) }
                        ActionRow("Save name")
                            .suffix {
                                Button("Rename") { model.renameSelectedDevice(to: customDeviceName) }
                                    .valign(.center)
                            }
                        SwitchRow("Verbose kernel boot (-v)", isOn: $verboseBoot)
                        EntryRow("GDB debug port (next boot)", text: $debugPortText)
                        ActionRow("Save boot options")
                            .suffix {
                                Button("Apply") {
                                    model.verboseBoot = verboseBoot
                                    model.debugPortText = debugPortText
                                    model.showToast("Boot options saved for next start")
                                }
                                .valign(.center)
                            }
                        ActionRow("Erase All Content & Settings")
                            .subtitle("Reset user data; keep prepared firmware")
                            .suffix {
                                if confirmErase {
                                    HStack(spacing: 4) {
                                        Button("Confirm Erase") {
                                            confirmErase = false
                                            model.eraseSelectedDevice()
                                        }
                                        .style("destructive-action")
                                        Button("Cancel") { confirmErase = false }
                                    }
                                    .valign(.center)
                                } else {
                                    Button("Erase…") { confirmErase = true }
                                        .style("destructive-action")
                                        .valign(.center)
                                }
                            }
                        ActionRow("Remove from Library")
                            .subtitle("Deletes device data from disk")
                            .suffix {
                                if confirmRemoveDevice {
                                    HStack(spacing: 4) {
                                        Button("Confirm Remove") {
                                            confirmRemoveDevice = false
                                            model.removeSelectedDevice()
                                        }
                                        .style("destructive-action")
                                        Button("Cancel") { confirmRemoveDevice = false }
                                    }
                                    .valign(.center)
                                } else {
                                    Button("Remove…") { confirmRemoveDevice = true }
                                        .valign(.center)
                                }
                            }
                    }
                }

                FormSection("Snapshots") {
                    Form {
                        EntryRow("Snapshot name", text: $snapshotName)
                            .onSubmit {
                                model.saveSnapshot(name: snapshotName)
                                snapshotName = ""
                            }
                        ActionRow("Save current state")
                            .suffix {
                                Button("Save") {
                                    model.saveSnapshot(name: snapshotName)
                                    snapshotName = ""
                                }
                                .style("suggested-action")
                                .valign(.center)
                            }
                        ForEach(model.snapshots.map { NamedItem(name: $0) }) { snap in
                            ActionRow(snap.name)
                                .suffix {
                                    Button("Restore") { model.loadSnapshot() }
                                        .valign(.center)
                                }
                        }
                    }
                }

                FormSection("Tweaks") {
                    Form {
                        ForEach(
                            Tweak.allCases
                                .filter { $0 != .coreAnimationColors && $0 != .timeMachine }
                                .map { TweakRowItem(tweak: $0, version: iosVer) }
                        ) { item in
                            let isOn = model.tweakSettings.isOn(item.tweak)
                            let note = item.tweak.note(
                                version: item.version,
                                guestTools: true,
                                clockPinned: false
                            )
                            ActionRow(item.tweak.title)
                                .subtitle(note ?? item.tweak.caption(version: item.version))
                                .suffix {
                                    Button(isOn ? "On" : "Off") {
                                        model.setTweak(item.tweak, enabled: !isOn)
                                    }
                                    .style(isOn ? "suggested-action" : "flat")
                                    .valign(.center)
                                }
                        }
                        ComboRow(
                            "Core Animation Colors",
                            selection: $caColorIndex,
                            values: CAColorOption.allCases
                        )
                        ActionRow("Apply Core Animation highlight")
                            .suffix {
                                Button("Apply") {
                                    let opt = CAColorOption(rawValue: caColorIndex) ?? .off
                                    model.setCoreAnimationColor(opt.colorValue)
                                }
                                .valign(.center)
                            }
                        let tmOn = model.tweakSettings.isOn(.timeMachine)
                        ActionRow("Time Machine (Jan 9, 2007)")
                            .subtitle("Boot guest clock at Macworld 2007")
                            .suffix {
                                Button(tmOn ? "On" : "Off") {
                                    model.setTimeMachineMacworld(!tmOn)
                                }
                                .style(tmOn ? "suggested-action" : "flat")
                                .valign(.center)
                            }
                    }
                }

                FormSection("Hidden Apple Apps") {
                    Form {
                        ActionRow("Discover internal bundles")
                            .subtitle("Field Test, DemoApp, Diagnostics")
                            .suffix {
                                Button("Refresh") { model.refreshHiddenApps() }
                                    .valign(.center)
                            }
                        ForEach(model.hiddenApps.map { HiddenAppRowItem(app: $0) }) { item in
                            ActionRow(item.app.name)
                                .subtitle(item.app.bundleID)
                                .suffix {
                                    Button("Open") { model.openHiddenApp(item.app) }
                                        .style("suggested-action")
                                        .valign(.center)
                                }
                        }
                    }
                }

                FormSection("Console & Diagnostics") {
                    Form {
                        ComboRow(
                            "Log source",
                            selection: $consoleSourceIndex,
                            values: ConsoleSourceOption.allCases
                        )
                        EntryRow("Filter lines", text: $consoleFilterText)
                            .onSubmit {
                                model.consoleSource =
                                    ConsoleLogSource(rawValue: consoleSourceIndex) ?? .deviceConsole
                                model.consoleFilter = consoleFilterText
                                revision += 1
                            }
                        ActionRow("Console controls")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Refresh") {
                                        model.consoleSource =
                                            ConsoleLogSource(rawValue: consoleSourceIndex)
                                            ?? .deviceConsole
                                        model.consoleFilter = consoleFilterText
                                        revision += 1
                                    }
                                    Button("Clear") {
                                        model.consoleSource =
                                            ConsoleLogSource(rawValue: consoleSourceIndex)
                                            ?? .deviceConsole
                                        model.clearCurrentConsole()
                                    }
                                }
                                .valign(.center)
                            }
                        ActionRow(
                            String(
                                model.currentConsoleText()
                                    .split(separator: "\n", omittingEmptySubsequences: false)
                                    .suffix(18)
                                    .joined(separator: "\n")
                            )
                        )
                        ActionRow("Diagnostics & Bug Report")
                            .subtitle("Scrubbed logs and device metadata")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Copy Info") { model.copyBugReportInfo() }
                                    Button("Export .zip…") { model.exportDiagnostics() }
                                        .style("suggested-action")
                                }
                                .valign(.center)
                            }
                    }
                }
            }
        }

        // MARK: - Storage Page

        @ViewBuilder var storagePageView: Body {
            let report = model.storageReport()
            ScrollView {
                Clamp()
                    .child {
                        VStack(spacing: 16) {
                            FormSection("Library Summary") {
                                Form {
                                    ActionRow("Total usage")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.totalBytes))
                                    ActionRow("Devices")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.devicesBytes))
                                    ActionRow("Apple Firmwares (.ipsw)")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.ipswsBytes))
                                        .suffix {
                                            Button("Import IPSW…") { model.pickAndImportIPSW() }
                                                .valign(.center)
                                        }
                                    ActionRow("Cached Apps (.ipa)")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.appsBytes))
                                        .suffix {
                                            Button("Remove Cached Apps") { model.clearCachedApps() }
                                                .valign(.center)
                                        }
                                    ActionRow("Logs & Temporary Cache")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.logsBytes))
                                        .suffix {
                                            Button("Clear Cache") { model.clearCache() }
                                                .valign(.center)
                                        }
                                }
                            }
                            if !report.items.isEmpty {
                                FormSection("Stored Items") {
                                    Form {
                                        ForEach(report.items.map { StorageRowItem(item: $0) }) { row in
                                            ActionRow(row.item.name)
                                                .subtitle(
                                                    "\(row.item.category.uppercased()) · \(CrossPlatformStorageActions.formatBytes(row.item.bytes))"
                                                )
                                                .suffix {
                                                    Button(icon: .default(icon: .userTrash)) {
                                                        model.deleteStorageItem(row.item)
                                                    }
                                                    .valign(.center)
                                                }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(24)
                    }
            }
        }

        // MARK: - Settings Page

        @ViewBuilder var settingsPageView: Body {
            ScrollView {
                Clamp()
                    .child {
                        VStack(spacing: 16) {
                            FormSection("Appearance, Clipboard & Capture") {
                                Form {
                                    ComboRow("Theme", selection: $themeMode, values: ThemeOption.allCases)
                                    ComboRow(
                                        "Clipboard sync",
                                        selection: $clipboardPolicy,
                                        values: ClipboardOption.allCases
                                    )
                                    SwitchRow("Include device frame in captures", isOn: $includeBezel)
                                    EntryRow("Capture folder", text: $screenshotFolderText)
                                    ActionRow("Save preferences")
                                        .subtitle(model.resolvedScreenshotFolder)
                                        .suffix {
                                            Button("Save") {
                                                model.themeMode = Int32(themeMode)
                                                model.settings.clipboardSyncMode =
                                                    clipboardPolicy == 2
                                                    ? "automatic" : (clipboardPolicy == 1 ? "onPaste" : "off")
                                                model.settings.includeBezelInCapture = includeBezel
                                                let folder = screenshotFolderText.trimmingCharacters(
                                                    in: .whitespacesAndNewlines
                                                )
                                                if !folder.isEmpty {
                                                    model.settings.screenshotFolder = folder
                                                }
                                                model.saveSettings()
                                                model.showToast("Settings saved")
                                            }
                                            .style("suggested-action")
                                            .valign(.center)
                                        }
                                }
                            }
                            FormSection("About Light Touch") {
                                Form {
                                    ActionRow("Light Touch")
                                        .subtitle(model.aboutCreditsText())
                                    ActionRow("Documentation & Notices")
                                        .suffix {
                                            HStack(spacing: 6) {
                                                Button("Help") { activePage = .help }
                                                Button("Open-Source Licenses") { activePage = .licenses }
                                            }
                                            .valign(.center)
                                        }
                                }
                            }
                        }
                        .padding(24)
                    }
            }
        }

        // MARK: - Searchable Help Page (Assets/Help.txt Parity)

        @ViewBuilder var helpPageView: Body {
            let topics = model.helpTopics(query: helpQuery)
            ScrollView {
                Clamp()
                    .child {
                        VStack(spacing: 16) {
                            FormSection("Search Help") {
                                Form {
                                    EntryRow("Filter topics", text: $helpQuery)
                                }
                            }
                            ForEach(
                                Array(topics.enumerated()).map {
                                    HelpRowItem(index: $0.offset, topic: $0.element)
                                }
                            ) { item in
                                FormSection(item.topic.title) {
                                    Form {
                                        ActionRow(item.topic.body)
                                    }
                                }
                            }
                        }
                        .padding(24)
                    }
            }
        }

        // MARK: - Open-Source Licenses Page (Assets/Licenses Parity)

        @ViewBuilder var licensesPageView: Body {
            let items = model.licenses()
            let safeIdx = items.isEmpty ? 0 : min(max(0, selectedLicenseIndex), items.count - 1)
            ScrollView {
                Clamp()
                    .child {
                        VStack(spacing: 16) {
                            FormSection("Components (\(items.count))") {
                                Form {
                                    ForEach(
                                        Array(items.enumerated()).map {
                                            LicenseRowItem(index: $0.offset, item: $0.element)
                                        }
                                    ) { row in
                                        ActionRow(row.item.name)
                                            .suffix {
                                                Button(safeIdx == row.index ? "Viewing" : "View") {
                                                    selectedLicenseIndex = row.index
                                                }
                                                .style(safeIdx == row.index ? "suggested-action" : "flat")
                                                .valign(.center)
                                            }
                                    }
                                }
                            }
                            if !items.isEmpty {
                                FormSection(items[safeIdx].name) {
                                    Form {
                                        ActionRow(items[safeIdx].text)
                                    }
                                }
                            }
                        }
                        .padding(24)
                    }
            }
        }

        // MARK: - Add Device Page

        @ViewBuilder var addDevicePageView: Body {
            let entries = model.catalog.entries.filter { showExperimental || DeviceCreationModel.isStable($0) }
            ScrollView {
                Clamp()
                    .child {
                        VStack(spacing: 16) {
                            FormSection("Options") {
                                Form {
                                    SwitchRow("Show experimental firmwares", isOn: $showExperimental)
                                    ActionRow("Have a local Apple IPSW file?")
                                        .subtitle("Matches SHA-1 against the catalog and prepares automatically")
                                        .suffix {
                                            Button("Import IPSW…") {
                                                model.pickAndImportIPSW()
                                                activePage = .device
                                            }
                                            .valign(.center)
                                        }
                                }
                            }
                            FormSection("Available Devices (\(entries.count))") {
                                Form {
                                    ForEach(entries.map { FirmwareRowItem(entry: $0) }) { item in
                                        ActionRow("\(model.displayName(for: item.entry)) — iOS \(item.entry.version)")
                                            .subtitle(firmwareCapabilitiesSubtitle(for: item.entry))
                                            .suffix {
                                                if model.isBasePrepared(for: item.entry) {
                                                    Button("Add Ready") {
                                                        model.libraryModel.add([item.entry.id])
                                                        model.selectDevice(item.entry.id, autoBoot: false)
                                                        activePage = .device
                                                    }
                                                    .style("suggested-action")
                                                    .valign(.center)
                                                } else {
                                                    Button("Add and Prepare") {
                                                        model.prepareFirmware(item.entry)
                                                        activePage = .device
                                                    }
                                                    .style("suggested-action")
                                                    .valign(.center)
                                                }
                                            }
                                    }
                                }
                            }
                        }
                        .padding(24)
                    }
            }
        }

        private func firmwareCapabilitiesSubtitle(for entry: FirmwareCatalog.Entry) -> String {
            var parts = ["\(entry.board) · \(entry.build)"]
            if let board = Board(rawValue: entry.board) {
                parts.append(board.arch.uppercased())
                if board.isPhone {
                    parts.append(board.hasGPS ? "Cellular + GPS" : "Cellular")
                } else {
                    parts.append("Wi-Fi")
                }
            }
            return parts.joined(separator: " · ")
        }
    }

    private struct NamedItem: Identifiable {
        let name: String
        var id: String { name }
    }

    private struct StoreAppRowItem: Identifiable {
        let app: CatalogApp
        var id: String { "\(app.name)-\(app.version ?? "")" }
    }

    private struct FirmwareRowItem: Identifiable {
        let entry: FirmwareCatalog.Entry
        var id: String { entry.id }
    }

    private struct ContainerRowItem: Identifiable {
        let index: Int
        let container: GuestFileContainer
        var id: String { "\(index)-\(container.rootPath)" }
    }

    private struct AccessibilityRowItem: Identifiable {
        let feature: AccessibilityFeature
        let version: String
        var id: Int { feature.rawValue }
    }

    private struct TweakRowItem: Identifiable {
        let tweak: Tweak
        let version: String
        var id: String { tweak.rawValue }
    }

    private struct HiddenAppRowItem: Identifiable {
        let app: HiddenApp
        var id: String { app.bundleID }
    }

    private struct StorageRowItem: Identifiable {
        let item: CrossPlatformStorageItem
        var id: String { item.path }
    }

    private struct HelpRowItem: Identifiable {
        let index: Int
        let topic: CrossPlatformHelpItem
        var id: String { "\(index)-\(topic.title)" }
    }

    private struct LicenseRowItem: Identifiable {
        let index: Int
        let item: CrossPlatformLicenseItem
        var id: String { "\(index)-\(item.directory)" }
    }
#else
    @main
    struct LightTouchAdwaitaApp {
        static func main() {}
    }
#endif
