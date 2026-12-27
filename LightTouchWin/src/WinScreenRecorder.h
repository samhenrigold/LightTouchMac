#pragma once

#include "pch.h"
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>

#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")

// Native Windows Media Foundation H.264 MP4 screen recorder.
// Encodes live BGRA frames directly to MP4 with zero external binaries and zero terminal windows.
class WinScreenRecorder {
  public:
    WinScreenRecorder() = default;
    ~WinScreenRecorder() { Stop(); }

    bool IsRecording() const { return m_recording; }
    std::wstring const &OutputPath() const { return m_path; }
    double ElapsedSeconds() const {
        if (!m_recording)
            return 0.0;
        return static_cast<double>(GetTickCount64() - m_startTick) / 1000.0;
    }

    bool Start(std::wstring const &mp4Path, int width, int height, int fps = 30) {
        Stop();
        // H.264 requires even width/height
        width = (width + 1) & ~1;
        height = (height + 1) & ~1;
        if (width < 16 || height < 16)
            return false;

        if (!m_mfStarted) {
            if (FAILED(MFStartup(MF_VERSION)))
                return false;
            m_mfStarted = true;
        }

        winrt::com_ptr<IMFAttributes> attrs;
        MFCreateAttributes(attrs.put(), 1);
        if (attrs)
            attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);

        winrt::com_ptr<IMFSinkWriter> writer;
        if (FAILED(MFCreateSinkWriterFromURL(mp4Path.c_str(), nullptr, attrs.get(), writer.put())))
            return false;

        // Output type: H.264
        winrt::com_ptr<IMFMediaType> outType;
        if (FAILED(MFCreateMediaType(outType.put())))
            return false;
        outType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        outType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
        outType->SetUINT32(MF_MT_AVG_BITRATE, 4000000);
        outType->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        MFSetAttributeSize(outType.get(), MF_MT_FRAME_SIZE, static_cast<UINT32>(width), static_cast<UINT32>(height));
        MFSetAttributeRatio(outType.get(), MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1);
        MFSetAttributeRatio(outType.get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

        DWORD streamIdx = 0;
        if (FAILED(writer->AddStream(outType.get(), &streamIdx)))
            return false;

        // Input type: RGB32 (BGRA)
        winrt::com_ptr<IMFMediaType> inType;
        if (FAILED(MFCreateMediaType(inType.put())))
            return false;
        inType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        inType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
        inType->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        MFSetAttributeSize(inType.get(), MF_MT_FRAME_SIZE, static_cast<UINT32>(width), static_cast<UINT32>(height));
        MFSetAttributeRatio(inType.get(), MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1);
        MFSetAttributeRatio(inType.get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

        if (FAILED(writer->SetInputMediaType(streamIdx, inType.get(), nullptr)))
            return false;
        if (FAILED(writer->BeginWriting()))
            return false;

        m_writer = std::move(writer);
        m_streamIdx = streamIdx;
        m_width = width;
        m_height = height;
        m_fps = fps;
        m_frameDuration = 10'000'000LL / fps;
        m_nextPts = 0;
        m_path = mp4Path;
        m_startTick = GetTickCount64();
        m_recording = true;
        return true;
    }

    bool WriteFrameBGRA(uint8_t const *bgra, int srcW, int srcH) {
        if (!m_recording || !m_writer || !bgra || srcW <= 0 || srcH <= 0)
            return false;

        DWORD dstStride = static_cast<DWORD>(m_width) * 4;
        DWORD bufLen = dstStride * static_cast<DWORD>(m_height);
        winrt::com_ptr<IMFMediaBuffer> buf;
        if (FAILED(MFCreateMemoryBuffer(bufLen, buf.put())))
            return false;

        BYTE *dst = nullptr;
        if (FAILED(buf->Lock(&dst, nullptr, nullptr)) || !dst)
            return false;

        memset(dst, 0, bufLen);
        int copyW = std::min(srcW, m_width);
        int copyH = std::min(srcH, m_height);
        // Media Foundation RGB32 expects bottom-up rows
        for (int y = 0; y < copyH; ++y) {
            int dstRow = m_height - 1 - y;
            memcpy(dst + static_cast<size_t>(dstRow) * dstStride,
                   bgra + static_cast<size_t>(y) * static_cast<size_t>(srcW) * 4, static_cast<size_t>(copyW) * 4);
        }
        buf->Unlock();
        buf->SetCurrentLength(bufLen);

        winrt::com_ptr<IMFSample> sample;
        if (FAILED(MFCreateSample(sample.put())))
            return false;
        sample->AddBuffer(buf.get());
        sample->SetSampleTime(m_nextPts);
        sample->SetSampleDuration(m_frameDuration);
        m_nextPts += m_frameDuration;

        return SUCCEEDED(m_writer->WriteSample(m_streamIdx, sample.get()));
    }

    std::wstring Stop() {
        if (!m_recording)
            return L"";
        m_recording = false;
        std::wstring saved = m_path;
        if (m_writer) {
            m_writer->Finalize();
            m_writer = nullptr;
        }
        return saved;
    }

  private:
    bool m_mfStarted = false;
    bool m_recording = false;
    winrt::com_ptr<IMFSinkWriter> m_writer;
    DWORD m_streamIdx = 0;
    int m_width = 0;
    int m_height = 0;
    int m_fps = 30;
    LONGLONG m_frameDuration = 333333;
    LONGLONG m_nextPts = 0;
    ULONGLONG m_startTick = 0;
    std::wstring m_path;
};
