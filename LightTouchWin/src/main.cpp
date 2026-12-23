#include "pch.h"
#include "XamlApp.h"
#include "AppController.h"
#include "DevicesWindow.h"
#include "AddDeviceWindow.h"
#include "DevicePropertiesWindow.h"
#include "DeviceWindow.h"

void AppController::ShowMainWindow(std::string const &initialDeviceID, bool autoBootQemu, bool openTools) {
    if (m_mainWindow) {
        if (!initialDeviceID.empty()) {
            m_mainWindow->SelectDevice(initialDeviceID, autoBootQemu);
        }
        if (openTools) {
            m_mainWindow->OpenTool(DeviceWindow::ToolKind::Apps);
        }
        m_mainWindow->Activate();
        return;
    }

    DeviceRecord initialDev{};
    if (!initialDeviceID.empty()) {
        if (auto found = FindDevice(initialDeviceID)) {
            initialDev = *found;
        }
    }
    if (initialDev.id.empty() && !m_devices.empty()) {
        for (auto const &d : m_devices) {
            if (d.isBootableLocally) {
                initialDev = d;
                break;
            }
        }
        if (initialDev.id.empty()) {
            initialDev = m_devices[0];
        }
    }

    m_mainWindow = new DeviceWindow(this, initialDev);
    if (!m_mainWindow->Create(0, autoBootQemu)) {
        delete m_mainWindow;
        m_mainWindow = nullptr;
        return;
    }
    if (openTools) {
        m_mainWindow->OpenTool(DeviceWindow::ToolKind::Apps);
    }
    RefreshDeviceCache();
    NotifyAllWindows();
    m_mainWindow->Activate();
}

void AppController::ShowDevicesWindow(bool goToSettings) {
    if (!m_mainWindow) {
        ShowMainWindow("", false, false);
    }
    if (m_mainWindow) {
        if (goToSettings) {
            m_mainWindow->ShowSection(DeviceWindow::MainSection::Settings);
        } else {
            m_mainWindow->ShowSection(DeviceWindow::MainSection::Device);
        }
        m_mainWindow->Activate();
    }
}

void AppController::ShowAddDeviceWindow(HWND ownerHwnd, std::wstring const &initialIpsw) {
    if (m_addDeviceWindow) {
        m_addDeviceWindow->Activate(initialIpsw);
        return;
    }
    m_addDeviceWindow = new AddDeviceWindow(this);
    HWND owner = ownerHwnd ? ownerHwnd : GetActiveWindow();
    if (!owner && m_mainWindow)
        owner = m_mainWindow->Handle();
    if (!owner && m_devicesWindow)
        owner = m_devicesWindow->Handle();
    if (!m_addDeviceWindow->Create(owner, initialIpsw)) {
        delete m_addDeviceWindow;
        m_addDeviceWindow = nullptr;
    }
}

void AppController::ShowDevicePropertiesWindow(std::string const &deviceID, HWND ownerHwnd) {
    auto it = m_propsWindows.find(deviceID);
    if (it != m_propsWindows.end() && it->second) {
        it->second->Activate();
        return;
    }
    auto dev = FindDevice(deviceID);
    if (!dev)
        return;
    HWND owner = ownerHwnd ? ownerHwnd : (m_mainWindow ? m_mainWindow->Handle() : nullptr);
    auto *win = new DevicePropertiesWindow(this, *dev);
    m_propsWindows[deviceID] = win;
    if (!win->Create(owner)) {
        m_propsWindows.erase(deviceID);
        delete win;
    }
}

void AppController::OnAddDeviceWindowClosed() {
    auto *w = m_addDeviceWindow;
    m_addDeviceWindow = nullptr;
    delete w;
    RefreshDeviceCache();
    NotifyAllWindows();
    CheckExitIfNoWindows();
}

void AppController::OnDevicePropertiesWindowClosed(std::string const &deviceID) {
    auto it = m_propsWindows.find(deviceID);
    if (it != m_propsWindows.end()) {
        auto *w = it->second;
        m_propsWindows.erase(it);
        delete w;
    }
    CheckExitIfNoWindows();
}

void AppController::OpenOrActivateDevice(std::string const &deviceID, bool autoBootQemu) {
    ShowMainWindow(deviceID, autoBootQemu, false);
}

void AppController::ShutDownDevice(std::string const &deviceID) {
    if (m_mainWindow) {
        m_mainWindow->ShutDownDeviceById(deviceID);
    } else {
        m_bridge.StopDevice(deviceID);
        MarkDeviceRunning(deviceID, false);
    }
}

void AppController::OnMainWindowClosed() {
    for (auto const &[id, _] : m_runningDevices) {
        m_bridge.StopDevice(id);
    }
    m_runningDevices.clear();
    auto *w = m_mainWindow;
    m_mainWindow = nullptr;
    delete w;
    CheckExitIfNoWindows();
}

void AppController::OnDevicesWindowClosed() {
    auto *w = m_devicesWindow;
    m_devicesWindow = nullptr;
    delete w;
    CheckExitIfNoWindows();
}

void AppController::OnDeviceWindowClosed(std::string const &deviceID) {
    m_bridge.StopDevice(deviceID);
    m_runningDevices.erase(deviceID);
    auto it = m_deviceWindows.find(deviceID);
    if (it != m_deviceWindows.end()) {
        auto *w = it->second;
        m_deviceWindows.erase(it);
        delete w;
    }
    RefreshDeviceCache();
    NotifyAllWindows();
    CheckExitIfNoWindows();
}

void AppController::ApplyThemeToAllWindows() {
    if (m_mainWindow)
        m_mainWindow->ApplyTheme();
    if (m_devicesWindow)
        m_devicesWindow->ApplyTheme();
    if (m_addDeviceWindow)
        m_addDeviceWindow->ApplyTheme();
    for (auto &[id, win] : m_propsWindows) {
        if (win)
            win->ApplyTheme();
    }
    for (auto &[id, win] : m_deviceWindows) {
        if (win)
            win->ApplyTheme();
    }
}

void AppController::NotifyAllWindows() {
    if (m_mainWindow)
        m_mainWindow->RefreshFromModel();
    if (m_devicesWindow)
        m_devicesWindow->RefreshFromModel();
    for (auto &[id, win] : m_propsWindows) {
        if (!win)
            continue;
        if (auto fresh = FindDevice(id)) {
            win->UpdateDevice(*fresh);
        } else if (win->Handle()) {
            PostMessageW(win->Handle(), WM_CLOSE, 0, 0);
        }
    }
    for (auto &[id, win] : m_deviceWindows) {
        if (!win)
            continue;
        if (auto fresh = FindDevice(id)) {
            win->UpdateDeviceMetadata(*fresh);
        }
    }
}

bool AppController::PreTranslateAny(MSG *msg) {
    if (!msg || !msg->hwnd)
        return false;
    // Route keyboard/accelerator pre-translation ONLY to the message's target top-level window
    HWND root = GetAncestor(msg->hwnd, GA_ROOT);
    if (!root)
        root = msg->hwnd;
    auto it = m_xamlSources.find(root);
    if (it == m_xamlSources.end() || !it->second)
        return false;
    auto native2 = it->second.try_as<IDesktopWindowXamlSourceNative2>();
    if (!native2)
        return false;
    BOOL processed = FALSE;
    native2->PreTranslateMessage(msg, &processed);
    return processed != FALSE;
}

void AppController::CheckExitIfNoWindows() {
    if (!m_mainWindow && !m_devicesWindow && !m_addDeviceWindow && m_propsWindows.empty() && m_deviceWindows.empty()) {
        PostQuitMessage(0);
    }
}

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, LPWSTR lpCmdLine, int) {
    std::wstring logPath = SwiftBridgeClient::ExeDirectory() + L"\\app.log";
    FILE *logf = _wfopen(logPath.c_str(), L"w");
    auto logMsg = [&](const char *s) {
        if (logf) {
            fprintf(logf, "%s\n", s);
            fflush(logf);
        }
    };

    try {
        SetCurrentProcessExplicitAppUserModelID(L"LightTouch.App");
        winrt::init_apartment(winrt::apartment_type::single_threaded);
        INITCOMMONCONTROLSEX icc{sizeof(icc), ICC_STANDARD_CLASSES};
        InitCommonControlsEx(&icc);

        auto xamlApp = winrt::make<LightTouchXamlApp>();
        logMsg("WinUI 2.7 XAML host initialized");

        AppController controller(hInstance);
        controller.Initialize();
        logMsg(controller.IsSwiftConnected() ? "Swift LightTouchSwiftBridge connected"
                                             : "Swift bridge not loaded (fallback mode)");

        std::wstring cmdLine = lpCmdLine ? lpCmdLine : L"";
        if (cmdLine.find(L"--theme-light") != std::wstring::npos) {
            controller.Settings().themeMode = AppThemeMode::Light;
        } else if (cmdLine.find(L"--theme-dark") != std::wstring::npos) {
            controller.Settings().themeMode = AppThemeMode::Dark;
        }
        std::string targetId;
        for (auto const &d : controller.Devices()) {
            if (d.board == "n72ap") {
                targetId = d.id;
                break;
            }
        }
        bool openTools = (cmdLine.find(L"--no-tools") == std::wstring::npos);
        bool bootLive = (cmdLine.find(L"--no-boot") == std::wstring::npos);
        controller.ShowMainWindow(targetId, bootLive, openTools);
        if (cmdLine.find(L"--store-tab") != std::wstring::npos && controller.MainWindow()) {
            controller.MainWindow()->SetAppsTabStore(true);
        }

        MSG msg{};
        while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
            if (msg.hwnd == nullptr && msg.message == WM_APP + 10) {
                controller.OnSwiftStateChangedOnUIThread();
                continue;
            }
            if (!controller.PreTranslateAny(&msg)) {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }

        controller.Shutdown();
        NativeDialogs::ReleaseTaskbarList();
        xamlApp = nullptr;
        winrt::uninit_apartment();
    } catch (winrt::hresult_error const &e) {
        char buf[1024];
        snprintf(buf, sizeof(buf), "WINRT ERROR: 0x%08X %s", static_cast<unsigned>(e.code().value),
                 WideToUtf8(e.message()).c_str());
        logMsg(buf);
    } catch (std::exception const &e) {
        logMsg(e.what());
    }

    if (logf)
        fclose(logf);
    return 0;
}
