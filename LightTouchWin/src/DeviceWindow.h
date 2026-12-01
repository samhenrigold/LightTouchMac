#pragma once
#include "pch.h"
#include "XamlApp.h"
#include "AppController.h"
#include "D3D11DeviceView.h"
#include "NativeDialogs.h"
#include "WinScreenRecorder.h"

class DeviceWindow {
  public:
    enum class ToolKind { None = 0, Apps, Files, Controls, Network, Advanced };
    enum class MainSection { Device = 0, Storage, Settings };

    DeviceWindow(AppController *app, DeviceRecord device) : m_app(app), m_device(std::move(device)) {}

    ~DeviceWindow() { Destroy(); }

    bool Create(int offsetIndex = 0, bool autoBootQemu = true) {
        (void)offsetIndex;
        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.lpfnWndProc = &DeviceWindow::WndProc;
            wc.hInstance = m_app->Instance();
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.hbrBackground = nullptr;
            wc.lpszClassName = L"LightTouchDeviceWindowClass";
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        UINT dpi = GetDpiForSystem();
        auto dip = [dpi](int v) { return MulDiv(v, static_cast<int>(dpi), 96); };
        RECT wa{};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        std::wstring title = L"Light Touch";
        int w = std::min(dip(1220), static_cast<int>((wa.right - wa.left) * 0.88));
        int h = std::min(dip(780), static_cast<int>((wa.bottom - wa.top) * 0.88));
        int x = wa.left + ((wa.right - wa.left) - w) / 2;
        int y = wa.top + ((wa.bottom - wa.top) - h) / 2;
        m_hwnd = CreateWindowExW(WS_EX_ACCEPTFILES, L"LightTouchDeviceWindowClass", title.c_str(), WS_OVERLAPPEDWINDOW,
                                 x, y, w, h, nullptr, nullptr, m_app->Instance(), this);
        if (!m_hwnd)
            return false;

        ApplyWindowIcons(m_hwnd);
        ApplyTitleBarTheme(m_hwnd, IsThemeDark(m_app->Settings().themeMode));

        m_xamlSource = wuxh::DesktopWindowXamlSource();
        auto interop = m_xamlSource.as<IDesktopWindowXamlSourceNative>();
        winrt::check_hresult(interop->AttachToWindow(m_hwnd));
        winrt::check_hresult(interop->get_WindowHandle(&m_islandHwnd));
        m_app->RegisterXamlSource(m_hwnd, m_xamlSource);
        m_app->SetNotifyHwnd(m_hwnd);

        BuildUI();
        m_xamlSource.Content(m_rootPage);

        RECT rc{};
        GetClientRect(m_hwnd, &rc);
        SetWindowPos(m_islandHwnd, nullptr, 0, 0, rc.right - rc.left, rc.bottom - rc.top, SWP_SHOWWINDOW);
        UpdateLayoutTierForClientWidth(rc.right - rc.left);
        UpdateAdaptiveLayout();
        ShowWindow(m_hwnd, SW_SHOWNORMAL);
        SetForegroundWindow(m_hwnd);
        UpdateWindow(m_hwnd);
        if (m_displayView) {
            if (auto ctrl = m_displayView->RootElement().try_as<wuxc::Control>()) {
                ctrl.Focus(wux::FocusState::Programmatic);
            }
        }

        // Boot real QEMU if this device has a prepared local base (e.g. n72ap-7E18)
        const char *autoPrepEnv = std::getenv("LT_AUTO_PREPARE");
        if (autoPrepEnv && *autoPrepEnv) {
            std::string pid(autoPrepEnv);
            SelectDevice(pid, false);
            m_app->StartPreparationJob(pid, m_device.displayName);
            m_app->RefreshDeviceCache();
            RefreshFromModel();
        } else if (autoBootQemu && !m_device.id.empty() && m_device.isBootableLocally && m_app->IsSwiftConnected()) {
            BootSelectedDevice();
        }
        UpdateCardHeaderStatus();
        UpdateStoppedOverlay();
        RebuildDeviceSidebar();

        // 60Hz presentation + Swift bridge pump, plus 250ms guest/prep watchdog timer
        SetTimer(m_hwnd, kFrameTimerId, 16, nullptr);
        SetTimer(m_hwnd, kPrepTimerId, 250, nullptr);
        return true;
    }

    void ShowSection(MainSection section) {
        if (section == MainSection::Storage) {
            m_settingsSubtab = 1;
            section = MainSection::Settings;
        }
        m_activeSection = section;
        if (!m_deviceContainer || !m_sectionPageHost)
            return;
        if (section == MainSection::Device) {
            m_deviceContainer.Visibility(wux::Visibility::Visible);
            m_sectionPageHost.Visibility(wux::Visibility::Collapsed);
            m_sectionPageHost.Children().Clear();
            UpdateWindowTitle();
        } else {
            m_deviceContainer.Visibility(wux::Visibility::Collapsed);
            m_sectionPageHost.Visibility(wux::Visibility::Visible);
            m_sectionPageHost.Children().Clear();
            m_sectionPageHost.Children().Append(BuildSettingsPage());
            UpdateWindowTitle();
        }
        m_lastSidebarSignature.clear();
        RebuildDeviceSidebar();
    }

    void SelectDevice(std::string const &deviceID, bool autoBootQemu = true) {
        auto fresh = m_app->FindDevice(deviceID);
        if (!fresh)
            return;

        ShowSection(MainSection::Device);

        if (deviceID != m_device.id) {
            if (m_recorder.IsRecording()) {
                ToggleScreenRecording();
            }
            if (!m_device.id.empty() && m_device.isLiveQemuRunning) {
                m_app->Bridge().SetScreenVisible(m_device.id, false);
            }
            if (m_displayView && m_viewportGrid) {
                uint32_t idx = 0;
                if (m_viewportGrid.Children().IndexOf(m_displayView->RootElement(), idx)) {
                    m_viewportGrid.Children().RemoveAt(idx);
                }
                m_displayView->Detach();
                m_displayView.reset();
            }

            m_device = *fresh;
            m_isPaused = false;
            m_isDeviceSleeping = false;
            m_lastAgentAlive = false;
            m_selectedInstalledBundleID.clear();
            m_selectedInstalledAppName.clear();
            UpdateSleepPresentation(false);
            if (m_miPauseResume)
                m_miPauseResume.Text(L"Pause");

            m_displayView = std::make_unique<D3D11DeviceView>(m_device, &m_app->Bridge(),
                                                              [this](std::wstring const &hint) { AppendLog(hint); });
            m_displayView->SetDarkTheme(IsThemeDark(m_app->Settings().themeMode));
            if (m_miBezel)
                m_displayView->SetShowBezel(m_miBezel.IsChecked());
            m_displayView->RootElement().Margin(wux::ThicknessHelper::FromLengths(16, 4, 16, 18));
            if (m_viewportGrid) {
                uint32_t insertIdx = (m_bgGradientImg != nullptr) ? 1u : 0u;
                m_viewportGrid.Children().InsertAt(insertIdx, m_displayView->RootElement());
            }
        } else {
            m_device = *fresh;
        }

        if (m_app->IsDeviceRunning(m_device.id) || m_device.isLiveQemuRunning) {
            m_device.isLiveQemuRunning = true;
            m_device.status = "Running";
            m_app->Bridge().SetScreenVisible(m_device.id, true);
            if (m_displayView) {
                m_displayView->MarkLiveQemuActive();
                m_displayView->Tick();
            }
        } else if (autoBootQemu && m_device.isBootableLocally && m_app->IsSwiftConnected()) {
            BootSelectedDevice();
        }

        UpdateWindowTitle();
        UpdateCardHeaderStatus();
        SyncRotateButton();
        UpdateStoppedOverlay();
        m_lastSidebarSignature.clear();
        RebuildDeviceSidebar();
        if (m_activeTool != ToolKind::None) {
            RebuildToolPane();
        }
        m_lastStoreSignature.clear();
        RefreshStoreResults();
        RefreshGuestViews();
        if (m_displayView) {
            if (auto ctrl = m_displayView->RootElement().try_as<wuxc::Control>()) {
                ctrl.Focus(wux::FocusState::Programmatic);
            }
        }
    }

    void RefreshFromModel() {
        auto const &devs = m_app->Devices();
        if (!m_device.id.empty()) {
            if (auto fresh = m_app->FindDevice(m_device.id)) {
                UpdateDeviceMetadata(*fresh);
            } else {
                // Selected device was removed
                if (!devs.empty()) {
                    SelectDevice(devs[0].id, false);
                } else {
                    m_device = DeviceRecord{};
                    UpdateWindowTitle();
                    UpdateCardHeaderStatus();
                    UpdateStoppedOverlay();
                }
            }
        } else if (!devs.empty()) {
            SelectDevice(devs[0].id, false);
        }
        RebuildDeviceSidebar();
        UpdateStoppedOverlay();
        UpdateCardHeaderStatus();
        if (m_activeSection == MainSection::Settings && m_storageDevCount) {
            m_storageDevCount.Text(FormatDeviceCount(devs.size()));
        }
    }

    void ShutDownDeviceById(std::string const &deviceID) {
        if (deviceID.empty())
            return;
        m_app->Bridge().StopDevice(deviceID);
        m_app->MarkDeviceRunning(deviceID, false);
        if (deviceID == m_device.id) {
            m_device.isLiveQemuRunning = false;
            m_device.status = "Shut down";
            m_isPaused = false;
            m_lastAgentAlive = false;
            if (m_miPauseResume)
                m_miPauseResume.Text(L"Pause");
            UpdateCardHeaderStatus();
            UpdateStoppedOverlay();
        }
        m_lastSidebarSignature.clear();
        RebuildDeviceSidebar();
    }

    void Activate() {
        if (!m_hwnd)
            return;
        if (IsIconic(m_hwnd))
            ShowWindow(m_hwnd, SW_RESTORE);
        ShowWindow(m_hwnd, SW_SHOW);
        SetWindowPos(m_hwnd, m_alwaysOnTop ? HWND_TOPMOST : HWND_TOP, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
        BringWindowToTop(m_hwnd);
        SetForegroundWindow(m_hwnd);
        if (m_islandHwnd)
            SetFocus(m_islandHwnd);
    }

    void UpdateDeviceMetadata(DeviceRecord const &fresh) {
        bool runningChanged = (m_device.isLiveQemuRunning != fresh.isLiveQemuRunning);
        bool bootableChanged = (m_device.isBootableLocally != fresh.isBootableLocally);
        m_device.displayName = fresh.displayName;
        m_device.modelName = fresh.modelName;
        m_device.osVersion = fresh.osVersion;
        m_device.isLiveQemuRunning = fresh.isLiveQemuRunning;
        m_device.isPreparing = fresh.isPreparing;
        m_device.prepProgress = fresh.prepProgress;
        m_device.prepPhase = fresh.prepPhase;
        m_device.isBootableLocally = fresh.isBootableLocally;
        m_device.status = fresh.status;
        UpdateWindowTitle();
        UpdateCardHeaderStatus();
        if (m_device.isLiveQemuRunning || runningChanged || bootableChanged) {
            RefreshStoreResults();
            RefreshGuestViews();
        }
    }

    void ApplyTheme() {
        if (!m_hwnd || !m_rootPage)
            return;
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        ApplyTitleBarTheme(m_hwnd, dark);
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);
        if (m_centerCard) {
            m_centerCard.Background(CardSurfaceBrush());
            m_centerCard.BorderBrush(CardBorderBrush());
        }
        if (m_toolBorder) {
            m_toolBorder.Background(m_layoutTier == LayoutTier::Overlay ? CardSurfaceBrush() : MakeBrush(0, 0, 0, 0));
            m_toolBorder.BorderBrush(CardBorderBrush());
        }
        if (m_displayView)
            m_displayView->SetDarkTheme(dark);
        BuildCommandBar();
        if (m_deviceContainer && m_deviceContainer.Children().Size() > 0) {
            m_deviceContainer.Children().RemoveAt(0);
            wuxc::Grid::SetRow(m_commandRow, 0);
            m_deviceContainer.Children().InsertAt(0, m_commandRow);
        }
        SyncRailSelection();
        m_lastStoreSignature.clear();
        m_lastGuestAppsSignature.clear();
        m_lastGuestFilesSignature.clear();
        if (m_activeTool != ToolKind::None) {
            RebuildToolPane();
            UpdateAdaptiveLayout();
        }
        if (m_activeSection != MainSection::Device) {
            ShowSection(m_activeSection);
        }
        m_lastSidebarSignature.clear();
        m_lastFooterSignature.clear();
        m_stoppedOverlayKey.clear();
        m_lastCardTitle.clear();
        m_lastCardStatus.clear();
        RebuildSidebarFooter();
        RebuildDeviceSidebar();
        UpdateCardHeaderStatus();
        UpdateStoppedOverlay();
    }

    void OpenTool(ToolKind kind) {
        if (m_activeSection != MainSection::Device)
            ShowSection(MainSection::Device);
        bool wasClosed = (m_activeTool == ToolKind::None);
        if (kind == ToolKind::Files) {
            m_controlsSubtab = 1;
            kind = ToolKind::Controls;
        } else if (kind == ToolKind::Advanced) {
            m_controlsSubtab = 2;
            kind = ToolKind::Controls;
        }
        m_activeTool = kind;
        if (kind != ToolKind::None)
            m_lastTool = kind;
        SyncRailSelection();
        m_lastStoreSignature.clear();
        RebuildToolPane();
        UpdateAdaptiveLayout();
        if (wasClosed && kind != ToolKind::None && m_toolBorder) {
            AnimateToolPaneIn();
        }
    }

    void SetAppsTabStore(bool store) {
        m_appsTabIsInstalled = !store;
        OpenTool(ToolKind::Apps);
    }

    HWND Handle() const { return m_hwnd; }
    std::string const &DeviceID() const { return m_device.id; }

    void Destroy() {
        if (m_hwnd) {
            KillTimer(m_hwnd, kFrameTimerId);
            KillTimer(m_hwnd, kBannerTimerId);
            KillTimer(m_hwnd, kCopiedTimerId);
            KillTimer(m_hwnd, kPrepTimerId);
            NativeDialogs::SetTaskbarProgress(m_hwnd, TBPF_NOPROGRESS);
            m_app->UnregisterXamlSource(m_hwnd);
        }
        if (m_displayView) {
            m_displayView->Detach();
            m_displayView.reset();
        }
        if (m_xamlSource) {
            m_xamlSource.Close();
            m_xamlSource = nullptr;
        }
        m_hwnd = nullptr;
        m_islandHwnd = nullptr;
    }

  private:
    enum class LayoutTier { Wide, Overlay, Narrow };
    static constexpr UINT_PTR kFrameTimerId = 201;
    static constexpr UINT_PTR kBannerTimerId = 202;
    static constexpr UINT_PTR kCopiedTimerId = 203;
    static constexpr UINT_PTR kPrepTimerId = 204;

    void UpdateWindowTitle() {
        if (!m_hwnd)
            return;
        std::wstring want = L"Light Touch";
        if (want != m_lastWindowTitle) {
            m_lastWindowTitle = want;
            SetWindowTextW(m_hwnd, want.c_str());
        }
        UpdateCardHeaderStatus();
    }

    void BootSelectedDevice() {
        if (m_device.id.empty() || !m_device.isBootableLocally || !m_app->IsSwiftConnected())
            return;
        if (m_app->Bridge().BootDevice(m_device.id)) {
            m_device.isLiveQemuRunning = true;
            m_device.status = "Running";
            m_app->MarkDeviceRunning(m_device.id, true);
            if (m_displayView) {
                m_displayView->MarkLiveQemuActive();
                m_displayView->Tick();
            }
            UpdateCardHeaderStatus();
            AppendLog(L"Live QEMU session active for " + Utf8ToWide(m_device.board + "-" + m_device.build));
        }
    }

    bool UpdateLayoutTierForClientWidth(int clientWidthPx) {
        UINT dpi = m_hwnd ? GetDpiForWindow(m_hwnd) : GetDpiForSystem();
        double effW = static_cast<double>(clientWidthPx) * 96.0 / std::max<UINT>(96, dpi);
        LayoutTier next = (effW < 560.0) ? LayoutTier::Narrow : (effW < 820.0) ? LayoutTier::Overlay : LayoutTier::Wide;
        bool changed = (next != m_layoutTier) || ((next == LayoutTier::Narrow) != m_isNarrow);
        m_layoutTier = next;
        m_isNarrow = (next == LayoutTier::Narrow);
        return changed;
    }

    static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        DeviceWindow *self = nullptr;
        if (msg == WM_NCCREATE) {
            auto *cs = reinterpret_cast<CREATESTRUCTW *>(lParam);
            self = static_cast<DeviceWindow *>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->m_hwnd = hwnd;
        } else {
            self = reinterpret_cast<DeviceWindow *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }

        if (self) {
            switch (msg) {
                case WM_ERASEBKGND:
                    return HandleThemeEraseBkgnd(hwnd, reinterpret_cast<HDC>(wParam),
                                                 IsThemeDark(self->m_app->Settings().themeMode));
                case WM_DPICHANGED: {
                    LRESULT r = HandleDpiChanged(hwnd, lParam);
                    RECT rc{};
                    GetClientRect(hwnd, &rc);
                    if (self->UpdateLayoutTierForClientWidth(rc.right - rc.left)) {
                        self->UpdateAdaptiveLayout();
                    }
                    return r;
                }
                case WM_SETFOCUS:
                    if (self->m_islandHwnd)
                        SetFocus(self->m_islandHwnd);
                    return 0;
                case WM_SETTINGCHANGE:
                    if (lParam && _wcsicmp(reinterpret_cast<wchar_t const *>(lParam), L"ImmersiveColorSet") == 0 &&
                        self->m_app->Settings().themeMode == AppThemeMode::System) {
                        self->ApplyTheme();
                    }
                    return 0;
                case WM_SIZE: {
                    int w = LOWORD(lParam);
                    int h = HIWORD(lParam);
                    if (self->m_device.isLiveQemuRunning) {
                        self->m_app->Bridge().SetScreenVisible(self->m_device.id, wParam != SIZE_MINIMIZED);
                    }
                    if (self->m_islandHwnd) {
                        SetWindowPos(self->m_islandHwnd, nullptr, 0, 0, w, h,
                                     SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOZORDER);
                    }
                    if (self->UpdateLayoutTierForClientWidth(w)) {
                        self->UpdateAdaptiveLayout();
                    }
                    return 0;
                }
                case WM_GETMINMAXINFO: {
                    // Aim for minimum width of 330 effective pixels
                    auto *mmi = reinterpret_cast<MINMAXINFO *>(lParam);
                    UINT dpi = GetDpiForWindow(hwnd);
                    mmi->ptMinTrackSize.x = static_cast<LONG>(330 * dpi / 96);
                    mmi->ptMinTrackSize.y = static_cast<LONG>(460 * dpi / 96);
                    return 0;
                }
                case WM_ACTIVATE:
                    if (LOWORD(wParam) == WA_INACTIVE && self->m_displayView) {
                        self->m_displayView->ReleaseAllInputs();
                    }
                    break;
                case WM_TIMER:
                    if (wParam == kFrameTimerId) {
                        self->m_app->Bridge().Pump();
                        if (self->m_displayView && self->m_activeSection == MainSection::Device) {
                            self->m_displayView->Tick();
                            if (self->m_recorder.IsRecording()) {
                                std::vector<uint8_t> bgra;
                                int w = 0, h = 0;
                                self->m_displayView->GetCaptureFramebuffer(
                                    self->m_app->Settings().includeBezelInCapture, bgra, w, h);
                                if (!bgra.empty() && w > 0 && h > 0) {
                                    self->m_recorder.WriteFrameBGRA(bgra.data(), w, h);
                                }
                                auto secs =
                                    static_cast<int>(std::chrono::duration_cast<std::chrono::seconds>(
                                                         std::chrono::steady_clock::now() - self->m_recordStartedAt)
                                                         .count());
                                if (secs != self->m_lastRecElapsedSec) {
                                    self->m_lastRecElapsedSec = secs;
                                    self->SyncRecordToolbarButton();
                                    self->UpdateCardHeaderStatus();
                                }
                            }
                            bool shiftDown = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                            if (shiftDown != self->m_lastShiftDown) {
                                self->m_lastShiftDown = shiftDown;
                                self->SyncRotateButton();
                            }
                        }
                    } else if (wParam == kPrepTimerId) {
                        self->m_app->Bridge().Pump();
                        if (self->m_activeSection == MainSection::Device && self->m_device.isLiveQemuRunning) {
                            bool sleeping = self->m_app->Bridge().IsSleeping(self->m_device.id);
                            self->UpdateSleepPresentation(sleeping);
                            auto gs = self->m_app->Bridge().GetGuestState(self->m_device.id);
                            if (gs.agentAlive && !self->m_lastAgentAlive) {
                                self->m_lastAgentAlive = true;
                                self->UpdateCardHeaderStatus();
                                self->m_app->Bridge().ListGuestApps(self->m_device.id);
                                self->RefreshGuestViews();
                            } else if (!gs.agentAlive && self->m_lastAgentAlive) {
                                self->m_lastAgentAlive = false;
                                self->UpdateCardHeaderStatus();
                                self->RefreshGuestViews();
                            }
                        } else if (self->m_isDeviceSleeping) {
                            self->UpdateSleepPresentation(false);
                        }
                        bool anyPrep = self->m_app->HasActivePrepJobs();
                        for (auto const &d : self->m_app->Devices()) {
                            if (d.isPreparing) {
                                anyPrep = true;
                                break;
                            }
                        }
                        if (anyPrep) {
                            self->m_app->TickPreparationJobs();
                            self->m_app->RefreshDeviceCache();
                            self->RefreshFromModel();
                        }
                    } else if (wParam == kBannerTimerId) {
                        KillTimer(hwnd, kBannerTimerId);
                        if (self->m_infoBar)
                            self->m_infoBar.IsOpen(false);
                    } else if (wParam == kCopiedTimerId) {
                        KillTimer(hwnd, kCopiedTimerId);
                        if (self->m_copyDiagBtn)
                            self->m_copyDiagBtn.Content(winrt::box_value(L"Copy diagnostics"));
                    }
                    return 0;
                case WM_APP + 10:
                    self->m_app->OnSwiftStateChangedOnUIThread();
                    return 0;
                case WM_APP + 11:
                    self->ProcessPendingNavInvocation();
                    return 0;
                case WM_DROPFILES: {
                    HDROP drop = reinterpret_cast<HDROP>(wParam);
                    UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
                    std::vector<std::wstring> files;
                    for (UINT i = 0; i < count; ++i) {
                        wchar_t buf[MAX_PATH]{};
                        if (DragQueryFileW(drop, i, buf, MAX_PATH) > 0)
                            files.emplace_back(buf);
                    }
                    DragFinish(drop);
                    self->HandleDroppedFiles(files);
                    return 0;
                }
                case WM_CLOSE:
                    if (self->HandleCloseRequest()) {
                        DestroyWindow(hwnd);
                    }
                    return 0;
                case WM_DESTROY: {
                    self->Destroy();
                    self->m_app->OnMainWindowClosed();
                    return 0;
                }
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    bool HandleCloseRequest() {
        if (m_recorder.IsRecording()) {
            m_recorder.Stop();
        }
        return true;
    }

    void ShutDownAndClose() { ShutDownDeviceById(m_device.id); }

    wuxm::Brush ThemeBrush(wchar_t const *key) { return SemanticBrushForTheme(key, m_app->Settings().themeMode); }

    wuxm::Brush CardSurfaceBrush() const {
        return IsThemeDark(m_app->Settings().themeMode) ? MakeBrush(0xFF, 0x27, 0x27, 0x27)
                                                        : MakeBrush(0xFF, 0xFA, 0xFA, 0xFA);
    }

    wuxm::Brush CardBorderBrush() const {
        return IsThemeDark(m_app->Settings().themeMode) ? MakeBrush(0xFF, 0x35, 0x35, 0x35)
                                                        : MakeBrush(0xFF, 0xE5, 0xE5, 0xE5);
    }

    wuxm::Brush WellSurfaceBrush() const {
        return IsThemeDark(m_app->Settings().themeMode) ? MakeBrush(0xFF, 0x32, 0x32, 0x32)
                                                        : MakeBrush(0xFF, 0xFF, 0xFF, 0xFF);
    }

    wuxm::Brush AccentBlueBrush() const {
        return IsThemeDark(m_app->Settings().themeMode) ? MakeBrush(0xFF, 0x00, 0x78, 0xD4)
                                                        : MakeBrush(0xFF, 0x00, 0x67, 0xC0);
    }

    wuxm::Brush AccentIndicatorBrush() const {
        return IsThemeDark(m_app->Settings().themeMode) ? MakeBrush(0xFF, 0x60, 0xCD, 0xFF)
                                                        : MakeBrush(0xFF, 0x00, 0x67, 0xC0);
    }

    void UpdateCardHeaderStatus() {
        if (m_cardTitleText) {
            std::wstring wantTitle = m_device.id.empty() ? L"Light Touch" : Utf8ToWide(m_device.displayName);
            if (wantTitle != m_lastCardTitle) {
                m_lastCardTitle = wantTitle;
                m_cardTitleText.Text(wantTitle);
            }
        }
        if (m_cardStatusText) {
            std::wstring sub;
            if (m_device.id.empty()) {
                sub = L"No device selected";
            } else if (m_device.isPreparing) {
                sub = m_device.prepPhase.empty() ? L"Preparing…" : Utf8ToWide(m_device.prepPhase);
            } else if (m_device.isLiveQemuRunning) {
                if (m_recorder.IsRecording()) {
                    wchar_t rbuf[48];
                    swprintf_s(rbuf, L"Recording %d:%02d", m_lastRecElapsedSec / 60, m_lastRecElapsedSec % 60);
                    sub = rbuf;
                } else if (m_isPaused) {
                    sub = L"Paused";
                } else if (m_isDeviceSleeping) {
                    sub = L"Asleep";
                } else if (!m_lastAgentAlive) {
                    sub = L"Starting iOS…";
                } else {
                    std::string ver = m_device.osVersion;
                    if (!ver.empty() && ver.rfind("iOS", 0) != 0 && ver.rfind("iPhone OS", 0) != 0)
                        ver = "iOS " + ver;
                    sub = Utf8ToWide(ver);
                }
            } else if (!m_device.isBootableLocally) {
                sub = L"Needs firmware";
            } else {
                sub = L"Shut down";
            }
            if (sub != m_lastCardStatus) {
                m_lastCardStatus = sub;
                m_cardStatusText.Text(sub);
            }
        }
        if (m_powerBtn) {
            int wantTip = m_device.isLiveQemuRunning ? 1 : 0;
            if (wantTip != m_lastPowerTipState) {
                m_lastPowerTipState = wantTip;
                wuxc::ToolTipService::SetToolTip(
                    m_powerBtn, winrt::box_value(m_device.isLiveQemuRunning ? L"Shut Down" : L"Start Device"));
            }
        }
    }

    wux::UIElement MakeRecordConcentricIcon(bool recording) {
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto stroke = recording ? MakeBrush(0xFF, 0xD1, 0x34, 0x38)
                                : (dark ? MakeBrush(0xE6, 0xFF, 0xFF, 0xFF) : MakeBrush(0xE0, 0x1A, 0x1A, 0x1A));
        wuxc::Grid g;
        g.Width(16);
        g.Height(16);
        wuxs::Ellipse outer;
        outer.Width(15);
        outer.Height(15);
        outer.Stroke(stroke);
        outer.StrokeThickness(1.3);
        outer.HorizontalAlignment(wux::HorizontalAlignment::Center);
        outer.VerticalAlignment(wux::VerticalAlignment::Center);
        g.Children().Append(outer);

        if (recording) {
            wuxc::Border sq;
            sq.Width(6);
            sq.Height(6);
            sq.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(1.2));
            sq.Background(stroke);
            sq.HorizontalAlignment(wux::HorizontalAlignment::Center);
            sq.VerticalAlignment(wux::VerticalAlignment::Center);
            g.Children().Append(sq);
        } else {
            wuxs::Ellipse inner;
            inner.Width(8.5);
            inner.Height(8.5);
            inner.Fill(stroke);
            inner.HorizontalAlignment(wux::HorizontalAlignment::Center);
            inner.VerticalAlignment(wux::VerticalAlignment::Center);
            g.Children().Append(inner);
        }
        return g;
    }

    void SyncRecordToolbarButton() {
        if (!m_recToolbarBtn)
            return;
        bool rec = m_recorder.IsRecording();
        m_recToolbarBtn.Content(MakeRecordConcentricIcon(rec));
        if (rec) {
            wchar_t tbuf[64];
            swprintf_s(tbuf, L"Stop recording (%d:%02d) — Esc discards", m_lastRecElapsedSec / 60,
                       m_lastRecElapsedSec % 60);
            wuxc::ToolTipService::SetToolTip(m_recToolbarBtn, winrt::box_value(tbuf));
        } else {
            wuxc::ToolTipService::SetToolTip(m_recToolbarBtn, winrt::box_value(L"Record Screen"));
        }
    }

    wux::Style ThemeStyle(wchar_t const *key) {
        auto res = wux::Application::Current().Resources();
        if (res.HasKey(winrt::box_value(key))) {
            return res.Lookup(winrt::box_value(key)).as<wux::Style>();
        }
        return nullptr;
    }

    wux::UIElement MakeAppsGridIcon(bool active) {
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto stroke = active ? MakeBrush(0xFF, 0xFF, 0xFF, 0xFF)
                             : (dark ? MakeBrush(0xE6, 0xFF, 0xFF, 0xFF) : MakeBrush(0xE0, 0x1A, 0x1A, 0x1A));
        wuxc::Grid g;
        g.Width(14);
        g.Height(14);
        wuxc::RowDefinition r0, r1;
        r0.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        r1.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        g.RowDefinitions().Append(r0);
        g.RowDefinitions().Append(r1);
        wuxc::ColumnDefinition c0, c1;
        c0.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        c1.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        g.ColumnDefinitions().Append(c0);
        g.ColumnDefinitions().Append(c1);

        for (int r = 0; r < 2; ++r) {
            for (int c = 0; c < 2; ++c) {
                wuxc::Border cell;
                cell.Width(5.5);
                cell.Height(5.5);
                cell.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(1.3));
                cell.BorderBrush(stroke);
                cell.BorderThickness(wux::ThicknessHelper::FromUniformLength(1.25));
                cell.HorizontalAlignment(c == 0 ? wux::HorizontalAlignment::Left : wux::HorizontalAlignment::Right);
                cell.VerticalAlignment(r == 0 ? wux::VerticalAlignment::Top : wux::VerticalAlignment::Bottom);
                wuxc::Grid::SetRow(cell, r);
                wuxc::Grid::SetColumn(cell, c);
                g.Children().Append(cell);
            }
        }
        return g;
    }

    wux::UIElement BuildSidebar() {
        m_sidebarPane = wuxc::Grid();
        wuxc::RowDefinition rTop, rList, rFoot;
        rTop.Height(wux::GridLengthHelper::Auto());
        rList.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        rFoot.Height(wux::GridLengthHelper::Auto());
        m_sidebarPane.RowDefinitions().Append(rTop);
        m_sidebarPane.RowDefinitions().Append(rList);
        m_sidebarPane.RowDefinitions().Append(rFoot);

        wuxc::Button hamBtn;
        hamBtn.Width(36);
        hamBtn.Height(32);
        hamBtn.Padding(wux::ThicknessHelper::FromUniformLength(0));
        hamBtn.Margin(wux::ThicknessHelper::FromLengths(8, 6, 0, 6));
        hamBtn.Background(MakeBrush(0, 0, 0, 0));
        hamBtn.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
        hamBtn.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(5));
        hamBtn.Content(MakeGlyph(L"\uE700", 15));
        wuxc::ToolTipService::SetToolTip(hamBtn, winrt::box_value(L"Toggle sidebar"));
        wuxa::AutomationProperties::SetName(hamBtn, L"Toggle sidebar");
        hamBtn.Click([this](auto const &, auto const &) {
            m_sidebarExpanded = !m_sidebarExpanded;
            m_lastSidebarSignature.clear();
            m_lastFooterSignature.clear();
            RebuildSidebarFooter();
            RebuildDeviceSidebar();
            UpdateAdaptiveLayout();
        });
        wuxc::Grid::SetRow(hamBtn, 0);
        m_sidebarPane.Children().Append(hamBtn);

        wuxc::ScrollViewer sv;
        sv.VerticalScrollBarVisibility(wuxc::ScrollBarVisibility::Auto);
        sv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);
        m_sidebarListPanel = wuxc::StackPanel();
        m_sidebarListPanel.Spacing(2);
        m_sidebarListPanel.Padding(wux::ThicknessHelper::FromLengths(6, 0, 8, 4));
        sv.Content(m_sidebarListPanel);
        wuxc::Grid::SetRow(sv, 1);
        m_sidebarPane.Children().Append(sv);

        m_sidebarFooterPanel = wuxc::StackPanel();
        m_sidebarFooterPanel.Spacing(2);
        m_sidebarFooterPanel.Padding(wux::ThicknessHelper::FromLengths(6, 6, 8, 10));
        wuxc::Grid::SetRow(m_sidebarFooterPanel, 2);
        m_sidebarPane.Children().Append(m_sidebarFooterPanel);

        RebuildSidebarFooter();
        return m_sidebarPane;
    }

    void RebuildSidebarFooter() {
        if (!m_sidebarFooterPanel)
            return;
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        std::string footerSig = std::string(dark ? "D|" : "L|") + (m_sidebarExpanded ? "E|" : "C|") +
                                std::to_string(static_cast<int>(m_activeSection));
        if (footerSig == m_lastFooterSignature)
            return;
        m_lastFooterSignature = footerSig;
        m_sidebarFooterPanel.Children().Clear();
        auto hoverBr = dark ? MakeBrush(0x14, 0xFF, 0xFF, 0xFF) : MakeBrush(0x0E, 0x00, 0x00, 0x00);
        auto selBr = dark ? MakeBrush(0xFF, 0x2D, 0x2D, 0x2D) : MakeBrush(0xFF, 0xE8, 0xE8, 0xE8);

        auto makeFooterRow = [&](wchar_t const *glyph, wchar_t const *label, bool isSelected,
                                 std::function<void()> onClick) {
            wuxc::Border rowBorder;
            rowBorder.Height(36);
            rowBorder.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            rowBorder.Background(isSelected ? selBr : MakeBrush(0, 0, 0, 0));

            wuxc::Grid g;
            if (isSelected) {
                wuxc::Border bar;
                bar.Width(3);
                bar.Height(16);
                bar.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(1.5));
                bar.Background(AccentIndicatorBrush());
                bar.HorizontalAlignment(wux::HorizontalAlignment::Left);
                bar.VerticalAlignment(wux::VerticalAlignment::Center);
                g.Children().Append(bar);
            }

            wuxc::StackPanel sp;
            sp.Orientation(wuxc::Orientation::Horizontal);
            sp.Spacing(12);
            sp.VerticalAlignment(wux::VerticalAlignment::Center);
            sp.Margin(wux::ThicknessHelper::FromLengths(10, 0, 8, 0));
            auto ic = MakeGlyph(glyph, 14.5);
            ic.Width(18);
            ic.VerticalAlignment(wux::VerticalAlignment::Center);
            sp.Children().Append(ic);
            if (m_sidebarExpanded) {
                wuxc::TextBlock tb;
                tb.Text(label);
                tb.FontSize(13);
                tb.VerticalAlignment(wux::VerticalAlignment::Center);
                tb.TextTrimming(wux::TextTrimming::CharacterEllipsis);
                sp.Children().Append(tb);
            }
            g.Children().Append(sp);
            rowBorder.Child(g);
            wuxc::ToolTipService::SetToolTip(rowBorder, winrt::box_value(label));
            rowBorder.PointerEntered([rowBorder, isSelected, hoverBr](auto const &, auto const &) {
                if (!isSelected)
                    rowBorder.Background(hoverBr);
            });
            rowBorder.PointerExited([rowBorder, isSelected](auto const &, auto const &) {
                if (!isSelected)
                    rowBorder.Background(MakeBrush(0, 0, 0, 0));
            });
            rowBorder.Tapped([fn = std::move(onClick)](auto const &, wuxi::TappedRoutedEventArgs const &e) {
                fn();
                e.Handled(true);
            });
            return rowBorder;
        };

        m_sidebarFooterPanel.Children().Append(
            makeFooterRow(L"\uE710", L"Add Device...", false, [this]() { m_app->ShowAddDeviceWindow(m_hwnd); }));
        m_sidebarFooterPanel.Children().Append(
            makeFooterRow(L"\uE713", L"Settings", m_activeSection == MainSection::Settings, [this]() {
                if (m_activeSection == MainSection::Settings)
                    ShowSection(MainSection::Device);
                else
                    ShowSection(MainSection::Settings);
            }));
    }

    void BuildUI() {
        m_rootPage = wuxc::Page();
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);

        m_rootGrid = wuxc::Grid();
        m_colSidebar = wuxc::ColumnDefinition();
        m_colSidebar.Width(wux::GridLengthHelper::FromValueAndType(244, wux::GridUnitType::Pixel));
        m_colDisplay = wuxc::ColumnDefinition();
        m_colDisplay.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        m_colTool = wuxc::ColumnDefinition();
        m_colTool.Width(wux::GridLengthHelper::FromValueAndType(0, wux::GridUnitType::Pixel));
        m_colRail = wuxc::ColumnDefinition();
        m_colRail.Width(wux::GridLengthHelper::FromValueAndType(44, wux::GridUnitType::Pixel));
        m_rootGrid.ColumnDefinitions().Append(m_colSidebar);
        m_rootGrid.ColumnDefinitions().Append(m_colDisplay);
        m_rootGrid.ColumnDefinitions().Append(m_colTool);
        m_rootGrid.ColumnDefinitions().Append(m_colRail);
        m_workspaceGrid = m_rootGrid;
        m_rootPage.Content(m_rootGrid);

        // Global device-window keyboard shortcuts (F1 Help, F6 focus cycle, F11 full screen, Esc discard/dismiss,
        // Ctrl+Shift+S/R)
        m_rootGrid.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            auto key = e.Key();
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
            bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
            if (key == winrt::Windows::System::VirtualKey::F1) {
                ShowHelpDialog();
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::F6) {
                CycleFocusRegion(shift);
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::F11) {
                ToggleFullScreen();
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::Escape) {
                if (m_recorder.IsRecording()) {
                    DiscardScreenRecording();
                    e.Handled(true);
                } else if (m_isFullScreen) {
                    ToggleFullScreen();
                    e.Handled(true);
                } else if (m_activeTool != ToolKind::None && m_layoutTier == LayoutTier::Overlay) {
                    OpenTool(ToolKind::None);
                    e.Handled(true);
                }
            } else if (ctrl && shift && key == winrt::Windows::System::VirtualKey::S) {
                TakeScreenshot();
                e.Handled(true);
            } else if (ctrl && alt && key == winrt::Windows::System::VirtualKey::S) {
                SaveScreenshotAs();
                e.Handled(true);
            } else if (ctrl && alt && key == winrt::Windows::System::VirtualKey::I) {
                OpenTool(m_activeTool == ToolKind::None ? m_lastTool : ToolKind::None);
                e.Handled(true);
            } else if (ctrl && !shift && key == winrt::Windows::System::VirtualKey::H) {
                if (m_displayView)
                    m_displayView->TriggerHomeButton();
                e.Handled(true);
            } else if (ctrl && !shift && key == winrt::Windows::System::VirtualKey::L) {
                if (m_displayView)
                    m_displayView->TriggerLockButton();
                e.Handled(true);
            } else if (ctrl && key == winrt::Windows::System::VirtualKey::R) {
                PerformRotate(!shift);
                e.Handled(true);
            } else if (ctrl && !shift && key == winrt::Windows::System::VirtualKey::V) {
                if (m_device.isLiveQemuRunning && m_app->Settings().clipboardPolicy != 0) {
                    auto clip = NativeDialogs::ReadClipboardText(m_hwnd);
                    if (!clip.empty()) {
                        m_app->Bridge().SendPaste(m_device.id, clip);
                        e.Handled(true);
                    }
                }
            } else if (key == winrt::Windows::System::VirtualKey::Space && m_isDeviceSleeping && m_displayView) {
                m_displayView->TriggerLockButton();
                e.Handled(true);
            } else if (ctrl && !shift && key == winrt::Windows::System::VirtualKey::N) {
                m_app->ShowAddDeviceWindow(m_hwnd);
                e.Handled(true);
            } else if (ctrl && !shift && static_cast<int>(key) == VK_OEM_COMMA) {
                ShowSection(MainSection::Settings);
                e.Handled(true);
            } else if (ctrl && !shift && key == winrt::Windows::System::VirtualKey::W) {
                PostMessageW(m_hwnd, WM_CLOSE, 0, 0);
                e.Handled(true);
            }
        });

        // Column 0: Seamless Mica Left Sidebar
        auto sidebar = BuildSidebar();
        wuxc::Grid::SetColumn(sidebar.as<wux::FrameworkElement>(), 0);
        m_rootGrid.Children().Append(sidebar);

        // Column 1: Elevated Rounded Center Card (flush to bottom edge, matching WinUI 3 Fluent mockup)
        m_centerCard = wuxc::Border();
        m_centerCard.Background(CardSurfaceBrush());
        m_centerCard.BorderBrush(CardBorderBrush());
        m_centerCard.BorderThickness(wux::ThicknessHelper::FromLengths(1, 1, 1, 0));
        m_centerCard.CornerRadius(wux::CornerRadiusHelper::FromRadii(8, 8, 0, 0));
        m_centerCard.Margin(wux::ThicknessHelper::FromLengths(0, 2, 0, 0));

        m_contentHost = wuxc::Grid();

        m_deviceContainer = wuxc::Grid();
        wuxc::RowDefinition rCmd, rBody;
        rCmd.Height(wux::GridLengthHelper::Auto());
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        m_deviceContainer.RowDefinitions().Append(rCmd);
        m_deviceContainer.RowDefinitions().Append(rBody);

        BuildCommandBar();
        wuxc::Grid::SetRow(m_commandRow, 0);
        m_deviceContainer.Children().Append(m_commandRow);

        m_viewportGrid = wuxc::Grid();

        // Optional Mac gradient.jpeg backdrop (hidden by default so the clean studio card shines; toggleable in View)
        {
            wchar_t exeBuf[MAX_PATH] = {};
            GetModuleFileNameW(nullptr, exeBuf, MAX_PATH);
            auto gradPath = std::filesystem::path(exeBuf).parent_path() / L"assets" / L"gradient.jpeg";
            if (std::filesystem::exists(gradPath)) {
                m_bgGradientImg = wuxc::Image();
                m_bgGradientImg.Stretch(wuxm::Stretch::UniformToFill);
                m_bgGradientImg.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
                m_bgGradientImg.VerticalAlignment(wux::VerticalAlignment::Stretch);
                m_bgGradientImg.IsHitTestVisible(false);
                m_bgGradientImg.Visibility(m_showGradientBackdrop ? wux::Visibility::Visible
                                                                  : wux::Visibility::Collapsed);
                std::wstring uri = L"file:///" + gradPath.wstring();
                for (auto &ch : uri)
                    if (ch == L'\\')
                        ch = L'/';
                m_bgGradientImg.Source(wuxm::Imaging::BitmapImage(winrt::Windows::Foundation::Uri(uri)));
                m_viewportGrid.Children().Append(m_bgGradientImg);
            }
        }

        m_displayView = std::make_unique<D3D11DeviceView>(m_device, &m_app->Bridge(),
                                                          [this](std::wstring const &hint) { AppendLog(hint); });
        m_displayView->SetDarkTheme(IsThemeDark(m_app->Settings().themeMode));
        m_displayView->RootElement().Margin(wux::ThicknessHelper::FromLengths(16, 4, 16, 18));
        m_viewportGrid.Children().Append(m_displayView->RootElement());

        m_stoppedOverlay = wuxc::Grid();
        m_stoppedOverlay.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        m_stoppedOverlay.VerticalAlignment(wux::VerticalAlignment::Stretch);
        m_stoppedOverlay.Visibility(wux::Visibility::Collapsed);
        wuxc::Canvas::SetZIndex(m_stoppedOverlay, 8);
        m_viewportGrid.Children().Append(m_stoppedOverlay);

        m_sleepOverlay = wuxc::Grid();
        m_sleepOverlay.HorizontalAlignment(wux::HorizontalAlignment::Center);
        m_sleepOverlay.VerticalAlignment(wux::VerticalAlignment::Center);
        m_sleepOverlay.Visibility(wux::Visibility::Collapsed);
        wuxc::Canvas::SetZIndex(m_sleepOverlay, 9);
        m_viewportGrid.Children().Append(m_sleepOverlay);

        m_infoBar = muxc::InfoBar();
        m_infoBar.IsOpen(false);
        m_infoBar.VerticalAlignment(wux::VerticalAlignment::Bottom);
        m_infoBar.HorizontalAlignment(wux::HorizontalAlignment::Center);
        m_infoBar.MaxWidth(520);
        m_infoBar.Margin(wux::ThicknessHelper::FromLengths(16, 0, 16, 16));
        m_infoBar.CloseButtonClick([this](auto const &, auto const &) {
            if (m_hwnd)
                KillTimer(m_hwnd, kBannerTimerId);
        });
        wuxc::Canvas::SetZIndex(m_infoBar, 20);
        m_viewportGrid.Children().Append(m_infoBar);

        wuxc::Grid::SetRow(m_viewportGrid, 1);
        m_deviceContainer.Children().Append(m_viewportGrid);

        m_sectionPageHost = wuxc::Grid();
        m_sectionPageHost.Visibility(wux::Visibility::Collapsed);

        m_contentHost.Children().Append(m_deviceContainer);
        m_contentHost.Children().Append(m_sectionPageHost);
        m_centerCard.Child(m_contentHost);
        wuxc::Grid::SetColumn(m_centerCard, 1);
        m_rootGrid.Children().Append(m_centerCard);

        // Column 2: Seamless Mica Right Inspector Pane (borderless in Wide mode, floating card in Overlay mode)
        m_toolBorder = wuxc::Border();
        m_toolBorder.Background(MakeBrush(0, 0, 0, 0));
        m_toolBorder.BorderBrush(CardBorderBrush());
        m_toolBorder.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
        m_toolBorder.Visibility(wux::Visibility::Collapsed);
        wuxc::Grid::SetColumn(m_toolBorder, 2);
        wuxc::Canvas::SetZIndex(m_toolBorder, 10);
        m_rootGrid.Children().Append(m_toolBorder);

        m_toolSplitter = wuxc::Border();
        m_toolSplitter.Width(5);
        m_toolSplitter.HorizontalAlignment(wux::HorizontalAlignment::Left);
        m_toolSplitter.VerticalAlignment(wux::VerticalAlignment::Stretch);
        m_toolSplitter.Background(MakeBrush(0, 0, 0, 0));
        m_toolSplitter.Visibility(wux::Visibility::Collapsed);
        wuxc::Grid::SetColumn(m_toolSplitter, 2);
        wuxc::Canvas::SetZIndex(m_toolSplitter, 15);
        m_toolSplitter.PointerEntered(
            [this](auto const &, auto const &) { SetCursor(LoadCursorW(nullptr, IDC_SIZEWE)); });
        m_toolSplitter.PointerPressed([this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            m_draggingSplitter = true;
            POINT pt{};
            GetCursorPos(&pt);
            m_splitterStartScreenX = pt.x;
            m_splitterStartWidth = m_toolWidth;
            m_toolSplitter.CapturePointer(e.Pointer());
            SetCursor(LoadCursorW(nullptr, IDC_SIZEWE));
            e.Handled(true);
        });
        m_toolSplitter.PointerMoved([this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            SetCursor(LoadCursorW(nullptr, IDC_SIZEWE));
            if (!m_draggingSplitter)
                return;
            POINT pt{};
            GetCursorPos(&pt);
            UINT dpi = m_hwnd ? GetDpiForWindow(m_hwnd) : GetDpiForSystem();
            double dx = static_cast<double>(m_splitterStartScreenX - pt.x) * 96.0 / std::max<UINT>(96, dpi);
            m_toolWidth = std::clamp(m_splitterStartWidth + dx, 240.0, 520.0);
            if (m_layoutTier == LayoutTier::Wide) {
                m_colTool.Width(wux::GridLengthHelper::FromValueAndType(m_toolWidth, wux::GridUnitType::Pixel));
            } else if (m_layoutTier == LayoutTier::Overlay) {
                m_toolBorder.Width(m_toolWidth);
            }
            e.Handled(true);
        });
        auto endSplit = [this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            if (!m_draggingSplitter)
                return;
            m_draggingSplitter = false;
            m_toolSplitter.ReleasePointerCapture(e.Pointer());
            e.Handled(true);
        };
        m_toolSplitter.PointerReleased(endSplit);
        m_toolSplitter.PointerCanceled(endSplit);
        m_toolSplitter.PointerCaptureLost(endSplit);
        m_rootGrid.Children().Append(m_toolSplitter);

        // Column 3: Seamless 44ep Far-Right 3-Icon Strip (Apps, Network, Controls/Files/System)
        m_railBorder = wuxc::Border();
        m_railBorder.Background(MakeBrush(0, 0, 0, 0));
        m_railBorder.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
        m_railBorder.Padding(wux::ThicknessHelper::FromLengths(4, 8, 6, 8));

        wuxc::StackPanel railStack;
        railStack.Spacing(4);
        railStack.HorizontalAlignment(wux::HorizontalAlignment::Center);

        auto addRailBtn = [&](wchar_t const *tip, ToolKind kind) {
            wuxc::Button b;
            b.Width(32);
            b.Height(32);
            b.Padding(wux::ThicknessHelper::FromUniformLength(0));
            b.Background(MakeBrush(0, 0, 0, 0));
            b.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            b.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            wuxc::ToolTipService::SetToolTip(b, winrt::box_value(tip));
            wuxa::AutomationProperties::SetName(b, tip);
            b.Click(
                [this, kind](auto const &, auto const &) { OpenTool(m_activeTool == kind ? ToolKind::None : kind); });
            m_railActionButtons[kind] = b;
            railStack.Children().Append(b);
        };
        addRailBtn(L"Apps", ToolKind::Apps);
        addRailBtn(L"Network", ToolKind::Network);
        addRailBtn(L"Controls, Files & System", ToolKind::Controls);

        m_railBorder.Child(railStack);
        wuxc::Grid::SetColumn(m_railBorder, 3);
        m_rootGrid.Children().Append(m_railBorder);
        SyncRailSelection();
    }

    void SyncRailSelection() {
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto inactiveFg = dark ? MakeBrush(0xE6, 0xFF, 0xFF, 0xFF) : MakeBrush(0xDF, 0x1A, 0x1A, 0x1A);
        auto activeFg = MakeBrush(0xFF, 0xFF, 0xFF, 0xFF);
        for (auto &[kind, btn] : m_railActionButtons) {
            if (!btn)
                continue;
            bool active = (m_activeTool == kind);
            btn.Background(active ? AccentBlueBrush() : MakeBrush(0, 0, 0, 0));
            if (kind == ToolKind::Apps) {
                btn.Content(MakeAppsGridIcon(active));
            } else {
                auto ic = MakeGlyph(kind == ToolKind::Network ? L"\uE774" : L"\uE9E9", 15);
                ic.Foreground(active ? activeFg : inactiveFg);
                btn.Content(ic);
            }
        }
    }

    void BuildCommandBar() {
        m_commandRow = wuxc::Grid();
        m_commandRow.Padding(wux::ThicknessHelper::FromLengths(22, 12, 14, 6));

        wuxc::ColumnDefinition cLeft, cRight;
        cLeft.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cRight.Width(wux::GridLengthHelper::Auto());
        m_commandRow.ColumnDefinitions().Append(cLeft);
        m_commandRow.ColumnDefinitions().Append(cRight);

        // Left: 2-line Device Title + Dynamic Status Subtitle
        wuxc::StackPanel titleSp;
        titleSp.Spacing(1);
        titleSp.VerticalAlignment(wux::VerticalAlignment::Center);
        titleSp.Margin(wux::ThicknessHelper::FromLengths(0, 0, 12, 0));

        m_cardTitleText = wuxc::TextBlock();
        m_cardTitleText.FontSize(14);
        m_cardTitleText.FontWeight(wui::Text::FontWeights::SemiBold());
        m_cardTitleText.TextTrimming(wux::TextTrimming::CharacterEllipsis);
        titleSp.Children().Append(m_cardTitleText);

        m_cardStatusText = wuxc::TextBlock();
        m_cardStatusText.FontSize(12);
        m_cardStatusText.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        m_cardStatusText.TextTrimming(wux::TextTrimming::CharacterEllipsis);
        titleSp.Children().Append(m_cardStatusText);

        wuxc::Grid::SetColumn(titleSp, 0);
        m_commandRow.Children().Append(titleSp);

        // Right: 5-group borderless icon toolbar (Power | Lock Home Rotate | Zoom | Shot Rec | ...)
        wuxc::StackPanel bar;
        bar.Orientation(wuxc::Orientation::Horizontal);
        bar.Spacing(2);
        bar.VerticalAlignment(wux::VerticalAlignment::Center);

        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto iconFg = dark ? MakeBrush(0xE6, 0xFF, 0xFF, 0xFF) : MakeBrush(0xE0, 0x1A, 0x1A, 0x1A);

        auto makeIconBtn = [&](wchar_t const *glyph, wchar_t const *tip, std::function<void()> onClick) {
            wuxc::Button b;
            b.Width(32);
            b.Height(32);
            b.Padding(wux::ThicknessHelper::FromUniformLength(0));
            b.Background(MakeBrush(0, 0, 0, 0));
            b.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            b.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(4));
            if (glyph && *glyph) {
                auto ic = MakeGlyph(glyph, 14.5);
                ic.Foreground(iconFg);
                b.Content(ic);
            }
            wuxc::ToolTipService::SetToolTip(b, winrt::box_value(tip));
            wuxa::AutomationProperties::SetName(b, tip);
            if (onClick) {
                b.Click([fn = std::move(onClick)](auto const &, auto const &) { fn(); });
            }
            return b;
        };

        auto makeDivider = [&]() {
            wuxc::Border div;
            div.Width(1);
            div.Height(18);
            div.Background(dark ? MakeBrush(0x28, 0xFF, 0xFF, 0xFF) : MakeBrush(0x1E, 0x00, 0x00, 0x00));
            div.VerticalAlignment(wux::VerticalAlignment::Center);
            div.Margin(wux::ThicknessHelper::FromLengths(5, 0, 5, 0));
            return div;
        };

        // Group 1: Power
        m_powerBtn = makeIconBtn(L"\uE7E8", L"Shut Down", [this]() {
            if (m_device.id.empty())
                return;
            if (m_device.isLiveQemuRunning) {
                ShutDownDeviceById(m_device.id);
            } else if (m_device.isBootableLocally) {
                BootSelectedDevice();
                UpdateStoppedOverlay();
                RebuildDeviceSidebar();
            } else if (!m_device.isPreparing) {
                m_app->StartPreparationJob(m_device.id, m_device.displayName);
                m_app->RefreshDeviceCache();
                RefreshFromModel();
            }
        });
        bar.Children().Append(m_powerBtn);
        bar.Children().Append(makeDivider());

        // Group 2: Lock, Home, Rotate
        bar.Children().Append(makeIconBtn(L"\uE72E", L"Lock / Wake (Ctrl+L)", [this]() {
            if (m_displayView)
                m_displayView->TriggerLockButton();
        }));
        bar.Children().Append(makeIconBtn(L"\uE80F", L"Home (Ctrl+H)", [this]() {
            if (m_displayView)
                m_displayView->TriggerHomeButton();
        }));
        m_rotToolbarBtn = makeIconBtn(L"\uE7AD", L"Rotate (Ctrl+R, Shift rotates left)", [this]() {
            int deg = m_displayView ? m_displayView->Rotation() : 0;
            bool shiftPressed = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
            bool clockwise = (deg == 270) != shiftPressed;
            PerformRotate(clockwise);
        });
        bar.Children().Append(m_rotToolbarBtn);
        bar.Children().Append(makeDivider());

        // Group 3: Zoom & View menu
        auto zoomBtn = makeIconBtn(L"\uE721", L"Zoom & View", nullptr);
        {
            wuxc::MenuFlyout zf;
            auto zFit = wuxc::ToggleMenuFlyoutItem();
            zFit.Text(L"Fit to Window");
            zFit.IsChecked(m_displayView ? m_displayView->GetZoomMode() == D3D11DeviceView::ZoomMode::Fit : true);
            auto z1x = wuxc::ToggleMenuFlyoutItem();
            z1x.Text(L"Actual Size (1:1)");
            z1x.IsChecked(m_displayView ? m_displayView->GetZoomMode() == D3D11DeviceView::ZoomMode::ActualPixels
                                        : false);
            auto z2x = wuxc::ToggleMenuFlyoutItem();
            z2x.Text(L"Zoom 2×");
            z2x.IsChecked(m_displayView ? m_displayView->GetZoomMode() == D3D11DeviceView::ZoomMode::Scale2x : false);
            auto setZoom = [this, zFit, z1x, z2x](D3D11DeviceView::ZoomMode mode) {
                if (m_displayView)
                    m_displayView->SetZoomMode(mode);
                zFit.IsChecked(mode == D3D11DeviceView::ZoomMode::Fit);
                z1x.IsChecked(mode == D3D11DeviceView::ZoomMode::ActualPixels);
                z2x.IsChecked(mode == D3D11DeviceView::ZoomMode::Scale2x);
            };
            zFit.Click([setZoom](auto const &, auto const &) { setZoom(D3D11DeviceView::ZoomMode::Fit); });
            z1x.Click([setZoom](auto const &, auto const &) { setZoom(D3D11DeviceView::ZoomMode::ActualPixels); });
            z2x.Click([setZoom](auto const &, auto const &) { setZoom(D3D11DeviceView::ZoomMode::Scale2x); });
            zf.Items().Append(zFit);
            zf.Items().Append(z1x);
            zf.Items().Append(z2x);
            zf.Items().Append(wuxc::MenuFlyoutSeparator());

            m_miBezel = wuxc::ToggleMenuFlyoutItem();
            m_miBezel.Text(L"Show Device Frame");
            m_miBezel.IsChecked(m_displayView ? m_displayView->ShowBezel() : true);
            m_miBezel.Click([this](auto const &, auto const &) {
                if (m_displayView)
                    m_displayView->SetShowBezel(m_miBezel.IsChecked());
            });
            zf.Items().Append(m_miBezel);

            auto miDots = wuxc::ToggleMenuFlyoutItem();
            miDots.Text(L"Show Finger Dots");
            miDots.IsChecked(m_displayView ? m_displayView->ShowFingerDots() : false);
            miDots.Click([this, miDots](auto const &, auto const &) {
                if (m_displayView)
                    m_displayView->SetShowFingerDots(miDots.IsChecked());
            });
            zf.Items().Append(miDots);

            auto miGrad = wuxc::ToggleMenuFlyoutItem();
            miGrad.Text(L"Classic Gradient Backdrop");
            miGrad.IsChecked(m_showGradientBackdrop);
            miGrad.Click([this, miGrad](auto const &, auto const &) {
                m_showGradientBackdrop = miGrad.IsChecked();
                if (m_bgGradientImg) {
                    m_bgGradientImg.Visibility(m_showGradientBackdrop ? wux::Visibility::Visible
                                                                      : wux::Visibility::Collapsed);
                }
            });
            zf.Items().Append(miGrad);

            auto miTop = wuxc::ToggleMenuFlyoutItem();
            miTop.Text(L"Always on Top");
            miTop.IsChecked(m_alwaysOnTop);
            miTop.Click([this, miTop](auto const &, auto const &) {
                ToggleAlwaysOnTop();
                miTop.IsChecked(m_alwaysOnTop);
            });
            zf.Items().Append(miTop);

            m_miFullScreen = wuxc::ToggleMenuFlyoutItem();
            m_miFullScreen.Text(L"Full Screen");
            m_miFullScreen.KeyboardAcceleratorTextOverride(L"F11");
            m_miFullScreen.IsChecked(m_isFullScreen);
            m_miFullScreen.Click([this](auto const &, auto const &) { ToggleFullScreen(); });
            zf.Items().Append(m_miFullScreen);
            zoomBtn.Flyout(zf);
        }
        bar.Children().Append(zoomBtn);
        bar.Children().Append(makeDivider());

        // Group 4: Screenshot & Record
        bar.Children().Append(
            makeIconBtn(L"\uE722", L"Save Screenshot (Ctrl+Shift+S)", [this]() { TakeScreenshot(); }));

        m_recToolbarBtn = makeIconBtn(nullptr, L"Record Screen", [this]() { ToggleScreenRecording(); });
        SyncRecordToolbarButton();
        bar.Children().Append(m_recToolbarBtn);
        bar.Children().Append(makeDivider());

        // Group 5: More (...) menu with full Mac feature parity
        auto moreBtn = makeIconBtn(L"\uE712", L"More Actions", nullptr);
        {
            wuxc::MenuFlyout mf;
            auto makeItem = [](wchar_t const *text, wchar_t const *accel, std::function<void()> fn) {
                wuxc::MenuFlyoutItem mi;
                mi.Text(text);
                if (accel && *accel)
                    mi.KeyboardAcceleratorTextOverride(accel);
                mi.Click([f = std::move(fn)](auto const &, auto const &) { f(); });
                return mi;
            };

            mf.Items().Append(makeItem(L"Install App (.ipa)…", L"", [this]() {
                auto title = L"Install App on " + Utf8ToWide(m_device.displayName);
                auto picked = NativeDialogs::PickFileOpen(m_hwnd, title.c_str(), L"iOS App (*.ipa)", L"*.ipa");
                if (picked)
                    HandleDroppedFiles({*picked});
            }));
            mf.Items().Append(makeItem(L"Import Media…", L"", [this]() {
                auto picked = NativeDialogs::PickFileOpen(m_hwnd, L"Import Photos or Media",
                                                          L"Media (*.jpg;*.png;*.mp3;*.m4a;*.mp4;*.mov)",
                                                          L"*.jpg;*.jpeg;*.png;*.gif;*.bmp;*.mp3;*.m4a;*.mp4;*.mov");
                if (picked)
                    HandleDroppedFiles({*picked});
            }));
            mf.Items().Append(makeItem(L"Browse Files", L"", [this]() { OpenTool(ToolKind::Files); }));
            mf.Items().Append(makeItem(L"Console & Tweaks", L"", [this]() { OpenTool(ToolKind::Advanced); }));
            mf.Items().Append(wuxc::MenuFlyoutSeparator());

            mf.Items().Append(makeItem(L"Copy Screenshot", L"", [this]() {
                if (m_displayView &&
                    m_displayView->CopyScreenshotToClipboard(m_app->Settings().includeBezelInCapture)) {
                    ShowBanner(muxc::InfoBarSeverity::Success, L"Screenshot copied", L"Copied to clipboard.");
                }
            }));
            mf.Items().Append(makeItem(L"Save Screenshot As…", L"Ctrl+Alt+S", [this]() { SaveScreenshotAs(); }));
            mf.Items().Append(makeItem(L"Open Screenshots Folder", L"", [this]() {
                NativeDialogs::OpenFolderInExplorer(m_app->Settings().screenshotFolder);
            }));
            mf.Items().Append(wuxc::MenuFlyoutSeparator());

            mf.Items().Append(makeItem(L"Save Snapshot", L"", [this]() {
                if (m_device.isLiveQemuRunning)
                    m_app->Bridge().SaveSnapshot(m_device.id);
            }));
            mf.Items().Append(makeItem(L"Resume Snapshot", L"", [this]() {
                if (m_device.isLiveQemuRunning)
                    m_app->Bridge().ResumeSnapshot(m_device.id);
            }));
            m_miPauseResume = makeItem(m_isPaused ? L"Resume" : L"Pause", L"", [this]() {
                if (!m_device.isLiveQemuRunning)
                    return;
                m_isPaused = !m_isPaused;
                m_app->Bridge().SendMachineOp(m_device.id, m_isPaused ? "pause" : "resume");
                if (m_miPauseResume)
                    m_miPauseResume.Text(m_isPaused ? L"Resume" : L"Pause");
                UpdateCardHeaderStatus();
            });
            mf.Items().Append(m_miPauseResume);
            mf.Items().Append(makeItem(L"Restart", L"", [this]() {
                if (m_device.isLiveQemuRunning) {
                    m_isPaused = false;
                    if (m_miPauseResume)
                        m_miPauseResume.Text(L"Pause");
                    m_app->Bridge().SendMachineOp(m_device.id, "reset");
                    UpdateCardHeaderStatus();
                }
            }));
            mf.Items().Append(makeItem(L"Erase All Content and Settings…", L"", [this]() { ConfirmEraseDevice(); }));
            mf.Items().Append(wuxc::MenuFlyoutSeparator());

            mf.Items().Append(makeItem(L"Light Touch Help", L"F1", [this]() { ShowHelpDialog(); }));
            mf.Items().Append(makeItem(L"Keyboard Shortcuts", L"", [this]() { ShowShortcutsDialog(); }));
            mf.Items().Append(makeItem(L"Copy Bug Report Info", L"", [this]() {
                auto info = m_app->Bridge().GetBugReportInfo(m_device.id);
                if (!info.empty()) {
                    NativeDialogs::CopyTextToClipboard(m_hwnd, Utf8ToWide(info));
                    ShowBanner(muxc::InfoBarSeverity::Success, L"Copied bug report info", L"");
                }
            }));
            mf.Items().Append(makeItem(L"Export Diagnostics…", L"", [this]() { ExportDiagnosticsZip(); }));
            mf.Items().Append(makeItem(L"Open-Source Licenses", L"", [this]() { ShowLicensesDialog(); }));
            mf.Items().Append(makeItem(L"About Light Touch", L"", [this]() { ShowAboutDialog(); }));
            moreBtn.Flyout(mf);
        }
        bar.Children().Append(moreBtn);

        wuxc::Grid::SetColumn(bar, 1);
        m_commandRow.Children().Append(bar);
        UpdateCardHeaderStatus();
    }

    void UpdateAdaptiveLayout() {
        if (!m_rootGrid)
            return;

        if (m_sidebarPane && m_colSidebar) {
            bool showSb = !m_isFullScreen && !m_isNarrow;
            m_sidebarPane.Visibility(showSb ? wux::Visibility::Visible : wux::Visibility::Collapsed);
            double sbW = showSb ? (m_sidebarExpanded ? 244.0 : 48.0) : 0.0;
            m_colSidebar.Width(wux::GridLengthHelper::FromValueAndType(sbW, wux::GridUnitType::Pixel));
        }

        UpdateWindowTitle();

        bool toolOpen = (m_activeTool != ToolKind::None) && !m_isFullScreen;
        if (!toolOpen) {
            m_colDisplay.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            m_colTool.Width(wux::GridLengthHelper::FromValueAndType(0, wux::GridUnitType::Pixel));
            m_toolBorder.Visibility(wux::Visibility::Collapsed);
            if (m_centerCard)
                m_centerCard.Visibility(wux::Visibility::Visible);
        } else if (m_layoutTier == LayoutTier::Narrow) {
            wuxc::Grid::SetColumn(m_toolBorder, 2);
            m_toolBorder.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
            m_toolBorder.Width(std::numeric_limits<double>::quiet_NaN());
            m_toolBorder.Background(MakeBrush(0, 0, 0, 0));
            m_toolBorder.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            m_colDisplay.Width(wux::GridLengthHelper::FromValueAndType(0, wux::GridUnitType::Pixel));
            m_colTool.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            m_toolBorder.Visibility(wux::Visibility::Visible);
            if (m_centerCard)
                m_centerCard.Visibility(wux::Visibility::Collapsed);
        } else if (m_layoutTier == LayoutTier::Overlay) {
            wuxc::Grid::SetColumn(m_toolBorder, 1);
            m_toolBorder.HorizontalAlignment(wux::HorizontalAlignment::Right);
            m_toolBorder.Width(m_toolWidth);
            m_toolBorder.Background(CardSurfaceBrush());
            m_toolBorder.BorderBrush(CardBorderBrush());
            m_toolBorder.BorderThickness(wux::ThicknessHelper::FromLengths(1, 0, 0, 0));
            m_colDisplay.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            m_colTool.Width(wux::GridLengthHelper::FromValueAndType(0, wux::GridUnitType::Pixel));
            m_toolBorder.Visibility(wux::Visibility::Visible);
            if (m_centerCard)
                m_centerCard.Visibility(wux::Visibility::Visible);
        } else {
            wuxc::Grid::SetColumn(m_toolBorder, 2);
            m_toolBorder.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
            m_toolBorder.Width(std::numeric_limits<double>::quiet_NaN());
            m_toolBorder.Background(MakeBrush(0, 0, 0, 0));
            m_toolBorder.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            m_colDisplay.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            m_colTool.Width(wux::GridLengthHelper::FromValueAndType(m_toolWidth, wux::GridUnitType::Pixel));
            m_toolBorder.Visibility(wux::Visibility::Visible);
            if (m_centerCard)
                m_centerCard.Visibility(wux::Visibility::Visible);
        }
        if (m_toolSplitter) {
            bool showSplit = toolOpen && (m_layoutTier == LayoutTier::Wide);
            m_toolSplitter.Visibility(showSplit ? wux::Visibility::Visible : wux::Visibility::Collapsed);
        }

        bool showRail = !m_isNarrow && !m_isFullScreen;
        if (m_railBorder && m_colRail) {
            m_railBorder.Visibility(showRail ? wux::Visibility::Visible : wux::Visibility::Collapsed);
            m_colRail.Width(wux::GridLengthHelper::FromValueAndType(showRail ? 44 : 0, wux::GridUnitType::Pixel));
        }
    }

    // MARK: - Docked Tools Pane (Apps / Files / Controls / Network / Advanced)

    wux::UIElement MakeUnderlineTabBar(std::vector<wchar_t const *> const &tabs, int activeIdx,
                                       std::function<void(int)> onSelect) {
        wuxc::Grid barGrid;
        barGrid.Padding(wux::ThicknessHelper::FromLengths(16, 10, 10, 6));
        wuxc::ColumnDefinition cTabs, cTrailing;
        cTabs.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cTrailing.Width(wux::GridLengthHelper::Auto());
        barGrid.ColumnDefinitions().Append(cTabs);
        barGrid.ColumnDefinitions().Append(cTrailing);

        wuxc::StackPanel sp;
        sp.Orientation(wuxc::Orientation::Horizontal);
        sp.Spacing(20);
        sp.VerticalAlignment(wux::VerticalAlignment::Center);

        for (int i = 0; i < static_cast<int>(tabs.size()); ++i) {
            bool active = (i == activeIdx);
            wuxc::Button tabBtn;
            tabBtn.Padding(wux::ThicknessHelper::FromLengths(2, 2, 2, 0));
            tabBtn.Background(MakeBrush(0, 0, 0, 0));
            tabBtn.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            tabBtn.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(4));

            wuxc::StackPanel col;
            col.Spacing(5);
            wuxc::TextBlock lbl;
            lbl.Text(tabs[i]);
            lbl.FontSize(13);
            lbl.FontWeight(active ? wui::Text::FontWeights::SemiBold() : wui::Text::FontWeights::Normal());
            lbl.Foreground(ThemeBrush(active ? L"TextFillColorPrimaryBrush" : L"TextFillColorSecondaryBrush"));
            col.Children().Append(lbl);

            wuxc::Border pill;
            pill.Width(16);
            pill.Height(3);
            pill.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(1.5));
            pill.HorizontalAlignment(wux::HorizontalAlignment::Center);
            pill.Background(active ? AccentIndicatorBrush() : MakeBrush(0, 0, 0, 0));
            col.Children().Append(pill);

            tabBtn.Content(col);
            if (onSelect) {
                tabBtn.Click([onSelect, i](auto const &, auto const &) { onSelect(i); });
            }
            sp.Children().Append(tabBtn);
        }

        wuxc::Grid::SetColumn(sp, 0);
        barGrid.Children().Append(sp);

        if (m_isNarrow) {
            m_toolBackBtn = wuxc::Button();
            m_toolBackBtn.Background(MakeBrush(0, 0, 0, 0));
            m_toolBackBtn.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            m_toolBackBtn.Content(winrt::box_value(L"← Device"));
            m_toolBackBtn.Click([this](auto const &, auto const &) { OpenTool(ToolKind::None); });
            wuxc::Grid::SetColumn(m_toolBackBtn, 1);
            barGrid.Children().Append(m_toolBackBtn);
        }
        return barGrid;
    }

    wuxc::Border MakeRoundedAppIcon(std::string const &localPath, std::string const &remoteIconURL) {
        wuxc::Border well;
        well.Width(36);
        well.Height(36);
        well.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(8));
        well.Background(WellSurfaceBrush());
        well.BorderBrush(CardBorderBrush());
        well.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
        well.Margin(wux::ThicknessHelper::FromLengths(0, 0, 12, 0));
        well.VerticalAlignment(wux::VerticalAlignment::Center);

        wuxm::Imaging::BitmapImage bmp{nullptr};
        if (!localPath.empty()) {
            bmp = GetCachedBitmap(Utf8ToWide(localPath), 72);
        }
        if (!bmp && !remoteIconURL.empty()) {
            bmp = GetCachedBitmapFromUri(Utf8ToWide(remoteIconURL), 72);
        }

        if (bmp) {
            try {
                wuxm::ImageBrush ib;
                ib.ImageSource(bmp);
                ib.Stretch(wuxm::Stretch::UniformToFill);
                wuxc::Border inner;
                inner.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(7));
                inner.Background(ib);
                well.Child(inner);
            } catch (...) {
            }
        }
        return well;
    }

    void RebuildToolPane() {
        if (!m_toolBorder)
            return;
        m_logTextBlock = nullptr;
        m_advancedMetaText = nullptr;
        m_guestAppsPanel = nullptr;
        m_guestAppsStatus = nullptr;
        m_uninstallMinusBtn = nullptr;
        m_filesListPanel = nullptr;
        m_filesBreadcrumb = nullptr;
        m_filesStatusText = nullptr;
        m_storeStatusText = nullptr;
        m_storeListPanel = nullptr;
        m_toolBackBtn = nullptr;
        m_lastGuestAppsSignature.clear();
        m_lastGuestFilesSignature.clear();
        m_lastStoreSignature.clear();
        if (m_activeTool == ToolKind::None) {
            m_toolBorder.Child(nullptr);
            return;
        }

        if (m_activeTool == ToolKind::Apps) {
            m_toolBorder.Child(BuildAppsTool());
            return;
        }

        wuxc::Grid shell;
        wuxc::RowDefinition rTop, rBody;
        rTop.Height(wux::GridLengthHelper::Auto());
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        shell.RowDefinitions().Append(rTop);
        shell.RowDefinitions().Append(rBody);

        if (m_activeTool == ToolKind::Network) {
            auto tabBar = MakeUnderlineTabBar({L"Network"}, 0, nullptr);
            wuxc::Grid::SetRow(tabBar.as<wux::FrameworkElement>(), 0);
            shell.Children().Append(tabBar);

            wuxc::ScrollViewer sv;
            sv.Padding(wux::ThicknessHelper::FromLengths(16, 6, 12, 16));
            sv.Content(BuildNetworkTool());
            wuxc::Grid::SetRow(sv, 1);
            shell.Children().Append(sv);
        } else {
            auto tabBar = MakeUnderlineTabBar({L"Controls", L"Files", L"System"}, m_controlsSubtab, [this](int idx) {
                if (idx != m_controlsSubtab) {
                    m_controlsSubtab = idx;
                    RebuildToolPane();
                }
            });
            wuxc::Grid::SetRow(tabBar.as<wux::FrameworkElement>(), 0);
            shell.Children().Append(tabBar);

            wuxc::ScrollViewer sv;
            sv.Padding(wux::ThicknessHelper::FromLengths(16, 6, 12, 16));
            if (m_controlsSubtab == 1)
                sv.Content(BuildFilesTool());
            else if (m_controlsSubtab == 2)
                sv.Content(BuildAdvancedTool());
            else
                sv.Content(BuildControlsTool());
            wuxc::Grid::SetRow(sv, 1);
            shell.Children().Append(sv);
        }

        m_toolBorder.Child(shell);
    }

    wux::UIElement BuildAppsTool() {
        wuxc::Grid root;
        wuxc::RowDefinition rTabs, rBody, rBottom;
        rTabs.Height(wux::GridLengthHelper::Auto());
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        rBottom.Height(wux::GridLengthHelper::Auto());
        root.RowDefinitions().Append(rTabs);
        root.RowDefinitions().Append(rBody);
        root.RowDefinitions().Append(rBottom);

        auto tabBar =
            MakeUnderlineTabBar({L"Installed", L"Legacy Store"}, m_appsTabIsInstalled ? 0 : 1, [this](int idx) {
                bool wantInstalled = (idx == 0);
                if (wantInstalled != m_appsTabIsInstalled) {
                    m_appsTabIsInstalled = wantInstalled;
                    m_lastStoreSignature.clear();
                    RebuildToolPane();
                }
            });
        wuxc::Grid::SetRow(tabBar.as<wux::FrameworkElement>(), 0);
        root.Children().Append(tabBar);

        if (m_appsTabIsInstalled) {
            wuxc::ScrollViewer instSv;
            instSv.Padding(wux::ThicknessHelper::FromLengths(10, 4, 8, 8));
            instSv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

            wuxc::StackPanel instSp;
            instSp.Spacing(2);

            m_guestAppsStatus = wuxc::TextBlock();
            m_guestAppsStatus.FontSize(12);
            m_guestAppsStatus.Margin(wux::ThicknessHelper::FromLengths(6, 10, 6, 4));
            m_guestAppsStatus.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            m_guestAppsStatus.TextWrapping(wux::TextWrapping::Wrap);
            instSp.Children().Append(m_guestAppsStatus);

            m_guestAppsPanel = wuxc::StackPanel();
            m_guestAppsPanel.Spacing(2);
            instSp.Children().Append(m_guestAppsPanel);

            instSv.Content(instSp);
            wuxc::Grid::SetRow(instSv, 1);
            root.Children().Append(instSv);

            // Bottom-left [ + | − ] segmented pill matching 8c25a2d2.png
            wuxc::Border segPill;
            segPill.HorizontalAlignment(wux::HorizontalAlignment::Left);
            segPill.Margin(wux::ThicknessHelper::FromLengths(16, 6, 16, 12));
            segPill.Height(30);
            segPill.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            segPill.Background(WellSurfaceBrush());
            segPill.BorderBrush(CardBorderBrush());
            segPill.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));

            wuxc::Grid segGrid;
            wuxc::ColumnDefinition sc0, scDiv, sc1;
            sc0.Width(wux::GridLengthHelper::FromValueAndType(34, wux::GridUnitType::Pixel));
            scDiv.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Pixel));
            sc1.Width(wux::GridLengthHelper::FromValueAndType(34, wux::GridUnitType::Pixel));
            segGrid.ColumnDefinitions().Append(sc0);
            segGrid.ColumnDefinitions().Append(scDiv);
            segGrid.ColumnDefinitions().Append(sc1);

            wuxc::Button plusBtn;
            plusBtn.Width(34);
            plusBtn.Height(28);
            plusBtn.Padding(wux::ThicknessHelper::FromUniformLength(0));
            plusBtn.Background(MakeBrush(0, 0, 0, 0));
            plusBtn.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            plusBtn.Content(MakeGlyph(L"\uE710", 11.5));
            wuxc::ToolTipService::SetToolTip(plusBtn, winrt::box_value(L"Install App (.ipa)…"));
            plusBtn.Click([this](auto const &, auto const &) {
                auto title = L"Install App on " + Utf8ToWide(m_device.displayName);
                auto picked = NativeDialogs::PickFileOpen(m_hwnd, title.c_str(), L"iOS App (*.ipa)", L"*.ipa");
                if (picked)
                    HandleDroppedFiles({*picked});
            });
            wuxc::Grid::SetColumn(plusBtn, 0);
            segGrid.Children().Append(plusBtn);

            wuxc::Border vdiv;
            vdiv.Width(1);
            vdiv.Height(16);
            vdiv.Background(CardBorderBrush());
            vdiv.VerticalAlignment(wux::VerticalAlignment::Center);
            wuxc::Grid::SetColumn(vdiv, 1);
            segGrid.Children().Append(vdiv);

            m_uninstallMinusBtn = wuxc::Button();
            m_uninstallMinusBtn.Width(34);
            m_uninstallMinusBtn.Height(28);
            m_uninstallMinusBtn.Padding(wux::ThicknessHelper::FromUniformLength(0));
            m_uninstallMinusBtn.Background(MakeBrush(0, 0, 0, 0));
            m_uninstallMinusBtn.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            m_uninstallMinusBtn.Content(MakeGlyph(L"\uE738", 11.5));
            m_uninstallMinusBtn.IsEnabled(!m_selectedInstalledBundleID.empty());
            wuxc::ToolTipService::SetToolTip(m_uninstallMinusBtn, winrt::box_value(L"Uninstall Selected App"));
            m_uninstallMinusBtn.Click([this](auto const &, auto const &) {
                if (!m_selectedInstalledBundleID.empty()) {
                    ConfirmUninstallApp(m_selectedInstalledBundleID, m_selectedInstalledAppName.empty()
                                                                         ? m_selectedInstalledBundleID
                                                                         : m_selectedInstalledAppName);
                }
            });
            wuxc::Grid::SetColumn(m_uninstallMinusBtn, 2);
            segGrid.Children().Append(m_uninstallMinusBtn);

            segPill.Child(segGrid);
            wuxc::Grid::SetRow(segPill, 2);
            root.Children().Append(segPill);

            if (m_device.isLiveQemuRunning) {
                m_app->Bridge().ListGuestApps(m_device.id);
            }
            auto curStore = m_app->Bridge().GetStoreResults(m_device.id);
            if (curStore.apps.empty() && !curStore.isSearching && !curStore.failed) {
                m_app->Bridge().SearchStore(m_device.id, "");
            }
            RefreshGuestAppsPanel();
        } else {
            wuxc::Grid storeGrid;
            wuxc::RowDefinition srSearch, srList;
            srSearch.Height(wux::GridLengthHelper::Auto());
            srList.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            storeGrid.RowDefinitions().Append(srSearch);
            storeGrid.RowDefinitions().Append(srList);

            // Clean rounded Search input with leading magnifying glass matching a91a34c7.png
            wuxc::Border searchBoxFrame;
            searchBoxFrame.Margin(wux::ThicknessHelper::FromLengths(14, 2, 10, 8));
            searchBoxFrame.Height(32);
            searchBoxFrame.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            searchBoxFrame.Background(WellSurfaceBrush());
            searchBoxFrame.BorderBrush(CardBorderBrush());
            searchBoxFrame.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
            searchBoxFrame.Padding(wux::ThicknessHelper::FromLengths(10, 0, 6, 0));

            wuxc::Grid sg;
            wuxc::ColumnDefinition sgIcon, sgInput;
            sgIcon.Width(wux::GridLengthHelper::Auto());
            sgInput.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            sg.ColumnDefinitions().Append(sgIcon);
            sg.ColumnDefinitions().Append(sgInput);

            auto mag = MakeGlyph(L"\uE721", 12.5);
            mag.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            mag.VerticalAlignment(wux::VerticalAlignment::Center);
            mag.Margin(wux::ThicknessHelper::FromLengths(0, 0, 4, 0));
            sg.Children().Append(mag);

            wuxc::TextBox searchInput;
            searchInput.PlaceholderText(L"Search");
            searchInput.Text(Utf8ToWide(m_appsSearchDraft));
            searchInput.FontSize(13);
            searchInput.Foreground(ThemeBrush(L"TextFillColorPrimaryBrush"));
            searchInput.PlaceholderForeground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            searchInput.Background(MakeBrush(0, 0, 0, 0));
            searchInput.BorderThickness(wux::ThicknessHelper::FromUniformLength(0));
            searchInput.VerticalAlignment(wux::VerticalAlignment::Center);
            searchInput.Padding(wux::ThicknessHelper::FromLengths(4, 5, 4, 5));
            {
                auto clearBr = MakeBrush(0, 0, 0, 0);
                auto sres = searchInput.Resources();
                sres.Insert(winrt::box_value(L"TextControlBackground"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlBackgroundPointerOver"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlBackgroundFocused"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlBorderBrush"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlBorderBrushPointerOver"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlBorderBrushFocused"), clearBr);
                sres.Insert(winrt::box_value(L"TextControlForeground"), ThemeBrush(L"TextFillColorPrimaryBrush"));
                sres.Insert(winrt::box_value(L"TextControlForegroundPointerOver"),
                            ThemeBrush(L"TextFillColorPrimaryBrush"));
                sres.Insert(winrt::box_value(L"TextControlForegroundFocused"),
                            ThemeBrush(L"TextFillColorPrimaryBrush"));
                sres.Insert(winrt::box_value(L"TextControlPlaceholderForeground"),
                            ThemeBrush(L"TextFillColorSecondaryBrush"));
                sres.Insert(winrt::box_value(L"TextControlPlaceholderForegroundPointerOver"),
                            ThemeBrush(L"TextFillColorSecondaryBrush"));
                sres.Insert(winrt::box_value(L"TextControlPlaceholderForegroundFocused"),
                            ThemeBrush(L"TextFillColorSecondaryBrush"));
            }
            searchInput.TextChanged([this, searchInput](auto const &, auto const &) {
                std::string next = WideToUtf8(searchInput.Text());
                bool cleared = !m_appsSearchDraft.empty() && next.empty();
                m_appsSearchDraft = std::move(next);
                if (cleared) {
                    m_app->Bridge().SearchStore(m_device.id, "");
                    m_lastStoreSignature.clear();
                    RefreshStoreResults();
                }
            });
            searchInput.KeyDown([this, searchInput](auto const &, wuxi::KeyRoutedEventArgs const &e) {
                if (e.Key() == winrt::Windows::System::VirtualKey::Enter) {
                    m_appsSearchDraft = WideToUtf8(searchInput.Text());
                    m_app->Bridge().SearchStore(m_device.id, m_appsSearchDraft);
                    m_lastStoreSignature.clear();
                    RefreshStoreResults();
                    e.Handled(true);
                }
            });
            wuxc::Grid::SetColumn(searchInput, 1);
            sg.Children().Append(searchInput);

            searchBoxFrame.Child(sg);
            wuxc::Grid::SetRow(searchBoxFrame, 0);
            storeGrid.Children().Append(searchBoxFrame);

            wuxc::ScrollViewer storeSv;
            storeSv.Padding(wux::ThicknessHelper::FromLengths(10, 0, 8, 12));
            storeSv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

            wuxc::StackPanel storeSp;
            storeSp.Spacing(2);

            m_storeStatusText = wuxc::TextBlock();
            m_storeStatusText.FontSize(12);
            m_storeStatusText.Margin(wux::ThicknessHelper::FromLengths(6, 8, 6, 4));
            m_storeStatusText.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            m_storeStatusText.TextWrapping(wux::TextWrapping::Wrap);
            storeSp.Children().Append(m_storeStatusText);

            m_storeListPanel = wuxc::StackPanel();
            m_storeListPanel.Spacing(2);
            storeSp.Children().Append(m_storeListPanel);

            storeSv.Content(storeSp);
            wuxc::Grid::SetRow(storeSv, 1);
            storeGrid.Children().Append(storeSv);

            wuxc::Grid::SetRow(storeGrid, 1);
            wuxc::Grid::SetRowSpan(storeGrid, 2);
            root.Children().Append(storeGrid);

            auto initialStore = m_app->Bridge().GetStoreResults(m_device.id);
            if (initialStore.apps.empty() && !initialStore.isSearching && !initialStore.failed) {
                m_app->Bridge().SearchStore(m_device.id, m_appsSearchDraft);
            }
            m_lastStoreSignature.clear();
            RefreshStoreResults();
        }

        m_populateInstalledFn = [this]() { RefreshGuestAppsPanel(); };
        return root;
    }

    void RefreshStoreResults() {
        if (!m_storeListPanel || !m_storeStatusText)
            return;
        auto st = m_app->Bridge().GetStoreResults(m_device.id);

        int cachedIcons = 0;
        for (auto const &a : st.apps) {
            if (!a.iconPath.empty())
                ++cachedIcons;
        }
        std::string sig = m_device.id + "|" + st.query + "|" + st.statusText + "|" +
                          (m_storeCompatibleOnly ? "1" : "0") + "|" + std::to_string(st.apps.size()) + "|" +
                          std::to_string(cachedIcons) + "|" + std::to_string(m_installedBundleIDs.size());
        if (!st.apps.empty()) {
            sig += "|" + st.apps.front().name + "|" + st.apps.back().name;
        }
        if (sig == m_lastStoreSignature) {
            return;
        }
        m_lastStoreSignature = sig;
        m_storeListPanel.Children().Clear();

        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto hoverBr = dark ? MakeBrush(0x12, 0xFF, 0xFF, 0xFF) : MakeBrush(0x0A, 0x00, 0x00, 0x00);

        int shown = 0;
        for (auto const &app : st.apps) {
            if (m_storeCompatibleOnly && !app.compatible)
                continue;
            ++shown;

            wuxc::Border rowFrame;
            rowFrame.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            rowFrame.Padding(wux::ThicknessHelper::FromLengths(6, 6, 4, 6));
            rowFrame.Background(MakeBrush(0, 0, 0, 0));
            rowFrame.PointerEntered([rowFrame, hoverBr](auto const &, auto const &) { rowFrame.Background(hoverBr); });
            rowFrame.PointerExited(
                [rowFrame](auto const &, auto const &) { rowFrame.Background(MakeBrush(0, 0, 0, 0)); });

            wuxc::Grid row;
            wuxc::ColumnDefinition c1, c2, c3;
            c1.Width(wux::GridLengthHelper::Auto());
            c2.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            c3.Width(wux::GridLengthHelper::Auto());
            row.ColumnDefinitions().Append(c1);
            row.ColumnDefinitions().Append(c2);
            row.ColumnDefinitions().Append(c3);

            auto iconWell = MakeRoundedAppIcon(app.iconPath, app.iconURL);
            if (!app.compatible)
                iconWell.Opacity(0.55);
            row.Children().Append(iconWell);

            wuxc::StackPanel info;
            info.VerticalAlignment(wux::VerticalAlignment::Center);
            info.Spacing(1);
            info.Margin(wux::ThicknessHelper::FromLengths(0, 0, 8, 0));

            wuxc::TextBlock nm;
            nm.Text(Utf8ToWide(app.name));
            nm.FontSize(13);
            nm.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            if (!app.compatible)
                nm.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));

            std::string subStr = app.subtitle;
            if (subStr.empty()) {
                subStr = app.version.empty() ? app.developer : app.version;
            }
            wuxc::TextBlock mt;
            mt.Text(Utf8ToWide(subStr));
            mt.FontSize(11.5);
            mt.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            mt.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            info.Children().Append(nm);
            info.Children().Append(mt);
            wuxc::Grid::SetColumn(info, 1);
            row.Children().Append(info);

            std::wstring wname = Utf8ToWide(app.name);
            bool alreadyInstalled =
                (!app.bundleID.empty() && std::find(m_installedBundleIDs.begin(), m_installedBundleIDs.end(),
                                                    app.bundleID) != m_installedBundleIDs.end()) ||
                (std::find(m_installedApps.begin(), m_installedApps.end(), wname) != m_installedApps.end());

            wuxc::Button instBtn;
            instBtn.Content(winrt::box_value(alreadyInstalled ? L"Open" : L"Install"));
            instBtn.MinWidth(58);
            instBtn.Height(26);
            instBtn.Padding(wux::ThicknessHelper::FromLengths(10, 0, 10, 1));
            instBtn.FontSize(12);
            instBtn.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(4));
            instBtn.VerticalAlignment(wux::VerticalAlignment::Center);
            instBtn.IsEnabled(alreadyInstalled || app.compatible);
            instBtn.Click([this, instBtn, alreadyInstalled, bid = app.bundleID, wname, appName = app.name,
                           url = app.downloadURL](auto const &, auto const &) {
                if (alreadyInstalled && !bid.empty()) {
                    m_app->Bridge().LaunchGuestApp(m_device.id, bid);
                    return;
                }
                instBtn.Content(winrt::box_value(L"…"));
                instBtn.IsEnabled(false);
                m_app->Bridge().DownloadStoreIpa(m_device.id, appName, url);
                AppendLog(L"Downloading " + wname);
            });
            wuxc::Grid::SetColumn(instBtn, 2);
            row.Children().Append(instBtn);

            wuxc::MenuFlyout ctx;
            wuxc::MenuFlyoutItem miInfo;
            miInfo.Text(L"App Details…");
            miInfo.Click([this, app](auto const &, auto const &) { ShowStoreAppDetailsDialog(app); });
            ctx.Items().Append(miInfo);
            wuxc::ToggleMenuFlyoutItem miCompat;
            miCompat.Text(L"Compatible Apps Only");
            miCompat.IsChecked(m_storeCompatibleOnly);
            miCompat.Click([this, miCompat](auto const &, auto const &) {
                m_storeCompatibleOnly = miCompat.IsChecked();
                m_lastStoreSignature.clear();
                RefreshStoreResults();
            });
            ctx.Items().Append(miCompat);
            rowFrame.ContextFlyout(ctx);

            rowFrame.Child(row);
            m_storeListPanel.Children().Append(rowFrame);
        }

        if (shown == 0) {
            m_storeStatusText.Text(Utf8ToWide(st.statusText.empty() ? "Searching Legacy Store…" : st.statusText));
            m_storeStatusText.Visibility(wux::Visibility::Visible);
        } else {
            m_storeStatusText.Visibility(wux::Visibility::Collapsed);
        }
    }

    void RefreshGuestViews() {
        auto gs = m_app->Bridge().GetGuestState(m_device.id);
        if (!gs.transferStatus.empty() && gs.transferStatus != m_lastTransferStatus) {
            m_lastTransferStatus = gs.transferStatus;
            AppendLog(Utf8ToWide(gs.transferStatus));
            if (gs.transferStatus.find("failed") != std::string::npos) {
                ShowBanner(muxc::InfoBarSeverity::Error, L"Transfer failed", Utf8ToWide(gs.transferStatus));
            } else if (gs.transferStatus.find("Installed ") == 0 || gs.transferStatus.find("Saved ") == 0 ||
                       gs.transferStatus.find("Uploaded ") == 0) {
                ShowBanner(muxc::InfoBarSeverity::Success, Utf8ToWide(gs.transferStatus), L"");
            } else if (gs.transferStatus.find("Downloading ") == 0 || gs.transferStatus.find("Installing ") == 0) {
                ShowBanner(muxc::InfoBarSeverity::Informational, Utf8ToWide(gs.transferStatus), L"");
            }
        }
        RefreshGuestAppsPanel();
        RefreshStoreResults();
        RefreshGuestFilesPanel();
        if (m_app->Settings().clipboardPolicy == 2 && m_device.isLiveQemuRunning) {
            auto [serial, clip] = m_app->Bridge().GetGuestClipboard(m_device.id);
            if (serial != 0 && serial != m_lastGuestClipboardSerial) {
                m_lastGuestClipboardSerial = serial;
                if (!clip.empty()) {
                    NativeDialogs::CopyTextToClipboard(m_hwnd, Utf8ToWide(clip));
                }
            }
        }
        if (m_advancedMetaText) {
            std::wstring agentStr =
                gs.agentAlive ? L"Connected" : (m_device.isLiveQemuRunning ? L"Waiting" : L"Offline");
            std::wstring txt = L"Device: " + Utf8ToWide(m_device.displayName) + L"\nBoard: " +
                               Utf8ToWide(m_device.board + " (" + m_device.build + ")") + L"\nStatus: " +
                               Utf8ToWide(m_device.status) + L"\nGuest agent: " + agentStr;
            if (!gs.frontmost.empty()) {
                txt += L"\nFrontmost: " + Utf8ToWide(gs.frontmost);
            }
            m_advancedMetaText.Text(txt);
        }
    }

    void RefreshGuestAppsPanel() {
        auto gs = m_app->Bridge().GetGuestState(m_device.id);
        m_installedApps.clear();
        m_installedBundleIDs.clear();
        bool selectedStillExists = false;
        for (auto const &app : gs.apps) {
            m_installedApps.push_back(Utf8ToWide(app.name));
            if (!app.bundleID.empty()) {
                m_installedBundleIDs.push_back(app.bundleID);
                if (app.bundleID == m_selectedInstalledBundleID)
                    selectedStillExists = true;
            }
        }
        if (!selectedStillExists) {
            m_selectedInstalledBundleID.clear();
            m_selectedInstalledAppName.clear();
        }
        if (m_uninstallMinusBtn) {
            m_uninstallMinusBtn.IsEnabled(!m_selectedInstalledBundleID.empty());
        }
        if (!m_guestAppsPanel || !m_guestAppsStatus)
            return;

        bool dark = IsThemeDark(m_app->Settings().themeMode);
        std::string appsSig = m_device.id + "|" + (dark ? "D|" : "L|") + (gs.agentAlive ? "A|" : "N|") +
                              (m_device.isLiveQemuRunning ? "R|" : "S|") + gs.appsStatus + "|" +
                              m_selectedInstalledBundleID + "|";
        for (auto const &app : gs.apps) {
            appsSig += app.bundleID + ":" + app.name + ":" + app.subtitle + ":" + app.iconPath + ";";
        }
        if (appsSig == m_lastGuestAppsSignature)
            return;
        m_lastGuestAppsSignature = appsSig;

        m_guestAppsPanel.Children().Clear();
        if (gs.apps.empty()) {
            std::string msg = gs.appsStatus;
            if (msg.empty())
                msg = gs.agentAlive ? "No installed apps"
                                    : (m_device.isLiveQemuRunning ? "Starting iOS…" : "Device is shut down");
            m_guestAppsStatus.Text(Utf8ToWide(msg));
            m_guestAppsStatus.Visibility(wux::Visibility::Visible);
            return;
        }
        m_guestAppsStatus.Visibility(wux::Visibility::Collapsed);

        auto selBr = dark ? MakeBrush(0xFF, 0x2D, 0x2D, 0x2D) : MakeBrush(0xFF, 0xE6, 0xE6, 0xE6);
        auto hoverBr = dark ? MakeBrush(0x12, 0xFF, 0xFF, 0xFF) : MakeBrush(0x0A, 0x00, 0x00, 0x00);

        for (auto const &app : gs.apps) {
            bool isSelected = (!app.bundleID.empty() && app.bundleID == m_selectedInstalledBundleID);

            wuxc::Border rowFrame;
            rowFrame.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            rowFrame.Padding(wux::ThicknessHelper::FromLengths(6, 6, 8, 6));
            rowFrame.Background(isSelected ? selBr : MakeBrush(0, 0, 0, 0));

            wuxc::Grid row;
            wuxc::ColumnDefinition cIcon, cText;
            cIcon.Width(wux::GridLengthHelper::Auto());
            cText.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            row.ColumnDefinitions().Append(cIcon);
            row.ColumnDefinitions().Append(cText);

            auto iconWell = MakeRoundedAppIcon(app.iconPath, "");
            wuxc::Grid::SetColumn(iconWell, 0);
            row.Children().Append(iconWell);

            wuxc::StackPanel textSp;
            textSp.VerticalAlignment(wux::VerticalAlignment::Center);
            textSp.Spacing(1);

            wuxc::TextBlock tb;
            tb.Text(Utf8ToWide(app.name));
            tb.FontSize(13);
            tb.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            textSp.Children().Append(tb);

            std::string subStr = app.subtitle;
            if (subStr.empty())
                subStr = app.version.empty() ? app.bundleID : app.version;
            wuxc::TextBlock sub;
            sub.Text(Utf8ToWide(subStr));
            sub.FontSize(11.5);
            sub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            sub.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            textSp.Children().Append(sub);
            wuxc::Grid::SetColumn(textSp, 1);
            row.Children().Append(textSp);

            rowFrame.PointerEntered([rowFrame, isSelected, hoverBr](auto const &, auto const &) {
                if (!isSelected)
                    rowFrame.Background(hoverBr);
            });
            rowFrame.PointerExited([rowFrame, isSelected](auto const &, auto const &) {
                if (!isSelected)
                    rowFrame.Background(MakeBrush(0, 0, 0, 0));
            });
            rowFrame.Tapped(
                [this, bid = app.bundleID, appName = app.name](auto const &, wuxi::TappedRoutedEventArgs const &e) {
                    m_selectedInstalledBundleID = bid;
                    m_selectedInstalledAppName = appName;
                    m_lastGuestAppsSignature.clear();
                    RefreshGuestAppsPanel();
                    e.Handled(true);
                });
            rowFrame.DoubleTapped([this, bid = app.bundleID](auto const &, wuxi::DoubleTappedRoutedEventArgs const &e) {
                if (!bid.empty())
                    m_app->Bridge().LaunchGuestApp(m_device.id, bid);
                e.Handled(true);
            });

            wuxc::MenuFlyout ctx;
            wuxc::MenuFlyoutItem miOpen;
            miOpen.Text(L"Open");
            miOpen.Click([this, bid = app.bundleID](auto const &, auto const &) {
                m_app->Bridge().LaunchGuestApp(m_device.id, bid);
            });
            ctx.Items().Append(miOpen);
            if (!app.containerPath.empty()) {
                wuxc::MenuFlyoutItem miFiles;
                miFiles.Text(L"Browse App Files");
                miFiles.Click([this, cp = app.containerPath](auto const &, auto const &) {
                    m_guestFilesPath = cp;
                    OpenTool(ToolKind::Files);
                    m_app->Bridge().ListGuestFiles(m_device.id, cp);
                });
                ctx.Items().Append(miFiles);
            }
            ctx.Items().Append(wuxc::MenuFlyoutSeparator());
            wuxc::MenuFlyoutItem miRm;
            miRm.Text(L"Uninstall…");
            miRm.Click([this, bid = app.bundleID, appName = app.name](auto const &, auto const &) {
                ConfirmUninstallApp(bid, appName);
            });
            ctx.Items().Append(miRm);
            rowFrame.ContextFlyout(ctx);

            rowFrame.Child(row);
            m_guestAppsPanel.Children().Append(rowFrame);
        }
    }

    void UpdateFilesBreadcrumb(std::string const &path) {
        if (!m_filesBreadcrumb)
            return;
        auto crumbs = winrt::single_threaded_observable_vector<wf::IInspectable>();
        crumbs.Append(winrt::box_value(Utf8ToWide(m_device.displayName)));
        size_t pos = 0;
        while (pos < path.size()) {
            while (pos < path.size() && path[pos] == '/')
                ++pos;
            if (pos >= path.size())
                break;
            size_t next = path.find('/', pos);
            std::string seg = (next == std::string::npos) ? path.substr(pos) : path.substr(pos, next - pos);
            if (!seg.empty())
                crumbs.Append(winrt::box_value(Utf8ToWide(seg)));
            if (next == std::string::npos)
                break;
            pos = next + 1;
        }
        m_filesBreadcrumb.ItemsSource(crumbs);
    }

    void RefreshGuestFilesPanel() {
        if (!m_filesListPanel || !m_filesStatusText)
            return;
        auto gs = m_app->Bridge().GetGuestState(m_device.id);
        std::string nextPath = gs.filesPath.empty() ? "/var/mobile/Media" : gs.filesPath;
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        std::string filesSig = m_device.id + "|" + (dark ? "D|" : "L|") + (gs.agentAlive ? "A|" : "N|") + nextPath +
                               "|" + gs.filesStatus + "|";
        for (auto const &e : gs.files) {
            filesSig += e.name + (e.isDir ? ":D:" : ":F:") + std::to_string(e.size) + ";";
        }
        if (filesSig == m_lastGuestFilesSignature)
            return;
        m_lastGuestFilesSignature = filesSig;

        m_guestFilesPath = nextPath;
        UpdateFilesBreadcrumb(m_guestFilesPath);
        m_filesStatusText.Text(
            Utf8ToWide(gs.filesStatus.empty() ? (gs.agentAlive ? "" : "Waiting for guest agent") : gs.filesStatus));
        m_filesListPanel.Children().Clear();

        for (auto const &e : gs.files) {
            wuxc::Border card;
            card.Background(ThemeBrush(L"CardBackgroundFillColorDefaultBrush"));
            card.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
            card.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
            card.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            card.Padding(wux::ThicknessHelper::FromLengths(10, 6, 10, 6));

            wuxc::Grid row;
            wuxc::ColumnDefinition c1, c2, c3;
            c1.Width(wux::GridLengthHelper::Auto());
            c2.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            c3.Width(wux::GridLengthHelper::Auto());
            row.ColumnDefinitions().Append(c1);
            row.ColumnDefinitions().Append(c2);
            row.ColumnDefinitions().Append(c3);

            auto ic = MakeGlyph(e.isDir ? L"\uE8B7" : L"\uE8A5", 16);
            ic.Margin(wux::ThicknessHelper::FromLengths(0, 0, 10, 0));
            ic.VerticalAlignment(wux::VerticalAlignment::Center);
            row.Children().Append(ic);

            wuxc::StackPanel textCol;
            textCol.Margin(wux::ThicknessHelper::FromLengths(0, 0, 8, 0));
            wuxc::TextBlock nm;
            nm.Text(Utf8ToWide(e.name));
            nm.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            textCol.Children().Append(nm);
            if (!e.isDir) {
                wchar_t szBuf[32];
                if (e.size >= 1024 * 1024)
                    swprintf_s(szBuf, L"%.1f MB", static_cast<double>(e.size) / (1024.0 * 1024.0));
                else if (e.size >= 1024)
                    swprintf_s(szBuf, L"%.1f KB", static_cast<double>(e.size) / 1024.0);
                else
                    swprintf_s(szBuf, L"%lld B", static_cast<long long>(e.size));
                wuxc::TextBlock sub;
                sub.Text(szBuf);
                sub.FontSize(11);
                sub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
                textCol.Children().Append(sub);
            }
            wuxc::Grid::SetColumn(textCol, 1);
            row.Children().Append(textCol);

            wuxc::StackPanel rowActs;
            rowActs.Orientation(wuxc::Orientation::Horizontal);
            rowActs.Spacing(4);
            rowActs.VerticalAlignment(wux::VerticalAlignment::Center);

            wuxc::Button actBtn;
            actBtn.Content(winrt::box_value(e.isDir ? L"Open" : L"Save"));
            if (e.isDir) {
                actBtn.Click([this, p = e.path](auto const &, auto const &) {
                    m_guestFilesPath = p;
                    m_app->Bridge().ListGuestFiles(m_device.id, p);
                });
            } else {
                actBtn.Click([this, p = e.path, name = e.name](auto const &, auto const &) {
                    auto picked = NativeDialogs::PickFileSave(m_hwnd, L"Save file", Utf8ToWide(name).c_str(),
                                                              L"All Files (*.*)", L"*.*");
                    if (picked) {
                        m_app->Bridge().PullGuestFile(m_device.id, p, WideToUtf8(*picked));
                    }
                });
            }
            rowActs.Children().Append(actBtn);

            wuxc::Button renBtn;
            renBtn.Content(MakeGlyph(L"\uE8AC", 12));
            wuxc::ToolTipService::SetToolTip(renBtn, winrt::box_value(L"Rename"));
            renBtn.Click(
                [this, p = e.path, name = e.name](auto const &, auto const &) { PromptRenameGuestFile(p, name); });
            rowActs.Children().Append(renBtn);

            wuxc::Button delBtn;
            delBtn.Content(MakeGlyph(L"\uE74D", 12));
            wuxc::ToolTipService::SetToolTip(delBtn, winrt::box_value(L"Delete"));
            delBtn.Click(
                [this, p = e.path, name = e.name](auto const &, auto const &) { ConfirmDeleteGuestFile(p, name); });
            rowActs.Children().Append(delBtn);

            wuxc::Grid::SetColumn(rowActs, 2);
            row.Children().Append(rowActs);

            card.Child(row);
            m_filesListPanel.Children().Append(card);
        }
    }

    wux::UIElement BuildFilesTool() {
        wuxc::StackPanel sp;
        sp.Spacing(10);

        m_filesBreadcrumb = muxc::BreadcrumbBar();
        m_filesBreadcrumb.ItemClicked(
            [this](muxc::BreadcrumbBar const &, muxc::BreadcrumbBarItemClickedEventArgs const &args) {
                int idx = args.Index();
                if (idx <= 0) {
                    m_guestFilesPath = "/";
                } else {
                    std::string built;
                    int segCount = 0;
                    size_t pos = 0;
                    while (pos < m_guestFilesPath.size() && segCount < idx) {
                        while (pos < m_guestFilesPath.size() && m_guestFilesPath[pos] == '/')
                            ++pos;
                        if (pos >= m_guestFilesPath.size())
                            break;
                        size_t next = m_guestFilesPath.find('/', pos);
                        std::string seg = (next == std::string::npos) ? m_guestFilesPath.substr(pos)
                                                                      : m_guestFilesPath.substr(pos, next - pos);
                        built += "/" + seg;
                        ++segCount;
                        if (next == std::string::npos)
                            break;
                        pos = next + 1;
                    }
                    m_guestFilesPath = built.empty() ? "/" : built;
                }
                m_app->Bridge().ListGuestFiles(m_device.id, m_guestFilesPath);
            });
        UpdateFilesBreadcrumb(m_guestFilesPath);
        sp.Children().Append(m_filesBreadcrumb);

        wuxc::StackPanel actions;
        actions.Orientation(wuxc::Orientation::Horizontal);
        actions.Spacing(8);

        wuxc::Button upBtn;
        upBtn.Content(winrt::box_value(L"Up"));
        upBtn.Click([this](auto const &, auto const &) {
            auto pos = m_guestFilesPath.find_last_of('/');
            std::string parent = (pos == std::string::npos || pos == 0) ? "/" : m_guestFilesPath.substr(0, pos);
            m_guestFilesPath = parent;
            m_app->Bridge().ListGuestFiles(m_device.id, parent);
        });
        actions.Children().Append(upBtn);

        wuxc::Button refreshBtn;
        refreshBtn.Content(winrt::box_value(L"Refresh"));
        refreshBtn.Click(
            [this](auto const &, auto const &) { m_app->Bridge().ListGuestFiles(m_device.id, m_guestFilesPath); });
        actions.Children().Append(refreshBtn);

        wuxc::Button uploadBtn;
        uploadBtn.Content(winrt::box_value(L"Upload…"));
        uploadBtn.Click([this](auto const &, auto const &) {
            auto picked = NativeDialogs::PickFileOpen(m_hwnd, L"Upload file", L"All Files (*.*)", L"*.*");
            if (picked) {
                m_app->Bridge().PushGuestFile(m_device.id, WideToUtf8(*picked), m_guestFilesPath);
            }
        });
        actions.Children().Append(uploadBtn);

        wuxc::Button mkdirBtn;
        mkdirBtn.Content(winrt::box_value(L"New folder…"));
        mkdirBtn.Click([this](auto const &, auto const &) { PromptNewGuestFolder(); });
        actions.Children().Append(mkdirBtn);
        sp.Children().Append(actions);

        // Source container switcher (Media / File System / App Containers) + Show Hidden toggle
        auto gsInit = m_app->Bridge().GetGuestState(m_device.id);
        wuxc::ComboBox containerCombo;
        containerCombo.Header(winrt::box_value(L"Container"));
        containerCombo.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        std::vector<GuestFileContainerRecord> containers = gsInit.fileContainers;
        if (containers.empty()) {
            containers = {{"Media", "/var/mobile/Media"}, {"File System", "/"}};
        }
        int selC = 0;
        for (size_t i = 0; i < containers.size(); ++i) {
            containerCombo.Items().Append(winrt::box_value(Utf8ToWide(containers[i].title)));
            if (m_guestFilesPath.rfind(containers[i].rootPath, 0) == 0 && containers[i].rootPath != "/")
                selC = static_cast<int>(i);
            else if (m_guestFilesPath == "/" && containers[i].rootPath == "/")
                selC = static_cast<int>(i);
        }
        containerCombo.SelectedIndex(selC);
        containerCombo.SelectionChanged([this, containerCombo, containers](auto const &, auto const &) {
            int idx = containerCombo.SelectedIndex();
            if (idx >= 0 && idx < static_cast<int>(containers.size())) {
                m_guestFilesPath = containers[idx].rootPath;
                m_app->Bridge().ListGuestFiles(m_device.id, m_guestFilesPath);
            }
        });
        sp.Children().Append(containerCombo);

        wuxc::CheckBox hiddenChk;
        hiddenChk.Content(winrt::box_value(L"Show hidden files"));
        hiddenChk.IsChecked(gsInit.showHiddenFiles);
        hiddenChk.Click([this, hiddenChk](auto const &, auto const &) {
            bool on = hiddenChk.IsChecked() && hiddenChk.IsChecked().Value();
            m_app->Bridge().GuestFileOp(m_device.id, "show_hidden", on ? "1" : "0");
        });
        sp.Children().Append(hiddenChk);

        m_filesStatusText = wuxc::TextBlock();
        m_filesStatusText.FontSize(12);
        m_filesStatusText.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        sp.Children().Append(m_filesStatusText);

        m_filesListPanel = wuxc::StackPanel();
        m_filesListPanel.Spacing(6);
        sp.Children().Append(m_filesListPanel);

        if (m_device.isLiveQemuRunning) {
            m_app->Bridge().ListGuestFiles(m_device.id, m_guestFilesPath);
        }
        RefreshGuestFilesPanel();
        return sp;
    }

    wux::UIElement BuildControlsTool() {
        wuxc::StackPanel sp;
        sp.Spacing(8);

        auto makeExpander = [](wchar_t const *header, wux::UIElement const &body, bool expanded) {
            muxc::Expander exp;
            exp.Header(winrt::box_value(header));
            exp.Content(body);
            exp.IsExpanded(expanded);
            exp.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
            exp.HorizontalContentAlignment(wux::HorizontalAlignment::Stretch);
            return exp;
        };

        // Hardware buttons (Home is already in CommandBar above — no duplication)
        {
            wuxc::StackPanel hw;
            hw.Spacing(8);

            wuxc::StackPanel row1;
            row1.Orientation(wuxc::Orientation::Horizontal);
            row1.Spacing(8);
            wuxc::Button bLock, bShake;
            bLock.Content(winrt::box_value(L"Lock / Wake"));
            bLock.Click([this](auto const &, auto const &) {
                if (m_displayView)
                    m_displayView->TriggerLockButton();
            });
            bShake.Content(winrt::box_value(L"Shake"));
            bShake.Click([this](auto const &, auto const &) {
                if (m_displayView)
                    m_displayView->TriggerShake();
                m_app->Bridge().SendShake(m_device.id);
            });
            row1.Children().Append(bLock);
            row1.Children().Append(bShake);
            hw.Children().Append(row1);

            wuxc::StackPanel row2;
            row2.Orientation(wuxc::Orientation::Horizontal);
            row2.Spacing(8);
            wuxc::Button bRotL, bRotR;
            bRotL.Content(winrt::box_value(L"Rotate left"));
            bRotL.Click([this](auto const &, auto const &) { PerformRotate(false); });
            bRotR.Content(winrt::box_value(L"Rotate right"));
            bRotR.Click([this](auto const &, auto const &) { PerformRotate(true); });
            row2.Children().Append(bRotL);
            row2.Children().Append(bRotR);
            hw.Children().Append(row2);

            sp.Children().Append(makeExpander(L"Hardware", hw, true));
        }

        // Carrier (only for cellular devices — hidden on Wi-Fi-only iPod touch / Wi-Fi iPad)
        if (m_device.hasCellular) {
            wuxc::StackPanel car;
            car.Spacing(10);

            wuxc::TextBox carrierBox;
            carrierBox.Header(winrt::box_value(L"Carrier"));
            carrierBox.Text(Utf8ToWide(m_carrierDraft));
            carrierBox.TextChanged([this, carrierBox](auto const &, auto const &) {
                m_carrierDraft = WideToUtf8(carrierBox.Text());
                if (m_displayView)
                    m_displayView->SetCarrierName(m_carrierDraft);
                if (!m_carrierDraft.empty())
                    m_app->Bridge().ModemSet(m_device.id, "carrier", m_carrierDraft);
            });
            car.Children().Append(carrierBox);

            wuxc::Slider sigSlider;
            sigSlider.Header(winrt::box_value(L"Signal bars (0–5)"));
            sigSlider.Minimum(0);
            sigSlider.Maximum(5);
            sigSlider.StepFrequency(1);
            sigSlider.Value(5);
            sigSlider.ValueChanged([this](auto const &, auto const &e) {
                int bars = static_cast<int>(e.NewValue());
                m_app->Bridge().ModemSet(m_device.id, "bars", std::to_string(bars));
            });
            car.Children().Append(sigSlider);

            wuxc::TextBox plmnBox;
            plmnBox.Header(winrt::box_value(L"MCC / MNC (PLMN)"));
            plmnBox.PlaceholderText(L"310260");
            plmnBox.Text(Utf8ToWide(m_plmnDraft));
            plmnBox.TextChanged([this, plmnBox](auto const &, auto const &) {
                m_plmnDraft = WideToUtf8(plmnBox.Text());
                if (m_plmnDraft.size() >= 5 && m_plmnDraft.size() <= 6)
                    m_app->Bridge().ModemSet(m_device.id, "plmn", m_plmnDraft);
            });
            car.Children().Append(plmnBox);

            wuxc::StackPanel simRow;
            simRow.Orientation(wuxc::Orientation::Horizontal);
            simRow.Spacing(12);
            wuxc::CheckBox regChk, simChk;
            regChk.Content(winrt::box_value(L"Registered"));
            regChk.IsChecked(true);
            regChk.Click([this, regChk](auto const &, auto const &) {
                bool on = regChk.IsChecked() && regChk.IsChecked().Value();
                m_app->Bridge().ModemSet(m_device.id, "registered", on ? "1" : "0");
            });
            simChk.Content(winrt::box_value(L"SIM present"));
            simChk.IsChecked(true);
            simChk.Click([this, simChk](auto const &, auto const &) {
                bool on = simChk.IsChecked() && simChk.IsChecked().Value();
                m_app->Bridge().ModemSet(m_device.id, "sim-present", on ? "1" : "0");
            });
            simRow.Children().Append(regChk);
            simRow.Children().Append(simChk);
            car.Children().Append(simRow);

            wuxc::StackPanel callRow;
            callRow.Orientation(wuxc::Orientation::Horizontal);
            callRow.Spacing(6);
            wuxc::Button bRing, bAns, bHang;
            bRing.Content(winrt::box_value(L"Ring"));
            bRing.Click([this](auto const &, auto const &) {
                std::string num = m_smsNumberDraft.empty() ? "+15555550100" : m_smsNumberDraft;
                m_app->Bridge().ModemSet(m_device.id, "incoming-call", num);
                ShowBanner(muxc::InfoBarSeverity::Informational, L"Incoming call simulated", Utf8ToWide(num));
            });
            bAns.Content(winrt::box_value(L"Answer"));
            bAns.Click(
                [this](auto const &, auto const &) { m_app->Bridge().ModemSet(m_device.id, "remote-answer", "1"); });
            bHang.Content(winrt::box_value(L"Hang up"));
            bHang.Click(
                [this](auto const &, auto const &) { m_app->Bridge().ModemSet(m_device.id, "remote-hangup", "1"); });
            callRow.Children().Append(bRing);
            callRow.Children().Append(bAns);
            callRow.Children().Append(bHang);
            car.Children().Append(callRow);

            wuxc::TextBox numBox;
            numBox.Header(winrt::box_value(L"From"));
            numBox.Text(Utf8ToWide(m_smsNumberDraft));
            numBox.TextChanged(
                [this, numBox](auto const &, auto const &) { m_smsNumberDraft = WideToUtf8(numBox.Text()); });
            car.Children().Append(numBox);

            wuxc::Button sendBtn;
            sendBtn.Content(winrt::box_value(L"Send SMS"));
            sendBtn.IsEnabled(!m_smsMessageDraft.empty());
            if (auto st = ThemeStyle(L"AccentButtonStyle"))
                sendBtn.Style(st);

            wuxc::TextBox msgBox;
            msgBox.Header(winrt::box_value(L"Message"));
            msgBox.PlaceholderText(L"Message text");
            msgBox.Text(Utf8ToWide(m_smsMessageDraft));
            msgBox.TextChanged([this, msgBox, sendBtn](auto const &, auto const &) {
                m_smsMessageDraft = WideToUtf8(msgBox.Text());
                sendBtn.IsEnabled(!m_smsMessageDraft.empty());
            });
            auto doSend = [this, msgBox, sendBtn]() {
                if (m_smsMessageDraft.empty())
                    return;
                m_app->Bridge().ModemSet(m_device.id, "incoming-sms", m_smsNumberDraft + "|" + m_smsMessageDraft);
                if (m_displayView)
                    m_displayView->PushIncomingSMS(m_smsNumberDraft, m_smsMessageDraft);
                AppendLog(L"SMS sent from " + Utf8ToWide(m_smsNumberDraft));
                m_smsMessageDraft.clear();
                msgBox.Text(L"");
                sendBtn.IsEnabled(false);
                msgBox.Focus(wux::FocusState::Programmatic);
            };
            msgBox.KeyDown([doSend](auto const &, wuxi::KeyRoutedEventArgs const &e) {
                if (e.Key() == winrt::Windows::System::VirtualKey::Enter) {
                    doSend();
                    e.Handled(true);
                }
            });
            car.Children().Append(msgBox);

            wuxc::StackPanel sendRow;
            sendRow.Orientation(wuxc::Orientation::Horizontal);
            sendRow.Spacing(8);
            sendBtn.Click([doSend](auto const &, auto const &) { doSend(); });
            sendRow.Children().Append(sendBtn);

            wuxc::Button callBtn;
            callBtn.Content(winrt::box_value(L"Incoming call"));
            callBtn.Click([this](auto const &, auto const &) {
                m_app->Bridge().ModemSet(m_device.id, "incoming-call", m_smsNumberDraft);
                if (m_displayView)
                    m_displayView->PushIncomingSMS(m_smsNumberDraft, "Incoming call");
                ShowBanner(muxc::InfoBarSeverity::Informational, L"Incoming call",
                           L"From " + Utf8ToWide(m_smsNumberDraft));
            });
            sendRow.Children().Append(callBtn);
            car.Children().Append(sendRow);

            sp.Children().Append(makeExpander(L"Carrier", car, true));
        }

        // Sensors: Location (real WinUI 2.7 NumberBox with bounds & NaN guard) + Tilt
        {
            wuxc::StackPanel sens;
            sens.Spacing(10);

            muxc::NumberBox latBox;
            latBox.Header(winrt::box_value(L"Latitude"));
            latBox.Minimum(-90.0);
            latBox.Maximum(90.0);
            latBox.Value(m_lat);
            latBox.SpinButtonPlacementMode(muxc::NumberBoxSpinButtonPlacementMode::Compact);
            latBox.ValueChanged([this](muxc::NumberBox const &b, auto const &) {
                if (!std::isnan(b.Value()))
                    m_lat = std::clamp(b.Value(), -90.0, 90.0);
            });
            sens.Children().Append(latBox);

            muxc::NumberBox lonBox;
            lonBox.Header(winrt::box_value(L"Longitude"));
            lonBox.Minimum(-180.0);
            lonBox.Maximum(180.0);
            lonBox.Value(m_lon);
            lonBox.SpinButtonPlacementMode(muxc::NumberBoxSpinButtonPlacementMode::Compact);
            lonBox.ValueChanged([this](muxc::NumberBox const &b, auto const &) {
                if (!std::isnan(b.Value()))
                    m_lon = std::clamp(b.Value(), -180.0, 180.0);
            });
            sens.Children().Append(lonBox);

            wuxc::StackPanel locBtns;
            locBtns.Orientation(wuxc::Orientation::Horizontal);
            locBtns.Spacing(8);

            wuxc::Button applyLoc;
            applyLoc.Content(winrt::box_value(L"Apply location"));
            applyLoc.Click([this](auto const &, auto const &) {
                char fixBuf[128];
                snprintf(fixBuf, sizeof(fixBuf), "%.6f,%.6f,0,0.00,-1.0,5", m_lat, m_lon);
                m_app->Bridge().ModemSet(m_device.id, "gps-fix", fixBuf);
                wchar_t buf[128];
                swprintf_s(buf, L"%.4f, %.4f", m_lat, m_lon);
                ShowBanner(muxc::InfoBarSeverity::Success, L"Location updated", buf);
            });
            locBtns.Children().Append(applyLoc);

            wuxc::Button walkBtn;
            walkBtn.Content(winrt::box_value(m_isWalkingGps ? L"Stop walk" : L"Walk circle"));
            walkBtn.Click([this, walkBtn](auto const &, auto const &) {
                m_isWalkingGps = m_app->Bridge().ToggleGpsWalk(m_device.id, m_lat, m_lon);
                walkBtn.Content(winrt::box_value(m_isWalkingGps ? L"Stop walk" : L"Walk circle"));
                ShowBanner(muxc::InfoBarSeverity::Informational,
                           m_isWalkingGps ? L"Walking GPS circle" : L"Stopped GPS walk", L"");
            });
            locBtns.Children().Append(walkBtn);
            sens.Children().Append(locBtns);

            wuxc::StackPanel tiltRow;
            tiltRow.Orientation(wuxc::Orientation::Horizontal);
            tiltRow.Spacing(6);
            auto mkTilt = [&](wchar_t const *glyph, wchar_t const *lbl, bool iconAfter, double dx, double dy) {
                wuxc::Button b;
                if (glyph) {
                    wuxc::StackPanel bp;
                    bp.Orientation(wuxc::Orientation::Horizontal);
                    bp.Spacing(4);
                    wuxc::TextBlock tb;
                    tb.Text(lbl);
                    if (!iconAfter)
                        bp.Children().Append(MakeGlyph(glyph, 12));
                    bp.Children().Append(tb);
                    if (iconAfter)
                        bp.Children().Append(MakeGlyph(glyph, 12));
                    b.Content(bp);
                } else {
                    b.Content(winrt::box_value(lbl));
                }
                b.Click([this, dx, dy](auto const &, auto const &) {
                    if (m_displayView)
                        m_displayView->SetTilt(dx, dy);
                });
                return b;
            };
            tiltRow.Children().Append(mkTilt(L"\uE72B", L"Left", false, -1.0, 0.0));
            tiltRow.Children().Append(mkTilt(nullptr, L"Center", false, 0.0, 0.0));
            tiltRow.Children().Append(mkTilt(L"\uE72A", L"Right", true, 1.0, 0.0));
            sens.Children().Append(tiltRow);

            wuxc::StackPanel compassRow;
            compassRow.Orientation(wuxc::Orientation::Horizontal);
            compassRow.Spacing(6);
            auto mkCompass = [&](wchar_t const *lbl, int32_t deg) {
                wuxc::Button b;
                b.Content(winrt::box_value(lbl));
                b.Click([this, deg](auto const &, auto const &) { m_app->Bridge().SetCompass(m_device.id, deg); });
                return b;
            };
            compassRow.Children().Append(mkCompass(L"N", 0));
            compassRow.Children().Append(mkCompass(L"E", 90));
            compassRow.Children().Append(mkCompass(L"S", 180));
            compassRow.Children().Append(mkCompass(L"W", 270));
            sens.Children().Append(compassRow);

            sp.Children().Append(makeExpander(L"Location and tilt", sens, false));
        }

        // Tweaks & Accessibility (Mac TweakApplier + AccessibilityFeature parity)
        {
            wuxc::StackPanel tw;
            tw.Spacing(8);
            wuxc::ToggleSwitch dotsSw;
            dotsSw.Header(winrt::box_value(L"Show finger dots"));
            dotsSw.IsOn(m_displayView ? m_displayView->ShowFingerDots() : false);
            dotsSw.Toggled([this, dotsSw](auto const &, auto const &) {
                if (m_displayView)
                    m_displayView->SetShowFingerDots(dotsSw.IsOn());
            });
            tw.Children().Append(dotsSw);

            auto addTweakToggle = [&](wchar_t const *label, std::string tweakRaw) {
                wuxc::ToggleSwitch ts;
                ts.Header(winrt::box_value(label));
                ts.Toggled([this, ts, tweakRaw](auto const &, auto const &) {
                    m_app->Bridge().ApplyTweak(m_device.id, "__tweak__", tweakRaw, ts.IsOn() ? "true" : "false");
                });
                tw.Children().Append(ts);
            };
            addTweakToggle(L"Marketing Status Bar (9:41)", "cleanStatusBar");
            addTweakToggle(L"Slow Animations", "slowAnimations");
            addTweakToggle(L"Core Animation Colors", "coreAnimationColors");

            auto addA11yToggle = [&](wchar_t const *label, std::string key) {
                wuxc::ToggleSwitch ts;
                ts.Header(winrt::box_value(label));
                ts.Toggled([this, ts, key](auto const &, auto const &) {
                    m_app->Bridge().SetAccessibility(m_device.id, key, ts.IsOn());
                });
                tw.Children().Append(ts);
            };
            addA11yToggle(L"VoiceOver", "VoiceOverTouchEnabled");
            addA11yToggle(L"Zoom", "ZoomTouchEnabled");
            addA11yToggle(L"White on Black / Invert Colors", "InvertColorsEnabled");
            addA11yToggle(L"Mono Audio", "MonoAudioEnabled");
            addA11yToggle(L"Speak Auto-text", "SpeakCorrectionsEnabled");
            sp.Children().Append(makeExpander(L"Tweaks and accessibility", tw, false));
        }

        // Power & USB (native WinUI Slider + ToggleSwitches)
        {
            wuxc::StackPanel pwr;
            pwr.Spacing(10);

            wuxc::Slider batSlider;
            batSlider.Header(winrt::box_value(L"Battery level"));
            batSlider.Minimum(0);
            batSlider.Maximum(100);
            batSlider.Value(m_batteryLevel);
            batSlider.ValueChanged([this](auto const &, wuxcp::RangeBaseValueChangedEventArgs const &args) {
                int next = static_cast<int>(std::lround(args.NewValue()));
                if (next != m_batteryLevel) {
                    m_batteryLevel = next;
                    m_app->Bridge().SetBattery(m_device.id, m_batteryLevel, m_isCharging);
                }
            });
            pwr.Children().Append(batSlider);

            wuxc::ToggleSwitch chgToggle;
            chgToggle.Header(winrt::box_value(L"Charging"));
            chgToggle.IsOn(m_isCharging);
            chgToggle.Toggled([this, chgToggle](auto const &, auto const &) {
                m_isCharging = chgToggle.IsOn();
                m_app->Bridge().SetBattery(m_device.id, m_batteryLevel, m_isCharging);
            });
            pwr.Children().Append(chgToggle);

            wuxc::ToggleSwitch usbToggle;
            usbToggle.Header(winrt::box_value(L"USB connected"));
            usbToggle.IsOn(m_usbConnected);
            usbToggle.Toggled([this, usbToggle](auto const &, auto const &) {
                m_usbConnected = usbToggle.IsOn();
                m_app->Bridge().SetUSB(m_device.id, m_usbConnected);
            });
            pwr.Children().Append(usbToggle);

            sp.Children().Append(makeExpander(L"Power and USB", pwr, false));
        }

        return sp;
    }

    wux::UIElement BuildNetworkTool() {
        wuxc::StackPanel sp;
        sp.Spacing(14);

        muxc::RadioButtons modes;
        modes.Header(winrt::box_value(L"Network"));
        modes.Items().Append(winrt::box_value(L"Live web"));
        modes.Items().Append(winrt::box_value(L"Wayback Machine"));
        modes.Items().Append(winrt::box_value(L"Offline"));
        modes.SelectedIndex(m_networkMode);
        sp.Children().Append(modes);

        wuxc::StackPanel wbPanel;
        wbPanel.Spacing(10);
        wbPanel.Visibility(m_networkMode == 1 ? wux::Visibility::Visible : wux::Visibility::Collapsed);

        wuxc::CalendarDatePicker picker;
        picker.Header(winrt::box_value(L"Archive date"));
        picker.PlaceholderText(L"Pick a historical date");
        picker.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        int yy = 2009, mm = 6, dd = 29;
        if (sscanf_s(m_waybackDate.c_str(), "%d-%d-%d", &yy, &mm, &dd) == 3) {
            SYSTEMTIME st{};
            st.wYear = static_cast<WORD>(yy);
            st.wMonth = static_cast<WORD>(mm);
            st.wDay = static_cast<WORD>(dd);
            st.wHour = 12;
            FILETIME ft{};
            if (SystemTimeToFileTime(&st, &ft)) {
                picker.Date(winrt::clock::from_file_time(ft));
            }
        }
        picker.DateChanged(
            [this](wuxc::CalendarDatePicker const &, wuxc::CalendarDatePickerDateChangedEventArgs const &args) {
                if (auto d = args.NewDate()) {
                    FILETIME utcFt = winrt::clock::to_file_time(d.Value());
                    FILETIME localFt{};
                    SYSTEMTIME st{};
                    if (FileTimeToLocalFileTime(&utcFt, &localFt) && FileTimeToSystemTime(&localFt, &st)) {
                        char buf[32];
                        snprintf(buf, sizeof(buf), "%04u-%02u-%02u", st.wYear, st.wMonth, st.wDay);
                        m_waybackDate = buf;
                        if (m_networkMode == 1)
                            m_app->Bridge().SetWaybackDate(m_device.id, m_waybackDate);
                        AppendLog(L"Wayback archive date set to " + Utf8ToWide(m_waybackDate));
                    }
                }
            });
        wbPanel.Children().Append(picker);
        sp.Children().Append(wbPanel);

        modes.SelectionChanged([this, modes, wbPanel](auto const &, auto const &) {
            m_networkMode = std::max(0, modes.SelectedIndex());
            wbPanel.Visibility(m_networkMode == 1 ? wux::Visibility::Visible : wux::Visibility::Collapsed);
            m_app->Bridge().SetNetRestrict(m_device.id, m_networkMode == 2);
            m_app->Bridge().SetWaybackDate(m_device.id, m_networkMode == 1 ? m_waybackDate : "");
        });

        wuxc::ToggleSwitch lanToggle;
        lanToggle.Header(winrt::box_value(L"Attach to local network"));
        lanToggle.IsOn(false);
        lanToggle.Toggled([this, lanToggle](auto const &, auto const &) {
            m_app->Bridge().SetLocalNetwork(m_device.id, lanToggle.IsOn());
        });
        sp.Children().Append(lanToggle);

        return sp;
    }

    wux::UIElement BuildAdvancedTool() {
        wuxc::StackPanel sp;
        sp.Spacing(12);

        auto gs = m_app->Bridge().GetGuestState(m_device.id);
        std::wstring agentStr = gs.agentAlive ? L"Connected" : (m_device.isLiveQemuRunning ? L"Waiting" : L"Offline");
        std::wstring metaTxt = L"Device: " + Utf8ToWide(m_device.displayName) + L"\nBoard: " +
                               Utf8ToWide(m_device.board + " (" + m_device.build + ")") + L"\nStatus: " +
                               Utf8ToWide(m_device.status) + L"\nGuest agent: " + agentStr;
        if (!gs.frontmost.empty()) {
            metaTxt += L"\nFrontmost: " + Utf8ToWide(gs.frontmost);
        }

        m_advancedMetaText = wuxc::TextBlock();
        m_advancedMetaText.IsTextSelectionEnabled(true);
        m_advancedMetaText.TextWrapping(wux::TextWrapping::Wrap);
        m_advancedMetaText.Text(metaTxt);
        sp.Children().Append(m_advancedMetaText);

        wuxc::StackPanel btnRows;
        btnRows.Spacing(8);

        wuxc::StackPanel row1;
        row1.Orientation(wuxc::Orientation::Horizontal);
        row1.Spacing(8);
        wuxc::Button copyBtn;
        copyBtn.Content(winrt::box_value(L"Copy bug report"));
        copyBtn.Click([this](auto const &, auto const &) {
            auto info = m_app->Bridge().GetBugReportInfo(m_device.id);
            if (!info.empty()) {
                NativeDialogs::CopyTextToClipboard(m_hwnd, Utf8ToWide(info));
                ShowBanner(muxc::InfoBarSeverity::Success, L"Copied bug report info", L"");
            }
        });
        row1.Children().Append(copyBtn);

        wuxc::Button refreshLogBtn;
        refreshLogBtn.Content(winrt::box_value(L"Refresh serial"));
        refreshLogBtn.Click([this](auto const &, auto const &) {
            auto serial = m_app->Bridge().GetLogs(m_device.id);
            if (!serial.empty()) {
                m_sessionLog = Utf8ToWide(serial);
                if (m_logTextBlock)
                    m_logTextBlock.Text(m_sessionLog);
            }
        });
        row1.Children().Append(refreshLogBtn);
        btnRows.Children().Append(row1);

        wuxc::StackPanel row2;
        row2.Orientation(wuxc::Orientation::Horizontal);
        row2.Spacing(8);
        wuxc::Button diagBtn;
        diagBtn.Content(winrt::box_value(L"Export diagnostics…"));
        diagBtn.Click([this](auto const &, auto const &) { ExportDiagnosticsZip(); });
        row2.Children().Append(diagBtn);

        wuxc::Button logBtn;
        logBtn.Content(winrt::box_value(L"Open state folder"));
        logBtn.Click([this](auto const &, auto const &) {
            NativeDialogs::OpenFolderInExplorer(Utf8ToWide(m_app->StateRoot()));
        });
        row2.Children().Append(logBtn);
        btnRows.Children().Append(row2);

        wuxc::Button eraseBtn;
        eraseBtn.Content(winrt::box_value(L"Erase all content and settings…"));
        eraseBtn.Click([this](auto const &, auto const &) { ConfirmEraseDevice(); });
        btnRows.Children().Append(eraseBtn);
        sp.Children().Append(btnRows);

        // Stock iOS Tweaks (Mac TweaksPanel + HiddenApp + Multi-Source Console parity)
        wuxc::TextBlock tweaksHdr;
        tweaksHdr.Text(L"Tweaks");
        tweaksHdr.FontWeight(wui::Text::FontWeights::SemiBold());
        sp.Children().Append(tweaksHdr);

        struct TweakItem {
            char const *rawName;
            wchar_t const *label;
        };
        static const TweakItem kTweaks[] = {
            {"signalNumbers", L"Signal as Numbers"},
            {"keynoteClock", L"Keynote Clock"},
            {"cleanStatusBar", L"Marketing Status Bar"},
            {"slowAnimations", L"Slow Animations"},
            {"coreAnimationColors", L"Core Animation Colors"},
            {"emojiEverywhere", L"Emoji Keyboard Everywhere"},
            {"safariDebug", L"Safari Debugging"},
            {"timeMachine", L"Time Machine (Macworld 2007)"},
        };
        for (auto const &tw : kTweaks) {
            wuxc::ToggleSwitch ts;
            ts.Header(winrt::box_value(tw.label));
            ts.OnContent(winrt::box_value(L"On"));
            ts.OffContent(winrt::box_value(L"Off"));
            ts.Toggled([this, rawName = std::string(tw.rawName), label = std::wstring(tw.label), ts](auto const &,
                                                                                                     auto const &) {
                m_app->Bridge().ApplyTweak(m_device.id, "__tweak__", rawName, ts.IsOn() ? "true" : "false");
                ShowBanner(muxc::InfoBarSeverity::Informational, label, ts.IsOn() ? L"Enabled" : L"Disabled");
            });
            sp.Children().Append(ts);
        }

        wuxc::ComboBox caCombo;
        caCombo.Header(winrt::box_value(L"Core Animation color mode"));
        caCombo.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        caCombo.Items().Append(winrt::box_value(L"Blended Layers"));
        caCombo.Items().Append(winrt::box_value(L"Copied Images"));
        caCombo.Items().Append(winrt::box_value(L"Misaligned Images"));
        caCombo.Items().Append(winrt::box_value(L"Offscreen-Rendered"));
        caCombo.Items().Append(winrt::box_value(L"Flash Updated Regions"));
        caCombo.SelectedIndex(0);
        caCombo.SelectionChanged([this, caCombo](auto const &, auto const &) {
            static const char *vals[] = {"4", "2", "16384", "131072", "1"};
            int idx = caCombo.SelectedIndex();
            if (idx >= 0 && idx < 5)
                m_app->Bridge().ApplyTweak(m_device.id, "__ca_color__", "color", vals[idx]);
        });
        sp.Children().Append(caCombo);

        // Hidden Apple Apps discovery (`Field Test`, `Demo`, `Diagnostics`, `Setup Assistant`, etc.)
        wuxc::StackPanel hiddenSection;
        hiddenSection.Spacing(6);
        wuxc::StackPanel hiddenHdrRow;
        hiddenHdrRow.Orientation(wuxc::Orientation::Horizontal);
        hiddenHdrRow.Spacing(8);
        wuxc::TextBlock hiddenLbl;
        hiddenLbl.Text(L"Hidden Apple apps");
        hiddenLbl.FontWeight(wui::Text::FontWeights::SemiBold());
        hiddenLbl.VerticalAlignment(wux::VerticalAlignment::Center);
        hiddenHdrRow.Children().Append(hiddenLbl);
        wuxc::StackPanel hiddenList;
        hiddenList.Spacing(4);
        wuxc::Button scanHiddenBtn;
        scanHiddenBtn.Content(winrt::box_value(L"Discover"));
        scanHiddenBtn.Click([this, hiddenList](auto const &, auto const &) {
            hiddenList.Children().Clear();
            auto apps = m_app->Bridge().GetHiddenApps(m_device.id);
            if (apps.empty()) {
                wuxc::TextBlock noneTb;
                noneTb.Text(L"No hidden apps found (or guest agent not ready).");
                noneTb.FontSize(12);
                noneTb.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
                hiddenList.Children().Append(noneTb);
                return;
            }
            for (auto const &ha : apps) {
                wuxc::Button openHa;
                openHa.Content(winrt::box_value(L"Open " + Utf8ToWide(ha.name)));
                openHa.Click([this, bid = ha.bundleID](auto const &, auto const &) {
                    m_app->Bridge().LaunchGuestApp(m_device.id, bid);
                });
                hiddenList.Children().Append(openHa);
            }
        });
        hiddenHdrRow.Children().Append(scanHiddenBtn);
        hiddenSection.Children().Append(hiddenHdrRow);
        hiddenSection.Children().Append(hiddenList);
        sp.Children().Append(hiddenSection);

        // Multi-source Console (Device Console, Light Touch, Emulator, USB + Filter + Clear)
        wuxc::TextBlock logHeader;
        logHeader.Text(L"Console");
        logHeader.FontWeight(wui::Text::FontWeights::SemiBold());
        sp.Children().Append(logHeader);

        wuxc::ComboBox logSrcCombo;
        logSrcCombo.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        logSrcCombo.Items().Append(winrt::box_value(L"Device Console (serial.log)"));
        logSrcCombo.Items().Append(winrt::box_value(L"Light Touch (bridge.log)"));
        logSrcCombo.Items().Append(winrt::box_value(L"Emulator (native.log)"));
        logSrcCombo.Items().Append(winrt::box_value(L"USB (usbmuxd.log)"));
        logSrcCombo.SelectedIndex(m_consoleSourceIdx);
        sp.Children().Append(logSrcCombo);

        wuxc::Grid filterRow;
        wuxc::ColumnDefinition cf1, cf2;
        cf1.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cf2.Width(wux::GridLengthHelper::Auto());
        filterRow.ColumnDefinitions().Append(cf1);
        filterRow.ColumnDefinitions().Append(cf2);
        wuxc::TextBox logFilterBox;
        logFilterBox.PlaceholderText(L"Filter log lines…");
        logFilterBox.Text(Utf8ToWide(m_consoleFilter));
        logFilterBox.Margin(wux::ThicknessHelper::FromLengths(0, 0, 6, 0));
        filterRow.Children().Append(logFilterBox);
        wuxc::Button clearLogBtn;
        clearLogBtn.Content(winrt::box_value(L"Clear"));
        wuxc::Grid::SetColumn(clearLogBtn, 1);
        filterRow.Children().Append(clearLogBtn);
        sp.Children().Append(filterRow);

        m_logTextBlock = wuxc::TextBlock();
        m_logTextBlock.FontFamily(wuxm::FontFamily(L"Cascadia Mono, Consolas"));
        m_logTextBlock.FontSize(11);
        m_logTextBlock.TextWrapping(wux::TextWrapping::Wrap);
        m_logTextBlock.IsTextSelectionEnabled(true);
        auto reloadConsole = [this]() {
            auto txt = m_app->Bridge().GetConsoleLog(m_device.id, m_consoleSourceIdx, m_consoleFilter, false);
            m_sessionLog = txt.empty() ? m_sessionLog : Utf8ToWide(txt);
            if (m_logTextBlock)
                m_logTextBlock.Text(m_sessionLog);
        };
        logSrcCombo.SelectionChanged([this, logSrcCombo, reloadConsole](auto const &, auto const &) {
            m_consoleSourceIdx = std::max(0, logSrcCombo.SelectedIndex());
            m_sessionLog.clear();
            reloadConsole();
        });
        logFilterBox.TextChanged([this, logFilterBox, reloadConsole](auto const &, auto const &) {
            m_consoleFilter = WideToUtf8(logFilterBox.Text());
            reloadConsole();
        });
        clearLogBtn.Click([this](auto const &, auto const &) {
            m_app->Bridge().GetConsoleLog(m_device.id, m_consoleSourceIdx, "", true);
            m_sessionLog.clear();
            if (m_logTextBlock)
                m_logTextBlock.Text(L"");
        });
        reloadConsole();
        sp.Children().Append(m_logTextBlock);

        return sp;
    }

    // MARK: - Actions (Screenshot, Recording, Full Screen, Drag & Drop, F6 Focus)

    void ShowStoreAppDetailsDialog(StoreAppRecord const &app) {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(Utf8ToWide(app.name)));
        dlg.CloseButtonText(L"Close");
        wuxc::StackPanel sp;
        sp.Spacing(8);
        std::string info = "Developer: " + (app.developer.empty() ? "Unknown" : app.developer) +
                           "\nVersion: " + (app.version.empty() ? "Unknown" : app.version) + "\nCompatibility: " +
                           (app.compatible ? "Compatible" : (app.reason.empty() ? "Incompatible" : app.reason));
        if (app.size > 0) {
            char buf[64];
            snprintf(buf, sizeof(buf), "\nSize: %.1f MB", static_cast<double>(app.size) / (1024.0 * 1024.0));
            info += buf;
        }
        wuxc::TextBlock tb;
        tb.Text(Utf8ToWide(info));
        tb.TextWrapping(wux::TextWrapping::Wrap);
        tb.IsTextSelectionEnabled(true);
        sp.Children().Append(tb);
        dlg.Content(sp);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &, auto const &) { m_dialogOpen = false; });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ShowAboutDialog() {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"About Light Touch"));
        dlg.SecondaryButtonText(L"Show Licenses");
        dlg.CloseButtonText(L"Close");
        wuxc::ScrollViewer sv;
        sv.MaxHeight(420);
        wuxc::TextBlock tb;
        tb.Text(Utf8ToWide(m_app->Bridge().GetAboutText()));
        tb.TextWrapping(wux::TextWrapping::Wrap);
        tb.IsTextSelectionEnabled(true);
        sv.Content(tb);
        dlg.Content(sv);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Secondary) {
                    ShowLicensesDialog();
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ShowHelpDialog() {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Light Touch Help"));
        dlg.CloseButtonText(L"Close");

        wuxc::StackPanel root;
        root.Spacing(10);
        root.MinWidth(480);

        wuxc::TextBox searchBox;
        searchBox.PlaceholderText(L"Search Help topics…");
        root.Children().Append(searchBox);

        wuxc::ScrollViewer sv;
        sv.Height(380);
        wuxc::StackPanel topicsPanel;
        topicsPanel.Spacing(12);
        sv.Content(topicsPanel);
        root.Children().Append(sv);

        auto populate = [this, topicsPanel](std::string const &q) {
            topicsPanel.Children().Clear();
            std::string devName = m_device.modelName.empty() ? "iPod touch" : m_device.modelName;
            auto items = m_app->Bridge().GetHelpTopics(devName, q);
            for (auto const &it : items) {
                wuxc::StackPanel card;
                card.Spacing(4);
                wuxc::TextBlock h;
                h.Text(Utf8ToWide(it.title));
                h.FontWeight(wui::Text::FontWeights::SemiBold());
                h.TextWrapping(wux::TextWrapping::Wrap);
                card.Children().Append(h);
                wuxc::TextBlock b;
                b.Text(Utf8ToWide(it.body));
                b.FontSize(12);
                b.TextWrapping(wux::TextWrapping::Wrap);
                b.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
                b.IsTextSelectionEnabled(true);
                card.Children().Append(b);
                topicsPanel.Children().Append(card);
            }
        };
        populate("");
        searchBox.TextChanged(
            [searchBox, populate](auto const &, auto const &) { populate(WideToUtf8(searchBox.Text())); });

        dlg.Content(root);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &, auto const &) { m_dialogOpen = false; });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ShowLicensesDialog() {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Open-Source Licenses"));
        dlg.CloseButtonText(L"Close");

        auto licenses = m_app->Bridge().GetLicenses();
        wuxc::StackPanel root;
        root.Spacing(8);
        root.MinWidth(520);

        wuxc::ComboBox pkgCombo;
        pkgCombo.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        for (auto const &l : licenses) {
            pkgCombo.Items().Append(winrt::box_value(Utf8ToWide(l.name)));
        }
        root.Children().Append(pkgCombo);

        wuxc::ScrollViewer sv;
        sv.Height(360);
        wuxc::TextBlock bodyTb;
        bodyTb.FontFamily(wuxm::FontFamily(L"Cascadia Mono, Consolas"));
        bodyTb.FontSize(11);
        bodyTb.TextWrapping(wux::TextWrapping::Wrap);
        bodyTb.IsTextSelectionEnabled(true);
        if (!licenses.empty()) {
            pkgCombo.SelectedIndex(0);
            bodyTb.Text(Utf8ToWide(licenses[0].text));
        } else {
            bodyTb.Text(Utf8ToWide(m_app->Bridge().GetAboutText()));
        }
        pkgCombo.SelectionChanged([pkgCombo, licenses, bodyTb](auto const &, auto const &) {
            int idx = pkgCombo.SelectedIndex();
            if (idx >= 0 && idx < static_cast<int>(licenses.size())) {
                bodyTb.Text(Utf8ToWide(licenses[idx].text));
            }
        });
        sv.Content(bodyTb);
        root.Children().Append(sv);
        dlg.Content(root);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &, auto const &) { m_dialogOpen = false; });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ConfirmUninstallApp(std::string const &bundleID, std::string const &appName) {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Uninstall \"" + Utf8ToWide(appName) + L"\"?"));
        dlg.Content(winrt::box_value(L"Deleting this app also deletes all of its data on " +
                                     Utf8ToWide(m_device.displayName) + L"."));
        dlg.PrimaryButtonText(L"Uninstall");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Close);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this, bundleID](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Primary) {
                    m_app->Bridge().UninstallGuestApp(m_device.id, bundleID);
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void PromptNewGuestFolder() {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"New folder"));
        dlg.PrimaryButtonText(L"Create");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
        wuxc::TextBox tb;
        tb.PlaceholderText(L"Folder name");
        tb.Text(L"New Folder");
        tb.SelectAll();
        dlg.Content(tb);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this, tb](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Primary) {
                    std::string name = WideToUtf8(tb.Text());
                    if (!name.empty()) {
                        std::string full = (m_guestFilesPath == "/") ? ("/" + name) : (m_guestFilesPath + "/" + name);
                        m_app->Bridge().GuestFileOp(m_device.id, "mkdir", full);
                    }
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void PromptRenameGuestFile(std::string const &oldPath, std::string const &oldName) {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Rename item"));
        dlg.PrimaryButtonText(L"Rename");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
        wuxc::TextBox tb;
        tb.Text(Utf8ToWide(oldName));
        tb.SelectAll();
        dlg.Content(tb);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this, oldPath, oldName, tb](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Primary) {
                    std::string next = WideToUtf8(tb.Text());
                    if (!next.empty() && next != oldName) {
                        auto slash = oldPath.find_last_of('/');
                        std::string dir = (slash == std::string::npos || slash == 0) ? "" : oldPath.substr(0, slash);
                        m_app->Bridge().GuestFileOp(m_device.id, "rename", oldPath, dir + "/" + next);
                    }
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ConfirmDeleteGuestFile(std::string const &path, std::string const &name) {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Delete \"" + Utf8ToWide(name) + L"\"?"));
        dlg.Content(winrt::box_value(L"This item will be permanently deleted from the device."));
        dlg.PrimaryButtonText(L"Delete");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Close);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this, path](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Primary) {
                    m_app->Bridge().GuestFileOp(m_device.id, "delete", path);
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ExportDiagnosticsZip() {
        auto picked = NativeDialogs::PickFileSave(m_hwnd, L"Export Diagnostics", L"LightTouch-diagnostics.zip",
                                                  L"ZIP Archive (*.zip)", L"*.zip");
        if (picked) {
            m_app->Bridge().ExportDiagnostics(m_device.id, WideToUtf8(*picked));
            ShowBanner(muxc::InfoBarSeverity::Informational, L"Exporting diagnostics…", L"");
        }
    }

    void ConfirmEraseDevice() {
        if (m_dialogOpen || !m_rootGrid || !m_rootGrid.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootGrid.XamlRoot());
        dlg.Title(winrt::box_value(L"Erase All Content and Settings?"));
        dlg.Content(winrt::box_value(L"This erases all apps, settings, and user data on " +
                                     Utf8ToWide(m_device.displayName) + L". The base firmware stays intact."));
        dlg.PrimaryButtonText(L"Erase");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Close);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &asyncOp, auto const &) {
                m_dialogOpen = false;
                if (asyncOp.GetResults() == wuxc::ContentDialogResult::Primary) {
                    if (m_app->Bridge().EraseDevice(m_device.id)) {
                        ShowBanner(muxc::InfoBarSeverity::Success, L"Device erased",
                                   L"All content and settings have been reset.");
                    }
                }
            });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ToggleScreenRecording() {
        if (m_recorder.IsRecording()) {
            std::wstring saved = m_recorder.OutputPath();
            m_recorder.Stop();
            m_lastRecElapsedSec = -1;
            SyncRecordToolbarButton();
            UpdateCardHeaderStatus();
            if (!saved.empty()) {
                std::wstring fname = saved;
                auto pos = fname.find_last_of(L"\\/");
                if (pos != std::wstring::npos)
                    fname = fname.substr(pos + 1);
                AppendLog(L"Saved recording: " + saved);
                ShowBanner(muxc::InfoBarSeverity::Success, L"Recording saved", fname, L"Show in folder",
                           [saved]() { NativeDialogs::ShowInExplorer(saved); });
            }
            return;
        }
        if (!m_displayView)
            return;
        std::vector<uint8_t> bgra;
        int w = 0, h = 0;
        m_displayView->GetCaptureFramebuffer(m_app->Settings().includeBezelInCapture, bgra, w, h);
        if (w < 16 || h < 16) {
            ShowBanner(muxc::InfoBarSeverity::Warning, L"Cannot record", L"Device display is not active yet.");
            return;
        }
        SYSTEMTIME st{};
        GetLocalTime(&st);
        wchar_t fname[256];
        std::wstring safeName = Utf8ToWide(m_device.displayName);
        for (auto &ch : safeName) {
            if (ch == L'\\' || ch == L'/' || ch == L':' || ch == L'*' || ch == L'?' || ch == L'"' || ch == L'<' ||
                ch == L'>' || ch == L'|')
                ch = L'_';
        }
        swprintf_s(fname, L"%s-%04d%02d%02d-%02d%02d%02d.mp4", safeName.c_str(), st.wYear, st.wMonth, st.wDay, st.wHour,
                   st.wMinute, st.wSecond);
        std::wstring fullPath = m_app->Settings().screenshotFolder + L"\\" + fname;
        if (m_recorder.Start(fullPath, w, h, 30)) {
            m_recordStartedAt = std::chrono::steady_clock::now();
            m_lastRecElapsedSec = 0;
            if (!bgra.empty())
                m_recorder.WriteFrameBGRA(bgra.data(), w, h);
            SyncRecordToolbarButton();
            UpdateCardHeaderStatus();
            ShowBanner(muxc::InfoBarSeverity::Informational, L"Recording started",
                       std::wstring(fname) + L" (Press Esc to discard)");
        } else {
            ShowBanner(muxc::InfoBarSeverity::Error, L"Recording failed",
                       L"Could not start H.264 encoder for " + fullPath);
        }
    }

    void DiscardScreenRecording() {
        if (!m_recorder.IsRecording())
            return;
        std::wstring saved = m_recorder.OutputPath();
        m_recorder.Stop();
        m_lastRecElapsedSec = -1;
        if (!saved.empty()) {
            std::error_code ec;
            std::filesystem::remove(saved, ec);
        }
        SyncRecordToolbarButton();
        UpdateCardHeaderStatus();
        ShowBanner(muxc::InfoBarSeverity::Informational, L"Recording discarded", L"");
    }

    void SaveScreenshotAs() {
        if (!m_displayView)
            return;
        std::vector<uint8_t> bgra;
        int w = 0, h = 0;
        m_displayView->GetCaptureFramebuffer(m_app->Settings().includeBezelInCapture, bgra, w, h);
        auto picked = NativeDialogs::PickFileSave(m_hwnd, L"Save Screenshot As", L"Screenshot.png",
                                                  L"PNG Image (*.png)", L"*.png");
        if (!picked)
            return;
        if (NativeDialogs::SaveBgraToPng(*picked, bgra.data(), w, h)) {
            ShowBanner(muxc::InfoBarSeverity::Success, L"Screenshot saved", *picked, L"Show in folder",
                       [p = *picked]() { NativeDialogs::ShowInExplorer(p); });
        }
    }

    void TakeScreenshot() {
        if (!m_displayView)
            return;
        std::vector<uint8_t> bgra;
        int w = 0, h = 0;
        m_displayView->GetCaptureFramebuffer(m_app->Settings().includeBezelInCapture, bgra, w, h);

        SYSTEMTIME st{};
        GetLocalTime(&st);
        wchar_t fname[256];
        std::wstring safeName = Utf8ToWide(m_device.displayName);
        for (auto &ch : safeName) {
            if (ch == L'\\' || ch == L'/' || ch == L':' || ch == L'*' || ch == L'?' || ch == L'"' || ch == L'<' ||
                ch == L'>' || ch == L'|')
                ch = L'_';
        }
        swprintf_s(fname, L"%s-%04d%02d%02d-%02d%02d%02d.png", safeName.c_str(), st.wYear, st.wMonth, st.wDay, st.wHour,
                   st.wMinute, st.wSecond);
        std::wstring fullPath = m_app->Settings().screenshotFolder + L"\\" + fname;

        if (NativeDialogs::SaveBgraToPng(fullPath, bgra.data(), w, h)) {
            AppendLog(L"Saved screenshot: " + fullPath);
            ShowBanner(muxc::InfoBarSeverity::Success, L"Screenshot saved", fname, L"Show in folder",
                       [fullPath]() { NativeDialogs::ShowInExplorer(fullPath); });
        } else {
            ShowBanner(muxc::InfoBarSeverity::Error, L"Screenshot failed",
                       L"Could not write to " + m_app->Settings().screenshotFolder);
        }
    }

    void ToggleFullScreen() {
        if (!m_hwnd)
            return;
        HWND zOrder = m_alwaysOnTop ? HWND_TOPMOST : HWND_TOP;
        if (!m_isFullScreen) {
            m_savedStyle = GetWindowLongW(m_hwnd, GWL_STYLE);
            m_savedPlacement.length = sizeof(m_savedPlacement);
            GetWindowPlacement(m_hwnd, &m_savedPlacement);
            MONITORINFO mi{sizeof(mi)};
            GetMonitorInfoW(MonitorFromWindow(m_hwnd, MONITOR_DEFAULTTONEAREST), &mi);
            SetWindowLongW(m_hwnd, GWL_STYLE, m_savedStyle & ~WS_OVERLAPPEDWINDOW);
            SetWindowPos(m_hwnd, zOrder, mi.rcMonitor.left, mi.rcMonitor.top, mi.rcMonitor.right - mi.rcMonitor.left,
                         mi.rcMonitor.bottom - mi.rcMonitor.top, SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
            m_isFullScreen = true;
        } else {
            SetWindowLongW(m_hwnd, GWL_STYLE, m_savedStyle);
            SetWindowPlacement(m_hwnd, &m_savedPlacement);
            SetWindowPos(m_hwnd, m_alwaysOnTop ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
            m_isFullScreen = false;
        }
        if (m_miFullScreen)
            m_miFullScreen.IsChecked(m_isFullScreen);
        if (m_narrowFullScreen)
            m_narrowFullScreen.IsChecked(m_isFullScreen);
        UpdateAdaptiveLayout();
    }

    void ToggleAlwaysOnTop() {
        m_alwaysOnTop = !m_alwaysOnTop;
        SetWindowPos(m_hwnd, m_alwaysOnTop ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    void HandleDroppedFiles(std::vector<std::wstring> const &files) {
        auto endsWithCI = [](std::wstring const &s, wchar_t const *ext) {
            size_t n = wcslen(ext);
            return s.size() >= n && _wcsicmp(s.c_str() + s.size() - n, ext) == 0;
        };
        for (auto const &f : files) {
            auto fname = std::filesystem::path(f).filename().wstring();
            if (endsWithCI(f, L".ipa")) {
                m_app->Bridge().InstallIPA(m_device.id, WideToUtf8(f));
                ShowBanner(muxc::InfoBarSeverity::Informational, L"Installing " + fname, L"");
                AppendLog(L"Installing IPA: " + f);
            } else if (endsWithCI(f, L".png") || endsWithCI(f, L".jpg") || endsWithCI(f, L".jpeg") ||
                       endsWithCI(f, L".gif") || endsWithCI(f, L".bmp") || endsWithCI(f, L".mp3") ||
                       endsWithCI(f, L".m4a") || endsWithCI(f, L".mp4") || endsWithCI(f, L".mov")) {
                m_app->Bridge().ImportMedia(m_device.id, WideToUtf8(f));
                ShowBanner(muxc::InfoBarSeverity::Informational, L"Importing " + fname, L"");
                AppendLog(L"Importing media: " + f);
            } else {
                ShowBanner(muxc::InfoBarSeverity::Warning, L"Unsupported file",
                           L"Drop .ipa packages or photos/media (.png, .jpg, .mp3, .mp4).");
            }
        }
    }

    void CycleFocusRegion(bool reverse) {
        if (m_displayView)
            m_displayView->ReleaseAllInputs();
        std::vector<wuxc::Control> targets;
        if (m_powerBtn)
            targets.push_back(m_powerBtn);
        if (m_displayView && m_displayView->RootElement().Visibility() == wux::Visibility::Visible) {
            if (auto c = m_displayView->RootElement().try_as<wuxc::Control>())
                targets.push_back(c);
        }
        if (m_railBorder && m_railBorder.Visibility() == wux::Visibility::Visible) {
            auto it = m_railActionButtons.find(ToolKind::Apps);
            if (it != m_railActionButtons.end() && it->second)
                targets.push_back(it->second);
        }
        if (targets.empty())
            return;
        int n = static_cast<int>(targets.size());
        m_focusRegion = (m_focusRegion + (reverse ? n - 1 : 1)) % n;
        targets[m_focusRegion].Focus(wux::FocusState::Keyboard);
    }

    void ShowShortcutsDialog() {
        if (m_dialogOpen || !m_rootPage || !m_rootPage.XamlRoot())
            return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootPage.XamlRoot());
        dlg.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        dlg.Title(winrt::box_value(L"Keyboard shortcuts"));
        dlg.CloseButtonText(L"Close");
        dlg.DefaultButton(wuxc::ContentDialogButton::Close);

        wuxc::StackPanel list;
        list.Spacing(8);
        list.MinWidth(320);

        struct ShortcutRow {
            wchar_t const *action;
            wchar_t const *keys;
        };
        const ShortcutRow rows[] = {
            {L"Home", L"Ctrl+H"},
            {L"Lock / Wake", L"Ctrl+L"},
            {L"Rotate right", L"Ctrl+R"},
            {L"Rotate left", L"Ctrl+Shift+R"},
            {L"Paste clipboard", L"Ctrl+V"},
            {L"Screenshot", L"Ctrl+Shift+S"},
            {L"Full screen", L"F11"},
            {L"Cycle focus", L"F6"},
            {L"Close window", L"Ctrl+W"},
        };
        for (auto const &r : rows) {
            wuxc::Grid g;
            wuxc::ColumnDefinition c1, c2;
            c1.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            c2.Width(wux::GridLengthHelper::Auto());
            g.ColumnDefinitions().Append(c1);
            g.ColumnDefinitions().Append(c2);

            wuxc::TextBlock act;
            act.Text(r.action);
            act.VerticalAlignment(wux::VerticalAlignment::Center);
            g.Children().Append(act);

            wuxc::Border pill;
            pill.Background(ThemeBrush(L"ControlFillColorSecondaryBrush"));
            pill.BorderBrush(ThemeBrush(L"ControlStrokeColorDefaultBrush"));
            pill.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
            pill.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(4));
            pill.Padding(wux::ThicknessHelper::FromLengths(8, 2, 8, 2));
            wuxc::TextBlock keyTxt;
            keyTxt.Text(r.keys);
            keyTxt.FontFamily(wuxm::FontFamily(L"Cascadia Mono, Consolas"));
            keyTxt.FontSize(12);
            pill.Child(keyTxt);
            wuxc::Grid::SetColumn(pill, 1);
            g.Children().Append(pill);

            list.Children().Append(g);
        }
        dlg.Content(list);
        try {
            auto op = dlg.ShowAsync();
            op.Completed([this](auto const &, auto const &) { m_dialogOpen = false; });
        } catch (...) {
            m_dialogOpen = false;
        }
    }

    void ShowBanner(muxc::InfoBarSeverity sev, std::wstring const &title, std::wstring const &msg,
                    std::wstring const &actionLabel = L"", std::function<void()> action = nullptr) {
        if (!m_infoBar)
            return;
        if (m_hwnd)
            KillTimer(m_hwnd, kBannerTimerId);
        m_infoBar.Severity(sev);
        m_infoBar.Title(title);
        m_infoBar.Message(msg);
        if (!actionLabel.empty() && action) {
            wuxc::Button btn;
            btn.Content(winrt::box_value(actionLabel));
            btn.Click([act = std::move(action), this](auto const &, auto const &) {
                if (m_hwnd)
                    KillTimer(m_hwnd, kBannerTimerId);
                act();
                m_infoBar.IsOpen(false);
            });
            m_infoBar.ActionButton(btn);
        } else {
            m_infoBar.ActionButton(nullptr);
        }
        m_infoBar.IsOpen(true);
        if (m_hwnd && (sev == muxc::InfoBarSeverity::Success || sev == muxc::InfoBarSeverity::Informational)) {
            SetTimer(m_hwnd, kBannerTimerId, 4000, nullptr);
        }
    }

    void AppendLog(std::wstring const &line) {
        m_sessionLog += line + L"\n";
        if (m_logTextBlock)
            m_logTextBlock.Text(m_sessionLog);
    }

    AppController *m_app = nullptr;
    DeviceRecord m_device;
    HWND m_hwnd = nullptr;
    HWND m_islandHwnd = nullptr;
    wuxh::DesktopWindowXamlSource m_xamlSource{nullptr};

    wuxc::Page m_rootPage{nullptr};
    wuxc::Grid m_rootGrid{nullptr};
    wuxc::Grid m_menuContainer{nullptr};
    wuxc::MenuBar m_menuBar{nullptr};
    wuxc::Button m_narrowMenuBtn{nullptr};
    wuxc::ToggleMenuFlyoutItem m_miBezel{nullptr};
    wuxc::ToggleMenuFlyoutItem m_miFullScreen{nullptr};
    wuxc::MenuFlyoutItem m_miPauseResume{nullptr};
    wuxc::ToggleMenuFlyoutItem m_narrowBezel{nullptr};
    wuxc::ToggleMenuFlyoutItem m_narrowFullScreen{nullptr};
    wuxc::Grid m_commandRow{nullptr};
    void AnimateToolPaneIn() {
        if (!m_toolBorder)
            return;
        wuxm::TranslateTransform tt;
        tt.X(20.0);
        m_toolBorder.RenderTransform(tt);
        m_toolBorder.Opacity(0.0);

        wuxma::Storyboard sb;
        auto dur = wux::DurationHelper::FromTimeSpan(std::chrono::milliseconds(167));
        wuxma::CubicEase ease;
        ease.EasingMode(wuxma::EasingMode::EaseOut);

        wuxma::DoubleAnimation slide;
        slide.From(20.0);
        slide.To(0.0);
        slide.Duration(dur);
        slide.EasingFunction(ease);
        wuxma::Storyboard::SetTarget(slide, tt);
        wuxma::Storyboard::SetTargetProperty(slide, L"X");
        sb.Children().Append(slide);

        wuxma::DoubleAnimation fade;
        fade.From(0.0);
        fade.To(1.0);
        fade.Duration(dur);
        fade.EasingFunction(ease);
        wuxma::Storyboard::SetTarget(fade, m_toolBorder);
        wuxma::Storyboard::SetTargetProperty(fade, L"Opacity");
        sb.Children().Append(fade);

        sb.Begin();
    }

    void PerformRotate(bool clockwise) {
        if (m_displayView) {
            if (clockwise)
                m_displayView->RotateClockwise();
            else
                m_displayView->RotateCounterClockwise();
        }
        m_app->Bridge().SendRotate(m_device.id, clockwise);
        SyncRotateButton();
    }

    void SyncRotateButton() {
        if (!m_rotToolbarBtn)
            return;
        int deg = m_displayView ? m_displayView->Rotation() : 0;
        bool shiftPressed = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
        bool clockwise = (deg == 270) != shiftPressed;
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto ic = MakeGlyph(clockwise ? L"\uE7AD" : L"\uE7A7", 14.5);
        ic.Foreground(dark ? MakeBrush(0xE6, 0xFF, 0xFF, 0xFF) : MakeBrush(0xE0, 0x1A, 0x1A, 0x1A));
        m_rotToolbarBtn.Content(ic);
        wuxc::ToolTipService::SetToolTip(
            m_rotToolbarBtn,
            winrt::box_value(clockwise ? L"Rotate Right (Shift rotates left)" : L"Rotate Left (Shift rotates right)"));
    }

    bool m_lastShiftDown = false;
    muxc::InfoBar m_infoBar{nullptr};

    wuxc::Grid m_workspaceGrid{nullptr};
    wuxc::Grid m_sidebarPane{nullptr};
    wuxc::StackPanel m_sidebarListPanel{nullptr};
    wuxc::StackPanel m_sidebarFooterPanel{nullptr};
    wuxc::ColumnDefinition m_colSidebar{nullptr};
    wuxc::ColumnDefinition m_colDisplay{nullptr};
    wuxc::ColumnDefinition m_colTool{nullptr};
    wuxc::ColumnDefinition m_colRail{nullptr};
    wuxc::Border m_centerCard{nullptr};
    wuxc::Grid m_viewportGrid{nullptr};
    wuxc::Image m_bgGradientImg{nullptr};
    wuxc::TextBlock m_cardTitleText{nullptr};
    wuxc::TextBlock m_cardStatusText{nullptr};
    wuxc::Button m_powerBtn{nullptr};
    wuxc::Button m_rotToolbarBtn{nullptr};
    wuxc::Button m_recToolbarBtn{nullptr};
    wuxc::Button m_uninstallMinusBtn{nullptr};
    wuxc::Border m_toolBorder{nullptr};
    wuxc::Border m_toolSplitter{nullptr};
    wuxc::Border m_railBorder{nullptr};
    double m_toolWidth = 268.0;
    bool m_sidebarExpanded = true;
    bool m_showGradientBackdrop = false;
    int m_controlsSubtab = 0;
    int m_settingsSubtab = 0;
    int m_lastRecElapsedSec = -1;
    std::string m_selectedInstalledBundleID;
    std::string m_selectedInstalledAppName;
    bool m_draggingSplitter = false;
    LONG m_splitterStartScreenX = 0;
    double m_splitterStartWidth = 268.0;
    std::map<ToolKind, wuxc::Button> m_railActionButtons;
    wuxc::Button m_toolBackBtn{nullptr};
    wuxc::TextBlock m_logTextBlock{nullptr};
    wuxc::TextBlock m_advancedMetaText{nullptr};
    wuxc::TextBlock m_storeStatusText{nullptr};
    wuxc::StackPanel m_storeListPanel{nullptr};
    wuxc::TextBlock m_guestAppsStatus{nullptr};
    wuxc::StackPanel m_guestAppsPanel{nullptr};
    muxc::BreadcrumbBar m_filesBreadcrumb{nullptr};
    wuxc::TextBlock m_filesStatusText{nullptr};
    wuxc::StackPanel m_filesListPanel{nullptr};
    std::function<void()> m_populateInstalledFn;
    std::string m_guestFilesPath = "/var/mobile/Media";
    std::string m_lastTransferStatus;
    uint64_t m_lastGuestClipboardSerial = 0;

    std::unique_ptr<D3D11DeviceView> m_displayView;
    ToolKind m_activeTool = ToolKind::Apps;
    ToolKind m_lastTool = ToolKind::Apps;
    LayoutTier m_layoutTier = LayoutTier::Wide;
    bool m_isNarrow = false;
    bool m_isFullScreen = false;
    bool m_alwaysOnTop = false;
    bool m_isPaused = false;
    LONG m_savedStyle = 0;
    WINDOWPLACEMENT m_savedPlacement{sizeof(WINDOWPLACEMENT)};
    int m_focusRegion = 1;

    static std::wstring FormatDeviceCount(size_t n) {
        wchar_t buf[64];
        swprintf_s(buf, n == 1 ? L"%zu device in library" : L"%zu devices in library", n);
        return buf;
    }

    void SyncSidebarSelection() { RebuildSidebarFooter(); }

    void RebuildDeviceSidebar() {
        if (!m_sidebarListPanel)
            return;
        auto const &devs = m_app->Devices();
        std::string sig = (m_sidebarExpanded ? "E|" : "C|") +
                          (m_activeSection == MainSection::Device ? m_device.id : "__section__") + "|";
        for (auto const &d : devs) {
            sig += d.id + "|" + d.displayName + "|" + d.board + "|" +
                   (d.isLiveQemuRunning ? "R" : (d.isPreparing ? "P" : "S")) + ";";
        }
        if (sig == m_lastSidebarSignature) {
            RebuildSidebarFooter();
            return;
        }
        m_lastSidebarSignature = sig;
        RebuildSidebarFooter();

        m_sidebarListPanel.Children().Clear();
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        auto selBr = dark ? MakeBrush(0xFF, 0x2D, 0x2D, 0x2D) : MakeBrush(0xFF, 0xE8, 0xE8, 0xE8);
        auto hoverBr = dark ? MakeBrush(0x14, 0xFF, 0xFF, 0xFF) : MakeBrush(0x0E, 0x00, 0x00, 0x00);

        for (auto const &d : devs) {
            bool isSelected = (m_activeSection == MainSection::Device && d.id == m_device.id);

            wuxc::Border rowBorder;
            rowBorder.Height(36);
            rowBorder.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            rowBorder.Background(isSelected ? selBr : MakeBrush(0, 0, 0, 0));
            wuxc::ToolTipService::SetToolTip(rowBorder,
                                             winrt::box_value(Utf8ToWide(d.displayName + " — " + d.osVersion)));

            wuxc::Grid g;
            if (isSelected) {
                wuxc::Border bar;
                bar.Width(3);
                bar.Height(16);
                bar.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(1.5));
                bar.Background(AccentIndicatorBrush());
                bar.HorizontalAlignment(wux::HorizontalAlignment::Left);
                bar.VerticalAlignment(wux::VerticalAlignment::Center);
                g.Children().Append(bar);
            }

            wuxc::Grid inner;
            inner.Margin(wux::ThicknessHelper::FromLengths(10, 0, 10, 0));
            wuxc::ColumnDefinition cIcon, cName;
            cIcon.Width(wux::GridLengthHelper::Auto());
            cName.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            inner.ColumnDefinitions().Append(cIcon);
            inner.ColumnDefinitions().Append(cName);

            auto iconPath = DeviceFrameArt::ThumbPathForBoard(d.board);
            if (auto bmp = GetCachedBitmap(iconPath, 40)) {
                wuxc::Image img;
                img.Source(bmp);
                img.Width(18);
                img.Height(18);
                img.Stretch(wuxm::Stretch::Uniform);
                img.VerticalAlignment(wux::VerticalAlignment::Center);
                wuxc::Grid::SetColumn(img, 0);
                inner.Children().Append(img);
            } else {
                auto ic = MakeGlyph(d.isIPad ? L"\uE70A" : L"\uE8EA", 15);
                ic.Width(18);
                ic.VerticalAlignment(wux::VerticalAlignment::Center);
                wuxc::Grid::SetColumn(ic, 0);
                inner.Children().Append(ic);
            }

            if (m_sidebarExpanded) {
                wuxc::TextBlock nameTb;
                nameTb.Text(Utf8ToWide(d.displayName));
                nameTb.FontSize(13);
                nameTb.Margin(wux::ThicknessHelper::FromLengths(10, 0, 0, 0));
                nameTb.VerticalAlignment(wux::VerticalAlignment::Center);
                nameTb.TextTrimming(wux::TextTrimming::CharacterEllipsis);
                wuxc::Grid::SetColumn(nameTb, 1);
                inner.Children().Append(nameTb);
            }

            g.Children().Append(inner);
            rowBorder.Child(g);

            rowBorder.PointerEntered([rowBorder, isSelected, hoverBr](auto const &, auto const &) {
                if (!isSelected)
                    rowBorder.Background(hoverBr);
            });
            rowBorder.PointerExited([rowBorder, isSelected](auto const &, auto const &) {
                if (!isSelected)
                    rowBorder.Background(MakeBrush(0, 0, 0, 0));
            });

            std::string devId = d.id;
            std::string devName = d.displayName;
            bool isRunning = d.isLiveQemuRunning;
            rowBorder.Tapped([this, devId](auto const &, wuxi::TappedRoutedEventArgs const &e) {
                SelectDevice(devId, false);
                e.Handled(true);
            });

            wuxc::MenuFlyout ctx;
            if (isRunning) {
                wuxc::MenuFlyoutItem miStop;
                miStop.Text(L"Shut down");
                miStop.Icon(MakeGlyph(L"\uE7E8", 14));
                miStop.Click([this, devId](auto const &, auto const &) { ShutDownDeviceById(devId); });
                ctx.Items().Append(miStop);
            } else {
                wuxc::MenuFlyoutItem miStart;
                miStart.Text(L"Start");
                miStart.Icon(MakeGlyph(L"\uE768", 14));
                miStart.Click([this, devId](auto const &, auto const &) { SelectDevice(devId, true); });
                ctx.Items().Append(miStart);
            }

            wuxc::MenuFlyoutItem miRen;
            miRen.Text(L"Rename…");
            miRen.Icon(MakeGlyph(L"\uE8AC", 14));
            miRen.Click([this, devId, devName](auto const &, auto const &) { ShowRenameDeviceDialog(devId, devName); });
            ctx.Items().Append(miRen);

            wuxc::MenuFlyoutItem miFiles;
            miFiles.Text(L"Browse Files");
            miFiles.Icon(MakeGlyph(L"\uE8B7", 14));
            miFiles.Click([this, devId](auto const &, auto const &) {
                SelectDevice(devId, false);
                OpenTool(ToolKind::Files);
            });
            ctx.Items().Append(miFiles);

            wuxc::MenuFlyoutItem miProps;
            miProps.Text(L"Properties");
            miProps.Icon(MakeGlyph(L"\uE946", 14));
            miProps.Click(
                [this, devId](auto const &, auto const &) { m_app->ShowDevicePropertiesWindow(devId, m_hwnd); });
            ctx.Items().Append(miProps);

            ctx.Items().Append(wuxc::MenuFlyoutSeparator());

            wuxc::MenuFlyoutItem miRem;
            miRem.Text(L"Remove…");
            miRem.Icon(MakeGlyph(L"\uE74D", 14));
            miRem.Click([this, devId, devName](auto const &, auto const &) { ShowRemoveDeviceDialog(devId, devName); });
            ctx.Items().Append(miRem);

            rowBorder.ContextFlyout(ctx);
            m_sidebarListPanel.Children().Append(rowBorder);
        }
    }

    void UpdateStoppedOverlay() {
        if (!m_stoppedOverlay)
            return;

        if (!m_device.id.empty() && m_device.isLiveQemuRunning) {
            if (m_stoppedOverlayKey != "__running_hidden__") {
                m_stoppedOverlayKey = "__running_hidden__";
                m_stoppedTitleBlock = nullptr;
                m_stoppedSubBlock = nullptr;
                m_stoppedProgressBar = nullptr;
                m_stoppedOverlay.Children().Clear();
                m_stoppedOverlay.Visibility(wux::Visibility::Collapsed);
            }
            return;
        }

        bool dark = IsThemeDark(m_app->Settings().themeMode);
        std::string modeTag = m_device.id.empty() ? "E" : (m_device.isPreparing ? "P" : "S");
        std::string key = std::string(dark ? "D|" : "L|") + modeTag + "|" + m_device.id + "|" + m_device.board + "|" +
                          (m_device.isBootableLocally ? "1" : "0");

        auto computeSubText = [&]() -> std::wstring {
            if (m_device.isPreparing) {
                return Utf8ToWide(m_device.prepPhase.empty() ? "Connecting to firmware server…" : m_device.prepPhase);
            }
            if (!m_device.prepPhase.empty() && m_device.prepPhase.rfind("Failed:", 0) == 0) {
                return Utf8ToWide(m_device.prepPhase);
            }
            return Utf8ToWide(m_device.osVersion + " · Shut down");
        };

        if (key == m_stoppedOverlayKey) {
            if (m_stoppedTitleBlock) {
                auto wantTitle = Utf8ToWide(m_device.displayName);
                if (m_stoppedTitleBlock.Text() != wantTitle)
                    m_stoppedTitleBlock.Text(wantTitle);
            }
            if (m_stoppedSubBlock) {
                auto wantSub = computeSubText();
                if (m_stoppedSubBlock.Text() != wantSub)
                    m_stoppedSubBlock.Text(wantSub);
            }
            if (m_device.isPreparing && m_stoppedProgressBar) {
                bool wantIndet = (m_device.prepProgress <= 0.001);
                if (wantIndet != m_stoppedProgressIndeterminate) {
                    m_stoppedProgressIndeterminate = wantIndet;
                    m_stoppedProgressBar.IsIndeterminate(wantIndet);
                }
                if (!wantIndet) {
                    m_stoppedProgressBar.Value(std::clamp(m_device.prepProgress * 100.0, 0.0, 100.0));
                }
            }
            ++m_stoppedOverlayInPlaceCount;
            if (const char *statsEnv = std::getenv("LT_OVERLAY_STATS_PATH"); statsEnv && *statsEnv) {
                std::ofstream out(statsEnv, std::ios::binary | std::ios::trunc);
                if (out) {
                    out << "overlay_builds=" << m_stoppedOverlayBuildCount
                        << " in_place_updates=" << m_stoppedOverlayInPlaceCount << " progress=" << m_device.prepProgress
                        << " phase=" << m_device.prepPhase << "\n";
                }
            }
            return;
        }

        m_stoppedOverlayKey = key;
        m_stoppedTitleBlock = nullptr;
        m_stoppedSubBlock = nullptr;
        m_stoppedProgressBar = nullptr;
        ++m_stoppedOverlayBuildCount;
        if (const char *statsEnv = std::getenv("LT_OVERLAY_STATS_PATH"); statsEnv && *statsEnv) {
            std::ofstream out(statsEnv, std::ios::binary | std::ios::trunc);
            if (out) {
                out << "overlay_builds=" << m_stoppedOverlayBuildCount << " key=" << key << "\n";
            }
        }

        m_stoppedOverlay.Children().Clear();
        m_stoppedOverlay.Background(CardSurfaceBrush());
        m_stoppedOverlay.Visibility(wux::Visibility::Visible);

        wuxc::StackPanel sp;
        sp.HorizontalAlignment(wux::HorizontalAlignment::Center);
        sp.VerticalAlignment(wux::VerticalAlignment::Center);
        sp.Spacing(12);
        sp.MaxWidth(360);

        if (m_device.id.empty()) {
            auto ic = MakeGlyph(L"\uE8EA", 44);
            ic.HorizontalAlignment(wux::HorizontalAlignment::Center);
            ic.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            sp.Children().Append(ic);

            wuxc::TextBlock t;
            t.Text(L"No devices yet");
            ApplyTextStyle(t, L"SubtitleTextBlockStyle");
            t.HorizontalAlignment(wux::HorizontalAlignment::Center);
            sp.Children().Append(t);

            wuxc::Button addBtn;
            addBtn.Content(winrt::box_value(L"Add device…"));
            addBtn.HorizontalAlignment(wux::HorizontalAlignment::Center);
            ApplyControlStyle(addBtn, L"AccentButtonStyle");
            addBtn.Click([this](auto const &, auto const &) { m_app->ShowAddDeviceWindow(m_hwnd); });
            sp.Children().Append(addBtn);
        } else {
            auto iconPath = DeviceFrameArt::ThumbPathForBoard(m_device.board);
            if (auto bmp = GetCachedBitmap(iconPath, 168)) {
                wuxc::Image img;
                img.Source(bmp);
                img.Height(84);
                img.Stretch(wuxm::Stretch::Uniform);
                img.HorizontalAlignment(wux::HorizontalAlignment::Center);
                sp.Children().Append(img);
            }

            wuxc::TextBlock title;
            title.Text(Utf8ToWide(m_device.displayName));
            ApplyTextStyle(title, L"SubtitleTextBlockStyle");
            title.HorizontalAlignment(wux::HorizontalAlignment::Center);
            m_stoppedTitleBlock = title;
            sp.Children().Append(title);

            wuxc::TextBlock sub;
            sub.Text(computeSubText());
            sub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            sub.HorizontalAlignment(wux::HorizontalAlignment::Center);
            sub.TextAlignment(wux::TextAlignment::Center);
            sub.TextWrapping(wux::TextWrapping::Wrap);
            m_stoppedSubBlock = sub;
            sp.Children().Append(sub);

            if (m_device.isPreparing) {
                muxc::ProgressBar pb;
                pb.Width(260);
                pb.Minimum(0);
                pb.Maximum(100);
                pb.HorizontalAlignment(wux::HorizontalAlignment::Center);
                bool initIndet = (m_device.prepProgress <= 0.001);
                m_stoppedProgressIndeterminate = initIndet;
                pb.IsIndeterminate(initIndet);
                if (!initIndet) {
                    pb.Value(std::clamp(m_device.prepProgress * 100.0, 0.0, 100.0));
                }
                m_stoppedProgressBar = pb;
                sp.Children().Append(pb);

                wuxc::Button cancelPrepBtn;
                cancelPrepBtn.Content(winrt::box_value(L"Cancel"));
                cancelPrepBtn.HorizontalAlignment(wux::HorizontalAlignment::Center);
                cancelPrepBtn.Click([this](auto const &, auto const &) {
                    m_app->CancelPreparationJob(m_device.id);
                    UpdateStoppedOverlay();
                    RebuildDeviceSidebar();
                });
                sp.Children().Append(cancelPrepBtn);
            } else {
                wuxc::StackPanel btns;
                btns.Orientation(wuxc::Orientation::Horizontal);
                btns.HorizontalAlignment(wux::HorizontalAlignment::Center);
                btns.Spacing(8);

                if (m_device.isBootableLocally) {
                    wuxc::Button startBtn;
                    startBtn.Content(winrt::box_value(L"Start"));
                    ApplyControlStyle(startBtn, L"AccentButtonStyle");
                    startBtn.Click([this](auto const &, auto const &) {
                        BootSelectedDevice();
                        UpdateStoppedOverlay();
                        RebuildDeviceSidebar();
                    });
                    btns.Children().Append(startBtn);
                } else {
                    wuxc::Button prepBtn;
                    prepBtn.Content(winrt::box_value(L"Download and Prepare"));
                    ApplyControlStyle(prepBtn, L"AccentButtonStyle");
                    prepBtn.Click([this](auto const &, auto const &) {
                        m_app->StartPreparationJob(m_device.id, m_device.displayName);
                        m_app->RefreshDeviceCache();
                        RefreshFromModel();
                    });
                    btns.Children().Append(prepBtn);

                    wuxc::Button impBtn;
                    impBtn.Content(winrt::box_value(L"Import IPSW…"));
                    impBtn.Click([this](auto const &, auto const &) {
                        auto picked = NativeDialogs::PickFileOpen(m_hwnd, L"Import Apple Firmware (IPSW)",
                                                                  L"Apple Firmware (*.ipsw)", L"*.ipsw");
                        if (picked) {
                            m_app->ImportIPSW(WideToUtf8(*picked));
                            m_app->RefreshDeviceCache();
                            RefreshFromModel();
                        }
                    });
                    btns.Children().Append(impBtn);
                }

                wuxc::Button propsBtn;
                propsBtn.Content(winrt::box_value(L"Properties"));
                propsBtn.Click(
                    [this](auto const &, auto const &) { m_app->ShowDevicePropertiesWindow(m_device.id, m_hwnd); });
                btns.Children().Append(propsBtn);
                sp.Children().Append(btns);
            }
        }

        m_stoppedOverlay.Children().Append(sp);
    }

    winrt::fire_and_forget ShowRenameDeviceDialog(std::string deviceId, std::string currentName) {
        if (m_dialogOpen || !m_rootPage || !m_rootPage.XamlRoot())
            co_return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootPage.XamlRoot());
        dlg.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        dlg.Title(winrt::box_value(L"Rename device"));
        dlg.PrimaryButtonText(L"Rename");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Primary);

        wuxc::TextBox tb;
        tb.Text(Utf8ToWide(currentName));
        tb.SelectAll();
        dlg.Content(tb);

        wuxc::ContentDialogResult res = wuxc::ContentDialogResult::None;
        try {
            res = co_await dlg.ShowAsync();
        } catch (...) {
        }
        m_dialogOpen = false;
        if (res == wuxc::ContentDialogResult::Primary) {
            std::string next = WideToUtf8(std::wstring(tb.Text()));
            if (!next.empty() && next != currentName) {
                m_app->Bridge().RenameDevice(deviceId, next);
                m_app->RefreshDeviceCache();
                m_app->NotifyAllWindows();
            }
        }
    }

    winrt::fire_and_forget ShowRemoveDeviceDialog(std::string deviceId, std::string deviceName) {
        if (m_dialogOpen || !m_rootPage || !m_rootPage.XamlRoot())
            co_return;
        m_dialogOpen = true;
        wuxc::ContentDialog dlg;
        dlg.XamlRoot(m_rootPage.XamlRoot());
        dlg.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        dlg.Title(winrt::box_value(L"Remove \"" + Utf8ToWide(deviceName) + L"\"?"));
        dlg.Content(winrt::box_value(L"This permanently deletes the device and its saved state from your library."));
        dlg.PrimaryButtonText(L"Remove");
        dlg.CloseButtonText(L"Cancel");
        dlg.DefaultButton(wuxc::ContentDialogButton::Close);

        wuxc::ContentDialogResult res = wuxc::ContentDialogResult::None;
        try {
            res = co_await dlg.ShowAsync();
        } catch (...) {
        }
        m_dialogOpen = false;
        if (res == wuxc::ContentDialogResult::Primary) {
            ShutDownDeviceById(deviceId);
            m_app->Bridge().RemoveDevice(deviceId);
            m_app->RefreshDeviceCache();
            m_app->NotifyAllWindows();
        }
    }

    wuxc::Border MakeSettingsCard(wchar_t const *glyph, wchar_t const *title, wchar_t const *subtitle,
                                  wux::UIElement const &control, wuxc::TextBlock *outSub = nullptr) {
        wuxc::Border card;
        card.Background(ThemeBrush(L"CardBackgroundFillColorDefaultBrush"));
        card.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        card.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
        card.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
        card.Padding(wux::ThicknessHelper::FromLengths(16, 14, 16, 14));

        wuxc::Grid row;
        wuxc::ColumnDefinition cIcon, cText, cCtrl;
        cIcon.Width(wux::GridLengthHelper::Auto());
        cText.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cCtrl.Width(wux::GridLengthHelper::Auto());
        row.ColumnDefinitions().Append(cIcon);
        row.ColumnDefinitions().Append(cText);
        row.ColumnDefinitions().Append(cCtrl);

        auto ic = MakeGlyph(glyph, 18);
        ic.Margin(wux::ThicknessHelper::FromLengths(0, 0, 16, 0));
        ic.VerticalAlignment(wux::VerticalAlignment::Center);
        row.Children().Append(ic);

        wuxc::StackPanel textSp;
        textSp.VerticalAlignment(wux::VerticalAlignment::Center);
        textSp.Margin(wux::ThicknessHelper::FromLengths(0, 0, 16, 0));
        textSp.Spacing(2);
        wuxc::TextBlock t;
        t.Text(title);
        t.FontSize(14);
        textSp.Children().Append(t);
        if (subtitle && *subtitle) {
            wuxc::TextBlock sub;
            sub.Text(subtitle);
            sub.FontSize(12);
            sub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            sub.TextWrapping(wux::TextWrapping::Wrap);
            textSp.Children().Append(sub);
            if (outSub)
                *outSub = sub;
        }
        wuxc::Grid::SetColumn(textSp, 1);
        row.Children().Append(textSp);

        if (control) {
            wuxc::Grid::SetColumn(control.as<wux::FrameworkElement>(), 2);
            control.as<wux::FrameworkElement>().VerticalAlignment(wux::VerticalAlignment::Center);
            row.Children().Append(control);
        }

        card.Child(row);
        return card;
    }

    wux::UIElement BuildStoragePage() {
        wuxc::ScrollViewer sv;
        sv.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        sv.VerticalAlignment(wux::VerticalAlignment::Stretch);
        sv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

        wuxc::Grid outer;
        outer.Padding(wux::ThicknessHelper::FromLengths(28, 24, 28, 28));
        outer.HorizontalAlignment(wux::HorizontalAlignment::Stretch);

        wuxc::StackPanel root;
        root.Spacing(8);
        root.MaxWidth(920);
        root.HorizontalAlignment(wux::HorizontalAlignment::Left);

        wuxc::TextBlock title;
        title.Text(L"Storage");
        ApplyTextStyle(title, L"TitleTextBlockStyle");
        title.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 12));
        root.Children().Append(title);

        m_app->Bridge().RefreshStorage();
        auto st = m_app->Bridge().GetStorage();
        auto fmtBytes = [](int64_t bytes) -> std::wstring {
            wchar_t buf[64];
            if (bytes >= 1024LL * 1024 * 1024)
                swprintf_s(buf, L"%.2f GB", static_cast<double>(bytes) / (1024.0 * 1024.0 * 1024.0));
            else if (bytes >= 1024LL * 1024)
                swprintf_s(buf, L"%.1f MB", static_cast<double>(bytes) / (1024.0 * 1024.0));
            else if (bytes >= 1024LL)
                swprintf_s(buf, L"%.1f KB", static_cast<double>(bytes) / 1024.0);
            else
                swprintf_s(buf, L"%lld B", static_cast<long long>(bytes));
            return buf;
        };

        auto devCountStr = FormatDeviceCount(m_app->Devices().size());
        if (st.measured)
            devCountStr += L" · " + fmtBytes(st.devicesBytes);
        wuxc::Button openLib;
        openLib.Content(winrt::box_value(L"Open folder"));
        openLib.Click([this](auto const &, auto const &) {
            NativeDialogs::OpenFolderInExplorer(Utf8ToWide(m_app->StateRoot()));
        });
        root.Children().Append(
            MakeSettingsCard(L"\uE8EA", L"Devices", devCountStr.c_str(), openLib, &m_storageDevCount));

        wuxc::Button refreshStorageBtn;
        refreshStorageBtn.Content(winrt::box_value(L"Refresh"));
        refreshStorageBtn.Click([this](auto const &, auto const &) {
            m_app->Bridge().RefreshStorage();
            ShowSection(MainSection::Storage);
        });
        std::wstring totalSub = st.measured ? fmtBytes(st.totalBytes) : L"Calculating…";
        root.Children().Append(MakeSettingsCard(L"\uEDA2", L"Total storage", totalSub.c_str(), refreshStorageBtn));

        wuxc::Button cleanAppsBtn;
        cleanAppsBtn.Content(winrt::box_value(L"Remove cached apps"));
        auto report = m_app->Bridge().GetStorageReport();
        cleanAppsBtn.IsEnabled(report.appsBytes > 0);
        cleanAppsBtn.Click([this](auto const &, auto const &) {
            int n = m_app->Bridge().RemoveCachedApps();
            ShowBanner(muxc::InfoBarSeverity::Success, L"Cleared cached apps",
                       std::to_wstring(n) + L" cached .ipa file(s) removed.");
            ShowSection(MainSection::Storage);
        });
        std::wstring appsSub = fmtBytes(report.appsBytes);
        root.Children().Append(MakeSettingsCard(L"\uE71D", L"Cached apps (.ipa)", appsSub.c_str(), cleanAppsBtn));

        if (!report.items.empty()) {
            wuxc::TextBlock itemsHdr;
            itemsHdr.Text(L"Stored items");
            itemsHdr.FontWeight(wui::Text::FontWeights::SemiBold());
            itemsHdr.Margin(wux::ThicknessHelper::FromLengths(0, 12, 0, 4));
            root.Children().Append(itemsHdr);

            for (auto const &it : report.items) {
                wuxc::Button delBtn;
                delBtn.Content(MakeGlyph(L"\uE74D", 14));
                wuxc::ToolTipService::SetToolTip(delBtn, winrt::box_value(L"Delete item"));
                delBtn.Click([this, path = it.path](auto const &, auto const &) {
                    if (m_app->Bridge().DeleteStorageItem(path)) {
                        ShowSection(MainSection::Storage);
                    }
                });
                std::wstring sub = Utf8ToWide(it.category + " · " + it.formattedSize);
                root.Children().Append(MakeSettingsCard(L"\uE8B7", Utf8ToWide(it.name).c_str(), sub.c_str(), delBtn));
            }
        }

        wuxc::Button cleanBtn;
        cleanBtn.Content(winrt::box_value(L"Clean cache"));
        cleanBtn.IsEnabled(st.ipswBytes > 0);
        cleanBtn.Click([this](auto const &, auto const &) {
            std::error_code ec;
            auto downloadsDir = std::filesystem::path(Utf8ToWide(m_app->StateRoot())) / L"Downloads";
            if (std::filesystem::exists(downloadsDir, ec)) {
                for (auto const &entry : std::filesystem::directory_iterator(downloadsDir, ec)) {
                    if (entry.is_regular_file(ec) && entry.path().extension() == L".ipsw") {
                        std::filesystem::remove(entry.path(), ec);
                    }
                }
            }
            m_app->Bridge().RefreshStorage();
            ShowSection(MainSection::Storage);
        });
        std::wstring ipswSub = st.measured ? fmtBytes(st.ipswBytes) : L"0 B";
        root.Children().Append(MakeSettingsCard(L"\uE74D", L"Firmware cache", ipswSub.c_str(), cleanBtn));

        outer.Children().Append(root);
        sv.Content(outer);
        return sv;
    }

    wux::UIElement BuildSettingsPage() {
        wuxc::Grid pageShell;
        wuxc::RowDefinition rTop, rBody;
        rTop.Height(wux::GridLengthHelper::Auto());
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        pageShell.RowDefinitions().Append(rTop);
        pageShell.RowDefinitions().Append(rBody);

        wuxc::Grid topHeader;
        topHeader.Padding(wux::ThicknessHelper::FromLengths(12, 8, 18, 0));
        wuxc::ColumnDefinition cTabs, cBack;
        cTabs.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cBack.Width(wux::GridLengthHelper::Auto());
        topHeader.ColumnDefinitions().Append(cTabs);
        topHeader.ColumnDefinitions().Append(cBack);

        auto tabs = MakeUnderlineTabBar({L"General", L"Storage"}, m_settingsSubtab, [this](int idx) {
            if (idx != m_settingsSubtab) {
                m_settingsSubtab = idx;
                ShowSection(MainSection::Settings);
            }
        });
        wuxc::Grid::SetColumn(tabs.as<wux::FrameworkElement>(), 0);
        topHeader.Children().Append(tabs);

        wuxc::Button backBtn;
        backBtn.Content(winrt::box_value(L"Done"));
        backBtn.VerticalAlignment(wux::VerticalAlignment::Center);
        backBtn.Click([this](auto const &, auto const &) { ShowSection(MainSection::Device); });
        wuxc::Grid::SetColumn(backBtn, 1);
        topHeader.Children().Append(backBtn);

        wuxc::Grid::SetRow(topHeader, 0);
        pageShell.Children().Append(topHeader);

        if (m_settingsSubtab == 1) {
            auto storageEl = BuildStoragePage();
            wuxc::Grid::SetRow(storageEl.as<wux::FrameworkElement>(), 1);
            pageShell.Children().Append(storageEl);
            return pageShell;
        }

        wuxc::ScrollViewer sv;
        sv.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        sv.VerticalAlignment(wux::VerticalAlignment::Stretch);
        sv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

        wuxc::Grid outer;
        outer.Padding(wux::ThicknessHelper::FromLengths(28, 16, 28, 28));
        outer.HorizontalAlignment(wux::HorizontalAlignment::Stretch);

        wuxc::StackPanel root;
        root.Spacing(8);
        root.MaxWidth(920);
        root.HorizontalAlignment(wux::HorizontalAlignment::Left);

        wuxc::TextBlock title;
        title.Text(L"Settings");
        ApplyTextStyle(title, L"TitleTextBlockStyle");
        title.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 10));
        root.Children().Append(title);

        auto addSectionTitle = [&](wchar_t const *text, double topMargin = 10) {
            wuxc::TextBlock h;
            h.Text(text);
            ApplyTextStyle(h, L"BodyStrongTextBlockStyle");
            h.Margin(wux::ThicknessHelper::FromLengths(2, topMargin, 0, 4));
            root.Children().Append(h);
        };

        addSectionTitle(L"Appearance", 0);
        {
            wuxc::ComboBox themeCombo;
            themeCombo.Width(190);
            themeCombo.Items().Append(winrt::box_value(L"Use Windows setting"));
            themeCombo.Items().Append(winrt::box_value(L"Light"));
            themeCombo.Items().Append(winrt::box_value(L"Dark"));
            themeCombo.SelectedIndex(static_cast<int>(m_app->Settings().themeMode));
            themeCombo.SelectionChanged([this, themeCombo](auto const &, auto const &) {
                int idx = themeCombo.SelectedIndex();
                if (idx >= 0 && idx <= 2) {
                    m_app->Settings().themeMode = static_cast<AppThemeMode>(idx);
                    m_app->SaveSettings();
                    m_app->ApplyThemeToAllWindows();
                }
            });
            root.Children().Append(MakeSettingsCard(L"\uE790", L"Theme", L"Light, Dark, or system", themeCombo));
        }

        addSectionTitle(L"Input and capture");
        {
            wuxc::TextBlock pathSub;
            pathSub.Text(m_app->Settings().screenshotFolder);
            pathSub.FontSize(12);
            pathSub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            pathSub.TextTrimming(wux::TextTrimming::CharacterEllipsis);

            wuxc::StackPanel btns;
            btns.Orientation(wuxc::Orientation::Horizontal);
            btns.Spacing(8);
            wuxc::Button changeBtn;
            changeBtn.Content(winrt::box_value(L"Change…"));
            changeBtn.Click([this, pathSub](auto const &, auto const &) {
                auto picked = NativeDialogs::PickFolder(m_hwnd, L"Choose screenshots folder");
                if (picked) {
                    m_app->Settings().screenshotFolder = *picked;
                    pathSub.Text(*picked);
                    m_app->SaveSettings();
                }
            });
            wuxc::Button openBtn;
            openBtn.Content(winrt::box_value(L"Open"));
            openBtn.Click([this](auto const &, auto const &) {
                NativeDialogs::OpenFolderInExplorer(m_app->Settings().screenshotFolder);
            });
            btns.Children().Append(changeBtn);
            btns.Children().Append(openBtn);
            root.Children().Append(
                MakeSettingsCard(L"\uE722", L"Screenshots folder", m_app->Settings().screenshotFolder.c_str(), btns));

            wuxc::ToggleSwitch bezelToggle;
            bezelToggle.OnContent(winrt::box_value(L"On"));
            bezelToggle.OffContent(winrt::box_value(L"Off"));
            bezelToggle.MinWidth(0);
            bezelToggle.IsOn(m_app->Settings().includeBezelInCapture);
            bezelToggle.Toggled([this, bezelToggle](auto const &, auto const &) {
                m_app->Settings().includeBezelInCapture = bezelToggle.IsOn();
                m_app->SaveSettings();
            });
            root.Children().Append(
                MakeSettingsCard(L"\uE8EA", L"Include device frame", L"Show bezel in captures", bezelToggle));

            wuxc::ComboBox clipCombo;
            clipCombo.Width(190);
            clipCombo.Items().Append(winrt::box_value(L"Off"));
            clipCombo.Items().Append(winrt::box_value(L"On Paste (Ctrl+V)"));
            clipCombo.Items().Append(winrt::box_value(L"Automatic"));
            clipCombo.SelectedIndex(m_app->Settings().clipboardPolicy);
            clipCombo.SelectionChanged([this, clipCombo](auto const &, auto const &) {
                m_app->Settings().clipboardPolicy = std::max(0, clipCombo.SelectedIndex());
                m_app->SaveSettings();
            });
            root.Children().Append(
                MakeSettingsCard(L"\uE77F", L"Clipboard", L"Sync Windows clipboard with device", clipCombo));
        }

        addSectionTitle(L"About");
        {
            wuxc::StackPanel btns;
            btns.Orientation(wuxc::Orientation::Horizontal);
            btns.Spacing(8);
            m_copyDiagBtn = wuxc::Button();
            m_copyDiagBtn.Content(winrt::box_value(L"Copy diagnostics"));
            m_copyDiagBtn.Click([this](auto const &, auto const &) {
                std::wstring diag = L"Light Touch (Windows x64)\r\nState: " + Utf8ToWide(m_app->StateRoot());
                NativeDialogs::CopyTextToClipboard(m_hwnd, diag);
                if (m_copyDiagBtn)
                    m_copyDiagBtn.Content(winrt::box_value(L"Copied"));
                if (m_hwnd)
                    SetTimer(m_hwnd, kCopiedTimerId, 2000, nullptr);
            });
            wuxc::Button logBtn;
            logBtn.Content(winrt::box_value(L"Open state folder"));
            logBtn.Click([this](auto const &, auto const &) {
                NativeDialogs::OpenFolderInExplorer(Utf8ToWide(m_app->StateRoot()));
            });
            btns.Children().Append(m_copyDiagBtn);
            btns.Children().Append(logBtn);
            root.Children().Append(MakeSettingsCard(L"\uE946", L"Light Touch", L"Windows x64", btns));
        }

        outer.Children().Append(root);
        sv.Content(outer);
        wuxc::Grid::SetRow(sv, 1);
        pageShell.Children().Append(sv);
        return pageShell;
    }

    void ProcessPendingNavInvocation() {}

    void UpdateSleepPresentation(bool sleeping) {
        if (sleeping == m_isDeviceSleeping)
            return;
        m_isDeviceSleeping = sleeping;
        UpdateCardHeaderStatus();

        // Smooth 300ms device opacity fade (1.0 awake <-> 0.45 sleeping, matching macOS DisplayView.swift)
        if (m_displayView) {
            auto rootEl = m_displayView->RootElement();
            wuxma::Storyboard opSb;
            wuxma::DoubleAnimation opAnim;
            opAnim.To(sleeping ? 0.45 : 1.0);
            opAnim.Duration(wux::DurationHelper::FromTimeSpan(std::chrono::milliseconds(300)));
            wuxma::Storyboard::SetTarget(opAnim, rootEl);
            wuxma::Storyboard::SetTargetProperty(opAnim, L"Opacity");
            opSb.Children().Append(opAnim);
            opSb.Begin();
        }

        if (!m_sleepOverlay)
            return;
        if (m_sleepStoryboard) {
            m_sleepStoryboard.Stop();
            m_sleepStoryboard = nullptr;
        }
        m_sleepOverlay.Children().Clear();

        if (!sleeping) {
            m_sleepOverlay.Visibility(wux::Visibility::Collapsed);
            return;
        }

        m_sleepOverlay.Visibility(wux::Visibility::Visible);

        wuxc::StackPanel sp;
        sp.HorizontalAlignment(wux::HorizontalAlignment::Center);
        sp.VerticalAlignment(wux::VerticalAlignment::Center);
        sp.Spacing(12);

        // Animated floating "Z z z" canvas (160x100 ep, staggered 2.4s repeating float + drift + fade)
        wuxc::Canvas animCanvas;
        animCanvas.Width(160);
        animCanvas.Height(100);
        animCanvas.HorizontalAlignment(wux::HorizontalAlignment::Center);

        wuxma::Storyboard sb;
        sb.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());

        struct ZSpec {
            wchar_t const *ch;
            double fontSize;
            double startX;
            double startY;
            int delayMs;
        };
        ZSpec specs[3] = {
            {L"Z", 22.0, 52.0, 62.0, 0},
            {L"Z", 28.0, 74.0, 48.0, 700},
            {L"Z", 36.0, 98.0, 32.0, 1400},
        };
        auto cycleDur = wux::DurationHelper::FromTimeSpan(std::chrono::milliseconds(2400));
        wuxma::CubicEase easeOut;
        easeOut.EasingMode(wuxma::EasingMode::EaseOut);

        for (auto const &z : specs) {
            wuxc::TextBlock tb;
            tb.Text(z.ch);
            tb.FontSize(z.fontSize);
            tb.FontWeight(winrt::Windows::UI::Text::FontWeights::SemiBold());
            tb.Foreground(MakeBrush(0xFF, 0xFF, 0xFF, 0xFF));
            tb.Opacity(0.0);
            wuxc::Canvas::SetLeft(tb, z.startX);
            wuxc::Canvas::SetTop(tb, z.startY);

            wuxm::CompositeTransform ct;
            ct.ScaleX(0.7);
            ct.ScaleY(0.7);
            tb.RenderTransform(ct);
            tb.RenderTransformOrigin({0.5f, 0.5f});
            animCanvas.Children().Append(tb);

            wf::TimeSpan beginTime = std::chrono::milliseconds(z.delayMs);

            wuxma::DoubleAnimation dy;
            dy.From(0.0);
            dy.To(-36.0);
            dy.Duration(cycleDur);
            dy.BeginTime(beginTime);
            dy.EasingFunction(easeOut);
            dy.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());
            wuxma::Storyboard::SetTarget(dy, ct);
            wuxma::Storyboard::SetTargetProperty(dy, L"TranslateY");
            sb.Children().Append(dy);

            wuxma::DoubleAnimation dx;
            dx.From(0.0);
            dx.To(16.0);
            dx.Duration(cycleDur);
            dx.BeginTime(beginTime);
            dx.EasingFunction(easeOut);
            dx.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());
            wuxma::Storyboard::SetTarget(dx, ct);
            wuxma::Storyboard::SetTargetProperty(dx, L"TranslateX");
            sb.Children().Append(dx);

            wuxma::DoubleAnimation sx;
            sx.From(0.7);
            sx.To(1.15);
            sx.Duration(cycleDur);
            sx.BeginTime(beginTime);
            sx.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());
            wuxma::Storyboard::SetTarget(sx, ct);
            wuxma::Storyboard::SetTargetProperty(sx, L"ScaleX");
            sb.Children().Append(sx);

            wuxma::DoubleAnimation sy;
            sy.From(0.7);
            sy.To(1.15);
            sy.Duration(cycleDur);
            sy.BeginTime(beginTime);
            sy.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());
            wuxma::Storyboard::SetTarget(sy, ct);
            wuxma::Storyboard::SetTargetProperty(sy, L"ScaleY");
            sb.Children().Append(sy);

            wuxma::DoubleAnimationUsingKeyFrames opKf;
            opKf.BeginTime(beginTime);
            opKf.RepeatBehavior(wuxma::RepeatBehaviorHelper::Forever());
            auto addKf = [&](int ms, double val) {
                wuxma::LinearDoubleKeyFrame kf;
                kf.KeyTime(wuxma::KeyTimeHelper::FromTimeSpan(std::chrono::milliseconds(ms)));
                kf.Value(val);
                opKf.KeyFrames().Append(kf);
            };
            addKf(0, 0.0);
            addKf(450, 0.95);
            addKf(1600, 0.75);
            addKf(2400, 0.0);
            wuxma::Storyboard::SetTarget(opKf, tb);
            wuxma::Storyboard::SetTargetProperty(opKf, L"Opacity");
            sb.Children().Append(opKf);
        }

        sp.Children().Append(animCanvas);

        wuxc::Button wakeBtn;
        wakeBtn.Content(winrt::box_value(L"Wake"));
        wakeBtn.MinWidth(96);
        wakeBtn.HorizontalAlignment(wux::HorizontalAlignment::Center);
        wakeBtn.Click([this](auto const &, auto const &) {
            if (m_displayView)
                m_displayView->TriggerLockButton();
        });
        sp.Children().Append(wakeBtn);

        m_sleepOverlay.Children().Append(sp);
        m_sleepStoryboard = sb;
        m_sleepStoryboard.Begin();
    }

    // Single-window NavigationView shell state
    muxc::NavigationView m_navView{nullptr};
    muxc::NavigationViewItem m_navAddDevice{nullptr};
    muxc::NavigationViewItem m_navStorage{nullptr};
    wuxc::Grid m_contentHost{nullptr};
    wuxc::Grid m_deviceContainer{nullptr};
    wuxc::Grid m_sectionPageHost{nullptr};
    wuxc::Grid m_stoppedOverlay{nullptr};
    wuxc::Grid m_sleepOverlay{nullptr};
    wuxma::Storyboard m_sleepStoryboard{nullptr};
    bool m_isDeviceSleeping = false;
    bool m_pendingNavIsSettings = false;
    std::string m_pendingNavTag;
    wuxc::TextBlock m_storageDevCount{nullptr};
    wuxc::Button m_copyDiagBtn{nullptr};
    MainSection m_activeSection = MainSection::Device;
    std::string m_lastSidebarSignature;
    std::string m_lastFooterSignature;
    std::string m_lastGuestAppsSignature;
    std::string m_lastGuestFilesSignature;
    std::string m_stoppedOverlayKey;
    wuxc::TextBlock m_stoppedTitleBlock{nullptr};
    wuxc::TextBlock m_stoppedSubBlock{nullptr};
    muxc::ProgressBar m_stoppedProgressBar{nullptr};
    bool m_stoppedProgressIndeterminate = false;
    int m_stoppedOverlayBuildCount = 0;
    int m_stoppedOverlayInPlaceCount = 0;
    std::wstring m_lastWindowTitle;
    std::wstring m_lastCardTitle;
    std::wstring m_lastCardStatus;
    int m_lastPowerTipState = -1;

    int m_batteryLevel = 100;
    bool m_isCharging = true;
    bool m_usbConnected = true;

    // Persistent per-device tool drafts (survive snapping / narrow mode!)
    std::string m_appsSearchDraft;
    std::string m_lastStoreSignature;
    bool m_appsTabIsInstalled = true;
    bool m_lastAgentAlive = false;
    std::vector<std::wstring> m_installedApps;
    std::vector<std::string> m_installedBundleIDs;
    std::string m_carrierDraft = "Carrier";
    std::string m_plmnDraft = "310260";
    std::string m_smsNumberDraft = "+15555550100";
    std::string m_smsMessageDraft;
    double m_lat = 37.3318;
    double m_lon = -122.0312;
    bool m_isWalkingGps = false;
    int m_networkMode = 0;
    std::string m_waybackDate = "2009-06-29";
    int32_t m_consoleSourceIdx = 0;
    std::string m_consoleFilter;
    std::wstring m_sessionLog;
    WinScreenRecorder m_recorder;
    std::chrono::steady_clock::time_point m_recordStartedAt{};
    wuxc::AppBarButton m_recordBtn{nullptr};
    bool m_dialogOpen = false;
    bool m_storeCompatibleOnly = false;
};
