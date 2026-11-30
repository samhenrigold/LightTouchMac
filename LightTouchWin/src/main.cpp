#include "pch.h"
#include "XamlApp.h"
#include "AppController.h"
#include "DevicesWindow.h"
#include "AddDeviceWindow.h"
#include "DevicePropertiesWindow.h"
#include "DeviceWindow.h"

void AppController::ShowDevicesWindow(bool goToSettings) {
    if (!m_devicesWindow) {
        m_devicesWindow = new DevicesWindow(this);
        if (!m_devicesWindow->Create()) {
            delete m_devicesWindow;
            m_devicesWindow = nullptr;
            return;
        }
    }
    if (goToSettings) {
        m_devicesWindow->NavigateTo(DevicesWindow::Page::Settings);
    }
    m_devicesWindow->Activate();
}

void AppController::ShowAddDeviceWindow(HWND ownerHwnd, std::wstring const &initialIpsw) {
    if (m_addDeviceWindow) {
        m_addDeviceWindow->Activate(initialIpsw);
        return;
    }
    m_addDeviceWindow = new AddDeviceWindow(this);
    HWND owner = ownerHwnd ? ownerHwnd : GetActiveWindow();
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
    HWND owner = ownerHwnd ? ownerHwnd : (m_devicesWindow ? m_devicesWindow->Handle() : nullptr);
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
    // Persistent DeviceID deduplication: opening a device twice brings the same window forward
    auto it = m_deviceWindows.find(deviceID);
    if (it != m_deviceWindows.end() && it->second) {
        it->second->Activate();
        return;
    }

    auto dev = FindDevice(deviceID);
    if (!dev)
        return;

    int offset = static_cast<int>(m_deviceWindows.size());
    auto *win = new DeviceWindow(this, *dev);
    m_deviceWindows[deviceID] = win;
    if (!win->Create(offset, autoBootQemu)) {
        m_deviceWindows.erase(deviceID);
        delete win;
        return;
    }
    RefreshDeviceCache();
    NotifyAllWindows();
    // Ensure newly opened device window stays firmly above a maximized DevicesWindow
    win->Activate();
}

void AppController::ShutDownDevice(std::string const &deviceID) {
    auto it = m_deviceWindows.find(deviceID);
    if (it != m_deviceWindows.end() && it->second && it->second->Handle()) {
        PostMessageW(it->second->Handle(), WM_CLOSE, 0, 0);
    }
}

void AppController::OnDevicesWindowClosed() {
    auto *w = m_devicesWindow;
    m_devicesWindow = nullptr;
    delete w;
    CheckExitIfNoWindows();
}

void AppController::OnDeviceWindowClosed(std::string const &deviceID) {
    // Closing a device window shuts down its active session
    m_bridge.StopDevice(deviceID);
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
    if (!m_devicesWindow && !m_addDeviceWindow && m_propsWindows.empty() && m_deviceWindows.empty()) {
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
        controller.ShowDevicesWindow(false);

        // Optional demo / showcase CLI flags for live ThinkPad visual verification:
        //   --open-demo   opens the bundled iPod touch 2G device window side-by-side with Devices
        //   --tools       opens the docked Controls/Apps pane on the device window
        if (cmdLine.find(L"--open-demo") != std::wstring::npos) {
            auto const &devs = controller.Devices();
            std::string targetId;
            for (auto const &d : devs) {
                if (d.board == "n72ap") {
                    targetId = d.id;
                    break;
                }
            }
            if (targetId.empty() && !devs.empty())
                targetId = devs[0].id;
            if (!targetId.empty()) {
                bool bootLive = (cmdLine.find(L"--live-qemu") != std::wstring::npos);
                controller.OpenOrActivateDevice(targetId, bootLive);
                if (cmdLine.find(L"--tools") != std::wstring::npos) {
                    auto it = controller.OpenDeviceWindows().find(targetId);
                    if (it != controller.OpenDeviceWindows().end() && it->second) {
                        it->second->OpenTool(DeviceWindow::ToolKind::Apps);
                    }
                }
            }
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
