#pragma once
#include "pch.h"
#include "XamlApp.h"
#include "SwiftBridgeClient.h"
#include "NativeDialogs.h"

class DevicesWindow;
class DeviceWindow;
class AddDeviceWindow;
class DevicePropertiesWindow;

struct AppSettings {
    AppThemeMode themeMode = AppThemeMode::System;
    std::wstring screenshotFolder;
    bool includeBezelInCapture = true;
    int clipboardPolicy = 1; // 0 = Off, 1 = On Paste (Ctrl+V), 2 = Automatic

    AppSettings() {
        auto pics = NativeDialogs::GetKnownFolderPath(FOLDERID_Pictures);
        if (!pics.empty()) {
            screenshotFolder = pics + L"\\Light Touch";
        } else {
            screenshotFolder = SwiftBridgeClient::ExeDirectory() + L"\\Screenshots";
        }
    }

    static std::filesystem::path SettingsFilePath() {
        if (const char *localApp = std::getenv("LOCALAPPDATA"); localApp && *localApp) {
            return std::filesystem::path(Utf8ToWide(localApp)) / L"Light Touch" / L"settings.json";
        }
        return std::filesystem::path(SwiftBridgeClient::ExeDirectory()) / L"settings.json";
    }

    void Load() {
        std::error_code ec;
        auto path = SettingsFilePath();
        if (!std::filesystem::exists(path, ec))
            return;
        std::ifstream in(path, std::ios::binary);
        if (!in)
            return;
        std::string utf8((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        winrt::Windows::Data::Json::JsonObject obj{nullptr};
        if (!winrt::Windows::Data::Json::JsonObject::TryParse(Utf8ToWide(utf8), obj))
            return;
        int tm = static_cast<int>(obj.GetNamedNumber(L"themeMode", 0));
        if (tm >= 0 && tm <= 2)
            themeMode = static_cast<AppThemeMode>(tm);
        auto sf = std::wstring(obj.GetNamedString(L"screenshotFolder", L""));
        if (!sf.empty())
            screenshotFolder = sf;
        includeBezelInCapture = obj.GetNamedBoolean(L"includeBezelInCapture", includeBezelInCapture);
        int cp = static_cast<int>(obj.GetNamedNumber(L"clipboardPolicy", clipboardPolicy));
        if (cp >= 0 && cp <= 2)
            clipboardPolicy = cp;
    }

    void Save() const {
        winrt::Windows::Data::Json::JsonObject obj;
        obj.Insert(L"themeMode", winrt::Windows::Data::Json::JsonValue::CreateNumberValue(static_cast<int>(themeMode)));
        obj.Insert(L"screenshotFolder", winrt::Windows::Data::Json::JsonValue::CreateStringValue(screenshotFolder));
        obj.Insert(L"includeBezelInCapture",
                   winrt::Windows::Data::Json::JsonValue::CreateBooleanValue(includeBezelInCapture));
        obj.Insert(L"clipboardPolicy", winrt::Windows::Data::Json::JsonValue::CreateNumberValue(clipboardPolicy));

        std::error_code ec;
        auto path = SettingsFilePath();
        std::filesystem::create_directories(path.parent_path(), ec);
        std::ofstream out(path, std::ios::binary | std::ios::trunc);
        if (out) {
            std::string utf8 = WideToUtf8(obj.Stringify());
            out.write(utf8.data(), static_cast<std::streamsize>(utf8.size()));
        }
    }
};

class AppController {
  public:
    explicit AppController(HINSTANCE hInst) : m_hInst(hInst), m_uiThreadId(GetCurrentThreadId()) {}

    std::string const &StateRoot() const { return m_stateRoot; }

    void SetNotifyHwnd(HWND hwnd) { m_notifyHwnd = hwnd; }

    void OnSwiftStateChangedOnUIThread() {
        m_swiftNotifyQueued.store(false, std::memory_order_release);
        m_bridge.Pump();
        RefreshDeviceCache();
        NotifyAllWindows();
    }

    bool Initialize() {
        m_settings.Load();

        std::string stateRoot;
        if (const char *envState = std::getenv("LTM_STATE_DIR"); envState && *envState) {
            stateRoot = envState;
        } else if (const char *localApp = std::getenv("LOCALAPPDATA"); localApp && *localApp) {
            stateRoot = std::string(localApp) + "\\Light Touch\\Library";
        } else {
            stateRoot = WideToUtf8(SwiftBridgeClient::ExeDirectory()) + "\\State\\library";
        }

        std::string catalogPath;
        if (const char *envCat = std::getenv("LTM_CATALOG_PATH"); envCat && *envCat) {
            catalogPath = envCat;
        } else {
            catalogPath = WideToUtf8(SwiftBridgeClient::ExeDirectory() + L"\\firmware-catalog.json");
        }

        m_stateRoot = stateRoot;
        m_swiftConnected = m_bridge.Initialize(stateRoot, catalogPath, &AppController::OnSwiftStateChangedStatic, this);
        RefreshDeviceCache();
        return true;
    }

    void SaveSettings() { m_settings.Save(); }

    void Shutdown() { m_bridge.Shutdown(); }

    HINSTANCE Instance() const { return m_hInst; }
    SwiftBridgeClient &Bridge() { return m_bridge; }
    bool IsSwiftConnected() const { return m_swiftConnected; }
    AppSettings &Settings() { return m_settings; }

    std::vector<DeviceRecord> const &Devices() const { return m_devices; }

    std::optional<DeviceRecord> FindDevice(std::string const &id) const {
        for (auto const &d : m_devices) {
            if (d.id == id)
                return d;
        }
        return std::nullopt;
    }

    void RefreshDeviceCache() {
        if (m_swiftConnected) {
            auto fresh = m_bridge.GetDevices();
            // Merge transient local states (running sessions, preparation jobs)
            for (auto &d : fresh) {
                if (m_runningDevices.count(d.id) || m_deviceWindows.count(d.id)) {
                    d.isLiveQemuRunning = true;
                    d.status = "Running";
                }
                auto pit = m_prepJobs.find(d.id);
                if (pit != m_prepJobs.end()) {
                    d.isPreparing = true;
                    d.status = "Preparing";
                    d.prepProgress = pit->second.progress;
                    d.prepPhase = pit->second.phase;
                }
            }
            m_devices = std::move(fresh);
        } else if (m_devices.empty()) {
            // Fallback seed if Swift DLL is not loaded
            m_devices = {{"n72ap-7E18", "Pocket iPod", "iPod touch (2nd generation)", "iPhone OS 3.1.3", "n72ap",
                          "7E18", "Saved", true, false, false, false, 320, 480},
                         {"n90ap-10B329", "iPhone 4", "iPhone 4", "iOS 6.1.3", "n90ap", "10B329", "Shut down", false,
                          false, true, false, 640, 960},
                         {"k48ap-7B500", "Studio iPad", "iPad", "iOS 3.2", "k48ap", "7B500", "Shut down", false, false,
                          false, true, 768, 1024}};
        }
    }

    struct PrepJob {
        std::string deviceID;
        std::string deviceName;
        double progress = 0.0;
        std::string phase = "Downloading firmware…";
        bool cancelled = false;
    };

    void StartPreparationJob(std::string const &deviceID, std::string const &name) {
        if (m_swiftConnected && m_bridge.CanPrepare()) {
            m_bridge.PrepareDevice(deviceID);
        } else {
            m_prepJobs[deviceID] = PrepJob{deviceID, name, 0.08, "Downloading firmware…", false};
        }
        RefreshDeviceCache();
        NotifyAllWindows();
    }

    bool ImportIPSW(std::string const &ipswPath) {
        if (!m_swiftConnected)
            return false;
        bool ok = m_bridge.ImportIPSW(ipswPath);
        RefreshDeviceCache();
        NotifyAllWindows();
        return ok;
    }

    void CancelPreparationJob(std::string const &deviceID) {
        if (m_swiftConnected) {
            m_bridge.CancelJob(deviceID);
        }
        m_prepJobs.erase(deviceID);
        RefreshDeviceCache();
        NotifyAllWindows();
    }

    void TickPreparationJobs() {
        if (m_prepJobs.empty())
            return;
        bool changed = false;
        std::vector<std::string> finished;
        for (auto &[id, job] : m_prepJobs) {
            job.progress += 0.06;
            if (job.progress < 0.45) {
                job.phase = "Downloading firmware…";
            } else if (job.progress < 0.72) {
                job.phase = "Verifying download…";
            } else if (job.progress < 1.0) {
                job.phase = "Preparing device disk…";
            } else {
                finished.push_back(id);
            }
            changed = true;
        }
        for (auto const &id : finished) {
            m_prepJobs.erase(id);
        }
        if (changed) {
            RefreshDeviceCache();
            NotifyAllWindows();
        }
    }

    bool HasActivePrepJobs() const { return !m_prepJobs.empty(); }

    void MarkDeviceRunning(std::string const &deviceID, bool running) {
        if (running)
            m_runningDevices[deviceID] = true;
        else
            m_runningDevices.erase(deviceID);
        RefreshDeviceCache();
        NotifyAllWindows();
    }

    bool IsDeviceRunning(std::string const &deviceID) const { return m_runningDevices.count(deviceID) > 0; }
    DeviceWindow *MainWindow() const { return m_mainWindow; }

    // Window lifecycle & routing (defined in main.cpp after full window types are visible)
    void ShowMainWindow(std::string const &initialDeviceID = "", bool autoBootQemu = true, bool openTools = false);
    void ShowDevicesWindow(bool goToSettings = false);
    void ShowAddDeviceWindow(HWND ownerHwnd = nullptr, std::wstring const &initialIpsw = L"");
    void ShowDevicePropertiesWindow(std::string const &deviceID, HWND ownerHwnd = nullptr);
    void OpenOrActivateDevice(std::string const &deviceID, bool autoBootQemu = true);
    void ShutDownDevice(std::string const &deviceID);
    void OnMainWindowClosed();
    void OnDevicesWindowClosed();
    void OnAddDeviceWindowClosed();
    void OnDevicePropertiesWindowClosed(std::string const &deviceID);
    void OnDeviceWindowClosed(std::string const &deviceID);
    void ApplyThemeToAllWindows();
    void NotifyAllWindows();
    bool PreTranslateAny(MSG *msg);
    void CheckExitIfNoWindows();

    void RegisterXamlSource(HWND hwnd, wuxh::DesktopWindowXamlSource const &src) { m_xamlSources[hwnd] = src; }
    void UnregisterXamlSource(HWND hwnd) { m_xamlSources.erase(hwnd); }

    DeviceWindow *GetMainWindow() const { return m_mainWindow; }
    DevicesWindow *GetDevicesWindow() const { return m_devicesWindow; }
    std::unordered_map<std::string, DeviceWindow *> const &OpenDeviceWindows() const { return m_deviceWindows; }

  private:
    static void OnSwiftStateChangedStatic(void *ctx) {
        if (auto *self = static_cast<AppController *>(ctx)) {
            if (self->m_swiftNotifyQueued.exchange(true, std::memory_order_acq_rel))
                return;
            // Always post asynchronously so Swift callbacks never re-enter a tearing-down XAML ContentDialog/MenuFlyout
            if (self->m_notifyHwnd) {
                PostMessageW(self->m_notifyHwnd, WM_APP + 10, 0, 0);
            } else {
                PostThreadMessageW(self->m_uiThreadId, WM_APP + 10, 0, 0);
            }
        }
    }

    HINSTANCE m_hInst = nullptr;
    DWORD m_uiThreadId = 0;
    HWND m_notifyHwnd = nullptr;
    std::atomic<bool> m_swiftNotifyQueued{false};
    std::string m_stateRoot;
    SwiftBridgeClient m_bridge;
    bool m_swiftConnected = false;
    AppSettings m_settings;
    std::vector<DeviceRecord> m_devices;
    std::unordered_map<std::string, PrepJob> m_prepJobs;
    std::unordered_map<std::string, bool> m_runningDevices;

    DeviceWindow *m_mainWindow = nullptr;
    DevicesWindow *m_devicesWindow = nullptr;
    AddDeviceWindow *m_addDeviceWindow = nullptr;
    std::unordered_map<std::string, DevicePropertiesWindow *> m_propsWindows;
    std::unordered_map<std::string, DeviceWindow *> m_deviceWindows;
    std::unordered_map<HWND, wuxh::DesktopWindowXamlSource> m_xamlSources;
};
