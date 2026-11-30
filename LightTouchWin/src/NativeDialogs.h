#pragma once
#include "pch.h"

namespace NativeDialogs {

inline std::wstring GetKnownFolderPath(REFKNOWNFOLDERID id) {
    PWSTR path = nullptr;
    std::wstring result;
    if (SUCCEEDED(SHGetKnownFolderPath(id, 0, nullptr, &path)) && path) {
        result = path;
        CoTaskMemFree(path);
    }
    return result;
}

inline std::optional<std::wstring> PickFileOpen(HWND owner, wchar_t const *title, wchar_t const *filterName,
                                                wchar_t const *filterSpec) {
    winrt::com_ptr<IFileOpenDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dlg.put())))) {
        return std::nullopt;
    }
    if (title)
        dlg->SetTitle(title);
    if (filterName && filterSpec) {
        COMDLG_FILTERSPEC spec{filterName, filterSpec};
        dlg->SetFileTypes(1, &spec);
    }
    DWORD opts = 0;
    if (SUCCEEDED(dlg->GetOptions(&opts))) {
        dlg->SetOptions(opts | FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST);
    }
    if (FAILED(dlg->Show(owner))) {
        return std::nullopt;
    }
    winrt::com_ptr<IShellItem> item;
    if (FAILED(dlg->GetResult(item.put())))
        return std::nullopt;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path)
        return std::nullopt;
    std::wstring out(path);
    CoTaskMemFree(path);
    return out;
}

inline std::optional<std::wstring> PickFileSave(HWND owner, wchar_t const *title, wchar_t const *defaultName,
                                                wchar_t const *filterName, wchar_t const *filterSpec) {
    winrt::com_ptr<IFileSaveDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dlg.put())))) {
        return std::nullopt;
    }
    if (title)
        dlg->SetTitle(title);
    if (defaultName)
        dlg->SetFileName(defaultName);
    if (filterName && filterSpec) {
        COMDLG_FILTERSPEC spec{filterName, filterSpec};
        dlg->SetFileTypes(1, &spec);
    }
    if (FAILED(dlg->Show(owner)))
        return std::nullopt;
    winrt::com_ptr<IShellItem> item;
    if (FAILED(dlg->GetResult(item.put())))
        return std::nullopt;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path)
        return std::nullopt;
    std::wstring out(path);
    CoTaskMemFree(path);
    return out;
}

inline std::optional<std::wstring> PickFolder(HWND owner, wchar_t const *title) {
    winrt::com_ptr<IFileOpenDialog> dlg;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dlg.put())))) {
        return std::nullopt;
    }
    if (title)
        dlg->SetTitle(title);
    DWORD opts = 0;
    if (SUCCEEDED(dlg->GetOptions(&opts))) {
        dlg->SetOptions(opts | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM);
    }
    if (FAILED(dlg->Show(owner)))
        return std::nullopt;
    winrt::com_ptr<IShellItem> item;
    if (FAILED(dlg->GetResult(item.put())))
        return std::nullopt;
    PWSTR path = nullptr;
    if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path)
        return std::nullopt;
    std::wstring out(path);
    CoTaskMemFree(path);
    return out;
}

// Owner-bound native Win32 TaskDialogIndirect (per spec p. 12, 20: destructive actions keep Cancel focused)
inline int ShowOwnerTaskDialog(HWND owner, wchar_t const *title, wchar_t const *mainInstruction, wchar_t const *content,
                               std::vector<TASKDIALOG_BUTTON> const &buttons, int defaultButtonId,
                               PCWSTR mainIcon = nullptr) {
    TASKDIALOGCONFIG cfg{};
    cfg.cbSize = sizeof(cfg);
    cfg.hwndParent = owner;
    cfg.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION | TDF_POSITION_RELATIVE_TO_WINDOW;
    cfg.pszWindowTitle = title;
    cfg.pszMainInstruction = mainInstruction;
    cfg.pszContent = content;
    cfg.pszMainIcon = mainIcon;
    cfg.cButtons = static_cast<UINT>(buttons.size());
    cfg.pButtons = buttons.data();
    cfg.nDefaultButton = defaultButtonId;

    int pressed = IDCANCEL;
    TaskDialogIndirect(&cfg, &pressed, nullptr, nullptr);
    return pressed;
}

inline void ShowInExplorer(std::wstring const &filePath) {
    PIDLIST_ABSOLUTE pidl = ILCreateFromPathW(filePath.c_str());
    if (pidl) {
        SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
        ILFree(pidl);
    } else {
        ShellExecuteW(nullptr, L"open", filePath.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    }
}

inline void OpenFolderInExplorer(std::wstring const &dirPath) {
    std::error_code ec;
    std::filesystem::create_directories(dirPath, ec);
    ShellExecuteW(nullptr, L"open", dirPath.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
}

inline void CopyTextToClipboard(HWND owner, std::wstring const &text) {
    if (!OpenClipboard(owner))
        return;
    EmptyClipboard();
    size_t bytes = (text.size() + 1) * sizeof(wchar_t);
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (mem) {
        void *dst = GlobalLock(mem);
        if (dst) {
            memcpy(dst, text.c_str(), bytes);
            GlobalUnlock(mem);
        }
        SetClipboardData(CF_UNICODETEXT, mem);
    }
    CloseClipboard();
}

inline bool SaveBgraToPng(std::wstring const &path, const uint8_t *bgra, int width, int height) {
    if (!bgra || width <= 0 || height <= 0)
        return false;
    std::filesystem::path p(path);
    std::error_code ec;
    if (p.has_parent_path())
        std::filesystem::create_directories(p.parent_path(), ec);

    winrt::com_ptr<IWICImagingFactory> factory;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(factory.put())))) {
        return false;
    }
    winrt::com_ptr<IWICStream> stream;
    if (FAILED(factory->CreateStream(stream.put())))
        return false;
    if (FAILED(stream->InitializeFromFilename(path.c_str(), GENERIC_WRITE)))
        return false;

    winrt::com_ptr<IWICBitmapEncoder> encoder;
    if (FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, encoder.put())))
        return false;
    if (FAILED(encoder->Initialize(stream.get(), WICBitmapEncoderNoCache)))
        return false;

    winrt::com_ptr<IWICBitmapFrameEncode> frame;
    if (FAILED(encoder->CreateNewFrame(frame.put(), nullptr)))
        return false;
    if (FAILED(frame->Initialize(nullptr)))
        return false;
    if (FAILED(frame->SetSize(width, height)))
        return false;

    WICPixelFormatGUID fmt = GUID_WICPixelFormat32bppBGRA;
    if (FAILED(frame->SetPixelFormat(&fmt)))
        return false;
    UINT stride = static_cast<UINT>(width * 4);
    UINT total = stride * static_cast<UINT>(height);
    if (FAILED(frame->WritePixels(height, stride, total, const_cast<BYTE *>(bgra))))
        return false;
    if (FAILED(frame->Commit()))
        return false;
    return SUCCEEDED(encoder->Commit());
}

// Windows 7/11 Taskbar progress & state via ITaskbarList3 (explicitly released before COM shutdown)
inline winrt::com_ptr<ITaskbarList3> &TaskbarListStorage() {
    static winrt::com_ptr<ITaskbarList3> s_tb;
    return s_tb;
}

inline void ReleaseTaskbarList() { TaskbarListStorage() = nullptr; }

inline void SetTaskbarProgress(HWND hwnd, TBPFLAG state, ULONGLONG completed = 0, ULONGLONG total = 100) {
    if (!hwnd)
        return;
    auto &tb = TaskbarListStorage();
    if (!tb) {
        if (SUCCEEDED(CoCreateInstance(CLSID_TaskbarList, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(tb.put())))) {
            tb->HrInit();
        }
    }
    if (!tb)
        return;
    tb->SetProgressState(hwnd, state);
    if (state == TBPF_NORMAL || state == TBPF_PAUSED || state == TBPF_ERROR) {
        tb->SetProgressValue(hwnd, completed, total);
    }
}

inline std::string ReadClipboardText(HWND owner) {
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT) || !OpenClipboard(owner))
        return {};
    std::string result;
    if (HANDLE h = GetClipboardData(CF_UNICODETEXT)) {
        if (auto *ptr = static_cast<wchar_t const *>(GlobalLock(h))) {
            result = WideToUtf8(ptr);
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    return result;
}

} // namespace NativeDialogs
