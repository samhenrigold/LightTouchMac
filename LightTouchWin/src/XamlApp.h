#pragma once
#include "pch.h"

// Custom UWP XAML Application subclass implementing IXamlMetadataProvider
// so WinUI 2.7 (Microsoft.UI.Xaml 2.7) controls and XamlControlsResources load natively
// inside Win32 DesktopWindowXamlSource islands.
struct LightTouchXamlApp
    : winrt::Windows::UI::Xaml::ApplicationT<LightTouchXamlApp,
                                             winrt::Windows::UI::Xaml::Markup::IXamlMetadataProvider> {
    winrt::Microsoft::UI::Xaml::XamlTypeInfo::XamlControlsXamlMetaDataProvider m_provider{nullptr};
    wuxh::WindowsXamlManager m_manager{nullptr};

    LightTouchXamlApp() {
        m_manager = wuxh::WindowsXamlManager::InitializeForCurrentThread();
        m_provider = winrt::Microsoft::UI::Xaml::XamlTypeInfo::XamlControlsXamlMetaDataProvider();
        // Load WinUI 2.7 Fluent theme resources (ControlsResourcesVersion::Version2 for Windows 11 styling!)
        muxc::XamlControlsResources resources;
        resources.ControlsResourcesVersion(muxc::ControlsResourcesVersion::Version2);
        Resources().MergedDictionaries().Append(resources);
    }

    ~LightTouchXamlApp() {
        if (m_manager) {
            m_manager.Close();
            m_manager = nullptr;
        }
    }

    wux::Markup::IXamlType GetXamlType(wux::Interop::TypeName const &type) { return m_provider.GetXamlType(type); }

    wux::Markup::IXamlType GetXamlType(winrt::hstring const &fullName) { return m_provider.GetXamlType(fullName); }

    winrt::com_array<wux::Markup::XmlnsDefinition> GetXmlnsDefinitions() { return m_provider.GetXmlnsDefinitions(); }
};

// Theme helpers
enum class AppThemeMode { System = 0, Light = 1, Dark = 2 };

inline bool IsWindowsDarkMode() {
    DWORD value = 1;
    DWORD size = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size) == ERROR_SUCCESS) {
        return value == 0;
    }
    return false;
}

inline void ApplyWindowIcons(HWND hwnd) {
    static HICON s_small = nullptr;
    static HICON s_big = nullptr;
    static bool s_loaded = false;
    if (!s_loaded) {
        s_loaded = true;
        int sm = std::max(16, GetSystemMetrics(SM_CXSMICON));
        int lg = std::max(32, GetSystemMetrics(SM_CXICON));
        HINSTANCE hInst = GetModuleHandleW(nullptr);
        s_small = static_cast<HICON>(LoadImageW(hInst, MAKEINTRESOURCEW(1), IMAGE_ICON, sm, sm, LR_DEFAULTCOLOR));
        s_big = static_cast<HICON>(LoadImageW(hInst, MAKEINTRESOURCEW(1), IMAGE_ICON, lg, lg, LR_DEFAULTCOLOR));
        if (!s_small || !s_big) {
            wchar_t exePath[MAX_PATH]{};
            GetModuleFileNameW(nullptr, exePath, MAX_PATH);
            std::wstring icoPath = (std::filesystem::path(exePath).parent_path() / L"assets\\LightTouch.ico").wstring();
            if (!s_small)
                s_small = static_cast<HICON>(LoadImageW(nullptr, icoPath.c_str(), IMAGE_ICON, sm, sm, LR_LOADFROMFILE));
            if (!s_big)
                s_big = static_cast<HICON>(LoadImageW(nullptr, icoPath.c_str(), IMAGE_ICON, lg, lg, LR_LOADFROMFILE));
        }
    }
    if (s_small)
        SendMessageW(hwnd, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(s_small));
    if (s_big)
        SendMessageW(hwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(s_big));
}

inline void ApplyTitleBarTheme(HWND hwnd, bool isDark) {
    BOOL dark = isDark ? TRUE : FALSE;
    DwmSetWindowAttribute(hwnd, 20 /*DWMWA_USE_IMMERSIVE_DARK_MODE*/, &dark, sizeof(dark));
    DWORD cornerPref = 2 /*DWMWCP_ROUND*/;
    DwmSetWindowAttribute(hwnd, 33 /*DWMWA_WINDOW_CORNER_PREFERENCE*/, &cornerPref, sizeof(cornerPref));
    COLORREF captionColor = isDark ? RGB(0x20, 0x20, 0x20) : RGB(0xF3, 0xF3, 0xF3);
    DwmSetWindowAttribute(hwnd, 35 /*DWMWA_CAPTION_COLOR*/, &captionColor, sizeof(captionColor));
    COLORREF borderColor = isDark ? RGB(0x3A, 0x3A, 0x3A) : RGB(0xD0, 0xD0, 0xD0);
    DwmSetWindowAttribute(hwnd, 34 /*DWMWA_BORDER_COLOR*/, &borderColor, sizeof(borderColor));
}

inline LRESULT HandleThemeEraseBkgnd(HWND hwnd, HDC hdc, bool isDark) {
    RECT rc{};
    GetClientRect(hwnd, &rc);
    HBRUSH br = CreateSolidBrush(isDark ? RGB(0x20, 0x20, 0x20) : RGB(0xF3, 0xF3, 0xF3));
    FillRect(hdc, &rc, br);
    DeleteObject(br);
    return 1;
}

inline LRESULT HandleDpiChanged(HWND hwnd, LPARAM lParam) {
    auto const *suggested = reinterpret_cast<RECT const *>(lParam);
    if (suggested) {
        SetWindowPos(hwnd, nullptr, suggested->left, suggested->top, suggested->right - suggested->left,
                     suggested->bottom - suggested->top, SWP_NOZORDER | SWP_NOACTIVATE);
    }
    return 0;
}

inline wuxm::Imaging::BitmapImage GetCachedBitmapFromUri(std::wstring const &uriStr, int decodePixelHeight = 0) {
    if (uriStr.empty())
        return nullptr;
    static std::unordered_map<std::wstring, wuxm::Imaging::BitmapImage> s_uriCache;
    std::wstring key = uriStr + L"#" + std::to_wstring(decodePixelHeight);
    auto it = s_uriCache.find(key);
    if (it != s_uriCache.end())
        return it->second;
    try {
        wuxm::Imaging::BitmapImage bmp{wf::Uri{uriStr}};
        if (decodePixelHeight > 0)
            bmp.DecodePixelHeight(decodePixelHeight);
        s_uriCache.emplace(std::move(key), bmp);
        return bmp;
    } catch (...) {
        return nullptr;
    }
}

inline wuxm::Imaging::BitmapImage GetCachedBitmap(std::wstring const &filePath, int decodePixelHeight = 0) {
    if (filePath.empty() || GetFileAttributesW(filePath.c_str()) == INVALID_FILE_ATTRIBUTES)
        return nullptr;
    std::wstring uriStr = L"file:///";
    uriStr.reserve(filePath.size() + 8);
    for (wchar_t ch : filePath) {
        uriStr.push_back(ch == L'\\' ? L'/' : ch);
    }
    return GetCachedBitmapFromUri(uriStr, decodePixelHeight);
}

inline wuxc::Image MakeThumbImage(std::wstring const &filePath, double width, double height) {
    wuxc::Image img;
    img.Width(width);
    img.Height(height);
    img.Stretch(wuxm::Stretch::Uniform);
    int decodeH = static_cast<int>(std::max(32.0, height * 2.0));
    if (auto bmp = GetCachedBitmap(filePath, decodeH)) {
        img.Source(bmp);
    }
    return img;
}

inline wux::ElementTheme ResolveElementTheme(AppThemeMode mode) {
    switch (mode) {
        case AppThemeMode::Light:
            return wux::ElementTheme::Light;
        case AppThemeMode::Dark:
            return wux::ElementTheme::Dark;
        default:
            return IsWindowsDarkMode() ? wux::ElementTheme::Dark : wux::ElementTheme::Light;
    }
}

inline bool IsThemeDark(AppThemeMode mode) { return ResolveElementTheme(mode) == wux::ElementTheme::Dark; }

inline std::wstring Utf8ToWide(std::string_view s) {
    if (s.empty())
        return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring out(len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), len);
    return out;
}

inline std::string WideToUtf8(std::wstring_view s) {
    if (s.empty())
        return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0, nullptr, nullptr);
    std::string out(len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), len, nullptr, nullptr);
    return out;
}

inline wuxm::SolidColorBrush MakeBrush(uint8_t a, uint8_t r, uint8_t g, uint8_t b) {
    return wuxm::SolidColorBrush(wui::ColorHelper::FromArgb(a, r, g, b));
}

inline wuxm::Brush SemanticBrushForTheme(wchar_t const *key, AppThemeMode mode) {
    bool dark = IsThemeDark(mode);
    if (key) {
        if (wcscmp(key, L"TextFillColorPrimaryBrush") == 0)
            return dark ? MakeBrush(0xFF, 0xFF, 0xFF, 0xFF) : MakeBrush(0xE4, 0x00, 0x00, 0x00);
        if (wcscmp(key, L"TextFillColorSecondaryBrush") == 0)
            return dark ? MakeBrush(0xC5, 0xFF, 0xFF, 0xFF) : MakeBrush(0x9E, 0x00, 0x00, 0x00);
        if (wcscmp(key, L"TextFillColorTertiaryBrush") == 0)
            return dark ? MakeBrush(0x87, 0xFF, 0xFF, 0xFF) : MakeBrush(0x72, 0x00, 0x00, 0x00);
        if (wcscmp(key, L"TextFillColorDisabledBrush") == 0)
            return dark ? MakeBrush(0x5D, 0xFF, 0xFF, 0xFF) : MakeBrush(0x5C, 0x00, 0x00, 0x00);
        if (wcscmp(key, L"CardBackgroundFillColorDefaultBrush") == 0)
            return dark ? MakeBrush(0xFF, 0x2B, 0x2B, 0x2B) : MakeBrush(0xFF, 0xFB, 0xFB, 0xFB);
        if (wcscmp(key, L"CardBackgroundFillColorSecondaryBrush") == 0)
            return dark ? MakeBrush(0xFF, 0x26, 0x26, 0x26) : MakeBrush(0xFF, 0xF6, 0xF6, 0xF6);
        if (wcscmp(key, L"CardStrokeColorDefaultBrush") == 0 || wcscmp(key, L"DividerStrokeColorDefaultBrush") == 0)
            return dark ? MakeBrush(0x22, 0xFF, 0xFF, 0xFF) : MakeBrush(0x16, 0x00, 0x00, 0x00);
        if (wcscmp(key, L"LayerFillColorDefaultBrush") == 0)
            return dark ? MakeBrush(0xFF, 0x27, 0x27, 0x27) : MakeBrush(0xFF, 0xFA, 0xFA, 0xFA);
        if (wcscmp(key, L"SubtleFillColorSecondaryBrush") == 0)
            return dark ? MakeBrush(0x12, 0xFF, 0xFF, 0xFF) : MakeBrush(0x0A, 0x00, 0x00, 0x00);
    }
    auto themeKey = winrt::box_value(dark ? L"Dark" : L"Light");
    auto resKey = winrt::box_value(key);

    auto searchDict = [&](wux::ResourceDictionary const &dict) -> wuxm::Brush {
        auto td = dict.ThemeDictionaries();
        if (td.HasKey(themeKey)) {
            if (auto sub = td.Lookup(themeKey).try_as<wux::ResourceDictionary>()) {
                if (sub.HasKey(resKey)) {
                    if (auto b = sub.Lookup(resKey).try_as<wuxm::Brush>())
                        return b;
                }
            }
        }
        for (auto const &md : dict.MergedDictionaries()) {
            auto mtd = md.ThemeDictionaries();
            if (mtd.HasKey(themeKey)) {
                if (auto sub = mtd.Lookup(themeKey).try_as<wux::ResourceDictionary>()) {
                    if (sub.HasKey(resKey)) {
                        if (auto b = sub.Lookup(resKey).try_as<wuxm::Brush>())
                            return b;
                    }
                }
            }
        }
        return nullptr;
    };

    auto res = wux::Application::Current().Resources();
    if (auto found = searchDict(res))
        return found;
    if (res.HasKey(resKey)) {
        if (auto b = res.Lookup(resKey).try_as<wuxm::Brush>())
            return b;
    }
    return dark ? MakeBrush(0xFF, 0x20, 0x20, 0x20) : MakeBrush(0xFF, 0xF3, 0xF3, 0xF3);
}

inline wuxm::Brush SemanticBrush(wchar_t const *key) { return SemanticBrushForTheme(key, AppThemeMode::System); }

inline void SetAccessKey(wux::UIElement const &el, wchar_t const *key) { el.AccessKey(key); }

inline void ApplyTextStyle(wuxc::TextBlock const &tb, wchar_t const *styleKey) {
    auto res = wux::Application::Current().Resources();
    if (res.HasKey(winrt::box_value(styleKey))) {
        tb.Style(res.Lookup(winrt::box_value(styleKey)).as<wux::Style>());
    }
}

inline void ApplyControlStyle(wux::FrameworkElement const &el, wchar_t const *styleKey) {
    auto res = wux::Application::Current().Resources();
    if (res.HasKey(winrt::box_value(styleKey))) {
        el.Style(res.Lookup(winrt::box_value(styleKey)).as<wux::Style>());
    }
}

inline void
AddAccelerator(wux::UIElement const &item, winrt::Windows::System::VirtualKey key,
               winrt::Windows::System::VirtualKeyModifiers mods = winrt::Windows::System::VirtualKeyModifiers::None) {
    wuxi::KeyboardAccelerator acc;
    acc.Key(key);
    acc.Modifiers(mods);
    item.KeyboardAccelerators().Append(acc);
}

inline wuxc::FontIcon MakeGlyph(wchar_t const *glyph, double size = 16.0) {
    wuxc::FontIcon icon;
    icon.FontFamily(wuxm::FontFamily(L"Segoe Fluent Icons, Segoe MDL2 Assets"));
    icon.Glyph(glyph);
    icon.FontSize(size);
    return icon;
}

inline void ApplyMicaToPage(wuxc::Page const &page, AppThemeMode mode) {
    // Match DWMWA_CAPTION_COLOR (#F3F3F3 Light / #202020 Dark) exactly so the outer shell is 100% seamless!
    bool dark = IsThemeDark(mode);
    page.Background(dark ? MakeBrush(0xFF, 0x20, 0x20, 0x20) : MakeBrush(0xFF, 0xF3, 0xF3, 0xF3));
}
