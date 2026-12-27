#pragma once
#include "pch.h"

struct DeviceFrameSpec {
    wchar_t const *assetFile; // e.g. L"shell.png"
    int imgW;
    int imgH;
    int cutX;
    int cutY;
    int cutW;
    int cutH;
    int homeDiameter;
    int homeBottomInset;
};

namespace DeviceFrameArt {

inline std::wstring GetAssetsDir() {
    wchar_t exePath[MAX_PATH]{};
    GetModuleFileNameW(nullptr, exePath, MAX_PATH);
    std::filesystem::path p(exePath);
    return (p.parent_path() / L"assets").wstring();
}

// Exact 2D device frame geometry from LightTouchMac's HostRuntime/Board.swift
inline DeviceFrameSpec SpecForBoard(std::string const &board) {
    if (board == "n45ap") {
        return {L"shell-1g.png", 734, 1311, 70, 211, 594, 891, 112, 59};
    }
    if (board == "m68ap" || board == "n88ap") {
        return {L"shell-iphone2g.png", 383, 729, 33, 130, 320, 480, 70, 34};
    }
    if (board == "n72ap" || board == "n18ap") {
        return {L"shell.png", 737, 1318, 74, 213, 594, 891, 122, 54};
    }
    if (board == "k48ap") {
        return {L"ipad-frame.png", 852, 1108, 42, 42, 768, 1024, 31, 9};
    }
    if (board == "n81ap") {
        return {L"shell-4g.png", 696, 1310, 54, 213, 590, 886, 119, 49};
    }
    if (board == "n90ap") {
        return {L"shell-iphone4.png", 730, 1426, 48, 236, 640, 960, 140, 52};
    }
    if (board == "n42ap") {
        return {L"shell-iphone5.png", 762, 1599, 65, 236, 640, 1136, 140, 47};
    }
    // Default to iPod touch 2G frame
    return {L"shell.png", 737, 1318, 74, 213, 594, 891, 122, 54};
}

inline std::wstring FramePathForBoard(std::string const &board) {
    auto spec = SpecForBoard(board);
    return GetAssetsDir() + L"\\frames\\" + spec.assetFile;
}

inline std::wstring ThumbPathForBoard(std::string const &board) {
    if (!board.empty()) {
        std::wstring iconPath = GetAssetsDir() + L"\\icons\\" + std::wstring(board.begin(), board.end()) + L".png";
        if (GetFileAttributesW(iconPath.c_str()) != INVALID_FILE_ATTRIBUTES) {
            return iconPath;
        }
    }
    auto spec = SpecForBoard(board);
    return GetAssetsDir() + L"\\thumbs\\" + spec.assetFile;
}

inline std::wstring ThumbPathForProductType(std::string const &productType) {
    if (productType.find("iPad") != std::string::npos)
        return ThumbPathForBoard("k48ap");
    if (productType == "iPhone3,1" || productType == "iPhone3,2" || productType == "iPhone3,3")
        return ThumbPathForBoard("n90ap");
    if (productType.find("iPhone5") != std::string::npos)
        return ThumbPathForBoard("n42ap");
    if (productType == "iPhone2,1")
        return ThumbPathForBoard("n88ap");
    if (productType.find("iPhone") != std::string::npos)
        return ThumbPathForBoard("m68ap");
    if (productType == "iPod1,1")
        return ThumbPathForBoard("n45ap");
    if (productType == "iPod3,1")
        return ThumbPathForBoard("n18ap");
    if (productType == "iPod4,1")
        return ThumbPathForBoard("n81ap");
    return ThumbPathForBoard("n72ap");
}

// Decode a PNG file into 32-bit BGRA pixels via Windows Imaging Component (WIC)
inline bool LoadPngBgra(std::wstring const &path, std::vector<uint8_t> &outBgra, int &outW, int &outH) {
    winrt::com_ptr<IWICImagingFactory> factory;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(factory.put())))) {
        return false;
    }
    winrt::com_ptr<IWICBitmapDecoder> decoder;
    if (FAILED(factory->CreateDecoderFromFilename(path.c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnLoad,
                                                  decoder.put()))) {
        return false;
    }
    winrt::com_ptr<IWICBitmapFrameDecode> frame;
    if (FAILED(decoder->GetFrame(0, frame.put())))
        return false;

    UINT w = 0, h = 0;
    if (FAILED(frame->GetSize(&w, &h)) || w == 0 || h == 0)
        return false;

    winrt::com_ptr<IWICFormatConverter> converter;
    if (FAILED(factory->CreateFormatConverter(converter.put())))
        return false;
    if (FAILED(converter->Initialize(frame.get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0.0,
                                     WICBitmapPaletteTypeCustom))) {
        return false;
    }

    outW = static_cast<int>(w);
    outH = static_cast<int>(h);
    outBgra.resize(static_cast<size_t>(w) * h * 4);
    if (FAILED(converter->CopyPixels(nullptr, w * 4, static_cast<UINT>(outBgra.size()), outBgra.data()))) {
        outBgra.clear();
        return false;
    }
    return true;
}

} // namespace DeviceFrameArt
