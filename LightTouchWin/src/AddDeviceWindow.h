#pragma once
#include "pch.h"
#include "XamlApp.h"
#include "AppController.h"
#include "DeviceFrameArt.h"
#include "NativeDialogs.h"

// Dedicated top-level Add device dialog window (centered over invoking window, Windows HIG compliant)
class AddDeviceWindow {
  public:
    explicit AddDeviceWindow(AppController *app) : m_app(app) {}

    ~AddDeviceWindow() { Destroy(); }

    bool Create(HWND ownerHwnd, std::wstring const &initialIpsw = L"") {
        m_droppedIpswPath = initialIpsw;

        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.lpfnWndProc = &AddDeviceWindow::WndProc;
            wc.hInstance = m_app->Instance();
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.lpszClassName = L"LightTouchAddDeviceWindowClass";
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        UINT dpi = ownerHwnd ? GetDpiForWindow(ownerHwnd) : GetDpiForSystem();
        auto dip = [dpi](int v) { return MulDiv(v, static_cast<int>(dpi), 96); };
        int winW = dip(680);
        int winH = dip(520);

        // Multi-monitor-aware centering over the invoking window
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

        m_hwnd = CreateWindowExW(WS_EX_ACCEPTFILES, L"LightTouchAddDeviceWindowClass", L"Add device",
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

    void Activate(std::wstring const &newIpsw = L"") {
        if (!newIpsw.empty()) {
            m_droppedIpswPath = newIpsw;
            if (m_ipswBar) {
                m_ipswBar.Message(m_droppedIpswPath);
                m_ipswBar.IsOpen(true);
            }
        }
        if (!m_hwnd)
            return;
        if (IsIconic(m_hwnd))
            ShowWindow(m_hwnd, SW_RESTORE);
        ShowWindow(m_hwnd, SW_SHOW);
        BringWindowToTop(m_hwnd);
        SetForegroundWindow(m_hwnd);
    }

    void ApplyTheme() {
        if (!m_hwnd || !m_rootPage)
            return;
        ApplyTitleBarTheme(m_hwnd, IsThemeDark(m_app->Settings().themeMode));
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);
        if (m_detailPane) {
            m_detailPane.Background(ThemeBrush(L"LayerFillColorDefaultBrush"));
            m_detailPane.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        }
        if (m_sizeInfo) {
            m_sizeInfo.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        }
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
        AddDeviceWindow *self = nullptr;
        if (msg == WM_NCCREATE) {
            auto *cs = reinterpret_cast<CREATESTRUCTW *>(lParam);
            self = static_cast<AddDeviceWindow *>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->m_hwnd = hwnd;
        } else {
            self = reinterpret_cast<AddDeviceWindow *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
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
                    mmi->ptMinTrackSize.x = static_cast<LONG>(540 * dpi / 96);
                    mmi->ptMinTrackSize.y = static_cast<LONG>(420 * dpi / 96);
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
                case WM_DROPFILES: {
                    HDROP drop = reinterpret_cast<HDROP>(wParam);
                    wchar_t pathBuf[MAX_PATH]{};
                    if (DragQueryFileW(drop, 0, pathBuf, MAX_PATH) > 0) {
                        self->m_droppedIpswPath = pathBuf;
                        if (self->m_ipswBar) {
                            self->m_ipswBar.Message(self->m_droppedIpswPath);
                            self->m_ipswBar.IsOpen(true);
                        }
                    }
                    DragFinish(drop);
                    return 0;
                }
                case WM_DESTROY:
                    self->Destroy();
                    self->m_app->OnAddDeviceWindowClosed();
                    return 0;
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    wuxm::Brush ThemeBrush(wchar_t const *key) { return SemanticBrushForTheme(key, m_app->Settings().themeMode); }

    static std::wstring FormatDownloadSize(int64_t bytes) {
        if (bytes <= 0)
            return L"";
        double mb = static_cast<double>(bytes) / (1024.0 * 1024.0);
        wchar_t buf[128];
        if (mb >= 1024.0) {
            swprintf_s(buf, L"%.1f GB download", mb / 1024.0);
        } else {
            swprintf_s(buf, L"%.0f MB download", mb);
        }
        return buf;
    }

    int FindSelectedGroupIndex() const {
        if (!m_selectedGroupID.empty()) {
            for (size_t i = 0; i < m_catalogGroups.size(); ++i) {
                if (m_catalogGroups[i].id == m_selectedGroupID)
                    return static_cast<int>(i);
            }
        }
        return m_catalogGroups.empty() ? -1 : 0;
    }

    void BuildUI() {
        m_rootPage = wuxc::Page();
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);

        wuxc::Grid root;
        root.Padding(wux::ThicknessHelper::FromLengths(20, 16, 20, 20));
        root.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            if (e.Key() == winrt::Windows::System::VirtualKey::Escape ||
                (ctrl && e.Key() == winrt::Windows::System::VirtualKey::W)) {
                PostMessageW(m_hwnd, WM_CLOSE, 0, 0);
                e.Handled(true);
            }
        });

        wuxc::RowDefinition rBody, rFooter;
        rBody.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        rFooter.Height(wux::GridLengthHelper::Auto());
        root.RowDefinitions().Append(rBody);
        root.RowDefinitions().Append(rFooter);

        // Clean master-detail split: model list on base surface | layered details pane
        wuxc::Grid body;
        wuxc::ColumnDefinition cModels, cForm;
        cModels.Width(wux::GridLengthHelper::FromValueAndType(236, wux::GridUnitType::Pixel));
        cForm.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        body.ColumnDefinitions().Append(cModels);
        body.ColumnDefinitions().Append(cForm);

        // Left pane: device list + bottom "Show experimental" toggle (affects both device list & system versions)
        wuxc::Grid leftPane;
        leftPane.Margin(wux::ThicknessHelper::FromLengths(0, 0, 12, 0));
        wuxc::RowDefinition rList, rExp;
        rList.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        rExp.Height(wux::GridLengthHelper::Auto());
        leftPane.RowDefinitions().Append(rList);
        leftPane.RowDefinitions().Append(rExp);

        m_modelList = wuxc::ListView();
        m_modelList.SelectionMode(wuxc::ListViewSelectionMode::Single);
        m_modelList.ItemContainerTransitions().Clear();
        m_modelList.SelectionChanged([this](auto const &, auto const &) {
            if (m_suppressModelSync)
                return;
            int idx = m_modelList.SelectedIndex();
            if (idx < 0 || idx >= static_cast<int>(m_catalogGroups.size()))
                return;
            if (m_catalogGroups[idx].id != m_selectedGroupID) {
                m_selectedGroupID = m_catalogGroups[idx].id;
                m_selectedEntryID.clear();
                m_userEditedName = false;
                m_customNameDraft.clear();
            }
            PopulateDetailsForSelectedGroup();
        });
        wuxc::Grid::SetRow(m_modelList, 0);
        leftPane.Children().Append(m_modelList);

        wuxc::Border expFooter;
        expFooter.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        expFooter.BorderThickness(wux::ThicknessHelper::FromLengths(0, 1, 0, 0));
        expFooter.Padding(wux::ThicknessHelper::FromLengths(4, 10, 4, 0));
        expFooter.Margin(wux::ThicknessHelper::FromLengths(0, 8, 0, 0));

        wuxc::CheckBox expCheck;
        expCheck.Content(winrt::box_value(L"Show experimental"));
        expCheck.IsChecked(m_showExperimental);
        expCheck.Click([this, expCheck](auto const &, auto const &) {
            m_showExperimental = expCheck.IsChecked() && expCheck.IsChecked().Value();
            RefreshCatalogInPlace();
        });
        expFooter.Child(expCheck);
        wuxc::Grid::SetRow(expFooter, 1);
        leftPane.Children().Append(expFooter);

        body.Children().Append(leftPane);

        m_detailPane = wuxc::Border();
        m_detailPane.Background(ThemeBrush(L"LayerFillColorDefaultBrush"));
        m_detailPane.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
        m_detailPane.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
        m_detailPane.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(8));

        wuxc::ScrollViewer detailScroll;
        detailScroll.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);
        detailScroll.Padding(wux::ThicknessHelper::FromUniformLength(20));

        wuxc::StackPanel form;
        form.Spacing(12);

        m_modelHeading = wuxc::TextBlock();
        ApplyTextStyle(m_modelHeading, L"SubtitleTextBlockStyle");
        m_modelHeading.TextWrapping(wux::TextWrapping::Wrap);
        form.Children().Append(m_modelHeading);

        m_verCombo = wuxc::ComboBox();
        m_verCombo.Header(winrt::box_value(L"System version"));
        SetAccessKey(m_verCombo, L"V");
        m_verCombo.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        m_verCombo.SelectionChanged([this](auto const &, auto const &) {
            if (m_suppressModelSync)
                return;
            UpdateVersionDetails();
        });
        form.Children().Append(m_verCombo);

        m_nameBox = wuxc::TextBox();
        m_nameBox.Header(winrt::box_value(L"Device name"));
        SetAccessKey(m_nameBox, L"N");
        m_nameBox.TextChanged([this](auto const &, auto const &) {
            if (!m_suppressNameEdit) {
                m_userEditedName = true;
                m_customNameDraft = WideToUtf8(m_nameBox.Text());
            }
        });
        // Enter submits only from the text field (never hijacks Cancel / CheckBox / ComboBox)
        m_nameBox.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            if (e.Key() == winrt::Windows::System::VirtualKey::Enter) {
                CommitCreate();
                e.Handled(true);
            }
        });
        form.Children().Append(m_nameBox);

        m_sizeInfo = wuxc::TextBlock();
        ApplyTextStyle(m_sizeInfo, L"CaptionTextBlockStyle");
        m_sizeInfo.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        form.Children().Append(m_sizeInfo);

        m_featuresInfo = wuxc::TextBlock();
        ApplyTextStyle(m_featuresInfo, L"CaptionTextBlockStyle");
        m_featuresInfo.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        m_featuresInfo.TextWrapping(wux::TextWrapping::Wrap);
        form.Children().Append(m_featuresInfo);

        m_ipswBar = muxc::InfoBar();
        m_ipswBar.Severity(muxc::InfoBarSeverity::Informational);
        m_ipswBar.Title(L"Local firmware");
        m_ipswBar.Message(m_droppedIpswPath);
        m_ipswBar.IsOpen(!m_droppedIpswPath.empty());
        m_ipswBar.Closed([this](auto const &, auto const &) {
            m_droppedIpswPath.clear();
            UpdateVersionDetails();
        });
        form.Children().Append(m_ipswBar);

        detailScroll.Content(form);
        m_detailPane.Child(detailScroll);
        wuxc::Grid::SetColumn(m_detailPane, 1);
        body.Children().Append(m_detailPane);

        // Dialog footer: Choose IPSW... on left; uniform 112ep Create device + Cancel on right
        wuxc::Grid footer;
        footer.Margin(wux::ThicknessHelper::FromLengths(0, 16, 0, 0));
        wuxc::ColumnDefinition cfLeft, cfRight;
        cfLeft.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cfRight.Width(wux::GridLengthHelper::Auto());
        footer.ColumnDefinitions().Append(cfLeft);
        footer.ColumnDefinitions().Append(cfRight);

        wuxc::Button chooseIpswBtn;
        chooseIpswBtn.Content(winrt::box_value(L"Choose IPSW…"));
        SetAccessKey(chooseIpswBtn, L"I");
        chooseIpswBtn.Click([this](auto const &, auto const &) {
            auto picked = NativeDialogs::PickFileOpen(m_hwnd, L"Choose Apple Firmware (IPSW)",
                                                      L"Apple Firmware (*.ipsw)", L"*.ipsw");
            if (picked) {
                m_droppedIpswPath = *picked;
                if (m_ipswBar) {
                    m_ipswBar.Message(m_droppedIpswPath);
                    m_ipswBar.IsOpen(true);
                }
                UpdateVersionDetails();
            }
        });
        footer.Children().Append(chooseIpswBtn);

        m_createBtn = wuxc::Button();
        m_createBtn.Content(winrt::box_value(L"Add device"));
        m_createBtn.MinWidth(112);
        ApplyControlStyle(m_createBtn, L"AccentButtonStyle");
        m_createBtn.Click([this](auto const &, auto const &) { CommitCreate(); });

        wuxc::Grid::SetColumn(m_createBtn, 1);
        footer.Children().Append(m_createBtn);

        wuxc::Grid::SetRow(body, 0);
        wuxc::Grid::SetRow(footer, 1);
        root.Children().Append(body);
        root.Children().Append(footer);
        m_rootPage.Content(root);

        RefreshCatalogInPlace();
    }

    void RefreshCatalogInPlace() {
        m_catalogGroups = m_app->Bridge().GetCatalog(m_showExperimental);
        if (m_catalogGroups.empty()) {
            CatalogGroupRecord g1{"n90ap",
                                  "iPhone 4",
                                  "iPhone3,1",
                                  {{"n90ap-10B329", "n90ap", "10B329", "iOS 6.1.3", 950000000, false, false, ""}}};
            CatalogGroupRecord g2{"n72ap",
                                  "iPod touch (2nd generation)",
                                  "iPod2,1",
                                  {{"n72ap-7E18", "n72ap", "7E18", "iPhone OS 3.1.3", 250000000, false, true, ""}}};
            CatalogGroupRecord g3{"k48ap",
                                  "iPad",
                                  "iPad1,1",
                                  {{"k48ap-7B500", "k48ap", "7B500", "iOS 3.2", 470000000, false, false, ""}}};
            m_catalogGroups = {g1, g2, g3};
        }

        m_suppressModelSync = true;
        m_modelList.Items().Clear();
        for (auto const &g : m_catalogGroups) {
            wuxc::ListViewItem item;
            item.HorizontalContentAlignment(wux::HorizontalAlignment::Stretch);
            wuxc::Grid row;
            wuxc::ColumnDefinition cImg, cTxt;
            cImg.Width(wux::GridLengthHelper::Auto());
            cTxt.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            row.ColumnDefinitions().Append(cImg);
            row.ColumnDefinitions().Append(cTxt);
            row.Padding(wux::ThicknessHelper::FromLengths(4, 4, 4, 4));

            auto img = MakeThumbImage(DeviceFrameArt::ThumbPathForProductType(g.productType), 24, 32);
            img.Margin(wux::ThicknessHelper::FromLengths(0, 0, 12, 0));
            img.VerticalAlignment(wux::VerticalAlignment::Center);
            row.Children().Append(img);

            wuxc::TextBlock tb;
            tb.Text(Utf8ToWide(g.name));
            ApplyTextStyle(tb, L"BodyTextBlockStyle");
            tb.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            tb.VerticalAlignment(wux::VerticalAlignment::Center);
            wuxc::Grid::SetColumn(tb, 1);
            row.Children().Append(tb);

            item.Content(row);
            m_modelList.Items().Append(item);
        }

        // Preserve selection by stable group ID (not index!) when toggling experimental builds
        int idx = FindSelectedGroupIndex();
        if (idx >= 0) {
            m_selectedGroupID = m_catalogGroups[idx].id;
            m_modelList.SelectedIndex(idx);
            m_modelList.ScrollIntoView(m_modelList.Items().GetAt(idx));
        }
        m_suppressModelSync = false;

        PopulateDetailsForSelectedGroup();
    }

    void PopulateDetailsForSelectedGroup() {
        int groupIdx = FindSelectedGroupIndex();
        if (groupIdx < 0)
            return;
        auto const &g = m_catalogGroups[groupIdx];

        if (m_modelHeading)
            m_modelHeading.Text(Utf8ToWide(g.name));

        m_suppressNameEdit = true;
        if (m_nameBox) {
            m_nameBox.Text(Utf8ToWide(m_userEditedName && !m_customNameDraft.empty() ? m_customNameDraft : g.name));
        }
        m_suppressNameEdit = false;

        m_suppressModelSync = true;
        m_verCombo.Items().Clear();
        int targetVerIdx = 0;
        for (size_t i = 0; i < g.entries.size(); ++i) {
            auto const &e = g.entries[i];
            if (!m_selectedEntryID.empty() && e.id == m_selectedEntryID) {
                targetVerIdx = static_cast<int>(i);
            }
            std::string label = e.version + " (" + e.build + ")";
            m_verCombo.Items().Append(winrt::box_value(Utf8ToWide(label)));
        }
        if (!g.entries.empty()) {
            m_verCombo.SelectedIndex(targetVerIdx);
            m_selectedEntryID = g.entries[targetVerIdx].id;
        }
        m_suppressModelSync = false;

        UpdateVersionDetails();
    }

    void UpdateVersionDetails() {
        int groupIdx = FindSelectedGroupIndex();
        if (groupIdx < 0)
            return;
        auto const &g = m_catalogGroups[groupIdx];
        int verIdx = m_verCombo ? std::max(0, m_verCombo.SelectedIndex()) : 0;
        if (verIdx < 0 || verIdx >= static_cast<int>(g.entries.size()))
            return;
        auto const &entry = g.entries[verIdx];
        m_selectedEntryID = entry.id;

        std::wstring info = FormatDownloadSize(entry.downloadBytes);
        if (entry.isAdded && m_droppedIpswPath.empty()) {
            info = info.empty() ? L"Already added" : (info + L" · Already added");
        }
        if (m_sizeInfo)
            m_sizeInfo.Text(info);
        if (m_featuresInfo) {
            m_featuresInfo.Text(
                entry.featuresSummary.empty() ? L"" : (L"Capabilities: " + Utf8ToWide(entry.featuresSummary)));
            m_featuresInfo.Visibility(entry.featuresSummary.empty() ? wux::Visibility::Collapsed
                                                                    : wux::Visibility::Visible);
        }
        if (m_createBtn)
            m_createBtn.IsEnabled(!entry.isAdded || !m_droppedIpswPath.empty());
    }

    void CommitCreate() {
        int groupIdx = FindSelectedGroupIndex();
        if (groupIdx < 0)
            return;
        auto const &g = m_catalogGroups[groupIdx];
        int vIdx = m_verCombo ? std::max(0, m_verCombo.SelectedIndex()) : 0;
        if (vIdx < 0 || vIdx >= static_cast<int>(g.entries.size()))
            return;
        auto const &entry = g.entries[vIdx];
        if (entry.isAdded && m_droppedIpswPath.empty())
            return;

        std::string customName = m_nameBox ? WideToUtf8(m_nameBox.Text()) : g.name;
        // Trim whitespace
        size_t start = customName.find_first_not_of(" \t\r\n");
        size_t end = customName.find_last_not_of(" \t\r\n");
        customName = (start == std::string::npos) ? g.name : customName.substr(start, end - start + 1);

        if (!m_droppedIpswPath.empty()) {
            m_app->ImportIPSW(WideToUtf8(m_droppedIpswPath));
        } else if (m_app->Bridge().AddDevice(entry.id, customName)) {
            m_app->StartPreparationJob(entry.id, customName);
            m_app->OpenOrActivateDevice(entry.id, false);
        }
        PostMessageW(m_hwnd, WM_CLOSE, 0, 0);
    }

    AppController *m_app = nullptr;
    HWND m_hwnd = nullptr;
    HWND m_islandHwnd = nullptr;
    wuxh::DesktopWindowXamlSource m_xamlSource{nullptr};
    wuxc::Page m_rootPage{nullptr};
    wuxc::ListView m_modelList{nullptr};
    wuxc::Border m_detailPane{nullptr};
    wuxc::TextBlock m_modelHeading{nullptr};
    wuxc::ComboBox m_verCombo{nullptr};
    wuxc::TextBox m_nameBox{nullptr};
    wuxc::TextBlock m_sizeInfo{nullptr};
    wuxc::TextBlock m_featuresInfo{nullptr};
    muxc::InfoBar m_ipswBar{nullptr};
    wuxc::Button m_createBtn{nullptr};

    std::vector<CatalogGroupRecord> m_catalogGroups;
    std::string m_selectedGroupID;
    std::string m_selectedEntryID;
    bool m_showExperimental = false;
    bool m_userEditedName = false;
    bool m_suppressNameEdit = false;
    bool m_suppressModelSync = false;
    std::string m_customNameDraft;
    std::wstring m_droppedIpswPath;
};
