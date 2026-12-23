#pragma once
#include "pch.h"

struct DeviceRecord {
    std::string id;
    std::string displayName;
    std::string modelName;
    std::string osVersion;
    std::string board;
    std::string build;
    std::string status; // "Running", "Saved", "Shut down", "Preparing"
    bool isBootableLocally = false;
    bool isLiveQemuRunning = false;
    bool hasCellular = false;
    bool isIPad = false;
    int screenWidth = 320;
    int screenHeight = 480;
    bool isPreparing = false;
    double prepProgress = 0.0;
    std::string prepPhase;
};

struct CatalogEntryRecord {
    std::string id;
    std::string board;
    std::string build;
    std::string version;
    int64_t downloadBytes = 0;
    bool isExperimental = false;
    bool isAdded = false;
    std::string statusText;
    std::string featuresSummary;
};

struct CatalogGroupRecord {
    std::string id;
    std::string name;
    std::string productType;
    std::vector<CatalogEntryRecord> entries;
};

struct StoreAppRecord {
    int ipaID = 0;
    std::string bundleID;
    std::string name;
    std::string developer;
    std::string version;
    std::string minOS;
    int64_t size = 0;
    std::string subtitle;
    bool compatible = true;
    std::string reason;
    std::string downloadURL;
    std::string iconURL;
    std::string iconPath;
};

struct StoreStateRecord {
    std::string query;
    bool isSearching = false;
    bool failed = false;
    std::string statusText;
    std::vector<StoreAppRecord> apps;
};

struct StorageDeviceRecord {
    std::string id;
    std::string name;
    int64_t baseBytes = 0;
    int64_t dataBytes = 0;
    int64_t snapshotBytes = 0;
};

struct StorageSnapshotRecord {
    bool measured = false;
    int64_t totalBytes = 0;
    int64_t devicesBytes = 0;
    int64_t ipswBytes = 0;
    int64_t decryptedBytes = 0;
    int64_t logsBytes = 0;
    int64_t appsBytes = 0;
    std::vector<StorageDeviceRecord> devices;
};

struct GuestFileEntryRecord {
    std::string name;
    std::string path;
    bool isDir = false;
    int64_t size = 0;
};

struct GuestAppEntryRecord {
    std::string bundleID;
    std::string name;
    std::string version;
    int64_t sizeBytes = 0;
    std::string subtitle;
    std::string containerPath;
    std::string iconPath;
};

struct GuestFileContainerRecord {
    std::string title;
    std::string rootPath;
};

struct GuestStateRecord {
    bool agentAlive = false;
    int agentStatus = 0;
    bool locked = false;
    std::string frontmost;
    std::string filesPath = "/var/mobile/Media";
    std::string filesStatus;
    std::vector<GuestFileEntryRecord> files;
    std::vector<GuestFileContainerRecord> fileContainers;
    int64_t freeSpaceBytes = 0;
    bool showHiddenFiles = false;
    std::string appsStatus;
    std::vector<GuestAppEntryRecord> apps;
    std::string transferStatus;
};

struct HelpTopicRecord {
    std::string title;
    std::string body;
};

struct LicenseEntryRecord {
    std::string name;
    std::string directory;
    std::string text;
};

class SwiftBridgeClient {
  public:
    using StateCallback = void (*)(void *);

    SwiftBridgeClient() = default;
    ~SwiftBridgeClient() { Shutdown(); }

    static std::wstring ExeDirectory() {
        wchar_t buf[1024]{};
        DWORD len = GetModuleFileNameW(nullptr, buf, 1024);
        if (len == 0)
            return L".";
        std::wstring p(buf, len);
        auto pos = p.find_last_of(L"\\/");
        return pos == std::wstring::npos ? L"." : p.substr(0, pos);
    }

    bool Initialize(std::string const &stateRoot, std::string const &catalogPath, StateCallback cb, void *ctx) {
        SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS | LOAD_LIBRARY_SEARCH_USER_DIRS);
        auto exeDir = ExeDirectory();
        AddDllDirectory(exeDir.c_str());
        AddDllDirectory(L"C:\\Users\\shg\\AppData\\Local\\Programs\\Swift\\Runtimes\\6.4.1\\usr\\bin");
        AddDllDirectory(L"C:\\msys64\\ucrt64\\bin");

        std::wstring dllBeside = exeDir + L"\\LightTouchSwiftBridge.dll";
        m_mod = LoadLibraryExW(dllBeside.c_str(), nullptr, LOAD_WITH_ALTERED_SEARCH_PATH);
        if (!m_mod) {
            m_mod = LoadLibraryW(L"LightTouchSwiftBridge.dll");
        }
        if (!m_mod) {
            return false;
        }
        m_create = reinterpret_cast<CreateFn>(GetProcAddress(m_mod, "lt_bridge_create"));
        m_destroy = reinterpret_cast<DestroyFn>(GetProcAddress(m_mod, "lt_bridge_destroy"));
        m_freeStr = reinterpret_cast<FreeStrFn>(GetProcAddress(m_mod, "lt_bridge_free_string"));
        m_getDevices = reinterpret_cast<GetDevicesFn>(GetProcAddress(m_mod, "lt_bridge_get_devices_json"));
        m_getCatalog = reinterpret_cast<GetCatalogFn>(GetProcAddress(m_mod, "lt_bridge_get_catalog_json"));
        m_addDevice = reinterpret_cast<AddDeviceFn>(GetProcAddress(m_mod, "lt_bridge_add_device"));
        m_renameDevice = reinterpret_cast<RenameDeviceFn>(GetProcAddress(m_mod, "lt_bridge_rename_device"));
        m_removeDevice = reinterpret_cast<RemoveDeviceFn>(GetProcAddress(m_mod, "lt_bridge_remove_device"));
        m_pump = reinterpret_cast<PumpFn>(GetProcAddress(m_mod, "lt_bridge_pump"));
        m_isSleeping = reinterpret_cast<IsSleepingFn>(GetProcAddress(m_mod, "lt_bridge_is_sleeping"));
        m_bootDevice = reinterpret_cast<BootDeviceFn>(GetProcAddress(m_mod, "lt_bridge_boot_device"));
        m_stopDevice = reinterpret_cast<StopDeviceFn>(GetProcAddress(m_mod, "lt_bridge_stop_device"));
        m_pollFrame = reinterpret_cast<PollFrameFn>(GetProcAddress(m_mod, "lt_bridge_poll_frame"));
        m_touch = reinterpret_cast<TouchFn>(GetProcAddress(m_mod, "lt_bridge_touch"));
        m_touch2 = reinterpret_cast<Touch2Fn>(GetProcAddress(m_mod, "lt_bridge_touch2"));
        m_button = reinterpret_cast<ButtonFn>(GetProcAddress(m_mod, "lt_bridge_button"));
        m_machineOp = reinterpret_cast<MachineOpFn>(GetProcAddress(m_mod, "lt_bridge_machine_op"));
        m_rotate = reinterpret_cast<RotateFn>(GetProcAddress(m_mod, "lt_bridge_rotate"));
        m_shake = reinterpret_cast<ShakeFn>(GetProcAddress(m_mod, "lt_bridge_shake"));
        m_paste = reinterpret_cast<PasteFn>(GetProcAddress(m_mod, "lt_bridge_paste"));
        m_getLogs = reinterpret_cast<GetLogsFn>(GetProcAddress(m_mod, "lt_bridge_get_logs"));
        m_canPrepare = reinterpret_cast<CanPrepareFn>(GetProcAddress(m_mod, "lt_bridge_can_prepare"));
        m_prepareDevice = reinterpret_cast<PrepareDeviceFn>(GetProcAddress(m_mod, "lt_bridge_prepare_device"));
        m_importIpsw = reinterpret_cast<ImportIpswFn>(GetProcAddress(m_mod, "lt_bridge_import_ipsw"));
        m_cancelJob = reinterpret_cast<CancelJobFn>(GetProcAddress(m_mod, "lt_bridge_cancel_job"));
        m_searchStore = reinterpret_cast<SearchStoreFn>(GetProcAddress(m_mod, "lt_bridge_search_store"));
        m_getStoreResults =
            reinterpret_cast<GetStoreResultsFn>(GetProcAddress(m_mod, "lt_bridge_get_store_results_json"));
        m_refreshStorage = reinterpret_cast<RefreshStorageFn>(GetProcAddress(m_mod, "lt_bridge_refresh_storage"));
        m_getStorage = reinterpret_cast<GetStorageFn>(GetProcAddress(m_mod, "lt_bridge_get_storage_json"));
        m_setNetRestrict = reinterpret_cast<SetNetRestrictFn>(GetProcAddress(m_mod, "lt_bridge_set_net_restrict"));
        m_modemSet = reinterpret_cast<ModemSetFn>(GetProcAddress(m_mod, "lt_bridge_modem_set"));
        m_key = reinterpret_cast<KeyFn>(GetProcAddress(m_mod, "lt_bridge_key"));
        m_screenVisible = reinterpret_cast<ScreenVisibleFn>(GetProcAddress(m_mod, "lt_bridge_screen_visible"));
        m_getGuestState = reinterpret_cast<GetGuestStateFn>(GetProcAddress(m_mod, "lt_bridge_guest_state_json"));
        m_listGuestFiles = reinterpret_cast<ListGuestFilesFn>(GetProcAddress(m_mod, "lt_bridge_guest_list_files"));
        m_pullGuestFile = reinterpret_cast<PullGuestFileFn>(GetProcAddress(m_mod, "lt_bridge_guest_pull_file"));
        m_pushGuestFile = reinterpret_cast<PushGuestFileFn>(GetProcAddress(m_mod, "lt_bridge_guest_push_file"));
        m_listGuestApps = reinterpret_cast<ListGuestAppsFn>(GetProcAddress(m_mod, "lt_bridge_guest_list_apps"));
        m_launchGuestApp = reinterpret_cast<LaunchGuestAppFn>(GetProcAddress(m_mod, "lt_bridge_guest_launch_app"));
        m_installIpa = reinterpret_cast<InstallIpaFn>(GetProcAddress(m_mod, "lt_bridge_install_ipa"));
        m_uninstallGuestApp =
            reinterpret_cast<UninstallGuestAppFn>(GetProcAddress(m_mod, "lt_bridge_guest_uninstall_app"));
        m_storeDownloadIpa =
            reinterpret_cast<StoreDownloadIpaFn>(GetProcAddress(m_mod, "lt_bridge_store_download_ipa"));
        m_setBattery = reinterpret_cast<SetBatteryFn>(GetProcAddress(m_mod, "lt_bridge_set_battery"));
        m_setUsb = reinterpret_cast<SetUsbFn>(GetProcAddress(m_mod, "lt_bridge_set_usb"));
        m_saveSnapshot = reinterpret_cast<SaveSnapshotFn>(GetProcAddress(m_mod, "lt_bridge_save_snapshot"));
        m_resumeSnapshot = reinterpret_cast<SaveSnapshotFn>(GetProcAddress(m_mod, "lt_bridge_resume_snapshot"));
        m_setAttitude = reinterpret_cast<SetAttitudeFn>(GetProcAddress(m_mod, "lt_bridge_set_attitude"));
        m_setCompass = reinterpret_cast<SetCompassFn>(GetProcAddress(m_mod, "lt_bridge_set_compass"));
        m_setHardwareKeyboard = reinterpret_cast<SetUsbFn>(GetProcAddress(m_mod, "lt_bridge_set_hardware_keyboard"));
        m_setLocalNetwork = reinterpret_cast<SetUsbFn>(GetProcAddress(m_mod, "lt_bridge_set_local_network"));
        m_eraseDevice = reinterpret_cast<RemoveDeviceFn>(GetProcAddress(m_mod, "lt_bridge_erase_device"));
        m_bugReportInfo = reinterpret_cast<GetLogsFn>(GetProcAddress(m_mod, "lt_bridge_bug_report_info"));
        m_exportDiagnostics = reinterpret_cast<InstallIpaFn>(GetProcAddress(m_mod, "lt_bridge_export_diagnostics"));
        m_getGuestClipboard =
            reinterpret_cast<GetGuestClipboardFn>(GetProcAddress(m_mod, "lt_bridge_get_guest_clipboard"));
        m_setAccessibility = reinterpret_cast<SetAccessibilityFn>(GetProcAddress(m_mod, "lt_bridge_set_accessibility"));
        m_applyTweak = reinterpret_cast<ApplyTweakFn>(GetProcAddress(m_mod, "lt_bridge_apply_tweak"));
        m_storageReportJson = reinterpret_cast<GetStorageFn>(GetProcAddress(m_mod, "lt_bridge_storage_report_json"));
        m_deleteStorageItem = reinterpret_cast<RemoveDeviceFn>(GetProcAddress(m_mod, "lt_bridge_delete_storage_item"));
        m_removeCachedApps = reinterpret_cast<CanPrepareFn>(GetProcAddress(m_mod, "lt_bridge_remove_cached_apps"));
        m_getSettingsJson = reinterpret_cast<GetStorageFn>(GetProcAddress(m_mod, "lt_bridge_get_settings_json"));
        m_saveSettingsJson = reinterpret_cast<RemoveDeviceFn>(GetProcAddress(m_mod, "lt_bridge_save_settings_json"));
        m_aboutText = reinterpret_cast<AboutTextFn>(GetProcAddress(m_mod, "lt_bridge_about_text"));
        m_forceStop = reinterpret_cast<SaveSnapshotFn>(GetProcAddress(m_mod, "lt_bridge_force_stop"));
        m_setWayback = reinterpret_cast<InstallIpaFn>(GetProcAddress(m_mod, "lt_bridge_set_wayback"));
        m_importMedia = reinterpret_cast<InstallIpaFn>(GetProcAddress(m_mod, "lt_bridge_import_media"));
        m_helpTopicsJson = reinterpret_cast<HelpTopicsFn>(GetProcAddress(m_mod, "lt_bridge_help_topics_json"));
        m_licensesJson = reinterpret_cast<AboutTextFn>(GetProcAddress(m_mod, "lt_bridge_licenses_json"));
        m_hiddenAppsJson = reinterpret_cast<GetLogsFn>(GetProcAddress(m_mod, "lt_bridge_hidden_apps_json"));
        m_guestFileOp = reinterpret_cast<ApplyTweakFn>(GetProcAddress(m_mod, "lt_bridge_guest_file_op"));
        m_consoleLog = reinterpret_cast<ConsoleLogFn>(GetProcAddress(m_mod, "lt_bridge_console_log"));
        m_toggleGpsWalk = reinterpret_cast<ToggleWalkFn>(GetProcAddress(m_mod, "lt_bridge_toggle_gps_walk"));

        if (!m_create || !m_getDevices)
            return false;
        m_handle = m_create(stateRoot.c_str(), catalogPath.c_str(), cb, ctx);
        return m_handle != nullptr;
    }

    void Shutdown() {
        if (m_handle && m_destroy) {
            m_destroy(m_handle);
            m_handle = nullptr;
        }
        if (m_mod) {
            FreeLibrary(m_mod);
            m_mod = nullptr;
        }
    }

    bool IsConnected() const { return m_handle != nullptr; }

    std::vector<DeviceRecord> GetDevices() const {
        std::vector<DeviceRecord> out;
        if (!m_handle || !m_getDevices)
            return out;
        char *raw = m_getDevices(m_handle);
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);

        winrt::Windows::Data::Json::JsonArray arr{nullptr};
        if (!winrt::Windows::Data::Json::JsonArray::TryParse(wjson, arr))
            return out;
        for (uint32_t i = 0; i < arr.Size(); ++i) {
            auto obj = arr.GetObjectAt(i);
            DeviceRecord d;
            d.id = WideToUtf8(obj.GetNamedString(L"id", L""));
            d.displayName = WideToUtf8(obj.GetNamedString(L"displayName", L""));
            d.modelName = WideToUtf8(obj.GetNamedString(L"modelName", L""));
            d.osVersion = WideToUtf8(obj.GetNamedString(L"osVersion", L""));
            d.board = WideToUtf8(obj.GetNamedString(L"board", L""));
            d.build = WideToUtf8(obj.GetNamedString(L"build", L""));
            d.status = WideToUtf8(obj.GetNamedString(L"status", L"Shut down"));
            d.isBootableLocally = obj.GetNamedBoolean(L"isBootableLocally", false);
            d.isLiveQemuRunning = obj.GetNamedBoolean(L"isLiveQemuRunning", false);
            d.hasCellular = obj.GetNamedBoolean(L"hasCellular", false);
            d.isIPad = obj.GetNamedBoolean(L"isIPad", false);
            d.screenWidth = static_cast<int>(obj.GetNamedNumber(L"screenWidth", 320));
            d.screenHeight = static_cast<int>(obj.GetNamedNumber(L"screenHeight", 480));
            d.isPreparing = obj.GetNamedBoolean(L"isPreparing", false);
            d.prepProgress = obj.GetNamedNumber(L"prepProgress", 0.0);
            d.prepPhase = WideToUtf8(obj.GetNamedString(L"prepPhase", L""));
            out.push_back(std::move(d));
        }
        return out;
    }

    std::vector<CatalogGroupRecord> GetCatalog(bool showExperimental) const {
        std::vector<CatalogGroupRecord> out;
        if (!m_handle || !m_getCatalog)
            return out;
        char *raw = m_getCatalog(m_handle, showExperimental ? 1 : 0);
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);

        winrt::Windows::Data::Json::JsonArray arr{nullptr};
        if (!winrt::Windows::Data::Json::JsonArray::TryParse(wjson, arr))
            return out;
        for (uint32_t i = 0; i < arr.Size(); ++i) {
            auto obj = arr.GetObjectAt(i);
            CatalogGroupRecord g;
            g.id = WideToUtf8(obj.GetNamedString(L"id", L""));
            g.name = WideToUtf8(obj.GetNamedString(L"name", L""));
            g.productType = WideToUtf8(obj.GetNamedString(L"productType", L""));
            auto entries = obj.GetNamedArray(L"entries");
            for (uint32_t j = 0; j < entries.Size(); ++j) {
                auto eo = entries.GetObjectAt(j);
                CatalogEntryRecord e;
                e.id = WideToUtf8(eo.GetNamedString(L"id", L""));
                e.board = WideToUtf8(eo.GetNamedString(L"board", L""));
                e.build = WideToUtf8(eo.GetNamedString(L"build", L""));
                e.version = WideToUtf8(eo.GetNamedString(L"version", L""));
                e.downloadBytes = static_cast<int64_t>(eo.GetNamedNumber(L"downloadBytes", 0));
                e.isExperimental = eo.GetNamedBoolean(L"isExperimental", false);
                e.isAdded = eo.GetNamedBoolean(L"isAdded", false);
                e.statusText = WideToUtf8(eo.GetNamedString(L"statusText", L""));
                e.featuresSummary = WideToUtf8(eo.GetNamedString(L"featuresSummary", L""));
                g.entries.push_back(std::move(e));
            }
            out.push_back(std::move(g));
        }
        return out;
    }

    bool AddDevice(std::string const &catalogID, std::string const &customName) {
        if (!m_handle || !m_addDevice)
            return false;
        return m_addDevice(m_handle, catalogID.c_str(), customName.c_str()) != 0;
    }

    bool RenameDevice(std::string const &deviceID, std::string const &newName) {
        if (!m_handle || !m_renameDevice)
            return false;
        return m_renameDevice(m_handle, deviceID.c_str(), newName.c_str()) != 0;
    }

    bool RemoveDevice(std::string const &deviceID) {
        if (!m_handle || !m_removeDevice)
            return false;
        return m_removeDevice(m_handle, deviceID.c_str()) != 0;
    }

    bool BootDevice(std::string const &deviceID) {
        if (!m_handle || !m_bootDevice)
            return false;
        return m_bootDevice(m_handle, deviceID.c_str()) != 0;
    }

    bool StopDevice(std::string const &deviceID) {
        if (!m_handle || !m_stopDevice)
            return false;
        return m_stopDevice(m_handle, deviceID.c_str()) != 0;
    }

    bool PollFrame(std::string const &deviceID, const void **pixels, int32_t *w, int32_t *h, uint64_t *seq) {
        if (!m_handle || !m_pollFrame)
            return false;
        return m_pollFrame(m_handle, deviceID.c_str(), pixels, w, h, seq) != 0;
    }

    void SendTouch(std::string const &deviceID, int32_t finger, int32_t phase, double nx, double ny) {
        if (m_handle && m_touch)
            m_touch(m_handle, deviceID.c_str(), finger, phase, nx, ny);
    }

    void SendTouch2(std::string const &deviceID, int32_t phase, double nx, double ny) {
        if (m_handle && m_touch2)
            m_touch2(m_handle, deviceID.c_str(), phase, nx, ny);
    }

    void SendButton(std::string const &deviceID, int32_t code, bool down) {
        if (m_handle && m_button)
            m_button(m_handle, deviceID.c_str(), code, down ? 1 : 0);
    }

    void SendMachineOp(std::string const &deviceID, std::string const &op) {
        if (m_handle && m_machineOp)
            m_machineOp(m_handle, deviceID.c_str(), op.c_str());
    }

    void SendRotate(std::string const &deviceID, bool clockwise) {
        if (m_handle && m_rotate)
            m_rotate(m_handle, deviceID.c_str(), clockwise ? 1 : 0);
    }

    void SendShake(std::string const &deviceID) {
        if (m_handle && m_shake)
            m_shake(m_handle, deviceID.c_str());
    }

    void SendPaste(std::string const &deviceID, std::string const &text) {
        if (m_handle && m_paste)
            m_paste(m_handle, deviceID.c_str(), text.c_str());
    }

    std::string GetLogs(std::string const &deviceID) const {
        if (!m_handle || !m_getLogs)
            return "";
        char *raw = m_getLogs(m_handle, deviceID.c_str());
        if (!raw)
            return "";
        std::string s(raw);
        if (m_freeStr)
            m_freeStr(raw);
        return s;
    }

    bool CanPrepare() const { return m_handle && m_canPrepare && m_canPrepare(m_handle) != 0; }

    bool PrepareDevice(std::string const &catalogID) {
        if (!m_handle || !m_prepareDevice)
            return false;
        return m_prepareDevice(m_handle, catalogID.c_str()) != 0;
    }

    bool ImportIPSW(std::string const &ipswPath) {
        if (!m_handle || !m_importIpsw)
            return false;
        return m_importIpsw(m_handle, ipswPath.c_str()) != 0;
    }

    bool CancelJob(std::string const &catalogID) {
        if (!m_handle || !m_cancelJob)
            return false;
        return m_cancelJob(m_handle, catalogID.c_str()) != 0;
    }

    void SearchStore(std::string const &deviceID, std::string const &query) {
        if (m_handle && m_searchStore)
            m_searchStore(m_handle, deviceID.c_str(), query.c_str());
    }

    StoreStateRecord GetStoreResults(std::string const &deviceID) const {
        StoreStateRecord out;
        if (!m_handle || !m_getStoreResults)
            return out;
        char *raw = m_getStoreResults(m_handle, deviceID.c_str());
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);

        winrt::Windows::Data::Json::JsonObject obj{nullptr};
        if (!winrt::Windows::Data::Json::JsonObject::TryParse(wjson, obj))
            return out;
        out.query = WideToUtf8(obj.GetNamedString(L"query", L""));
        out.isSearching = obj.GetNamedBoolean(L"isSearching", false);
        out.failed = obj.GetNamedBoolean(L"failed", false);
        out.statusText = WideToUtf8(obj.GetNamedString(L"statusText", L""));
        if (obj.HasKey(L"apps")) {
            auto arr = obj.GetNamedArray(L"apps");
            for (uint32_t i = 0; i < arr.Size(); ++i) {
                auto a = arr.GetObjectAt(i);
                StoreAppRecord r;
                r.ipaID = static_cast<int>(a.GetNamedNumber(L"ipaID", 0));
                r.bundleID = WideToUtf8(a.GetNamedString(L"bundleID", L""));
                r.name = WideToUtf8(a.GetNamedString(L"name", L""));
                r.developer = WideToUtf8(a.GetNamedString(L"developer", L""));
                r.version = WideToUtf8(a.GetNamedString(L"version", L""));
                r.minOS = WideToUtf8(a.GetNamedString(L"minOS", L""));
                r.size = static_cast<int64_t>(a.GetNamedNumber(L"size", 0));
                r.subtitle = WideToUtf8(a.GetNamedString(L"subtitle", L""));
                r.compatible = a.GetNamedBoolean(L"compatible", true);
                r.reason = WideToUtf8(a.GetNamedString(L"reason", L""));
                r.downloadURL = WideToUtf8(a.GetNamedString(L"downloadURL", L""));
                r.iconURL = WideToUtf8(a.GetNamedString(L"iconURL", L""));
                if (a.HasKey(L"iconPath") &&
                    a.GetNamedValue(L"iconPath").ValueType() == winrt::Windows::Data::Json::JsonValueType::String) {
                    r.iconPath = WideToUtf8(a.GetNamedString(L"iconPath", L""));
                }
                out.apps.push_back(std::move(r));
            }
        }
        return out;
    }

    void RefreshStorage() {
        if (m_handle && m_refreshStorage)
            m_refreshStorage(m_handle);
    }

    StorageSnapshotRecord GetStorage() const {
        StorageSnapshotRecord out;
        if (!m_handle || !m_getStorage)
            return out;
        char *raw = m_getStorage(m_handle);
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);

        winrt::Windows::Data::Json::JsonObject obj{nullptr};
        if (!winrt::Windows::Data::Json::JsonObject::TryParse(wjson, obj))
            return out;
        out.measured = obj.GetNamedBoolean(L"measured", false);
        out.totalBytes = static_cast<int64_t>(obj.GetNamedNumber(L"totalBytes", 0));
        out.devicesBytes = static_cast<int64_t>(obj.GetNamedNumber(L"devicesBytes", 0));
        out.ipswBytes = static_cast<int64_t>(obj.GetNamedNumber(L"ipswBytes", 0));
        out.decryptedBytes = static_cast<int64_t>(obj.GetNamedNumber(L"decryptedBytes", 0));
        out.logsBytes = static_cast<int64_t>(obj.GetNamedNumber(L"logsBytes", 0));
        out.appsBytes = static_cast<int64_t>(obj.GetNamedNumber(L"appsBytes", 0));
        if (obj.HasKey(L"devices")) {
            auto arr = obj.GetNamedArray(L"devices");
            for (uint32_t i = 0; i < arr.Size(); ++i) {
                auto d = arr.GetObjectAt(i);
                StorageDeviceRecord r;
                r.id = WideToUtf8(d.GetNamedString(L"id", L""));
                r.name = WideToUtf8(d.GetNamedString(L"name", L""));
                r.baseBytes = static_cast<int64_t>(d.GetNamedNumber(L"baseBytes", 0));
                r.dataBytes = static_cast<int64_t>(d.GetNamedNumber(L"dataBytes", 0));
                r.snapshotBytes = static_cast<int64_t>(d.GetNamedNumber(L"snapshotBytes", 0));
                out.devices.push_back(std::move(r));
            }
        }
        return out;
    }

    void SetNetRestrict(std::string const &id, bool offline) {
        if (m_handle && m_setNetRestrict)
            m_setNetRestrict(m_handle, id.c_str(), offline ? 1 : 0);
    }

    void ModemSet(std::string const &id, std::string const &prop, std::string const &val) {
        if (m_handle && m_modemSet)
            m_modemSet(m_handle, id.c_str(), prop.c_str(), val.c_str());
    }

    void SendKey(std::string const &id, int32_t macKeyCode, bool down) {
        if (m_handle && m_key)
            m_key(m_handle, id.c_str(), macKeyCode, down ? 1 : 0);
    }

    void SetScreenVisible(std::string const &id, bool visible) {
        if (m_handle && m_screenVisible)
            m_screenVisible(m_handle, id.c_str(), visible ? 1 : 0);
    }

    void ListGuestFiles(std::string const &id, std::string const &path) {
        if (m_handle && m_listGuestFiles)
            m_listGuestFiles(m_handle, id.c_str(), path.c_str());
    }

    void PullGuestFile(std::string const &id, std::string const &remotePath, std::string const &localPath) {
        if (m_handle && m_pullGuestFile)
            m_pullGuestFile(m_handle, id.c_str(), remotePath.c_str(), localPath.c_str());
    }

    void PushGuestFile(std::string const &id, std::string const &localPath, std::string const &remoteDir) {
        if (m_handle && m_pushGuestFile)
            m_pushGuestFile(m_handle, id.c_str(), localPath.c_str(), remoteDir.c_str());
    }

    void ListGuestApps(std::string const &id) {
        if (m_handle && m_listGuestApps)
            m_listGuestApps(m_handle, id.c_str());
    }

    void LaunchGuestApp(std::string const &id, std::string const &bundleID) {
        if (m_handle && m_launchGuestApp)
            m_launchGuestApp(m_handle, id.c_str(), bundleID.c_str());
    }

    void InstallIPA(std::string const &id, std::string const &ipaPath) {
        if (m_handle && m_installIpa)
            m_installIpa(m_handle, id.c_str(), ipaPath.c_str());
    }

    void UninstallGuestApp(std::string const &id, std::string const &bundleID) {
        if (m_handle && m_uninstallGuestApp)
            m_uninstallGuestApp(m_handle, id.c_str(), bundleID.c_str());
    }

    void DownloadStoreIpa(std::string const &id, std::string const &appName, std::string const &url) {
        if (m_handle && m_storeDownloadIpa)
            m_storeDownloadIpa(m_handle, id.c_str(), appName.c_str(), url.c_str());
    }

    void SetBattery(std::string const &id, int32_t level, bool charging) {
        if (m_handle && m_setBattery)
            m_setBattery(m_handle, id.c_str(), level, charging ? 1 : 0);
    }

    void SetUSB(std::string const &id, bool connected) {
        if (m_handle && m_setUsb)
            m_setUsb(m_handle, id.c_str(), connected ? 1 : 0);
    }

    void SaveSnapshot(std::string const &id) {
        if (m_handle && m_saveSnapshot)
            m_saveSnapshot(m_handle, id.c_str());
    }

    GuestStateRecord GetGuestState(std::string const &id) {
        GuestStateRecord out;
        if (!m_handle || !m_getGuestState)
            return out;
        char *raw = m_getGuestState(m_handle, id.c_str());
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);

        winrt::Windows::Data::Json::JsonObject obj{nullptr};
        if (!winrt::Windows::Data::Json::JsonObject::TryParse(wjson, obj))
            return out;
        out.agentAlive = obj.GetNamedBoolean(L"agentAlive", false);
        out.agentStatus = static_cast<int>(obj.GetNamedNumber(L"agentStatus", 0));
        out.locked = obj.GetNamedBoolean(L"locked", false);
        out.frontmost = WideToUtf8(obj.GetNamedString(L"frontmost", L""));
        out.filesPath = WideToUtf8(obj.GetNamedString(L"filesPath", L"/var/mobile/Media"));
        out.filesStatus = WideToUtf8(obj.GetNamedString(L"filesStatus", L""));
        out.freeSpaceBytes = static_cast<int64_t>(obj.GetNamedNumber(L"freeSpaceBytes", 0));
        out.showHiddenFiles = obj.GetNamedBoolean(L"showHiddenFiles", false);
        out.appsStatus = WideToUtf8(obj.GetNamedString(L"appsStatus", L""));
        out.transferStatus = WideToUtf8(obj.GetNamedString(L"transferStatus", L""));
        if (obj.HasKey(L"fileContainers")) {
            auto carr = obj.GetNamedArray(L"fileContainers");
            for (uint32_t i = 0; i < carr.Size(); ++i) {
                auto c = carr.GetObjectAt(i);
                GuestFileContainerRecord fc;
                fc.title = WideToUtf8(c.GetNamedString(L"title", L""));
                fc.rootPath = WideToUtf8(c.GetNamedString(L"rootPath", L""));
                out.fileContainers.push_back(std::move(fc));
            }
        }
        if (obj.HasKey(L"files")) {
            auto arr = obj.GetNamedArray(L"files");
            for (uint32_t i = 0; i < arr.Size(); ++i) {
                auto f = arr.GetObjectAt(i);
                GuestFileEntryRecord r;
                r.name = WideToUtf8(f.GetNamedString(L"name", L""));
                r.path = WideToUtf8(f.GetNamedString(L"path", L""));
                r.isDir = f.GetNamedBoolean(L"isDir", false);
                r.size = static_cast<int64_t>(f.GetNamedNumber(L"size", 0));
                out.files.push_back(std::move(r));
            }
        }
        if (obj.HasKey(L"apps")) {
            auto arr = obj.GetNamedArray(L"apps");
            for (uint32_t i = 0; i < arr.Size(); ++i) {
                auto a = arr.GetObjectAt(i);
                GuestAppEntryRecord r;
                r.bundleID = WideToUtf8(a.GetNamedString(L"bundleID", L""));
                r.name = WideToUtf8(a.GetNamedString(L"name", L""));
                r.version = WideToUtf8(a.GetNamedString(L"version", L""));
                r.sizeBytes = static_cast<int64_t>(a.GetNamedNumber(L"sizeBytes", 0));
                r.subtitle = WideToUtf8(a.GetNamedString(L"subtitle", L""));
                if (a.HasKey(L"containerPath") && a.GetNamedValue(L"containerPath").ValueType() ==
                                                      winrt::Windows::Data::Json::JsonValueType::String) {
                    r.containerPath = WideToUtf8(a.GetNamedString(L"containerPath", L""));
                }
                if (a.HasKey(L"iconPath") &&
                    a.GetNamedValue(L"iconPath").ValueType() == winrt::Windows::Data::Json::JsonValueType::String) {
                    r.iconPath = WideToUtf8(a.GetNamedString(L"iconPath", L""));
                }
                out.apps.push_back(std::move(r));
            }
        }
        return out;
    }

    void Pump() {
        if (m_handle && m_pump)
            m_pump(m_handle);
    }

    bool IsSleeping(std::string const &deviceID) const {
        if (m_handle && m_isSleeping && !deviceID.empty())
            return m_isSleeping(m_handle, deviceID.c_str()) != 0;
        return false;
    }

    void ResumeSnapshot(std::string const &deviceID) {
        if (m_handle && m_resumeSnapshot)
            m_resumeSnapshot(m_handle, deviceID.c_str());
    }

    void SetAttitude(std::string const &deviceID, double pitch, double roll, int32_t pose = 0) {
        if (m_handle && m_setAttitude)
            m_setAttitude(m_handle, deviceID.c_str(), pitch, roll, pose);
    }

    void SetCompass(std::string const &deviceID, int32_t heading) {
        if (m_handle && m_setCompass)
            m_setCompass(m_handle, deviceID.c_str(), heading);
    }

    void SetHardwareKeyboard(std::string const &deviceID, bool connected) {
        if (m_handle && m_setHardwareKeyboard)
            m_setHardwareKeyboard(m_handle, deviceID.c_str(), connected ? 1 : 0);
    }

    void SetLocalNetwork(std::string const &deviceID, bool allow) {
        if (m_handle && m_setLocalNetwork)
            m_setLocalNetwork(m_handle, deviceID.c_str(), allow ? 1 : 0);
    }

    bool EraseDevice(std::string const &deviceID) {
        if (!m_handle || !m_eraseDevice)
            return false;
        return m_eraseDevice(m_handle, deviceID.c_str()) != 0;
    }

    std::string GetBugReportInfo(std::string const &deviceID) const {
        if (!m_handle || !m_bugReportInfo)
            return "";
        char *raw = m_bugReportInfo(m_handle, deviceID.c_str());
        if (!raw)
            return "";
        std::string s(raw);
        if (m_freeStr)
            m_freeStr(raw);
        return s;
    }

    void ExportDiagnostics(std::string const &deviceID, std::string const &destPath) {
        if (m_handle && m_exportDiagnostics)
            m_exportDiagnostics(m_handle, deviceID.c_str(), destPath.c_str());
    }

    std::pair<uint64_t, std::string> GetGuestClipboard(std::string const &deviceID) const {
        if (!m_handle || !m_getGuestClipboard)
            return {0, ""};
        uint64_t serial = 0;
        char *raw = m_getGuestClipboard(m_handle, deviceID.c_str(), &serial);
        if (!raw)
            return {serial, ""};
        std::string s(raw);
        if (m_freeStr)
            m_freeStr(raw);
        return {serial, std::move(s)};
    }

    void SetAccessibility(std::string const &deviceID, std::string const &key, bool enabled) {
        if (m_handle && m_setAccessibility)
            m_setAccessibility(m_handle, deviceID.c_str(), key.c_str(), enabled ? 1 : 0);
    }

    void ApplyTweak(std::string const &deviceID, std::string const &domain, std::string const &key,
                    std::string const &value) {
        if (m_handle && m_applyTweak)
            m_applyTweak(m_handle, deviceID.c_str(), domain.c_str(), key.c_str(), value.c_str());
    }

    struct StorageItemRecord {
        std::string name;
        std::string category;
        std::string path;
        int64_t bytes = 0;
        std::string formattedSize;
    };

    struct StorageReportRecord {
        int64_t devicesBytes = 0;
        int64_t ipswsBytes = 0;
        int64_t appsBytes = 0;
        int64_t logsBytes = 0;
        int64_t totalBytes = 0;
        std::vector<StorageItemRecord> items;
    };

    StorageReportRecord GetStorageReport() const {
        StorageReportRecord out;
        if (!m_handle || !m_storageReportJson)
            return out;
        char *raw = m_storageReportJson(m_handle);
        if (!raw)
            return out;
        std::string json(raw);
        if (m_freeStr)
            m_freeStr(raw);
        winrt::Windows::Data::Json::JsonObject obj;
        if (!winrt::Windows::Data::Json::JsonObject::TryParse(Utf8ToWide(json), obj))
            return out;
        out.devicesBytes = static_cast<int64_t>(obj.GetNamedNumber(L"devicesBytes", 0));
        out.ipswsBytes = static_cast<int64_t>(obj.GetNamedNumber(L"ipswsBytes", 0));
        out.appsBytes = static_cast<int64_t>(obj.GetNamedNumber(L"appsBytes", 0));
        out.logsBytes = static_cast<int64_t>(obj.GetNamedNumber(L"logsBytes", 0));
        out.totalBytes = static_cast<int64_t>(obj.GetNamedNumber(L"totalBytes", 0));
        if (obj.HasKey(L"items")) {
            auto arr = obj.GetNamedArray(L"items");
            for (uint32_t i = 0; i < arr.Size(); ++i) {
                auto it = arr.GetObjectAt(i);
                StorageItemRecord r;
                r.name = WideToUtf8(it.GetNamedString(L"name", L""));
                r.category = WideToUtf8(it.GetNamedString(L"category", L""));
                r.path = WideToUtf8(it.GetNamedString(L"path", L""));
                r.bytes = static_cast<int64_t>(it.GetNamedNumber(L"bytes", 0));
                r.formattedSize = WideToUtf8(it.GetNamedString(L"formattedSize", L""));
                out.items.push_back(std::move(r));
            }
        }
        return out;
    }

    bool DeleteStorageItem(std::string const &path) {
        if (!m_handle || !m_deleteStorageItem)
            return false;
        return m_deleteStorageItem(m_handle, path.c_str()) != 0;
    }

    int RemoveCachedApps() {
        if (!m_handle || !m_removeCachedApps)
            return 0;
        return static_cast<int>(m_removeCachedApps(m_handle));
    }

    std::string GetAboutText() const {
        if (!m_aboutText)
            return "Light Touch";
        char *raw = m_aboutText();
        if (!raw)
            return "Light Touch";
        std::string s(raw);
        if (m_freeStr)
            m_freeStr(raw);
        return s;
    }

    void ForceStop(std::string const &deviceID) {
        if (m_handle && m_forceStop)
            m_forceStop(m_handle, deviceID.c_str());
    }

    void SetWaybackDate(std::string const &deviceID, std::string const &dateStr) {
        if (m_handle && m_setWayback)
            m_setWayback(m_handle, deviceID.c_str(), dateStr.c_str());
    }

    void ImportMedia(std::string const &deviceID, std::string const &localPath) {
        if (m_handle && m_importMedia)
            m_importMedia(m_handle, deviceID.c_str(), localPath.c_str());
    }

    std::vector<HelpTopicRecord> GetHelpTopics(std::string const &deviceName, std::string const &query) const {
        std::vector<HelpTopicRecord> out;
        if (!m_helpTopicsJson)
            return out;
        char *raw = m_helpTopicsJson(deviceName.c_str(), query.c_str());
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);
        winrt::Windows::Data::Json::JsonArray arr{nullptr};
        if (!winrt::Windows::Data::Json::JsonArray::TryParse(wjson, arr))
            return out;
        for (uint32_t i = 0; i < arr.Size(); ++i) {
            auto o = arr.GetObjectAt(i);
            HelpTopicRecord r;
            r.title = WideToUtf8(o.GetNamedString(L"title", L""));
            r.body = WideToUtf8(o.GetNamedString(L"body", L""));
            out.push_back(std::move(r));
        }
        return out;
    }

    std::vector<LicenseEntryRecord> GetLicenses() const {
        std::vector<LicenseEntryRecord> out;
        if (!m_licensesJson)
            return out;
        char *raw = m_licensesJson();
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);
        winrt::Windows::Data::Json::JsonArray arr{nullptr};
        if (!winrt::Windows::Data::Json::JsonArray::TryParse(wjson, arr))
            return out;
        for (uint32_t i = 0; i < arr.Size(); ++i) {
            auto o = arr.GetObjectAt(i);
            LicenseEntryRecord r;
            r.name = WideToUtf8(o.GetNamedString(L"name", L""));
            r.directory = WideToUtf8(o.GetNamedString(L"directory", L""));
            r.text = WideToUtf8(o.GetNamedString(L"text", L""));
            out.push_back(std::move(r));
        }
        return out;
    }

    std::vector<GuestAppEntryRecord> GetHiddenApps(std::string const &deviceID) const {
        std::vector<GuestAppEntryRecord> out;
        if (!m_handle || !m_hiddenAppsJson)
            return out;
        char *raw = m_hiddenAppsJson(m_handle, deviceID.c_str());
        if (!raw)
            return out;
        std::wstring wjson = Utf8ToWide(raw);
        if (m_freeStr)
            m_freeStr(raw);
        winrt::Windows::Data::Json::JsonArray arr{nullptr};
        if (!winrt::Windows::Data::Json::JsonArray::TryParse(wjson, arr))
            return out;
        for (uint32_t i = 0; i < arr.Size(); ++i) {
            auto o = arr.GetObjectAt(i);
            GuestAppEntryRecord r;
            r.name = WideToUtf8(o.GetNamedString(L"name", L""));
            r.bundleID = WideToUtf8(o.GetNamedString(L"bundleID", L""));
            out.push_back(std::move(r));
        }
        return out;
    }

    void GuestFileOp(std::string const &deviceID, std::string const &op, std::string const &a1 = "",
                     std::string const &a2 = "") {
        if (m_handle && m_guestFileOp)
            m_guestFileOp(m_handle, deviceID.c_str(), op.c_str(), a1.c_str(), a2.c_str());
    }

    std::string GetConsoleLog(std::string const &deviceID, int32_t sourceIdx, std::string const &filter = "",
                              bool clearFirst = false) const {
        if (!m_handle || !m_consoleLog)
            return "";
        char *raw = m_consoleLog(m_handle, deviceID.c_str(), sourceIdx, filter.c_str(), clearFirst ? 1 : 0);
        if (!raw)
            return "";
        std::string s(raw);
        if (m_freeStr)
            m_freeStr(raw);
        return s;
    }

    bool ToggleGpsWalk(std::string const &deviceID, double lat, double lon) {
        if (!m_handle || !m_toggleGpsWalk)
            return false;
        return m_toggleGpsWalk(m_handle, deviceID.c_str(), lat, lon) != 0;
    }

  private:
    using CreateFn = void *(*)(const char *, const char *, StateCallback, void *);
    using DestroyFn = void (*)(void *);
    using PumpFn = void (*)(void *);
    using IsSleepingFn = int32_t (*)(void *, const char *);
    using FreeStrFn = void (*)(char *);
    using GetDevicesFn = char *(*)(void *);
    using GetCatalogFn = char *(*)(void *, int32_t);
    using AddDeviceFn = int32_t (*)(void *, const char *, const char *);
    using RenameDeviceFn = int32_t (*)(void *, const char *, const char *);
    using RemoveDeviceFn = int32_t (*)(void *, const char *);
    using BootDeviceFn = int32_t (*)(void *, const char *);
    using StopDeviceFn = int32_t (*)(void *, const char *);
    using PollFrameFn = int32_t (*)(void *, const char *, const void **, int32_t *, int32_t *, uint64_t *);
    using TouchFn = void (*)(void *, const char *, int32_t, int32_t, double, double);
    using Touch2Fn = void (*)(void *, const char *, int32_t, double, double);
    using ButtonFn = void (*)(void *, const char *, int32_t, int32_t);
    using MachineOpFn = void (*)(void *, const char *, const char *);
    using RotateFn = void (*)(void *, const char *, int32_t);
    using ShakeFn = void (*)(void *, const char *);
    using PasteFn = void (*)(void *, const char *, const char *);
    using GetLogsFn = char *(*)(void *, const char *);
    using CanPrepareFn = int32_t (*)(void *);
    using PrepareDeviceFn = int32_t (*)(void *, const char *);
    using ImportIpswFn = int32_t (*)(void *, const char *);
    using CancelJobFn = int32_t (*)(void *, const char *);
    using SearchStoreFn = void (*)(void *, const char *, const char *);
    using GetStoreResultsFn = char *(*)(void *, const char *);
    using RefreshStorageFn = void (*)(void *);
    using GetStorageFn = char *(*)(void *);
    using SetNetRestrictFn = void (*)(void *, const char *, int32_t);
    using ModemSetFn = void (*)(void *, const char *, const char *, const char *);
    using KeyFn = void (*)(void *, const char *, int32_t, int32_t);
    using ScreenVisibleFn = void (*)(void *, const char *, int32_t);
    using GetGuestStateFn = char *(*)(void *, const char *);
    using ListGuestFilesFn = void (*)(void *, const char *, const char *);
    using PullGuestFileFn = void (*)(void *, const char *, const char *, const char *);
    using PushGuestFileFn = void (*)(void *, const char *, const char *, const char *);
    using ListGuestAppsFn = void (*)(void *, const char *);
    using LaunchGuestAppFn = void (*)(void *, const char *, const char *);
    using InstallIpaFn = void (*)(void *, const char *, const char *);
    using UninstallGuestAppFn = void (*)(void *, const char *, const char *);
    using StoreDownloadIpaFn = void (*)(void *, const char *, const char *, const char *);
    using SetBatteryFn = void (*)(void *, const char *, int32_t, int32_t);
    using SetUsbFn = void (*)(void *, const char *, int32_t);
    using SaveSnapshotFn = void (*)(void *, const char *);
    using SetAttitudeFn = void (*)(void *, const char *, double, double, int32_t);
    using SetCompassFn = void (*)(void *, const char *, int32_t);
    using GetGuestClipboardFn = char *(*)(void *, const char *, uint64_t *);
    using SetAccessibilityFn = void (*)(void *, const char *, const char *, int32_t);
    using ApplyTweakFn = void (*)(void *, const char *, const char *, const char *, const char *);
    using AboutTextFn = char *(*)();
    using HelpTopicsFn = char *(*)(const char *, const char *);
    using ConsoleLogFn = char *(*)(void *, const char *, int32_t, const char *, int32_t);
    using ToggleWalkFn = int32_t (*)(void *, const char *, double, double);

    HMODULE m_mod = nullptr;
    void *m_handle = nullptr;
    CreateFn m_create = nullptr;
    DestroyFn m_destroy = nullptr;
    PumpFn m_pump = nullptr;
    IsSleepingFn m_isSleeping = nullptr;
    FreeStrFn m_freeStr = nullptr;
    GetDevicesFn m_getDevices = nullptr;
    GetCatalogFn m_getCatalog = nullptr;
    AddDeviceFn m_addDevice = nullptr;
    RenameDeviceFn m_renameDevice = nullptr;
    RemoveDeviceFn m_removeDevice = nullptr;
    BootDeviceFn m_bootDevice = nullptr;
    StopDeviceFn m_stopDevice = nullptr;
    PollFrameFn m_pollFrame = nullptr;
    TouchFn m_touch = nullptr;
    Touch2Fn m_touch2 = nullptr;
    ButtonFn m_button = nullptr;
    MachineOpFn m_machineOp = nullptr;
    RotateFn m_rotate = nullptr;
    ShakeFn m_shake = nullptr;
    PasteFn m_paste = nullptr;
    GetLogsFn m_getLogs = nullptr;
    CanPrepareFn m_canPrepare = nullptr;
    PrepareDeviceFn m_prepareDevice = nullptr;
    ImportIpswFn m_importIpsw = nullptr;
    CancelJobFn m_cancelJob = nullptr;
    SearchStoreFn m_searchStore = nullptr;
    GetStoreResultsFn m_getStoreResults = nullptr;
    RefreshStorageFn m_refreshStorage = nullptr;
    GetStorageFn m_getStorage = nullptr;
    SetNetRestrictFn m_setNetRestrict = nullptr;
    ModemSetFn m_modemSet = nullptr;
    KeyFn m_key = nullptr;
    ScreenVisibleFn m_screenVisible = nullptr;
    GetGuestStateFn m_getGuestState = nullptr;
    ListGuestFilesFn m_listGuestFiles = nullptr;
    PullGuestFileFn m_pullGuestFile = nullptr;
    PushGuestFileFn m_pushGuestFile = nullptr;
    ListGuestAppsFn m_listGuestApps = nullptr;
    LaunchGuestAppFn m_launchGuestApp = nullptr;
    InstallIpaFn m_installIpa = nullptr;
    UninstallGuestAppFn m_uninstallGuestApp = nullptr;
    StoreDownloadIpaFn m_storeDownloadIpa = nullptr;
    SetBatteryFn m_setBattery = nullptr;
    SetUsbFn m_setUsb = nullptr;
    SaveSnapshotFn m_saveSnapshot = nullptr;
    SaveSnapshotFn m_resumeSnapshot = nullptr;
    SetAttitudeFn m_setAttitude = nullptr;
    SetCompassFn m_setCompass = nullptr;
    SetUsbFn m_setHardwareKeyboard = nullptr;
    SetUsbFn m_setLocalNetwork = nullptr;
    RemoveDeviceFn m_eraseDevice = nullptr;
    GetLogsFn m_bugReportInfo = nullptr;
    InstallIpaFn m_exportDiagnostics = nullptr;
    GetGuestClipboardFn m_getGuestClipboard = nullptr;
    SetAccessibilityFn m_setAccessibility = nullptr;
    ApplyTweakFn m_applyTweak = nullptr;
    GetStorageFn m_storageReportJson = nullptr;
    RemoveDeviceFn m_deleteStorageItem = nullptr;
    CanPrepareFn m_removeCachedApps = nullptr;
    GetStorageFn m_getSettingsJson = nullptr;
    RemoveDeviceFn m_saveSettingsJson = nullptr;
    AboutTextFn m_aboutText = nullptr;
    SaveSnapshotFn m_forceStop = nullptr;
    InstallIpaFn m_setWayback = nullptr;
    InstallIpaFn m_importMedia = nullptr;
    HelpTopicsFn m_helpTopicsJson = nullptr;
    AboutTextFn m_licensesJson = nullptr;
    GetLogsFn m_hiddenAppsJson = nullptr;
    ApplyTweakFn m_guestFileOp = nullptr;
    ConsoleLogFn m_consoleLog = nullptr;
    ToggleWalkFn m_toggleGpsWalk = nullptr;
};
