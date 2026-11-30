#pragma once
#include "pch.h"
#include <winrt/Windows.UI.Xaml.Media.Animation.h>
#include "XamlApp.h"
#include "AppController.h"
#include "DeviceFrameArt.h"
#include "NativeDialogs.h"

class DevicesWindow {
  public:
    enum class Page { Collection, Storage, Settings };

    explicit DevicesWindow(AppController *app) : m_app(app) {}

    ~DevicesWindow() { Destroy(); }

    bool Create() {
        static bool classRegistered = false;
        if (!classRegistered) {
            WNDCLASSEXW wc{};
            wc.cbSize = sizeof(wc);
            wc.lpfnWndProc = &DevicesWindow::WndProc;
            wc.hInstance = m_app->Instance();
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.lpszClassName = L"LightTouchDevicesWindowClass";
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        UINT dpi = GetDpiForSystem();
        auto dip = [dpi](int v) { return MulDiv(v, static_cast<int>(dpi), 96); };
        RECT wa{};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
        int winW = std::min(dip(840), static_cast<int>((wa.right - wa.left) * 0.50));
        int winH = std::min(dip(680), static_cast<int>((wa.bottom - wa.top) * 0.84));
        int winX = wa.left + dip(20);
        int winY = wa.top + ((wa.bottom - wa.top) - winH) / 2;

        m_hwnd =
            CreateWindowExW(WS_EX_ACCEPTFILES, L"LightTouchDevicesWindowClass", L"Light Touch", WS_OVERLAPPEDWINDOW,
                            winX, winY, winW, winH, nullptr, nullptr, m_app->Instance(), this);
        if (!m_hwnd)
            return false;

        ApplyWindowIcons(m_hwnd);
        ApplyTitleBarTheme(m_hwnd, IsThemeDark(m_app->Settings().themeMode));

        m_xamlSource = wuxh::DesktopWindowXamlSource();
        auto interop = m_xamlSource.as<IDesktopWindowXamlSourceNative>();
        winrt::check_hresult(interop->AttachToWindow(m_hwnd));
        winrt::check_hresult(interop->get_WindowHandle(&m_islandHwnd));
        m_app->RegisterXamlSource(m_hwnd, m_xamlSource);

        BuildRootUI();
        m_xamlSource.Content(m_rootPage);

        RECT rc{};
        GetClientRect(m_hwnd, &rc);
        SetWindowPos(m_islandHwnd, nullptr, 0, 0, rc.right - rc.left, rc.bottom - rc.top, SWP_SHOWWINDOW);
        ShowWindow(m_hwnd, SW_SHOWNORMAL);
        SetForegroundWindow(m_hwnd);
        UpdateWindow(m_hwnd);

        SetTimer(m_hwnd, kPrepTimerId, 250, nullptr);
        return true;
    }

    void Activate() {
        if (!m_hwnd)
            return;
        if (IsIconic(m_hwnd))
            ShowWindow(m_hwnd, SW_RESTORE);
        ShowWindow(m_hwnd, SW_SHOW);
        SetForegroundWindow(m_hwnd);
    }

    void NavigateTo(Page p) {
        if (m_currentPage == p && m_pageHost && m_pageHost.Children().Size() > 0)
            return;
        m_currentPage = p;
        m_lastListSignature.clear();
        SyncNavSelection();
        RebuildActivePage();
    }

    void RefreshFromModel() {
        if (!m_rootPage)
            return;
        if (m_currentPage == Page::Collection) {
            SyncDeviceList();
        } else if (m_currentPage == Page::Storage && m_storageDevCount) {
            m_storageDevCount.Text(FormatDeviceCount(m_app->Devices().size()));
        }
    }

    void ApplyTheme() {
        if (!m_hwnd || !m_rootPage)
            return;
        bool dark = IsThemeDark(m_app->Settings().themeMode);
        ApplyTitleBarTheme(m_hwnd, dark);
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);
        m_lastListSignature.clear();
        RebuildActivePage();
    }

    HWND Handle() const { return m_hwnd; }

    void Destroy() {
        if (m_hwnd) {
            KillTimer(m_hwnd, kPrepTimerId);
            KillTimer(m_hwnd, kCopiedTimerId);
            NativeDialogs::SetTaskbarProgress(m_hwnd, TBPF_NOPROGRESS);
            m_app->UnregisterXamlSource(m_hwnd);
        }
        if (m_xamlSource) {
            m_xamlSource.Close();
            m_xamlSource = nullptr;
        }
        m_hwnd = nullptr;
        m_islandHwnd = nullptr;
    }

  private:
    static constexpr UINT_PTR kPrepTimerId = 101;
    static constexpr UINT_PTR kCopiedTimerId = 102;
    static constexpr UINT kMsgOpenSelected = WM_APP + 11;

    struct RowVisuals {
        std::string deviceID;
        wuxc::ListViewItem lvi{nullptr};
        wuxc::TextBlock nameBlock{nullptr};
        wuxc::TextBox editBox{nullptr};
        wuxs::Ellipse runDot{nullptr};
        wuxc::TextBlock statusText{nullptr};
        wuxc::TextBlock prepPhaseText{nullptr};
        muxc::ProgressBar prepBar{nullptr};
        wuxc::MenuFlyoutItem shutDownMenuItem{nullptr};
    };

    static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
        DevicesWindow *self = nullptr;
        if (msg == WM_NCCREATE) {
            auto *cs = reinterpret_cast<CREATESTRUCTW *>(lParam);
            self = static_cast<DevicesWindow *>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
            self->m_hwnd = hwnd;
            self->m_app->SetNotifyHwnd(hwnd);
        } else {
            self = reinterpret_cast<DevicesWindow *>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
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
                    mmi->ptMinTrackSize.x = static_cast<LONG>(330 * dpi / 96);
                    mmi->ptMinTrackSize.y = static_cast<LONG>(420 * dpi / 96);
                    return 0;
                }
                case WM_SIZE:
                    if (self->m_islandHwnd) {
                        SetWindowPos(self->m_islandHwnd, nullptr, 0, 0, LOWORD(lParam), HIWORD(lParam),
                                     SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOZORDER);
                    }
                    return 0;
                case kMsgOpenSelected:
                    self->OpenSelectedDevice();
                    return 0;
                case WM_APP + 10:
                    self->m_app->OnSwiftStateChangedOnUIThread();
                    return 0;
                case WM_TIMER:
                    if (wParam == kPrepTimerId) {
                        if (self->m_app->HasActivePrepJobs()) {
                            self->m_app->TickPreparationJobs();
                            self->UpdateTaskbarProgress();
                        } else if (self->m_taskbarProgressActive) {
                            NativeDialogs::SetTaskbarProgress(hwnd, TBPF_NOPROGRESS);
                            self->m_taskbarProgressActive = false;
                        }
                    } else if (wParam == kCopiedTimerId) {
                        KillTimer(hwnd, kCopiedTimerId);
                        if (self->m_copyDiagBtn) {
                            self->m_copyDiagBtn.Content(winrt::box_value(L"Copy diagnostics"));
                        }
                    }
                    return 0;
                case WM_DROPFILES: {
                    HDROP drop = reinterpret_cast<HDROP>(wParam);
                    wchar_t pathBuf[MAX_PATH]{};
                    if (DragQueryFileW(drop, 0, pathBuf, MAX_PATH) > 0) {
                        std::wstring dropped(pathBuf);
                        if (dropped.size() >= 5 && _wcsicmp(dropped.c_str() + dropped.size() - 5, L".ipsw") == 0) {
                            self->m_app->ShowAddDeviceWindow(hwnd, dropped);
                        } else {
                            self->ShowInfoBanner(muxc::InfoBarSeverity::Informational, L"Unsupported file",
                                                 L"Drop .ipsw files here, or drop .ipa files onto a device window.");
                        }
                    }
                    DragFinish(drop);
                    return 0;
                }
                case WM_SETTINGCHANGE:
                    if (lParam && _wcsicmp(reinterpret_cast<wchar_t const *>(lParam), L"ImmersiveColorSet") == 0 &&
                        self->m_app->Settings().themeMode == AppThemeMode::System) {
                        self->m_app->ApplyThemeToAllWindows();
                    }
                    return 0;
                case WM_DESTROY:
                    self->Destroy();
                    self->m_app->OnDevicesWindowClosed();
                    return 0;
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    void UpdateTaskbarProgress() {
        double sum = 0.0;
        int count = 0;
        for (auto const &d : m_app->Devices()) {
            if (d.isPreparing) {
                sum += std::clamp(d.prepProgress, 0.0, 1.0);
                ++count;
            }
        }
        if (count > 0) {
            ULONGLONG pct = static_cast<ULONGLONG>((sum / count) * 100.0);
            NativeDialogs::SetTaskbarProgress(m_hwnd, TBPF_NORMAL, pct, 100);
            m_taskbarProgressActive = true;
        } else if (m_taskbarProgressActive) {
            NativeDialogs::SetTaskbarProgress(m_hwnd, TBPF_NOPROGRESS);
            m_taskbarProgressActive = false;
        }
    }

    wuxm::Brush ThemeBrush(wchar_t const *key) { return SemanticBrushForTheme(key, m_app->Settings().themeMode); }

    wux::Style ThemeStyle(wchar_t const *key) {
        auto res = wux::Application::Current().Resources();
        if (res.HasKey(winrt::box_value(key))) {
            return res.Lookup(winrt::box_value(key)).as<wux::Style>();
        }
        return nullptr;
    }

    // Official Microsoft Windows 11 NavigationView shell template (Mica left sidebar + rounded content surface)
    void BuildRootUI() {
        m_rootPage = wuxc::Page();
        m_rootPage.RequestedTheme(ResolveElementTheme(m_app->Settings().themeMode));
        ApplyMicaToPage(m_rootPage, m_app->Settings().themeMode);

        m_navView = muxc::NavigationView();
        m_navView.PaneDisplayMode(muxc::NavigationViewPaneDisplayMode::Auto);
        m_navView.OpenPaneLength(216);
        m_navView.CompactPaneLength(48);
        m_navView.CompactModeThresholdWidth(560);
        m_navView.ExpandedModeThresholdWidth(760);
        m_navView.IsPaneOpen(true);
        m_navView.IsSettingsVisible(true);
        // Flat top-level NavigationView destinations (Devices / Storage / Settings) -> no Back button per Win11 HIG
        m_navView.IsBackButtonVisible(muxc::NavigationViewBackButtonVisible::Collapsed);

        // Built-in AutoSuggestBox inside NavigationView pane (standard Windows 11 Settings / Gallery placement)
        m_searchBox = wuxc::AutoSuggestBox();
        m_searchBox.PlaceholderText(L"Search devices");
        m_searchBox.QueryIcon(wuxc::SymbolIcon(wuxc::Symbol::Find));
        m_searchBox.Text(Utf8ToWide(m_searchQuery));
        m_searchBox.TextChanged([this](wuxc::AutoSuggestBox const &s, auto const &) {
            m_searchQuery = WideToUtf8(s.Text());
            if (m_currentPage != Page::Collection && !m_searchQuery.empty()) {
                NavigateTo(Page::Collection);
            } else if (m_currentPage == Page::Collection) {
                SyncDeviceList();
            }
        });
        m_navView.AutoSuggestBox(m_searchBox);

        // Primary sidebar navigation items
        auto makeNavItem = [](wchar_t const *label, wchar_t const *glyph, wchar_t const *tag) {
            muxc::NavigationViewItem item;
            item.Content(winrt::box_value(label));
            item.Icon(MakeGlyph(glyph, 16));
            item.Tag(winrt::box_value(tag));
            return item;
        };

        m_navDevices = makeNavItem(L"Devices", L"\uE8EA", L"devices");
        m_runningBadge = muxc::InfoBadge();
        m_runningBadge.Visibility(wux::Visibility::Collapsed);
        m_navDevices.InfoBadge(m_runningBadge);

        m_navStorage = makeNavItem(L"Storage", L"\uEDA2", L"storage");
        m_navView.MenuItems().Append(m_navDevices);
        m_navView.MenuItems().Append(m_navStorage);
        m_navView.SelectedItem(m_navDevices);

        m_navView.ItemInvoked([this](auto const &, muxc::NavigationViewItemInvokedEventArgs const &args) {
            if (args.IsSettingsInvoked()) {
                NavigateTo(Page::Settings);
                return;
            }
            if (auto container = args.InvokedItemContainer()) {
                if (auto tag = container.Tag().try_as<winrt::hstring>()) {
                    if (*tag == L"devices")
                        NavigateTo(Page::Collection);
                    else if (*tag == L"storage")
                        NavigateTo(Page::Storage);
                }
            }
        });

        // Window-wide keyboard shortcuts: Ctrl+N (Add), Ctrl+F (Search), Ctrl+W (Close)
        m_navView.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            auto key = e.Key();
            if (ctrl && key == winrt::Windows::System::VirtualKey::N) {
                m_app->ShowAddDeviceWindow(m_hwnd);
                e.Handled(true);
            } else if (ctrl && key == winrt::Windows::System::VirtualKey::F) {
                if (m_navView)
                    m_navView.IsPaneOpen(true);
                if (m_searchBox)
                    m_searchBox.Focus(wux::FocusState::Keyboard);
                e.Handled(true);
            } else if (ctrl && key == winrt::Windows::System::VirtualKey::W) {
                PostMessageW(m_hwnd, WM_CLOSE, 0, 0);
                e.Handled(true);
            }
        });

        m_pageHost = wuxc::Grid();
        m_navView.Content(m_pageHost);
        m_rootPage.Content(m_navView);

        RebuildActivePage();
    }

    void SyncNavSelection() {
        if (!m_navView)
            return;
        switch (m_currentPage) {
            case Page::Collection:
                m_navView.SelectedItem(m_navDevices);
                break;
            case Page::Storage:
                m_navView.SelectedItem(m_navStorage);
                break;
            case Page::Settings:
                m_navView.SelectedItem(m_navView.SettingsItem());
                break;
        }
    }

    void RebuildActivePage() {
        if (!m_pageHost)
            return;
        m_pageHost.Children().Clear();
        m_storageDevCount = nullptr;
        m_copyDiagBtn = nullptr;

        wux::UIElement pageEl{nullptr};
        switch (m_currentPage) {
            case Page::Collection:
                pageEl = BuildCollectionPage();
                SyncDeviceList();
                break;
            case Page::Storage:
                pageEl = BuildStoragePage();
                break;
            case Page::Settings:
                pageEl = BuildSettingsPage();
                break;
        }

        if (pageEl) {
            m_pageHost.Children().Append(pageEl);
        }
    }

    wuxc::Border MakeSettingsCard(wchar_t const *glyph, wchar_t const *titleText, wchar_t const *subtitleText,
                                  wux::UIElement const &rightControl, wuxc::TextBlock *outSubtitle = nullptr) {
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
        t.Text(titleText);
        t.FontSize(14);
        textSp.Children().Append(t);
        if (subtitleText && subtitleText[0] != L'\0') {
            wuxc::TextBlock s;
            s.Text(subtitleText);
            s.FontSize(12);
            s.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            s.TextWrapping(wux::TextWrapping::Wrap);
            if (outSubtitle)
                *outSubtitle = s;
            textSp.Children().Append(s);
        }
        wuxc::Grid::SetColumn(textSp, 1);
        row.Children().Append(textSp);

        if (auto fe = rightControl.try_as<wux::FrameworkElement>()) {
            fe.VerticalAlignment(wux::VerticalAlignment::Center);
            wuxc::Grid::SetColumn(fe, 2);
        }
        row.Children().Append(rightControl);

        card.Child(row);
        return card;
    }

    void ShowInfoBanner(muxc::InfoBarSeverity sev, std::wstring const &title, std::wstring const &msg,
                        std::wstring const &actionLabel = L"", std::function<void()> action = nullptr) {
        if (!m_infoBar)
            return;
        m_infoBar.Severity(sev);
        m_infoBar.Title(title);
        m_infoBar.Message(msg);
        if (!actionLabel.empty() && action) {
            wuxc::Button btn;
            btn.Content(winrt::box_value(actionLabel));
            btn.Click([act = std::move(action), this](auto const &, auto const &) {
                act();
                m_infoBar.IsOpen(false);
            });
            m_infoBar.ActionButton(btn);
        } else {
            m_infoBar.ActionButton(nullptr);
        }
        m_infoBar.IsOpen(true);
    }

    // MARK: - Collection Page (Devices inside NavigationView content frame)

    wux::UIElement BuildCollectionPage() {
        wuxc::Grid grid;
        grid.Padding(wux::ThicknessHelper::FromLengths(28, 24, 28, 24));
        wuxc::RowDefinition rHeader, rCmd, rBanner, rList;
        rHeader.Height(wux::GridLengthHelper::Auto());
        rCmd.Height(wux::GridLengthHelper::Auto());
        rBanner.Height(wux::GridLengthHelper::Auto());
        rList.Height(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        grid.RowDefinitions().Append(rHeader);
        grid.RowDefinitions().Append(rCmd);
        grid.RowDefinitions().Append(rBanner);
        grid.RowDefinitions().Append(rList);

        // Row 0: Clean page header ("Devices" + Accent "+ Add device…")
        wuxc::Grid header;
        wuxc::ColumnDefinition cTitle, cRight;
        cTitle.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cRight.Width(wux::GridLengthHelper::Auto());
        header.ColumnDefinitions().Append(cTitle);
        header.ColumnDefinitions().Append(cRight);
        header.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 8));

        wuxc::TextBlock titleBlock;
        titleBlock.Text(L"Devices");
        ApplyTextStyle(titleBlock, L"TitleTextBlockStyle");
        titleBlock.VerticalAlignment(wux::VerticalAlignment::Center);
        header.Children().Append(titleBlock);

        wuxc::Button addBtn;
        wuxc::StackPanel addSp;
        addSp.Orientation(wuxc::Orientation::Horizontal);
        addSp.Spacing(8);
        auto addGlyph = MakeGlyph(L"\uE710", 13);
        addGlyph.VerticalAlignment(wux::VerticalAlignment::Center);
        addSp.Children().Append(addGlyph);
        wuxc::TextBlock addLbl;
        addLbl.Text(L"Add device…");
        addLbl.VerticalAlignment(wux::VerticalAlignment::Center);
        addSp.Children().Append(addLbl);
        addBtn.Content(addSp);
        wuxc::ToolTipService::SetToolTip(addBtn, winrt::box_value(L"Add device (Ctrl+N)"));
        ApplyControlStyle(addBtn, L"AccentButtonStyle");
        addBtn.Click([this](auto const &, auto const &) { m_app->ShowAddDeviceWindow(m_hwnd); });
        wuxc::Grid::SetColumn(addBtn, 1);
        header.Children().Append(addBtn);
        wuxc::Grid::SetRow(header, 0);
        grid.Children().Append(header);

        // Row 1: Single CommandBar (left item verbs, destructive Remove in overflow, Sort right-aligned)
        wuxc::Grid barRow;
        wuxc::ColumnDefinition cCmd, cSort;
        cCmd.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
        cSort.Width(wux::GridLengthHelper::Auto());
        barRow.ColumnDefinitions().Append(cCmd);
        barRow.ColumnDefinitions().Append(cSort);
        barRow.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 8));

        wuxc::CommandBar cmdBar;
        cmdBar.Background(MakeBrush(0, 0, 0, 0));
        cmdBar.DefaultLabelPosition(wuxc::CommandBarDefaultLabelPosition::Right);
        cmdBar.IsDynamicOverflowEnabled(true);
        cmdBar.HorizontalAlignment(wux::HorizontalAlignment::Left);

        m_openBtn = wuxc::AppBarButton();
        m_openBtn.Icon(MakeGlyph(L"\uE768"));
        m_openBtn.Label(L"Open");
        wuxc::ToolTipService::SetToolTip(m_openBtn, winrt::box_value(L"Open device (Enter)"));
        m_openBtn.Click([this](auto const &, auto const &) { OpenSelectedDevice(); });
        cmdBar.PrimaryCommands().Append(m_openBtn);

        m_shutDownBtn = wuxc::AppBarButton();
        m_shutDownBtn.Icon(MakeGlyph(L"\uE7E8"));
        m_shutDownBtn.Label(L"Shut down");
        wuxc::ToolTipService::SetToolTip(m_shutDownBtn, winrt::box_value(L"Shut down running device"));
        m_shutDownBtn.Click([this](auto const &, auto const &) { ShutDownSelectedDevice(); });
        cmdBar.PrimaryCommands().Append(m_shutDownBtn);

        cmdBar.PrimaryCommands().Append(wuxc::AppBarSeparator());

        m_renameBtn = wuxc::AppBarButton();
        m_renameBtn.Icon(MakeGlyph(L"\uE8AC"));
        m_renameBtn.Label(L"Rename");
        wuxc::ToolTipService::SetToolTip(m_renameBtn, winrt::box_value(L"Rename device (F2)"));
        m_renameBtn.Click([this](auto const &, auto const &) { BeginInlineRename(); });
        cmdBar.PrimaryCommands().Append(m_renameBtn);

        m_propsBtn = wuxc::AppBarButton();
        m_propsBtn.Icon(MakeGlyph(L"\uE946"));
        m_propsBtn.Label(L"Properties");
        wuxc::ToolTipService::SetToolTip(m_propsBtn, winrt::box_value(L"Properties (Alt+Enter)"));
        m_propsBtn.Click([this](auto const &, auto const &) {
            if (!m_selectedDeviceID.empty())
                m_app->ShowDevicePropertiesWindow(m_selectedDeviceID, m_hwnd);
        });
        cmdBar.PrimaryCommands().Append(m_propsBtn);

        // Destructive/mutating Remove lives in SecondaryCommands overflow + context menu + Delete key
        m_removeBtn = wuxc::AppBarButton();
        m_removeBtn.Icon(MakeGlyph(L"\uE74D"));
        m_removeBtn.Label(L"Remove from library");
        m_removeBtn.Click([this](auto const &, auto const &) { RemoveSelectedFromLibrary(); });
        cmdBar.SecondaryCommands().Append(m_removeBtn);

        barRow.Children().Append(cmdBar);

        muxc::DropDownButton sortBtn;
        sortBtn.VerticalAlignment(wux::VerticalAlignment::Center);
        wuxc::StackPanel sortSp;
        sortSp.Orientation(wuxc::Orientation::Horizontal);
        sortSp.Spacing(6);
        auto sortGlyph = MakeGlyph(L"\uE8CB", 14);
        sortGlyph.VerticalAlignment(wux::VerticalAlignment::Center);
        sortSp.Children().Append(sortGlyph);
        m_sortLabel = wuxc::TextBlock();
        m_sortLabel.Text(SortModeLabel(m_sortMode));
        m_sortLabel.VerticalAlignment(wux::VerticalAlignment::Center);
        sortSp.Children().Append(m_sortLabel);
        sortBtn.Content(sortSp);

        wuxc::MenuFlyout sf;
        m_sortMenuItems.clear();
        auto addSortItem = [&](wchar_t const *lbl, int mode) {
            wuxc::ToggleMenuFlyoutItem mi;
            mi.Text(lbl);
            mi.IsChecked(m_sortMode == mode);
            mi.Click([this, mode](auto const &, auto const &) {
                m_sortMode = mode;
                if (m_sortLabel)
                    m_sortLabel.Text(SortModeLabel(mode));
                for (size_t k = 0; k < m_sortMenuItems.size(); ++k) {
                    if (m_sortMenuItems[k])
                        m_sortMenuItems[k].IsChecked(static_cast<int>(k) == mode);
                }
                SyncDeviceList();
            });
            m_sortMenuItems.push_back(mi);
            sf.Items().Append(mi);
        };
        addSortItem(L"Name", 0);
        addSortItem(L"System", 1);
        addSortItem(L"Status", 2);
        sortBtn.Flyout(sf);
        wuxc::Grid::SetColumn(sortBtn, 1);
        barRow.Children().Append(sortBtn);

        wuxc::Grid::SetRow(barRow, 1);
        grid.Children().Append(barRow);

        // Row 2: InfoBar (only when open)
        m_infoBar = muxc::InfoBar();
        m_infoBar.IsOpen(false);
        m_infoBar.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 10));
        wuxc::Grid::SetRow(m_infoBar, 2);
        grid.Children().Append(m_infoBar);

        // Row 3: Virtualized ListView with individual Windows 11 rounded card rows (no janky slide-in transitions)
        m_deviceList = wuxc::ListView();
        m_deviceList.SelectionMode(wuxc::ListViewSelectionMode::Single);
        m_deviceList.IsItemClickEnabled(false);
        m_deviceList.HorizontalContentAlignment(wux::HorizontalAlignment::Stretch);
        m_deviceList.ItemContainerTransitions().Clear();
        m_deviceList.SelectionChanged([this](auto const &, auto const &) {
            int idx = m_deviceList.SelectedIndex();
            if (idx >= 0 && idx < static_cast<int>(m_filteredDevices.size())) {
                m_selectedDeviceID = m_filteredDevices[idx].id;
            } else if (m_filteredDevices.empty()) {
                m_selectedDeviceID.clear();
            }
            UpdateCommandStates();
        });
        m_deviceList.DoubleTapped([this](auto const &, auto const &) {
            if (m_renamingDeviceID.empty() && !m_selectedDeviceID.empty() && m_hwnd) {
                // Defer activation past DoubleTapped pointer-up so DeviceWindow ALWAYS opens above a maximized
                // DevicesWindow
                PostMessageW(m_hwnd, kMsgOpenSelected, 0, 0);
            }
        });
        m_deviceList.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            if (!m_renamingDeviceID.empty())
                return;
            auto key = e.Key();
            bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
            if (key == winrt::Windows::System::VirtualKey::Enter && alt) {
                if (!m_selectedDeviceID.empty())
                    m_app->ShowDevicePropertiesWindow(m_selectedDeviceID, m_hwnd);
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::Enter) {
                OpenSelectedDevice();
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::F2) {
                BeginInlineRename();
                e.Handled(true);
            } else if (key == winrt::Windows::System::VirtualKey::Delete) {
                bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                if (shift) {
                    if (auto dev = m_app->FindDevice(m_selectedDeviceID)) {
                        ConfirmDeleteDevice(dev->id, dev->displayName);
                    }
                } else {
                    RemoveSelectedFromLibrary();
                }
                e.Handled(true);
            }
        });
        wuxc::Grid::SetRow(m_deviceList, 3);
        grid.Children().Append(m_deviceList);

        // Centered empty / no-matches state (shown when m_filteredDevices is empty)
        m_emptyState = wuxc::StackPanel();
        m_emptyState.HorizontalAlignment(wux::HorizontalAlignment::Center);
        m_emptyState.VerticalAlignment(wux::VerticalAlignment::Center);
        m_emptyState.Spacing(12);
        m_emptyState.Visibility(wux::Visibility::Collapsed);

        auto empIcon = MakeGlyph(L"\uE8EA", 36);
        empIcon.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
        empIcon.HorizontalAlignment(wux::HorizontalAlignment::Center);
        m_emptyState.Children().Append(empIcon);

        m_emptyTitle = wuxc::TextBlock();
        ApplyTextStyle(m_emptyTitle, L"SubtitleTextBlockStyle");
        m_emptyTitle.HorizontalAlignment(wux::HorizontalAlignment::Center);
        m_emptyState.Children().Append(m_emptyTitle);

        m_emptyActionBtn = wuxc::Button();
        m_emptyActionBtn.HorizontalAlignment(wux::HorizontalAlignment::Center);
        ApplyControlStyle(m_emptyActionBtn, L"AccentButtonStyle");
        m_emptyActionBtn.Click([this](auto const &, auto const &) {
            if (!m_searchQuery.empty()) {
                m_searchQuery.clear();
                if (m_searchBox)
                    m_searchBox.Text(L"");
                SyncDeviceList();
            } else {
                m_app->ShowAddDeviceWindow(m_hwnd);
            }
        });
        m_emptyState.Children().Append(m_emptyActionBtn);
        wuxc::Grid::SetRow(m_emptyState, 3);
        grid.Children().Append(m_emptyState);

        return grid;
    }

    static wchar_t const *SortModeLabel(int mode) {
        if (mode == 1)
            return L"Sort: System";
        if (mode == 2)
            return L"Sort: Status";
        return L"Sort: Name";
    }

    static int NaturalCompare(std::string const &a, std::string const &b) {
        std::wstring wa = Utf8ToWide(a);
        std::wstring wb = Utf8ToWide(b);
        int cmp =
            CompareStringEx(LOCALE_NAME_USER_DEFAULT, NORM_IGNORECASE | SORT_DIGITSASNUMBERS, wa.c_str(),
                            static_cast<int>(wa.size()), wb.c_str(), static_cast<int>(wb.size()), nullptr, nullptr, 0);
        return cmp - CSTR_EQUAL;
    }

    static std::wstring ToLowerWide(std::string const &s) {
        std::wstring w = Utf8ToWide(s);
        if (!w.empty())
            CharLowerBuffW(w.data(), static_cast<DWORD>(w.size()));
        return w;
    }

    void SyncDeviceList() {
        if (!m_deviceList || m_currentPage != Page::Collection)
            return;
        auto all = m_app->Devices();
        std::vector<DeviceRecord> nextFiltered;

        std::wstring qLower = ToLowerWide(m_searchQuery);

        for (auto const &d : all) {
            if (!qLower.empty()) {
                std::wstring hay = ToLowerWide(d.displayName + " " + d.modelName + " " + d.osVersion + " " + d.board);
                if (hay.find(qLower) == std::wstring::npos)
                    continue;
            }
            nextFiltered.push_back(d);
        }

        std::sort(nextFiltered.begin(), nextFiltered.end(), [this](auto const &a, auto const &b) {
            int primary = 0;
            if (m_sortMode == 1)
                primary = NaturalCompare(a.osVersion, b.osVersion);
            else if (m_sortMode == 2)
                primary = NaturalCompare(a.status, b.status);
            else
                primary = NaturalCompare(a.displayName, b.displayName);
            if (primary != 0)
                return primary < 0;
            int tie = NaturalCompare(a.displayName, b.displayName);
            if (tie != 0)
                return tie < 0;
            return a.id < b.id;
        });

        // Update live InfoBadge count on the Devices sidebar item
        int runningCount = 0;
        for (auto const &d : all) {
            if (d.status == "Running")
                ++runningCount;
        }
        if (m_runningBadge) {
            m_runningBadge.Value(runningCount);
            m_runningBadge.Visibility(runningCount > 0 ? wux::Visibility::Visible : wux::Visibility::Collapsed);
        }

        // Structural signature excludes rename state AND prepProgress so neither F2 rename nor 250ms progress ticks
        // rebuild the ListView!
        std::string structSig;
        for (auto const &d : nextFiltered) {
            structSig += d.id + ":" + (d.isPreparing ? "P" : "N") + ";";
        }

        if (structSig == m_lastListSignature && nextFiltered.size() == m_rowVisuals.size()) {
            m_filteredDevices = std::move(nextFiltered);
            for (size_t i = 0; i < m_filteredDevices.size(); ++i) {
                auto const &d = m_filteredDevices[i];
                auto &rv = m_rowVisuals[i];
                bool running = (d.status == "Running");
                if (rv.lvi) {
                    wuxa::AutomationProperties::SetName(
                        rv.lvi, Utf8ToWide(d.displayName + ", " + d.modelName + ", " + d.osVersion + ", " + d.status));
                }
                if (rv.nameBlock)
                    rv.nameBlock.Text(Utf8ToWide(d.displayName));
                if (rv.runDot)
                    rv.runDot.Visibility(running ? wux::Visibility::Visible : wux::Visibility::Collapsed);
                if (rv.statusText) {
                    rv.statusText.Text(Utf8ToWide(d.status));
                    rv.statusText.Foreground(
                        ThemeBrush(running ? L"TextFillColorPrimaryBrush" : L"TextFillColorSecondaryBrush"));
                }
                if (rv.prepPhaseText)
                    rv.prepPhaseText.Text(Utf8ToWide(d.prepPhase));
                if (rv.prepBar)
                    rv.prepBar.Value(std::clamp(d.prepProgress * 100.0, 0.0, 100.0));
                if (rv.shutDownMenuItem)
                    rv.shutDownMenuItem.IsEnabled(running);
            }
            UpdateCommandStates();
            return;
        }

        m_lastListSignature = structSig;
        m_filteredDevices = std::move(nextFiltered);
        m_renamingDeviceID.clear();
        m_rowVisuals.clear();
        m_deviceList.Items().Clear();

        int selectedIdx = -1;
        for (size_t i = 0; i < m_filteredDevices.size(); ++i) {
            auto const &d = m_filteredDevices[i];
            if (d.id == m_selectedDeviceID)
                selectedIdx = static_cast<int>(i);

            RowVisuals rv;
            rv.deviceID = d.id;

            wuxc::ListViewItem lvi;
            lvi.HorizontalContentAlignment(wux::HorizontalAlignment::Stretch);
            lvi.Padding(wux::ThicknessHelper::FromUniformLength(0));
            lvi.Margin(wux::ThicknessHelper::FromLengths(0, 0, 0, 6));
            wuxa::AutomationProperties::SetName(
                lvi, Utf8ToWide(d.displayName + ", " + d.modelName + ", " + d.osVersion + ", " + d.status));
            rv.lvi = lvi;

            // Right-clicking an unselected row selects it by stable device ID (never stale index)
            wuxc::MenuFlyout flyout;
            flyout.Opening([this, id = d.id](auto const &, auto const &) {
                if (!m_deviceList)
                    return;
                for (size_t k = 0; k < m_filteredDevices.size(); ++k) {
                    if (m_filteredDevices[k].id == id) {
                        m_deviceList.SelectedIndex(static_cast<int>(k));
                        m_selectedDeviceID = id;
                        UpdateCommandStates();
                        break;
                    }
                }
            });

            wuxc::MenuFlyoutItem miOpen;
            miOpen.Text(L"Open");
            miOpen.FontWeight(wui::Text::FontWeights::Bold());
            miOpen.Icon(MakeGlyph(L"\uE768", 14));
            miOpen.Click([this, id = d.id](auto const &, auto const &) {
                m_selectedDeviceID = id;
                OpenSelectedDevice();
            });
            flyout.Items().Append(miOpen);

            wuxc::MenuFlyoutItem miShut;
            miShut.Text(L"Shut down");
            miShut.Icon(MakeGlyph(L"\uE7E8", 14));
            miShut.IsEnabled(d.status == "Running");
            miShut.Click([this, id = d.id](auto const &, auto const &) { m_app->ShutDownDevice(id); });
            rv.shutDownMenuItem = miShut;
            flyout.Items().Append(miShut);

            wuxc::MenuFlyoutItem miRename;
            miRename.Text(L"Rename");
            miRename.Icon(MakeGlyph(L"\uE8AC", 14));
            miRename.KeyboardAcceleratorTextOverride(L"F2");
            miRename.Click([this, id = d.id](auto const &, auto const &) {
                m_selectedDeviceID = id;
                BeginInlineRename();
            });
            flyout.Items().Append(miRename);

            flyout.Items().Append(wuxc::MenuFlyoutSeparator());

            wuxc::MenuFlyoutItem miRemove;
            miRemove.Text(L"Remove from library");
            miRemove.Click([this, id = d.id](auto const &, auto const &) {
                m_selectedDeviceID = id;
                RemoveSelectedFromLibrary();
            });
            flyout.Items().Append(miRemove);

            wuxc::MenuFlyoutItem miDelete;
            miDelete.Text(L"Delete device");
            miDelete.Icon(MakeGlyph(L"\uE74D", 14));
            miDelete.KeyboardAcceleratorTextOverride(L"Shift+Del");
            miDelete.Click([this, id = d.id](auto const &, auto const &) {
                if (auto fresh = m_app->FindDevice(id)) {
                    ConfirmDeleteDevice(id, fresh->displayName);
                }
            });
            flyout.Items().Append(miDelete);

            flyout.Items().Append(wuxc::MenuFlyoutSeparator());

            wuxc::MenuFlyoutItem miProps;
            miProps.Text(L"Properties");
            miProps.Icon(MakeGlyph(L"\uE946", 14));
            miProps.KeyboardAcceleratorTextOverride(L"Alt+Enter");
            miProps.Click([this, id = d.id](auto const &, auto const &) {
                m_selectedDeviceID = id;
                m_app->ShowDevicePropertiesWindow(id, m_hwnd);
            });
            flyout.Items().Append(miProps);
            lvi.ContextFlyout(flyout);

            // Individual Windows 11 Settings-style card for each device (using ThemeBrush for Light & Dark!)
            wuxc::Border rowCard;
            rowCard.Background(ThemeBrush(L"CardBackgroundFillColorDefaultBrush"));
            rowCard.BorderBrush(ThemeBrush(L"CardStrokeColorDefaultBrush"));
            rowCard.BorderThickness(wux::ThicknessHelper::FromUniformLength(1));
            rowCard.CornerRadius(wux::CornerRadiusHelper::FromUniformRadius(6));
            rowCard.Padding(wux::ThicknessHelper::FromLengths(14, 10, 16, 10));

            wuxc::Grid row;
            wuxc::ColumnDefinition cIcon, cText, cStatus;
            cIcon.Width(wux::GridLengthHelper::Auto());
            cText.Width(wux::GridLengthHelper::FromValueAndType(1, wux::GridUnitType::Star));
            cStatus.Width(wux::GridLengthHelper::Auto());
            row.ColumnDefinitions().Append(cIcon);
            row.ColumnDefinitions().Append(cText);
            row.ColumnDefinitions().Append(cStatus);
            row.MinHeight(48);

            // Clean unbordered hardware thumbnail (no green box!)
            auto thumb = MakeThumbImage(DeviceFrameArt::ThumbPathForBoard(d.board), 36, 46);
            thumb.HorizontalAlignment(wux::HorizontalAlignment::Center);
            thumb.VerticalAlignment(wux::VerticalAlignment::Center);
            thumb.Margin(wux::ThicknessHelper::FromLengths(2, 0, 16, 0));
            row.Children().Append(thumb);

            wuxc::StackPanel textCol;
            textCol.VerticalAlignment(wux::VerticalAlignment::Center);
            textCol.Margin(wux::ThicknessHelper::FromLengths(0, 0, 12, 0));
            textCol.Spacing(2);

            // Keep both TextBlock and inline rename TextBox in the row so F2 toggles in place with zero rebuild
            wuxc::TextBlock nameBlock;
            nameBlock.Text(Utf8ToWide(d.displayName));
            ApplyTextStyle(nameBlock, L"BodyStrongTextBlockStyle");
            nameBlock.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            rv.nameBlock = nameBlock;
            textCol.Children().Append(nameBlock);

            wuxc::TextBox editBox;
            editBox.Text(Utf8ToWide(d.displayName));
            editBox.MaxWidth(280);
            editBox.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
            editBox.Visibility(wux::Visibility::Collapsed);
            editBox.KeyDown([this, id = d.id](wf::IInspectable const &sender, wuxi::KeyRoutedEventArgs const &e) {
                if (e.Key() == winrt::Windows::System::VirtualKey::Enter) {
                    auto tb = sender.as<wuxc::TextBox>();
                    CommitInlineRename(id, WideToUtf8(tb.Text()));
                    e.Handled(true);
                } else if (e.Key() == winrt::Windows::System::VirtualKey::Escape) {
                    CancelInlineRename();
                    e.Handled(true);
                }
            });
            editBox.LostFocus([this, id = d.id](wf::IInspectable const &sender, auto const &) {
                if (m_renamingDeviceID == id) {
                    auto tb = sender.as<wuxc::TextBox>();
                    CommitInlineRename(id, WideToUtf8(tb.Text()));
                }
            });
            rv.editBox = editBox;
            textCol.Children().Append(editBox);

            wuxc::TextBlock subBlock;
            std::string subStr = (d.displayName == d.modelName) ? d.osVersion : (d.modelName + " · " + d.osVersion);
            subBlock.Text(Utf8ToWide(subStr));
            ApplyTextStyle(subBlock, L"CaptionTextBlockStyle");
            subBlock.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
            subBlock.TextTrimming(wux::TextTrimming::CharacterEllipsis);
            textCol.Children().Append(subBlock);

            wuxc::Grid::SetColumn(textCol, 1);
            row.Children().Append(textCol);

            if (d.isPreparing) {
                wuxc::StackPanel prepBox;
                prepBox.Orientation(wuxc::Orientation::Horizontal);
                prepBox.Spacing(10);
                prepBox.VerticalAlignment(wux::VerticalAlignment::Center);

                wuxc::StackPanel pCol;
                pCol.Width(170);
                pCol.Spacing(4);
                wuxc::TextBlock pLbl;
                pLbl.Text(Utf8ToWide(d.prepPhase));
                pLbl.FontSize(12);
                rv.prepPhaseText = pLbl;
                pCol.Children().Append(pLbl);
                muxc::ProgressBar pb;
                pb.Minimum(0);
                pb.Maximum(100);
                pb.Value(std::clamp(d.prepProgress * 100.0, 0.0, 100.0));
                rv.prepBar = pb;
                pCol.Children().Append(pb);
                prepBox.Children().Append(pCol);

                wuxc::Button cancelBtn;
                cancelBtn.Content(winrt::box_value(L"Cancel"));
                cancelBtn.Click([this, id = d.id](auto const &, auto const &) { m_app->CancelPreparationJob(id); });
                prepBox.Children().Append(cancelBtn);

                wuxc::Grid::SetColumn(prepBox, 2);
                row.Children().Append(prepBox);
            } else {
                wuxc::StackPanel statusRow;
                statusRow.Orientation(wuxc::Orientation::Horizontal);
                statusRow.Spacing(8);
                statusRow.VerticalAlignment(wux::VerticalAlignment::Center);

                wuxs::Ellipse dot;
                dot.Width(8);
                dot.Height(8);
                dot.Fill(ThemeBrush(L"SystemFillColorSuccessBrush"));
                dot.Visibility(d.status == "Running" ? wux::Visibility::Visible : wux::Visibility::Collapsed);
                rv.runDot = dot;
                statusRow.Children().Append(dot);

                wuxc::TextBlock stText;
                stText.Text(Utf8ToWide(d.status));
                ApplyTextStyle(stText, L"BodyTextBlockStyle");
                stText.Foreground(
                    ThemeBrush(d.status == "Running" ? L"TextFillColorPrimaryBrush" : L"TextFillColorSecondaryBrush"));
                rv.statusText = stText;
                statusRow.Children().Append(stText);

                wuxc::Grid::SetColumn(statusRow, 2);
                row.Children().Append(statusRow);
            }

            rowCard.Child(row);
            lvi.Content(rowCard);
            m_deviceList.Items().Append(lvi);
            m_rowVisuals.push_back(std::move(rv));
        }

        if (m_emptyState) {
            bool isEmpty = m_filteredDevices.empty();
            m_emptyState.Visibility(isEmpty ? wux::Visibility::Visible : wux::Visibility::Collapsed);
            m_deviceList.Visibility(isEmpty ? wux::Visibility::Collapsed : wux::Visibility::Visible);
            if (isEmpty) {
                m_selectedDeviceID.clear();
                if (!m_searchQuery.empty()) {
                    m_emptyTitle.Text(L"No matching devices");
                    m_emptyActionBtn.Content(winrt::box_value(L"Clear search"));
                } else {
                    m_emptyTitle.Text(L"No devices yet");
                    m_emptyActionBtn.Content(winrt::box_value(L"Add device…"));
                }
            }
        }

        if (selectedIdx < 0 && !m_filteredDevices.empty()) {
            selectedIdx = 0;
            m_selectedDeviceID = m_filteredDevices[0].id;
        }
        if (selectedIdx >= 0)
            m_deviceList.SelectedIndex(selectedIdx);
        UpdateCommandStates();
    }

    void UpdateCommandStates() {
        bool hasSel = !m_selectedDeviceID.empty();
        bool isRunning = false;
        if (hasSel) {
            if (auto dev = m_app->FindDevice(m_selectedDeviceID)) {
                isRunning = (dev->status == "Running");
            }
        }
        if (m_openBtn)
            m_openBtn.IsEnabled(hasSel);
        if (m_shutDownBtn)
            m_shutDownBtn.IsEnabled(isRunning);
        if (m_renameBtn)
            m_renameBtn.IsEnabled(hasSel);
        if (m_propsBtn)
            m_propsBtn.IsEnabled(hasSel);
        if (m_removeBtn)
            m_removeBtn.IsEnabled(hasSel);
    }

    void OpenSelectedDevice() {
        if (!m_selectedDeviceID.empty())
            m_app->OpenOrActivateDevice(m_selectedDeviceID, true);
    }

    void ShutDownSelectedDevice() {
        if (!m_selectedDeviceID.empty())
            m_app->ShutDownDevice(m_selectedDeviceID);
    }

    void BeginInlineRename() {
        if (m_selectedDeviceID.empty())
            return;
        if (m_renamingDeviceID == m_selectedDeviceID)
            return;
        CancelInlineRename();
        m_renamingDeviceID = m_selectedDeviceID;
        for (size_t i = 0; i < m_rowVisuals.size(); ++i) {
            if (m_rowVisuals[i].deviceID == m_renamingDeviceID) {
                if (m_rowVisuals[i].nameBlock)
                    m_rowVisuals[i].nameBlock.Visibility(wux::Visibility::Collapsed);
                if (m_rowVisuals[i].editBox) {
                    m_rowVisuals[i].editBox.Text(Utf8ToWide(m_filteredDevices[i].displayName));
                    m_rowVisuals[i].editBox.Visibility(wux::Visibility::Visible);
                    m_rowVisuals[i].editBox.Focus(wux::FocusState::Programmatic);
                    m_rowVisuals[i].editBox.SelectAll();
                }
                break;
            }
        }
    }

    void CancelInlineRename(bool restoreFocus = false) {
        if (m_renamingDeviceID.empty())
            return;
        for (auto &rv : m_rowVisuals) {
            if (rv.deviceID == m_renamingDeviceID) {
                if (rv.editBox)
                    rv.editBox.Visibility(wux::Visibility::Collapsed);
                if (rv.nameBlock)
                    rv.nameBlock.Visibility(wux::Visibility::Visible);
                break;
            }
        }
        m_renamingDeviceID.clear();
        if (restoreFocus && m_deviceList) {
            m_deviceList.Focus(wux::FocusState::Keyboard);
        }
    }

    void CommitInlineRename(std::string const &id, std::string const &rawName) {
        CancelInlineRename(true);
        size_t s = rawName.find_first_not_of(" \t\r\n");
        size_t e = rawName.find_last_not_of(" \t\r\n");
        if (s == std::string::npos)
            return;
        std::string trimmed = rawName.substr(s, e - s + 1);
        if (auto cur = m_app->FindDevice(id); cur && cur->displayName == trimmed) {
            return;
        }
        m_app->Bridge().RenameDevice(id, trimmed);
        m_app->RefreshDeviceCache();
        m_app->NotifyAllWindows();
    }

    void RemoveSelectedFromLibrary() {
        if (m_selectedDeviceID.empty())
            return;
        auto dev = m_app->FindDevice(m_selectedDeviceID);
        if (!dev)
            return;
        std::string removedId = dev->id;
        std::string removedName = dev->displayName;
        m_app->Bridge().RemoveDevice(removedId);
        m_app->RefreshDeviceCache();
        m_selectedDeviceID.clear();
        SyncDeviceList();
        ShowInfoBanner(muxc::InfoBarSeverity::Informational, L"Removed",
                       Utf8ToWide(removedName + " removed. Disk files kept."), L"Undo",
                       [this, removedId, removedName]() {
                           m_app->Bridge().AddDevice(removedId, removedName);
                           m_app->RefreshDeviceCache();
                           m_selectedDeviceID = removedId;
                           SyncDeviceList();
                       });
    }

    void ConfirmDeleteDevice(std::string const &id, std::string const &name) {
        auto dev = m_app->FindDevice(id);
        bool isRunning = dev && dev->status == "Running";
        std::wstring mainInstr = L"Delete " + Utf8ToWide(name) + L"?";
        std::wstring content = isRunning ? L"This device is currently running. Deleting it will shut down the session "
                                           L"and permanently delete its disk, installed apps, and saved state."
                                         : L"This permanently deletes the device's disk, installed apps, and saved "
                                           L"state. Shared firmware caches are not affected.";
        std::vector<TASKDIALOG_BUTTON> btns = {{IDOK, isRunning ? L"Shut down and delete" : L"Delete device"},
                                               {IDCANCEL, L"Cancel"}};
        int choice = NativeDialogs::ShowOwnerTaskDialog(m_hwnd, L"Delete device", mainInstr.c_str(), content.c_str(),
                                                        btns, IDCANCEL, TD_WARNING_ICON);
        if (choice == IDOK) {
            if (isRunning)
                m_app->ShutDownDevice(id);
            m_app->Bridge().RemoveDevice(id);
            m_app->RefreshDeviceCache();
            m_selectedDeviceID.clear();
            SyncDeviceList();
        }
    }

    static std::wstring FormatDeviceCount(size_t n) {
        wchar_t buf[64];
        swprintf_s(buf, n == 1 ? L"%zu device in library" : L"%zu devices in library", n);
        return buf;
    }

    // MARK: - Storage Page (clean responsive Windows 11 layout at any width including maximized/full-screen)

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
        root.MaxWidth(1000);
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
            if (bytes >= 1024LL * 1024 * 1024) {
                swprintf_s(buf, L"%.2f GB", static_cast<double>(bytes) / (1024.0 * 1024.0 * 1024.0));
            } else if (bytes >= 1024LL * 1024) {
                swprintf_s(buf, L"%.1f MB", static_cast<double>(bytes) / (1024.0 * 1024.0));
            } else if (bytes >= 1024LL) {
                swprintf_s(buf, L"%.1f KB", static_cast<double>(bytes) / 1024.0);
            } else {
                swprintf_s(buf, L"%lld B", static_cast<long long>(bytes));
            }
            return buf;
        };

        auto devCountStr = FormatDeviceCount(m_app->Devices().size());
        if (st.measured) {
            devCountStr += L" · " + fmtBytes(st.devicesBytes);
        }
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
            NavigateTo(Page::Storage);
        });
        std::wstring totalSub = st.measured ? fmtBytes(st.totalBytes) : L"Calculating…";
        root.Children().Append(MakeSettingsCard(L"\uEDA2", L"Total storage", totalSub.c_str(), refreshStorageBtn));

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
            NavigateTo(Page::Storage);
        });
        std::wstring ipswSub = st.measured ? fmtBytes(st.ipswBytes) : L"0 B";
        root.Children().Append(MakeSettingsCard(L"\uE74D", L"Firmware cache", ipswSub.c_str(), cleanBtn));

        outer.Children().Append(root);
        sv.Content(outer);
        return sv;
    }

    // MARK: - Settings Page (Inside NavigationView content frame with sidebar intact)

    wux::UIElement BuildSettingsPage() {
        wuxc::ScrollViewer sv;
        sv.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        sv.VerticalAlignment(wux::VerticalAlignment::Stretch);
        sv.HorizontalScrollBarVisibility(wuxc::ScrollBarVisibility::Disabled);

        wuxc::Grid outer;
        outer.Padding(wux::ThicknessHelper::FromLengths(28, 24, 28, 28));
        outer.HorizontalAlignment(wux::HorizontalAlignment::Stretch);

        wuxc::StackPanel root;
        root.Spacing(8);
        root.MaxWidth(1000);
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
            auto makeFolderCard = [&](wchar_t const *glyph, wchar_t const *cardTitle, std::wstring &target) {
                wuxc::TextBlock pathSub;
                pathSub.Text(target);
                pathSub.FontSize(12);
                pathSub.Foreground(ThemeBrush(L"TextFillColorSecondaryBrush"));
                pathSub.TextTrimming(wux::TextTrimming::CharacterEllipsis);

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
                t.Text(cardTitle);
                t.FontSize(14);
                textSp.Children().Append(t);
                textSp.Children().Append(pathSub);
                wuxc::Grid::SetColumn(textSp, 1);
                row.Children().Append(textSp);

                wuxc::StackPanel btns;
                btns.Orientation(wuxc::Orientation::Horizontal);
                btns.Spacing(8);
                btns.VerticalAlignment(wux::VerticalAlignment::Center);
                wuxc::Button changeBtn;
                changeBtn.Content(winrt::box_value(L"Change…"));
                changeBtn.Click([this, &target, pathSub](auto const &, auto const &) {
                    auto picked = NativeDialogs::PickFolder(m_hwnd, L"Choose folder");
                    if (picked) {
                        target = *picked;
                        pathSub.Text(target);
                        m_app->SaveSettings();
                    }
                });
                wuxc::Button openBtn;
                openBtn.Content(winrt::box_value(L"Open"));
                openBtn.Click([&target](auto const &, auto const &) { NativeDialogs::OpenFolderInExplorer(target); });
                btns.Children().Append(changeBtn);
                btns.Children().Append(openBtn);
                wuxc::Grid::SetColumn(btns, 2);
                row.Children().Append(btns);

                card.Child(row);
                return card;
            };

            root.Children().Append(
                makeFolderCard(L"\uE722", L"Screenshots folder", m_app->Settings().screenshotFolder));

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
        return sv;
    }

    AppController *m_app = nullptr;
    HWND m_hwnd = nullptr;
    HWND m_islandHwnd = nullptr;
    wuxh::DesktopWindowXamlSource m_xamlSource{nullptr};

    wuxc::Page m_rootPage{nullptr};
    muxc::NavigationView m_navView{nullptr};
    muxc::NavigationViewItem m_navDevices{nullptr};
    muxc::InfoBadge m_runningBadge{nullptr};
    muxc::NavigationViewItem m_navStorage{nullptr};
    wuxc::Grid m_pageHost{nullptr};
    Page m_currentPage = Page::Collection;

    wuxc::ListView m_deviceList{nullptr};
    wuxc::AutoSuggestBox m_searchBox{nullptr};
    wuxc::TextBlock m_sortLabel{nullptr};
    std::vector<wuxc::ToggleMenuFlyoutItem> m_sortMenuItems;
    wuxc::AppBarButton m_openBtn{nullptr};
    wuxc::AppBarButton m_shutDownBtn{nullptr};
    wuxc::AppBarButton m_renameBtn{nullptr};
    wuxc::AppBarButton m_propsBtn{nullptr};
    wuxc::AppBarButton m_removeBtn{nullptr};
    muxc::InfoBar m_infoBar{nullptr};
    wuxc::TextBlock m_storageDevCount{nullptr};
    wuxc::Button m_copyDiagBtn{nullptr};

    std::vector<DeviceRecord> m_filteredDevices;
    std::vector<RowVisuals> m_rowVisuals;
    std::string m_lastListSignature;
    std::string m_selectedDeviceID;
    std::string m_renamingDeviceID;
    std::string m_searchQuery;
    int m_sortMode = 0;

    wuxc::StackPanel m_emptyState{nullptr};
    wuxc::TextBlock m_emptyTitle{nullptr};
    wuxc::Button m_emptyActionBtn{nullptr};
    bool m_taskbarProgressActive = false;
};
