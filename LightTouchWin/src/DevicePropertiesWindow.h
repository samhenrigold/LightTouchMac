#pragma once
#include "pch.h"
#include "XamlApp.h"
#include "AppController.h"
#include "DeviceFrameArt.h"
#include "NativeDialogs.h"

// Native Windows 11 modeless Properties window (Alt+Enter / Properties), matching File Explorer semantics
class DevicePropertiesWindow {
  public:
    DevicePropertiesWindow(AppController *app, DeviceRecord device) : m_app(app), m_device(std::move(device)) {}

    ~DevicePropertiesWindow() { Destroy(); }

    bool Create(HWND ownerHwnd) {
        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.lpfnWndProc = &DevicePropertiesWindow::WndProc;
            wc.hInstance = m_app->Instance();
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.lpszClassName = L"LightTouchDevicePropertiesWindowClass";
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        UINT dpi = ownerHwnd ? GetDpiForWindow(ownerHwnd) : GetDpiForSystem();
        auto dip = [dpi](int v) { return MulDiv(v, static_cast<int>(dpi), 96); };
        int winW = dip(468);
        int winH = dip(440);

        HMONITOR mon = ownerHwnd ? MonitorFromWindow(ownerHwnd, MONITOR_DEFAULTTONEAREST)
                                 : MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY);
        MONITORINFO mi{sizeof(mi)};
        RECT wa{};
        if (GetMonitorInfoW(mon, &mi)) {
            wa = mi.rcWork;
        } else {
            SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        }

        RECT refRect = wa;
        if (ownerHwnd && IsWindow(ownerHwnd) && !IsIconic(ownerHwnd)) {
            GetWindowRect(ownerHwnd, &refRect);
        }
        int maxX = std::max<int>(wa.left, wa.right - winW);
        int maxY = std::max<int>(wa.top, wa.bottom - winH);
        int winX = std::clamp<int>(refRect.left + ((refRect.right - refRect.left) - winW) / 2, wa.left, maxX);
        int winY = std::clamp<int>(refRect.top + ((refRect.bottom - refRect.top) - winH) / 2, wa.top, maxY);

        std::wstring title = Utf8ToWide(m_device.displayName) + L" Properties";
        m_hwnd = CreateWindowExW(0, L"LightTouchDevicePropertiesWindowClass", title.c_str(),
                                 WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME, winX, winY, winW, winH,
                                 ownerHwnd, nullptr, m_app->Instance(), this);
        if (!m_hwnd)
            return false;

        ApplyWindowIcons(m_hwnd);
        ApplyTitleBarTheme(m_hwnd, IsThemeDark(m_app->Settings().themeMode));

        m_xamlSource = wuxh::DesktopWindowXamlSource();
        auto interop = m_xamlSource.as<IDesktopWindowXamlSourceNative>();
        winrt::check_hresult(interop->AttachToWindow(m_hwnd));
        winrt::check_hresult(interop->get_WindowHandle(&m_islandHwnd));
        m_app->RegisterXamlSource(m_hwnd, m_xamlSource);

        BuildUI();
        m_xamlSource.Content(m_rootPage);

        RECT rc{};
        GetClientRect(m_hwnd, &rc);
        SetWindowPos(m_islandHwnd, nullptr, 0, 0, rc.right - rc.left, rc.bottom - rc.top, SWP_SHOWWINDOW);
        ShowWindow(m_hwnd, SW_SHOWNORMAL);
        BringWindowToTop(m_hwnd);
        SetForegroundWindow(m_hwnd);
        UpdateWindow(m_hwnd);
        return true;
    }

    void Activate() {
        if (!m_hwnd)
            return;
        if (IsIconic(m_hwnd))
            ShowWindow(m_hwnd, SW_RESTORE);
        ShowWindow(m_hwnd, SW_SHOW);
        BringWindowToTop(m_hwnd);
        SetForegroundWindow(m_hwnd);
    }

    void UpdateDevice(DeviceRecord const &fresh) {
        m_device = fresh;
        if (m_hwnd) {
            std::wstring title = Utf8ToWide(m_device.displayName) + L" Properties";
            SetWindowTextW(m_hwnd, title.c_str());
        }
        SyncFields();
    }

    void ApplyTheme() {
        if (!m_hwnd || !m_rootPage)
            return;
        ApplyTitleBarTheme(m_hwnd, IsThemeDark(m_app->Settings().themeMode));
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);
        if (m_infoCard) {
            m_infoCard.Background(ThemeBrush(L"CardBackgroundFillColorDefaultBrush"));
            m_infoCard.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        }
        for (auto &k : m_keyLabels) {
            if (k)
                k.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        }
        if (m_subTitle)
            m_subTitle.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        if (m_runDot)
            m_runDot.Fill(ThemeBrush(L"SystemFillColorSuccessBrush"));
    }

    HWND Handle() const { return m_hwnd; }

    void Destroy() {
        if (m_hwnd)
            m_app->UnregisterXamlSource(m_hwnd);
        if (m_xamlSource) {
            m_xamlSource.Close();
            m_xamlSource = nullptr;
        }
        m_hwnd = nullptr;
        m_islandHwnd = nullptr;
    }

  private:
    static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        DevicePropertiesWindow *self = nullptr;
        if (msg == WM_NCCREATE) {
            auto *cs = reinterpret_cast<CREATESTRUCTW *>(lParam);
            self = static_cast<DevicePropertiesWindow *>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->m_hwnd = hwnd;
        } else {
            self = reinterpret_cast<DevicePropertiesWindow *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }

        if (self) {
            switch (msg) {
                case WM_ERASEBKGND:
                    return HandleThemeEraseBkgnd(hwnd, reinterpret_cast<HDC>(wParam),
                                                 IsThemeDark(self->m_app->Settings().themeMode));
                case WM_DPICHANGED:
                    return HandleDpiChanged(hwnd, lParam);
                case WM_SETFOCUS:
                    if (self->m_islandHwnd)
                        SetFocus(self->m_islandHwnd);
                    return 0;
                case WM_GETMINMAXINFO: {
                    auto *mmi = reinterpret_cast<MINMAXINFO *>(lParam);
                    UINT dpi = GetDpiForWindow(hwnd);
                    mmi->ptMinTrackSize.x = static_cast<LONG>(400 * dpi / 96);
                    mmi->ptMinTrackSize.y = static_cast<LONG>(380 * dpi / 96);
                    return 0;
                }
                case WM_SETTINGCHANGE:
                    if (lParam && _wcsicmp(reinterpret_cast<wchar_t const *>(lParam), L"ImmersiveColorSet") == 0 &&
                        self->m_app->Settings().themeMode == AppThemeMode::System) {
                        self->m_app->ApplyThemeToAllWindows();
                    }
                    return 0;
                case WM_SIZE:
                    if (self->m_islandHwnd) {
                        SetWindowPos(self->m_islandHwnd, nullptr, 0, 0, LOWORD(lParam), HIWORD(lParam),
                                     SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOZORDER);
                    }
                    return 0;
                case WM_DESTROY: {
                    std::string id = self->m_device.id;
                    self->Destroy();
                    self->m_app->OnDevicePropertiesWindowClosed(id);
                    return 0;
                }
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    wuxm::Brush ThemeBrush(wchar_t const *key) { return SemanticBrushForTheme(key, m_app->Settings().themeMode); }

    std::wstring DeviceFolderPath() const {
        return L"C:\\Users\\shg\\Developer\\LightTouchWindows\\State\\library\\" + Utf8ToWide(m_device.id);
    }

    void BuildUI() {
        m_rootPage = wuxc::Page();
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);

        wuxc::Grid root;
        root.Padding(wux::ThicknessHelper::FromLengths(20, 18, 20, 20));
        root.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            if (e.Key() == winrt::Windows::System::VirtualKey::Escape ||
                (ctrl && e.Key() == winrt::Windows::System::VirtualKey::W)) {
                PostMessageW(m_hwnd, WM_CLOSE, 0, 0);
                e.Handled(true);
            }
        });

        wuxc::RowDefinition rHeader, rBody, rFooter;
        rHeader.Height(wux::GridLengthHelper::Auto());
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        rFooter.Height(wux::GridLengthHelper::Auto());
        root.RowDefinitions().Append(rHeader);
        root.RowDefinitions().Append(rBody);
        root.RowDefinitions().Append(rFooter);

        // Header: hardware thumbnail + device name + model/OS subtitle
        wuxc::Grid header;
        header.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 16));
        wuxc::ColumnDefinition hcIcon, hcText, hcStatus;
        hcIcon.Width(wux::GridLengthHelper::Auto());
        hcText.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        hcStatus.Width(wux::GridLengthHelper::Auto());
        header.ColumnDefinitions().Append(hcIcon);
        header.ColumnDefinitions().Append(hcText);
        header.ColumnDefinitions().Append(hcStatus);

        auto thumb = MakeThumbImage(DeviceFrameArt::ThumbPathForBoard(m_device.board), 36, 46);
        thumb.Margin(wux::ThicknessHelper::FromLengths(0, 0, 14, 0));
        thumb.VerticalAlignment(wux::VerticalAlignment::Center);
        header.Children().Append(thumb);

        wuxc::StackPanel titleCol;
        titleCol.VerticalAlignment(wux::VerticalAlignment::Center);
        titleCol.Spacing(2);
        m_nameTitle = wuxc::TextBlock();
        ApplyTextStyle(m_nameTitle, L"SubtitleTextBlockStyle");
        m_nameTitle.TextTrimming(wux::TextTrimming::CharacterEllipsis);
        m_subTitle = wuxc::TextBlock();
        ApplyTextStyle(m_subTitle, L"CaptionTextBlockStyle");
        m_subTitle.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        titleCol.Children().Append(m_nameTitle);
        titleCol.Children().Append(m_subTitle);
        wuxc::Grid::SetColumn(titleCol, 1);
        header.Children().Append(titleCol);

        wuxc::StackPanel statusPill;
        statusPill.Orientation(wuxc::Orientation::Horizontal);
        statusPill.Spacing(6);
        statusPill.VerticalAlignment(wux::VerticalAlignment::Center);
        m_runDot = wuxs::Ellipse();
        m_runDot.Width(8);
        m_runDot.Height(8);
        m_runDot.Fill(ThemeBrush(L"SystemFillColorSuccessBrush"));
        m_headerStatus = wuxc::TextBlock();
        ApplyTextStyle(m_headerStatus, L"BodyTextBlockStyle");
        statusPill.Children().Append(m_runDot);
        statusPill.Children().Append(m_headerStatus);
        wuxc::Grid::SetColumn(statusPill, 2);
        header.Children().Append(statusPill);

        root.Children().Append(header);

        // Body: scrollable properties card
        wuxc::ScrollViewer sv;
        sv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

        m_infoCard = wuxc::Border();
        m_infoCard.Background(ThemeBrush(L"CardBackgroundFillColorDefaultBrush"));
        m_infoCard.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        m_infoCard.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
        m_infoCard.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(8));
        m_infoCard.Padding(wux::ThicknessHelper::FromUniformLength(16));
        m_infoCard.VerticalAlignment(wux::VerticalAlignment::Top);

        wuxc::StackPanel rows;
        rows.Spacing(10);
        auto addRow = [&](wchar_t const *k) {
            wuxc::Grid r;
            wuxc::ColumnDefinition c1, c2;
            c1.Width(wux::GridLengthHelper::FromValueAndType(104, wux::GridUnitType::Pixel));
            c2.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            r.ColumnDefinitions().Append(c1);
            r.ColumnDefinitions().Append(c2);
            wuxc::TextBlock tk;
            tk.Text(k);
            tk.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            m_keyLabels.push_back(tk);
            wuxc::TextBlock tv;
            tv.IsTextSelectionEnabled(true);
            tv.TextWrapping(wux::TextWrapping::Wrap);
            wuxc::Grid::SetColumn(tv, 1);
            r.Children().Append(tk);
            r.Children().Append(tv);
            rows.Children().Append(r);
            return tv;
        };
        m_valId = addRow(L"Device ID");
        m_valModel = addRow(L"Model");
        m_valSystem = addRow(L"System");
        m_valDisplay = addRow(L"Display");
        m_valStatus = addRow(L"Status");
        m_valLocation = addRow(L"Location");

        m_infoCard.Child(rows);
        sv.Content(m_infoCard);
        wuxc::Grid::SetRow(sv, 1);
        root.Children().Append(sv);

        // Footer: Open, Shut down, Open folder on left; Close on right
        wuxc::Grid footer;
        footer.Margin(wux::ThicknessHelper::FromLengths(0, 16, 0, 0));
        wuxc::ColumnDefinition fcL, fcR;
        fcL.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        fcR.Width(wux::GridLengthHelper::Auto());
        footer.ColumnDefinitions().Append(fcL);
        footer.ColumnDefinitions().Append(fcR);

        wuxc::StackPanel leftBtns;
        leftBtns.Orientation(wuxc::Orientation::Horizontal);
        leftBtns.Spacing(8);

        wuxc::Button openBtn;
        openBtn.Content(winrt::box_value(L"Open"));
        ApplyControlStyle(openBtn, L"AccentButtonStyle");
        openBtn.Click([this](auto const &, auto const &) { m_app->OpenOrActivateDevice(m_device.id, true); });
        leftBtns.Children().Append(openBtn);

        m_shutBtn = wuxc::Button();
        m_shutBtn.Content(winrt::box_value(L"Shut down"));
        m_shutBtn.Click([this](auto const &, auto const &) { m_app->ShutDownDevice(m_device.id); });
        leftBtns.Children().Append(m_shutBtn);

        wuxc::Button folderBtn;
        folderBtn.Content(winrt::box_value(L"Open folder"));
        folderBtn.Click(
            [this](auto const &, auto const &) { NativeDialogs::OpenFolderInExplorer(DeviceFolderPath()); });
        leftBtns.Children().Append(folderBtn);
        footer.Children().Append(leftBtns);

        wuxc::Button closeBtn;
        closeBtn.Content(winrt::box_value(L"Close"));
        closeBtn.MinWidth(84);
        closeBtn.Click([this](auto const &, auto const &) { PostMessageW(m_hwnd, WM_CLOSE, 0, 0); });
        wuxc::Grid::SetColumn(closeBtn, 1);
        footer.Children().Append(closeBtn);

        wuxc::Grid::SetRow(footer, 2);
        root.Children().Append(footer);

        m_rootPage.Content(root);
        SyncFields();
    }

    void SyncFields() {
        bool running = (m_device.status == "Running");
        if (m_nameTitle)
            m_nameTitle.Text(Utf8ToWide(m_device.displayName));
        if (m_subTitle)
            m_subTitle.Text(Utf8ToWide(m_device.modelName + " · " + m_device.osVersion));
        if (m_runDot)
            m_runDot.Visibility(running ? wux::Visibility::Visible : wux::Visibility::Collapsed);
        if (m_headerStatus)
            m_headerStatus.Text(Utf8ToWide(m_device.status));
        if (m_valId)
            m_valId.Text(Utf8ToWide(m_device.id));
        if (m_valModel)
            m_valModel.Text(Utf8ToWide(m_device.modelName + " (" + m_device.board + ")"));
        if (m_valSystem)
            m_valSystem.Text(Utf8ToWide(m_device.osVersion + " (" + m_device.build + ")"));
        if (m_valDisplay)
            m_valDisplay.Text(
                Utf8ToWide(std::to_string(m_device.screenWidth) + " × " + std::to_string(m_device.screenHeight)));
        if (m_valStatus)
            m_valStatus.Text(Utf8ToWide(m_device.status));
        if (m_valLocation)
            m_valLocation.Text(DeviceFolderPath());
        if (m_shutBtn)
            m_shutBtn.IsEnabled(running);
    }

    AppController *m_app = nullptr;
    DeviceRecord m_device;
    HWND m_hwnd = nullptr;
    HWND m_islandHwnd = nullptr;
    wuxh::DesktopWindowXamlSource m_xamlSource{nullptr};

    wuxc::Page m_rootPage{nullptr};
    wuxc::TextBlock m_nameTitle{nullptr};
    wuxc::TextBlock m_subTitle{nullptr};
    wuxs::Ellipse m_runDot{nullptr};
    wuxc::TextBlock m_headerStatus{nullptr};
    wuxc::Border m_infoCard{nullptr};
    std::vector<wuxc::TextBlock> m_keyLabels;
    wuxc::TextBlock m_valId{nullptr};
    wuxc::TextBlock m_valModel{nullptr};
    wuxc::TextBlock m_valSystem{nullptr};
    wuxc::TextBlock m_valDisplay{nullptr};
    wuxc::TextBlock m_valStatus{nullptr};
    wuxc::TextBlock m_valLocation{nullptr};
    wuxc::Button m_shutBtn{nullptr};
};
