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
        @State private var appsSubtabIsInstalled = (ProcessInfo.processInfo.environment["LTG_STORE_TAB"] != "1")
        @State private var settingsSubtabIsStorage = false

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
                    "\(model.selectedDeviceID)|\(model.selectedInstalledBundleID)|\(model.isRunning)|\(model.isSleeping)|\(model.installedApps.count)|\(model.storeApps.count)|\(model.guestFiles.count)|\(model.isRecording ? model.recordingElapsedText : "")"
                if liveStateSummary != summary {
                    liveStateSummary = summary
                }
            }
            model.onToast = { [self] msg in
                toastTitle = msg
                toastSignal.signal()
            }
            model.onOpenHelp = { [self] in
                model.activeNavTarget = "help"
                activePage = .help
                model.refreshNativeListWidgets()
            }
            model.onSelectNavTarget = { [self] target in
                switch target {
                case "addDevice":
                    activePage = .addDevice
                case "settings":
                    themeMode = Int(model.themeMode)
                    clipboardPolicy =
                        model.settings.clipboardSyncMode == "automatic"
                        ? 2 : (model.settings.clipboardSyncMode == "onPaste" ? 1 : 0)
                    includeBezel = model.settings.includeBezelInCapture
                    screenshotFolderText = model.resolvedScreenshotFolder
                    settingsSubtabIsStorage = false
                    activePage = .settings
                default:
                    if let entry = model.selectedEntry {
                        customDeviceName = model.libraryModel.customName(for: entry) ?? ""
                    }
                    activePage = .device
                }
            }
        }

        // MARK: - Left Sidebar (GNOME HIG Single-Line Navigation Rows + Pinned Footer)

        @ViewBuilder var sidebarView: Body {
            ToolbarView()
                .topToolbar {
                    HeaderBar.empty()
                        .showEndTitleButtons(false)
                        .headerBarTitle {
                            WindowTitle(subtitle: "", title: "Light Touch")
                        }
                }
                .content {
                    VStack(spacing: 0) {
                        ScrollView {
                            SidebarDevicesWidget(controller: model)
                        }
                        .vexpand()
                        Separator()
                        SidebarFooterWidget(controller: model)
                    }
                }
        }

        // MARK: - Main Detail Area (Symbolic Icon-Only HeaderBar + Crisp Title)

        @ViewBuilder var detailAreaView: Body {
            ToolbarView()
                .topToolbar {
                    HeaderBar {
                        HStack(spacing: 2) {
                            Button(icon: .default(icon: .sidebarShow)) {
                                sidebarVisible.toggle()
                            }
                            .style("flat")
                            .tooltip("Toggle Sidebar")
                            if activePage != .device {
                                Button(icon: .custom(name: "go-previous-symbolic")) {
                                    model.activeNavTarget = "device"
                                    activePage = .device
                                    model.refreshNativeListWidgets()
                                }
                                .style("flat")
                                .tooltip("Back to Device")
                            }
                        }
                    } end: {
                        HStack(spacing: 2) {
                            if activePage == .device {
                                Button(icon: .custom(name: "system-shutdown-symbolic")) {
                                    if model.isRunning {
                                        model.stopSelectedDevice()
                                    } else if let e = model.selectedEntry, model.isBasePrepared(for: e) {
                                        model.bootSelectedDevice()
                                    } else if let e = model.selectedEntry {
                                        model.prepareFirmware(e)
                                    }
                                }
                                .style("flat")
                                .tooltip(model.isRunning ? "Shut Down" : "Start Device")

                                Button(icon: .custom(name: "changes-prevent-symbolic")) { model.pressLock() }
                                    .style("flat")
                                    .tooltip("Lock / Wake (Ctrl+L)")
                                Button(icon: .custom(name: "go-home-symbolic")) { model.pressHome() }
                                    .style("flat")
                                    .tooltip("Home (Ctrl+H)")
                                Button(icon: .default(icon: .objectRotateRight)) { model.rotate(delta: 1) }
                                    .style("flat")
                                    .tooltip("Rotate (Ctrl+Right)")

                                Button(icon: .default(icon: .cameraPhoto)) { model.takeScreenshot() }
                                    .style("flat")
                                    .tooltip("Save Screenshot (Ctrl+S)")
                                Button(icon: .custom(name: "media-record-symbolic")) {
                                    model.toggleRecording()
                                }
                                .style(model.isRecording ? "destructive-action" : "flat")
                                .tooltip(
                                    model.isRecording
                                        ? "Stop Recording (\(model.recordingElapsedText)) — Esc discards"
                                        : "Record Screen (Ctrl+R)"
                                )

                                Menu(icon: .custom(name: "open-menu-symbolic")) {
                                    MenuSection {
                                        Submenu("Zoom") {
                                            MenuButton("Fit to Window") {
                                                model.zoomMode = 0
                                                model.syncStageOptions()
                                                revision += 1
                                            }
                                            MenuButton("Actual Size (1:1)") {
                                                model.zoomMode = 1
                                                model.syncStageOptions()
                                                revision += 1
                                            }
                                            MenuButton("Zoom 2×") {
                                                model.zoomMode = 2
                                                model.syncStageOptions()
                                                revision += 1
                                            }
                                        }
                                        MenuButton(model.showBezel ? "Hide Device Frame" : "Show Device Frame") {
                                            model.showBezel.toggle()
                                            model.syncStageOptions()
                                            revision += 1
                                        }
                                        MenuButton(model.showFingerDots ? "Hide Finger Dots" : "Show Finger Dots") {
                                            model.showFingerDots.toggle()
                                            model.syncStageOptions()
                                            revision += 1
                                        }
                                        MenuButton(
                                            model.showGradientBackdrop
                                                ? "Studio Card Backdrop" : "Classic Gradient Backdrop"
                                        ) {
                                            model.showGradientBackdrop.toggle()
                                            model.syncStageOptions()
                                            revision += 1
                                        }
                                    }
                                    MenuSection {
                                        MenuButton("Install App (.ipa)…") { model.pickAndInstallIPA() }
                                        MenuButton("Import Media…") { model.pickAndImportMedia() }
                                        MenuButton("Copy Screenshot") { model.copyScreenshot() }
                                        MenuButton("Save Screenshot As…") { model.saveScreenshotAs() }
                                    }
                                    MenuSection {
                                        MenuButton("Browse Files") {
                                            inspectorVisible = true
                                            inspectorTab = .files
                                            model.listGuestFiles()
                                        }
                                        MenuButton("Console & Tweaks") {
                                            inspectorVisible = true
                                            inspectorTab = .advanced
                                            model.refreshSnapshots()
                                            model.refreshHiddenApps()
                                        }
                                        MenuButton("Light Touch Help") {
                                            model.activeNavTarget = "help"
                                            activePage = .help
                                            model.refreshNativeListWidgets()
                                        }
                                        MenuButton("Open-Source Licenses") {
                                            model.activeNavTarget = "licenses"
                                            activePage = .licenses
                                            model.refreshNativeListWidgets()
                                        }
                                    }
                                }
                                .style("flat")
                                .tooltip("View & More Actions")

                                Button(icon: .default(icon: .sidebarShowRight)) {
                                    inspectorVisible.toggle()
                                }
                                .style("flat")
                                .tooltip("Toggle Inspector")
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
                    return "Preparing firmware…"
                }
                if model.isRunning {
                    if model.isRecording { return "Recording \(model.recordingElapsedText)" }
                    if model.isPaused { return "Paused" }
                    if model.isSleeping { return "Asleep" }
                    return model.isAgentAlive ? "iOS \(e.version)" : "Starting iOS…"
                }
                return model.isBasePrepared(for: e) ? "Shut down" : "Needs firmware"
            case .storage:
                return "Library disk usage"
            case .settings:
                return "Preferences, Storage & About"
            case .addDevice:
                return "Choose model & firmware"
            case .help:
                return "Searchable user guide"
            case .licenses:
                return "Third-party software notices"
            }
        }

        // MARK: - Device Workspace (Studio Stage + Clean Action Bar When Stopped + Trailing Inspector)

        @ViewBuilder var deviceWorkspaceView: Body {
            OverlaySplitView(visible: $inspectorVisible) {
                inspectorView
            } content: {
                VStack(spacing: 0) {
                    DeviceViewportWidget(controller: model)
                        .hexpand()
                        .vexpand()
                    if model.isSleeping {
                        HStack(spacing: 10) {
                            Text("Asleep")
                                .style("dim-label")
                            Button("Wake") { model.pressLock() }
                        }
                        .halign(.center)
                        .padding(8)
                    } else if let entry = model.selectedEntry, model.hasActiveJob(for: entry) {
                        HStack(spacing: 10) {
                            Text("Preparing \(model.displayName(for: entry))…")
                                .style("dim-label")
                            Button("Cancel") { model.cancelPreparation(entry) }
                        }
                        .halign(.center)
                        .padding(8)
                    } else if let entry = model.selectedEntry, !model.isRunning {
                        HStack(spacing: 8) {
                            if model.isBasePrepared(for: entry) {
                                Button("Start") { model.bootSelectedDevice() }
                                    .style("pill")
                            } else {
                                Button("Download and Prepare") { model.prepareFirmware(entry) }
                                    .style("suggested-action")
                                Button("Import IPSW…") { model.pickAndImportIPSW(for: entry) }
                            }
                        }
                        .halign(.center)
                        .padding(10)
                    }
                }
            }
            .trailingSidebar()
        }

        // MARK: - Trailing Inspector (Clean Segmented Tabs + 3-Icon Mode Strip)

        @ViewBuilder var inspectorView: Body {
            let isToolsGroup = (inspectorTab == .controls || inspectorTab == .files || inspectorTab == .advanced)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if inspectorTab == .apps {
                        HStack(spacing: 2) {
                            Button("Installed") {
                                appsSubtabIsInstalled = true
                                model.refreshGuestApps()
                            }
                            .style(appsSubtabIsInstalled ? "ltg-seg-active" : "ltg-seg-inactive")
                            .style("flat")
                            Button("Legacy Store") {
                                appsSubtabIsInstalled = false
                                if model.storeApps.isEmpty { model.searchStore(query: model.storeQueryText) }
                            }
                            .style(!appsSubtabIsInstalled ? "ltg-seg-active" : "ltg-seg-inactive")
                            .style("flat")
                        }
                        .style("ltg-seg-box")
                        .halign(.start)
                        .hexpand()
                    } else if inspectorTab == .network {
                        Text("Network")
                            .style("heading")
                            .halign(.start)
                            .hexpand()
                    } else {
                        HStack(spacing: 2) {
                            Button("Controls") { inspectorTab = .controls }
                                .style(inspectorTab == .controls ? "ltg-seg-active" : "ltg-seg-inactive")
                                .style("flat")
                            Button("Files") {
                                inspectorTab = .files
                                model.listGuestFiles()
                            }
                            .style(inspectorTab == .files ? "ltg-seg-active" : "ltg-seg-inactive")
                            .style("flat")
                            Button("System") {
                                inspectorTab = .advanced
                                model.refreshSnapshots()
                                model.refreshHiddenApps()
                            }
                            .style(inspectorTab == .advanced ? "ltg-seg-active" : "ltg-seg-inactive")
                            .style("flat")
                        }
                        .style("ltg-seg-box")
                        .halign(.start)
                        .hexpand()
                    }

                    HStack(spacing: 2) {
                        Button(icon: .custom(name: "view-app-grid-symbolic")) {
                            inspectorTab = .apps
                            model.refreshGuestApps()
                        }
                        .style(inspectorTab == .apps ? "ltg-rail-active" : "flat")
                        .tooltip("Apps")

                        Button(icon: .custom(name: "web-browser-symbolic")) {
                            inspectorTab = .network
                        }
                        .style(inspectorTab == .network ? "ltg-rail-active" : "flat")
                        .tooltip("Network")

                        Button(icon: .custom(name: "preferences-system-symbolic")) {
                            if !isToolsGroup {
                                inspectorTab = .controls
                            }
                        }
                        .style(isToolsGroup ? "ltg-rail-active" : "flat")
                        .tooltip("Controls, Files & System")
                    }
                }
                .padding(8)

                if inspectorTab == .apps {
                    appsInspectorView
                        .vexpand()
                } else {
                    ScrollView {
                        VStack(spacing: 12) {
                            switch inspectorTab {
                            case .apps: []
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
        }

        // MARK: - Inspector: Apps (Borderless Rounded-Icon Rows + Bottom [ + | − ] Bar)

        @ViewBuilder var appsInspectorView: Body {
            if appsSubtabIsInstalled {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 4) {
                            if model.installedApps.isEmpty {
                                Text(
                                    model.isAgentAlive
                                        ? "No installed apps"
                                        : (model.isRunning ? "Starting iOS…" : "Device is shut down")
                                )
                                .style("dim-label")
                                .halign(.start)
                                .padding(8)
                            }
                            InstalledAppsWidget(controller: model)
                        }
                        .padding(8)
                    }
                    .vexpand()

                    HStack(spacing: 8) {
                        HStack(spacing: 0) {
                            Button(icon: .custom(name: "list-add-symbolic")) {
                                model.pickAndInstallIPA()
                            }
                            .tooltip("Install App (.ipa)…")
                            Button(icon: .custom(name: "list-remove-symbolic")) {
                                if !model.selectedInstalledBundleID.isEmpty {
                                    let bid = model.selectedInstalledBundleID
                                    model.selectedInstalledBundleID = ""
                                    model.uninstallGuestApp(bid)
                                }
                            }
                            .insensitive(model.selectedInstalledBundleID.isEmpty)
                            .tooltip("Uninstall Selected App")
                        }
                        .style("linked")
                        .halign(.start)
                    }
                    .padding(10)
                }
            } else {
                VStack(spacing: 4) {
                    VStack(spacing: 0) {
                        StoreSearchWidget(controller: model)
                    }
                    .padding(8, .horizontal)

                    ScrollView {
                        VStack(spacing: 4) {
                            if model.storeApps.isEmpty {
                                Text(model.storeStatus)
                                    .style("dim-label")
                                    .halign(.start)
                                    .padding(8)
                            }
                            StoreAppsWidget(controller: model)
                        }
                        .padding(8)
                    }
                    .vexpand()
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
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button("General") { settingsSubtabIsStorage = false }
                        .style(!settingsSubtabIsStorage ? "raised" : "flat")
                    Button("Storage") { settingsSubtabIsStorage = true }
                        .style(settingsSubtabIsStorage ? "raised" : "flat")
                }
                .style("linked")
                .halign(.center)
                .padding(12, .top)

                if settingsSubtabIsStorage {
                    storagePageView
                        .vexpand()
                } else {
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
                                                            ? "automatic"
                                                            : (clipboardPolicy == 1 ? "onPaste" : "off")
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
                    .vexpand()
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
