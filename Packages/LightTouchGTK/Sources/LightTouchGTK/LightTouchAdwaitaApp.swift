#if os(Linux)
    import Adwaita
    import CAdw
    import Foundation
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
            .defaultSize(width: 1220, height: 780)
            .title("Light Touch")
        }
    }

    // MARK: - Navigation & Inspector Enums

    enum MainPage: String, Identifiable, Equatable {
        case device
        case storage
        case settings
        case addDevice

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
            case .manual: "Manual"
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
        @State private var ipaPath = ""
        @State private var smsSender = "+1 (555) 014-2009"
        @State private var smsBody = ""
        @State private var carrierName = "Carrier"
        @State private var carrierSignal = 5
        @State private var storeCompatibleOnly = false
        @State private var tweakSignalNumbers = false
        @State private var tweakKeynoteClock = false
        @State private var tweakCleanStatusBar = false
        @State private var tweakSlowAnimations = false
        @State private var tweakCoreAnimColors = false
        @State private var tweakEmojiEverywhere = false
        @State private var tweakSafariDebug = false
        @State private var snapshotName = ""
        @State private var latText = "37.3318"
        @State private var lonText = "-122.0312"
        @State private var waybackDate = "2009-06-29"
        @State private var networkMode = 0
        @State private var lanIsolated = false
        @State private var isCharging = true
        @State private var usbConnected = true
        @State private var themeMode = 0
        @State private var clipboardPolicy = 2
        @State private var includeBezel = true
        @State private var showExperimental = false
        @State private var selectedFirmwareID = ""

        @State private var toastTitle = ""
        @State private var toastSignal = Signal()
        @State private var revision = 0

        private var model: LinuxAppModel { LinuxAppModel.shared }

        var view: Body {
            let _ = bindModelCallbacks()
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
                revision += 1
            }
            model.onToast = { [self] msg in
                toastTitle = msg
                toastSignal.signal()
            }
        }

        // MARK: - Left Sidebar (Devices + Storage + Settings)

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
                            VStack(spacing: 8) {
                                FormSection("Devices") {
                                    Form {
                                        ForEach(model.libraryModel.entries) { entry in
                                            ActionRow(model.displayName(for: entry))
                                                .subtitle(
                                                    "iOS \(entry.version) · \(entry.id == model.selectedDeviceID && model.isRunning ? "Running" : "Shut down")"
                                                )
                                                .suffix {
                                                    Button(
                                                        entry.id == model.selectedDeviceID && activePage == .device
                                                            ? "Active" : "Select"
                                                    ) {
                                                        model.selectDevice(entry.id)
                                                        activePage = .device
                                                    }
                                                    .valign(.center)
                                                }
                                        }
                                    }
                                }
                                FormSection("Library") {
                                    Form {
                                        ActionRow("Storage")
                                            .subtitle("Disk usage and firmware cache")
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
                                                    activePage = .settings
                                                }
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

        // MARK: - Main Detail Area

        @ViewBuilder var detailAreaView: Body {
            ToolbarView()
                .topToolbar {
                    HeaderBar {
                        Button(icon: .default(icon: .sidebarShow)) {
                            sidebarVisible.toggle()
                        }
                        .tooltip("Toggle Sidebar")
                    } end: {
                        HStack(spacing: 4) {
                            if activePage == .device {
                                Button("Home") { model.pressHome() }
                                Button("Lock") { model.pressLock() }
                                Button(icon: .default(icon: .objectRotateLeft)) { model.rotate(delta: -1) }
                                    .tooltip("Rotate Left")
                                Button(icon: .default(icon: .objectRotateRight)) { model.rotate(delta: 1) }
                                    .tooltip("Rotate Right")
                                Button(icon: .default(icon: .cameraPhoto)) { model.takeScreenshot() }
                                    .tooltip("Screenshot")
                                Button(model.isRecording ? "Stop" : "Record") { model.toggleRecording() }
                                    .style(model.isRecording ? "destructive-action" : "flat")
                                Button(icon: .default(icon: .sidebarShowRight)) {
                                    inspectorVisible.toggle()
                                }
                                .tooltip("Toggle Inspector")
                            } else {
                                Button("Back to Device") { activePage = .device }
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
                    }
                }
        }

        private var headerTitle: String {
            switch activePage {
            case .device: model.selectedEntry.map { model.displayName(for: $0) } ?? "Light Touch"
            case .storage: "Storage"
            case .settings: "Settings"
            case .addDevice: "Add Device"
            }
        }

        private var headerSubtitle: String {
            switch activePage {
            case .device:
                guard let e = model.selectedEntry else { return "No device selected" }
                return "iOS \(e.version) · \(model.isRunning ? (model.isSleeping ? "Asleep" : "Running") : "Shut down")"
            case .storage:
                return "Library disk usage"
            case .settings:
                return "Preferences & About"
            case .addDevice:
                return "Choose model & firmware"
            }
        }

        // MARK: - Device Workspace (Gradient Stage + Trailing Inspector)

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
                    } else if !model.isRunning, model.selectedEntry != nil {
                        HStack(spacing: 12) {
                            Text("Device is shut down")
                            Button("Start") { model.bootSelectedDevice() }
                                .style("suggested-action")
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
                            if tab == .advanced { model.refreshSnapshots() }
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

        // MARK: - Inspector: Apps (Mac AppRowCells parity)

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
                    FormSection("Install package") {
                        Form {
                            ActionRow("Install local .ipa")
                                .subtitle("Or drag and drop .ipa onto the device")
                                .suffix {
                                    Button("Choose .ipa…") { model.pickAndInstallIPA() }
                                        .style("suggested-action")
                                        .valign(.center)
                                }
                        }
                    }

                    FormSection(
                        model.isAgentAlive
                            ? "Installed Apps (\(model.installedApps.count))" : "Waiting for guest agent"
                    ) {
                        Form {
                            ForEach(model.installedApps) { app in
                                ActionRow(app.name)
                                    .subtitle(app.bundleID)
                                    .suffix {
                                        HStack(spacing: 6) {
                                            Button("Open") { model.launchGuestApp(app.bundleID) }
                                            Button(icon: .default(icon: .userTrash)) {
                                                model.uninstallGuestApp(app.bundleID)
                                            }
                                            .tooltip("Remove app")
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
                                ActionRow(item.app.name)
                                    .subtitle("\(item.app.developer ?? "") · v\(item.app.version ?? "")")
                                    .suffix {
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

        // MARK: - Inspector: Files

        @ViewBuilder var filesInspectorView: Body {
            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    Button("Up") { model.navigateFilesUp() }
                    Button("Refresh") { model.listGuestFiles() }
                    Button("Import Media…") { model.pickAndImportMedia() }
                        .style("suggested-action")
                }
                Text(model.guestFilesPath)
                    .ellipsize()
                FormSection(model.guestFilesStatus) {
                    Form {
                        ForEach(model.guestFiles) { entry in
                            ActionRow(entry.name)
                                .subtitle(entry.isDir ? "Folder" : "\(entry.size) bytes")
                                .suffix {
                                    Button(entry.isDir ? "Open" : "Save") {
                                        if entry.isDir {
                                            model.listGuestFiles(path: entry.path)
                                        } else {
                                            model.pullGuestFile(entry)
                                        }
                                    }
                                    .valign(.center)
                                }
                        }
                    }
                }
            }
        }

        // MARK: - Inspector: Controls

        @ViewBuilder var controlsInspectorView: Body {
            VStack(spacing: 12) {
                FormSection("Hardware Buttons") {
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
                        ActionRow("Audio")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Vol −") { model.pressVolDown() }
                                    Button("Vol +") { model.pressVolUp() }
                                    Button("Mute") { model.toggleMute() }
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
                        ActionRow("Update location")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("Set") {
                                        if let la = Double(latText), let lo = Double(lonText) {
                                            model.setGPS(lat: la, lon: lo)
                                        }
                                    }
                                    Button("Walk N") { model.walkGPS(dLat: 0.0005, dLon: 0) }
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
                        ActionRow("Signal: \(carrierSignal)/5 · 3G")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button("−") {
                                        carrierSignal = max(0, carrierSignal - 1)
                                        model.setCarrier(name: carrierName, signal: carrierSignal, dataType: "3G")
                                    }
                                    Button("+") {
                                        carrierSignal = min(5, carrierSignal + 1)
                                        model.setCarrier(name: carrierName, signal: carrierSignal, dataType: "3G")
                                    }
                                    Button("Apply") {
                                        model.setCarrier(name: carrierName, signal: carrierSignal, dataType: "3G")
                                    }
                                }
                                .valign(.center)
                            }
                        ActionRow("Simulate call")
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
                        ActionRow("Send SMS")
                            .suffix {
                                Button("Send") {
                                    model.sendSMS(sender: smsSender, body: smsBody)
                                    smsBody = ""
                                }
                                .style("suggested-action")
                                .valign(.center)
                            }
                    }
                }
            }
        }

        // MARK: - Inspector: Network & Wayback Machine

        @ViewBuilder var networkInspectorView: Body {
            VStack(spacing: 12) {
                FormSection("Web Access & Wayback Machine") {
                    Form {
                        ComboRow("Mode", selection: $networkMode, values: NetworkOption.allCases)
                        EntryRow("Wayback Date (YYYY-MM-DD)", text: $waybackDate)
                        SwitchRow("Isolate from local network (LAN)", isOn: $lanIsolated)
                        ActionRow("Apply network configuration")
                            .subtitle("Proxy port \(model.activeProxyPort)")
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

        // MARK: - Inspector: Advanced

        @ViewBuilder var advancedInspectorView: Body {
            VStack(spacing: 12) {
                FormSection("Machine") {
                    Form {
                        ActionRow("Power & execution")
                            .suffix {
                                HStack(spacing: 4) {
                                    Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }
                                    Button("Restart") { model.restartSelectedDevice() }
                                    Button("Shut Down") { model.stopSelectedDevice() }
                                        .style("destructive-action")
                                }
                                .valign(.center)
                            }
                        ActionRow("Diagnostics")
                            .subtitle("Export logs & metadata archive")
                            .suffix {
                                Button("Export .zip") { model.exportDiagnostics() }
                                    .valign(.center)
                            }
                        ActionRow("Erase All Content & Settings")
                            .subtitle("Reset user data; keep firmware")
                            .suffix {
                                Button("Erase") { model.eraseSelectedDevice() }
                                    .style("destructive-action")
                                    .valign(.center)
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
                        SwitchRow("Signal as Numbers", isOn: $tweakSignalNumbers)
                        SwitchRow("Keynote Clock", isOn: $tweakKeynoteClock)
                        SwitchRow("Marketing Status Bar", isOn: $tweakCleanStatusBar)
                        SwitchRow("Slow Animations", isOn: $tweakSlowAnimations)
                        SwitchRow("Core Animation Colors", isOn: $tweakCoreAnimColors)
                        SwitchRow("Emoji Keyboard Everywhere", isOn: $tweakEmojiEverywhere)
                        SwitchRow("Safari Debugging", isOn: $tweakSafariDebug)
                        ActionRow("Apply tweaks to guest")
                            .suffix {
                                Button("Apply") {
                                    model.applyTweak(.signalNumbers, enabled: tweakSignalNumbers)
                                    model.applyTweak(.keynoteClock, enabled: tweakKeynoteClock)
                                    model.applyTweak(.cleanStatusBar, enabled: tweakCleanStatusBar)
                                    model.applyTweak(.slowAnimations, enabled: tweakSlowAnimations)
                                    model.applyTweak(.coreAnimationColors, enabled: tweakCoreAnimColors)
                                    model.applyTweak(.emojiEverywhere, enabled: tweakEmojiEverywhere)
                                    model.applyTweak(.safariDebug, enabled: tweakSafariDebug)
                                }
                                .style("suggested-action")
                                .valign(.center)
                            }
                    }
                }

                FormSection("Session Log") {
                    Form {
                        ActionRow(model.sessionLog.suffix(8).joined(separator: "\n"))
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
                            FormSection("Library Storage") {
                                Form {
                                    ActionRow("Total usage")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.totalBytes))
                                    ActionRow("Devices")
                                        .subtitle(CrossPlatformStorageActions.formatBytes(report.devicesBytes))
                                    ActionRow("Firmware cache")
                                        .subtitle(
                                            CrossPlatformStorageActions.formatBytes(
                                                report.ipswsBytes + report.logsBytes)
                                        )
                                        .suffix {
                                            Button("Clear Cache") { model.clearCache() }
                                                .valign(.center)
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
                            FormSection("Appearance & Capture") {
                                Form {
                                    ComboRow("Theme", selection: $themeMode, values: ThemeOption.allCases)
                                    ComboRow("Clipboard", selection: $clipboardPolicy, values: ClipboardOption.allCases)
                                    SwitchRow("Include device frame in captures", isOn: $includeBezel)
                                    ActionRow("Save settings")
                                        .subtitle(model.resolvedScreenshotFolder)
                                        .suffix {
                                            Button("Save") {
                                                model.themeMode = Int32(themeMode)
                                                model.settings.clipboardSyncMode =
                                                    clipboardPolicy == 2
                                                    ? "automatic" : (clipboardPolicy == 1 ? "onPaste" : "off")
                                                model.settings.includeBezelInCapture = includeBezel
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
                                    ActionRow("Light Touch for Linux (Adwaita)")
                                        .subtitle(CrossPlatformHelp.aboutText)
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
                                }
                            }
                            FormSection("Available Devices") {
                                Form {
                                    ForEach(entries.map { FirmwareRowItem(entry: $0) }) { item in
                                        ActionRow("\(model.displayName(for: item.entry)) — iOS \(item.entry.version)")
                                            .subtitle("\(item.entry.board) · \(item.entry.build)")
                                            .suffix {
                                                Button("Add and Prepare") {
                                                    selectedFirmwareID = item.id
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
                        .padding(24)
                    }
            }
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
        var id: String { "\(entry.board)-\(entry.build)" }
    }
#else
    @main
    struct LightTouchAdwaitaApp {
        static func main() {}
    }
#endif
