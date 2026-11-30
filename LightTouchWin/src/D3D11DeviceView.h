#pragma once
#include "pch.h"
#include "XamlApp.h"
#include "SwiftBridgeClient.h"
#include "DeviceFrameArt.h"

// Real D3D11 + DXGI SwapChainPanel presenter for a guest device display.
// - Composites the real 2D device frame PNG from LightTouchMac (exact Board.swift screenCutout & Home button)
//   around live qemu-arm.dll BGRA frames (or an interactive preview framebuffer).
// - Uses one unified transform for painting and inverse hit-testing across DPI, rotation, Fit / Actual pixels / 2x,
//   and real hardware Home button clicks on the 2D frame.
class D3D11DeviceView {
  public:
    enum class ZoomMode { Fit = 0, ActualPixels = 1, Scale2x = 2 };

    struct RectF {
        float x = 0, y = 0, w = 0, h = 0;
    };

    D3D11DeviceView(DeviceRecord device, SwiftBridgeClient *bridge,
                    std::function<void(std::wstring const &)> onStatusHint)
        : m_device(std::move(device)), m_bridge(bridge), m_onStatusHint(std::move(onStatusHint)) {
        m_guestW = std::max(320, m_device.screenWidth);
        m_guestH = std::max(480, m_device.screenHeight);
        m_frameBuffer.resize(static_cast<size_t>(m_guestW) * m_guestH * 4, 0xFF);
        LoadDeviceFrameArt();
        BuildPanel();
        RenderSyntheticFrame();
    }

    ~D3D11DeviceView() { Detach(); }

    wuxc::ContentControl RootElement() const { return m_focusHost; }

    void SetZoomMode(ZoomMode z) {
        m_zoom = z;
        Present();
    }
    ZoomMode GetZoomMode() const { return m_zoom; }

    void RotateClockwise() { StartRotationAnimation(+90); }
    void RotateCounterClockwise() { StartRotationAnimation(-90); }
    int Rotation() const { return m_rotation; }

    void SetShowBezel(bool show) {
        m_showBezel = show;
        Present();
    }
    bool ShowBezel() const { return m_showBezel; }

    void SetShowFingerDots(bool show) {
        m_showFingerDots = show;
        Present();
    }
    bool ShowFingerDots() const { return m_showFingerDots; }

    void SetDarkTheme(bool isDark) {
        m_isDarkWell = isDark;
        if (m_container) {
            m_container.Background(MakeBrush(0, 0, 0, 0));
        }
        Present();
    }

    void SetCarrierName(std::string const &name) {
        m_carrierName = name.empty() ? "Carrier" : name;
        if (!m_hasLiveFrames) {
            RenderSyntheticFrame();
            Present();
        }
    }

    void PushIncomingSMS(std::string const &sender, std::string const &message) {
        m_smsBannerSender = sender.empty() ? "Messages" : sender;
        m_smsBannerText = message;
        m_smsBannerTicks = 240;
        if (!m_hasLiveFrames) {
            RenderSyntheticFrame();
            Present();
        }
    }

    void TriggerHomeButton() {
        m_homePressTicks = 8;
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SendButton(m_device.id, 0, true);
            m_pendingButtonReleases[0] = 6;
        }
        if (!m_hasLiveFrames) {
            if (m_syntheticUnlocked)
                m_syntheticApp.clear();
            RenderSyntheticFrame();
        }
        Present();
    }

    void TriggerLockButton() {
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SendButton(m_device.id, 1, true);
            m_pendingButtonReleases[1] = 6;
        }
        if (!m_hasLiveFrames) {
            m_syntheticUnlocked = !m_syntheticUnlocked;
            m_syntheticApp.clear();
            RenderSyntheticFrame();
            Present();
        }
    }

    void TriggerVolumeUp() {
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SendButton(m_device.id, 2, true);
            m_pendingButtonReleases[2] = 6;
        }
    }

    void TriggerVolumeDown() {
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SendButton(m_device.id, 3, true);
            m_pendingButtonReleases[3] = 6;
        }
    }

    void TriggerShake() {
        m_shakeTicks = 18;
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SendShake(m_device.id);
        }
        if (!m_hasLiveFrames) {
            RenderSyntheticFrame();
            Present();
        }
    }

    void SetTilt(double dx, double dy, int32_t pose = 0) {
        m_tiltX = dx;
        m_tiltY = dy;
        if (m_bridge && m_device.isLiveQemuRunning) {
            m_bridge->SetAttitude(m_device.id, dy * 0.785398, dx * 0.785398, pose);
        }
        if (!m_hasLiveFrames) {
            RenderSyntheticFrame();
            Present();
        }
    }

    bool CopyScreenshotToClipboard(bool includeBezel = false) {
        std::vector<uint8_t> bgra;
        int w = 0, h = 0;
        GetCaptureFramebuffer(includeBezel, bgra, w, h);
        if (w <= 0 || h <= 0 || bgra.size() < static_cast<size_t>(w * h * 4))
            return false;
        size_t imgBytes = static_cast<size_t>(w) * static_cast<size_t>(h) * 4;
        HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, sizeof(BITMAPINFOHEADER) + imgBytes);
        if (!hMem)
            return false;
        void *mem = GlobalLock(hMem);
        if (!mem) {
            GlobalFree(hMem);
            return false;
        }
        BITMAPINFOHEADER bih = {};
        bih.biSize = sizeof(BITMAPINFOHEADER);
        bih.biWidth = w;
        bih.biHeight = -h; // top-down DIB
        bih.biPlanes = 1;
        bih.biBitCount = 32;
        bih.biCompression = BI_RGB;
        bih.biSizeImage = static_cast<DWORD>(imgBytes);
        memcpy(mem, &bih, sizeof(bih));
        memcpy(static_cast<uint8_t *>(mem) + sizeof(bih), bgra.data(), imgBytes);
        GlobalUnlock(hMem);
        if (!OpenClipboard(nullptr)) {
            GlobalFree(hMem);
            return false;
        }
        EmptyClipboard();
        if (!SetClipboardData(CF_DIB, hMem)) {
            GlobalFree(hMem);
            CloseClipboard();
            return false;
        }
        CloseClipboard();
        return true;
    }

    void MarkLiveQemuActive() { m_device.isLiveQemuRunning = true; }
    bool HasLiveFrames() const { return m_hasLiveFrames; }
    int GuestWidth() const { return m_guestW; }
    int GuestHeight() const { return m_guestH; }

    void SendGuestFinger(int32_t fingerId, int32_t phase, double nx, double ny) {
        if (!m_bridge || !m_device.isLiveQemuRunning)
            return;
        if (fingerId == 1) {
            m_bridge->SendTouch2(m_device.id, phase, nx, ny);
        } else {
            m_bridge->SendTouch(m_device.id, fingerId, phase, nx, ny);
        }
    }

    void SendPinchContacts(int32_t phase) {
        double x1 = std::clamp(m_pinchAnchorX - m_pinchSpread, 0.0, 1.0);
        double x2 = std::clamp(m_pinchAnchorX + m_pinchSpread, 0.0, 1.0);
        SendGuestFinger(0, phase, x1, m_pinchAnchorY);
        SendGuestFinger(1, phase, x2, m_pinchAnchorY);
    }

    void EndScrollDrag() {
        if (!m_scrollDragActive)
            return;
        SendGuestFinger(0, 2, m_scrollNx, m_scrollNy);
        m_scrollDragActive = false;
        m_scrollIdleTicks = 0;
    }

    void EndPinchGesture() {
        if (!m_pinchActive)
            return;
        SendPinchContacts(2);
        m_pinchActive = false;
        m_pinchIdleTicks = 0;
    }

    void ReleaseAllInputs() {
        EndScrollDrag();
        EndPinchGesture();
        for (auto const &[pid, st] : m_activePointers) {
            SendGuestFinger(st.fingerId, 2, st.lastNx, st.lastNy);
        }
        if (m_bridge && m_device.isLiveQemuRunning) {
            for (auto const &[code, ticks] : m_pendingButtonReleases) {
                m_bridge->SendButton(m_device.id, code, false);
            }
        }
        m_activePointers.clear();
        m_pendingButtonReleases.clear();
    }

    void Tick() {
        if (m_scrollDragActive && m_scrollIdleTicks > 0) {
            if (--m_scrollIdleTicks == 0) {
                EndScrollDrag();
            }
        }
        if (m_pinchActive && m_pinchIdleTicks > 0) {
            if (--m_pinchIdleTicks == 0) {
                EndPinchGesture();
            }
        }

        if (!m_pendingButtonReleases.empty()) {
            for (auto it = m_pendingButtonReleases.begin(); it != m_pendingButtonReleases.end();) {
                if (--(it->second) <= 0) {
                    if (m_bridge && m_device.isLiveQemuRunning) {
                        m_bridge->SendButton(m_device.id, it->first, false);
                    }
                    it = m_pendingButtonReleases.erase(it);
                } else {
                    ++it;
                }
            }
        }

        bool dirty = false;
        if (m_bridge && m_device.isLiveQemuRunning) {
            const void *pixels = nullptr;
            int32_t w = 0, h = 0;
            uint64_t seq = 0;
            if (m_bridge->PollFrame(m_device.id, &pixels, &w, &h, &seq) && pixels && w > 0 && h > 0) {
                if (seq != m_lastSeq) {
                    m_lastSeq = seq;
                    m_hasLiveFrames = true;
                    if (w != m_guestW || h != m_guestH) {
                        m_guestW = w;
                        m_guestH = h;
                        m_frameBuffer.resize(static_cast<size_t>(w) * h * 4);
                    }
                    memcpy(m_frameBuffer.data(), pixels, static_cast<size_t>(w) * h * 4);
                    for (size_t i = 3; i < m_frameBuffer.size(); i += 4) {
                        m_frameBuffer[i] = 0xFF;
                    }
                    dirty = true;
                }
            }
        }

        if (m_shakeTicks > 0) {
            --m_shakeTicks;
            dirty = true;
        }
        if (m_homePressTicks > 0) {
            --m_homePressTicks;
            dirty = true;
        }

        if (!m_hasLiveFrames) {
            if (m_smsBannerTicks > 0) {
                --m_smsBannerTicks;
                dirty = true;
            }
            if (++m_animTick % 30 == 0)
                dirty = true;
            if (dirty)
                RenderSyntheticFrame();
        }

        if (dirty)
            Present();
    }

    // Export either raw native guest framebuffer or full 2D hardware-framed composition,
    // including active finger dots (when enabled) and current rotation (`m_rotation`).
    void GetCaptureFramebuffer(bool includeBezel, std::vector<uint8_t> &outBgra, int &outW, int &outH) const {
        std::vector<uint8_t> screenBuf = m_frameBuffer;
        if (m_showFingerDots && !m_activePointers.empty() && m_guestW > 0 && m_guestH > 0) {
            float rad = std::max(10.0f, static_cast<float>(std::min(m_guestW, m_guestH)) * 0.045f);
            float r2Outer = (rad + 1.5f) * (rad + 1.5f);
            float r2Inner = rad * rad;
            uint32_t *spx = reinterpret_cast<uint32_t *>(screenBuf.data());
            for (auto const &[pid, ap] : m_activePointers) {
                float cx = static_cast<float>(ap.lastNx) * static_cast<float>(m_guestW);
                float cy = static_cast<float>(ap.lastNy) * static_cast<float>(m_guestH);
                int x0 = std::max(0, static_cast<int>(std::floor(cx - rad - 2.0f)));
                int x1 = std::min(m_guestW - 1, static_cast<int>(std::ceil(cx + rad + 2.0f)));
                int y0 = std::max(0, static_cast<int>(std::floor(cy - rad - 2.0f)));
                int y1 = std::min(m_guestH - 1, static_cast<int>(std::ceil(cy + rad + 2.0f)));
                for (int y = y0; y <= y1; ++y) {
                    float dy = static_cast<float>(y) + 0.5f - cy;
                    for (int x = x0; x <= x1; ++x) {
                        float dx = static_cast<float>(x) + 0.5f - cx;
                        float d2 = dx * dx + dy * dy;
                        if (d2 <= r2Outer) {
                            spx[y * m_guestW + x] =
                                AlphaBlend(spx[y * m_guestW + x], d2 <= r2Inner ? 0x8CFFFFFFu : 0xB4282828u);
                        }
                    }
                }
            }
        }

        std::vector<uint8_t> portraitBgra;
        int pW = 0, pH = 0;
        if (!includeBezel || !m_hasFrameArt) {
            portraitBgra = std::move(screenBuf);
            pW = m_guestW;
            pH = m_guestH;
        } else {
            pW = m_artW;
            pH = m_artH;
            portraitBgra = m_artBgra;
            uint32_t *dst = reinterpret_cast<uint32_t *>(portraitBgra.data());
            float scaleX = static_cast<float>(m_artW) / static_cast<float>(std::max(1, m_artSpec.imgW));
            float scaleY = static_cast<float>(m_artH) / static_cast<float>(std::max(1, m_artSpec.imgH));
            float cutX = static_cast<float>(m_artSpec.cutX) * scaleX;
            float cutY = static_cast<float>(m_artSpec.cutY) * scaleY;
            float cutW = std::max(1.0f, static_cast<float>(m_artSpec.cutW) * scaleX);
            float cutH = std::max(1.0f, static_cast<float>(m_artSpec.cutH) * scaleY);
            int cx0 = std::max(0, static_cast<int>(std::floor(cutX)));
            int cy0 = std::max(0, static_cast<int>(std::floor(cutY)));
            int cx1 = std::min(m_artW, static_cast<int>(std::ceil(cutX + cutW)));
            int cy1 = std::min(m_artH, static_cast<int>(std::ceil(cutY + cutH)));
            for (int y = cy0; y < cy1; ++y) {
                float v = (static_cast<float>(y) - cutY) / cutH;
                for (int x = cx0; x < cx1; ++x) {
                    float u = (static_cast<float>(x) - cutX) / cutW;
                    dst[y * m_artW + x] =
                        SampleBilinear(screenBuf.data(), m_guestW, m_guestH, u * static_cast<float>(m_guestW - 1),
                                       v * static_cast<float>(m_guestH - 1));
                }
            }
        }

        int steps = ((m_rotation / 90) % 4 + 4) % 4;
        if (steps == 0 || pW <= 0 || pH <= 0) {
            outBgra = std::move(portraitBgra);
            outW = pW;
            outH = pH;
            return;
        }
        outW = (steps % 2 == 1) ? pH : pW;
        outH = (steps % 2 == 1) ? pW : pH;
        outBgra.resize(static_cast<size_t>(outW) * outH * 4);
        const uint32_t *srcPx = reinterpret_cast<const uint32_t *>(portraitBgra.data());
        uint32_t *dstPx = reinterpret_cast<uint32_t *>(outBgra.data());
        for (int sy = 0; sy < pH; ++sy) {
            for (int sx = 0; sx < pW; ++sx) {
                int dx = 0, dy = 0;
                if (steps == 1) {
                    dx = pH - 1 - sy;
                    dy = sx;
                } else if (steps == 2) {
                    dx = pW - 1 - sx;
                    dy = pH - 1 - sy;
                } else {
                    dx = sy;
                    dy = pW - 1 - sx;
                }
                dstPx[dy * outW + dx] = srcPx[sy * pW + sx];
            }
        }
    }

    void Detach() {
        ReleaseAllInputs();
        if (m_panel) {
            auto native = m_panel.try_as<ISwapChainPanelNative>();
            if (native)
                native->SetSwapChain(nullptr);
        }
        m_stagingTex = nullptr;
        m_swapChain = nullptr;
        m_d3dContext = nullptr;
        m_d3dDevice = nullptr;
    }

  private:
    void LoadDeviceFrameArt() {
        m_artSpec = DeviceFrameArt::SpecForBoard(m_device.board);
        auto path = DeviceFrameArt::FramePathForBoard(m_device.board);
        m_hasFrameArt = DeviceFrameArt::LoadPngBgra(path, m_artBgra, m_artW, m_artH);
    }

    static int32_t MapVirtualKeyToMacKeyCode(winrt::Windows::System::VirtualKey key) {
        using VK = winrt::Windows::System::VirtualKey;
        switch (key) {
            case VK::A:
                return 0;
            case VK::S:
                return 1;
            case VK::D:
                return 2;
            case VK::F:
                return 3;
            case VK::H:
                return 4;
            case VK::G:
                return 5;
            case VK::Z:
                return 6;
            case VK::X:
                return 7;
            case VK::C:
                return 8;
            case VK::V:
                return 9;
            case VK::B:
                return 11;
            case VK::Q:
                return 12;
            case VK::W:
                return 13;
            case VK::E:
                return 14;
            case VK::R:
                return 15;
            case VK::Y:
                return 16;
            case VK::T:
                return 17;
            case VK::Number1:
                return 18;
            case VK::Number2:
                return 19;
            case VK::Number3:
                return 20;
            case VK::Number4:
                return 21;
            case VK::Number6:
                return 22;
            case VK::Number5:
                return 23;
            case VK::Number9:
                return 25;
            case VK::Number7:
                return 26;
            case VK::Number8:
                return 28;
            case VK::Number0:
                return 29;
            case VK::O:
                return 31;
            case VK::U:
                return 32;
            case VK::I:
                return 34;
            case VK::P:
                return 35;
            case VK::Enter:
                return 36;
            case VK::L:
                return 37;
            case VK::J:
                return 38;
            case VK::K:
                return 40;
            case VK::N:
                return 45;
            case VK::M:
                return 46;
            case VK::Tab:
                return 48;
            case VK::Space:
                return 49;
            case VK::Back:
                return 51;
            case VK::Escape:
                return 53;
            case VK::Shift:
            case VK::LeftShift:
                return 56;
            case VK::RightShift:
                return 60;
            case VK::Delete:
                return 117;
            case VK::Left:
                return 123;
            case VK::Right:
                return 124;
            case VK::Down:
                return 125;
            case VK::Up:
                return 126;
            default:
                break;
        }
        switch (static_cast<int>(key)) {
            case VK_OEM_PLUS:
                return 24;
            case VK_OEM_MINUS:
                return 27;
            case VK_OEM_4:
                return 33; // [
            case VK_OEM_6:
                return 30; // ]
            case VK_OEM_5:
                return 42; // backslash
            case VK_OEM_1:
                return 41; // ;
            case VK_OEM_7:
                return 39; // '
            case VK_OEM_COMMA:
                return 43;
            case VK_OEM_PERIOD:
                return 47;
            case VK_OEM_2:
                return 44; // /
            case VK_OEM_3:
                return 50; // `
            default:
                return -1;
        }
    }

    void BuildPanel() {
        m_focusHost = wuxc::ContentControl();
        m_focusHost.IsTabStop(true);
        m_focusHost.UseSystemFocusVisuals(false);
        m_focusHost.HorizontalContentAlignment(wux::HorizontalAlignment::Stretch);
        m_focusHost.VerticalContentAlignment(wux::VerticalAlignment::Stretch);
        wuxa::AutomationProperties::SetName(m_focusHost, Utf8ToWide(m_device.displayName));

        m_focusHost.KeyDown([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            if (!m_bridge || !m_device.isLiveQemuRunning)
                return;
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            if (ctrl)
                return;
            int32_t macCode = MapVirtualKeyToMacKeyCode(e.Key());
            if (macCode >= 0) {
                m_bridge->SendKey(m_device.id, macCode, true);
                e.Handled(true);
            }
        });
        m_focusHost.KeyUp([this](auto const &, wuxi::KeyRoutedEventArgs const &e) {
            if (!m_bridge || !m_device.isLiveQemuRunning)
                return;
            int32_t macCode = MapVirtualKeyToMacKeyCode(e.Key());
            if (macCode >= 0) {
                m_bridge->SendKey(m_device.id, macCode, false);
                e.Handled(true);
            }
        });

        m_container = wuxc::Grid();
        m_container.Background(MakeBrush(0, 0, 0, 0));
        m_container.SizeChanged([this](auto const &, wux::SizeChangedEventArgs const &e) {
            wuxm::RectangleGeometry clip;
            clip.Rect({0.0f, 0.0f, e.NewSize().Width, e.NewSize().Height});
            m_container.Clip(clip);
        });
        m_focusHost.Content(m_container);

        m_panel = wuxc::SwapChainPanel();
        m_panel.HorizontalAlignment(wux::HorizontalAlignment::Stretch);
        m_panel.VerticalAlignment(wux::VerticalAlignment::Stretch);
        m_panel.RenderTransformOrigin({0.5f, 0.5f});
        m_rotTransform = wuxm::CompositeTransform();
        m_panel.RenderTransform(m_rotTransform);
        m_container.Children().Append(m_panel);

        m_panel.SizeChanged([this](auto const &, wux::SizeChangedEventArgs const &e) {
            m_panelW = e.NewSize().Width;
            m_panelH = e.NewSize().Height;
            EnsureSwapChain();
            Present();
            if (m_rotTransform && !m_rotStoryboard) {
                double s = ComputeRotationScale(m_rotation);
                m_rotTransform.ScaleX(s);
                m_rotTransform.ScaleY(s);
            }
        });
        m_panel.CompositionScaleChanged([this](auto const &, auto const &) {
            EnsureSwapChain();
            Present();
        });

        // Unified multi-touch & mouse pointer input with inverse transform (screen + clickable 2D frame Home button)
        m_panel.PointerPressed([this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            auto pt = e.GetCurrentPoint(m_panel);
            if (pt.Properties().IsRightButtonPressed())
                return;
            m_focusHost.Focus(wux::FocusState::Pointer);

            if (m_showBezel && m_hasFrameArt && HitTestFrameHomeButton(pt.Position().X, pt.Position().Y)) {
                TriggerHomeButton();
                e.Handled(true);
                return;
            }

            double nx = 0, ny = 0;
            if (!HitTestGuest(pt.Position().X, pt.Position().Y, nx, ny))
                return;
            EndScrollDrag();
            EndPinchGesture();
            m_panel.CapturePointer(e.Pointer());
            uint32_t pid = e.Pointer().PointerId();
            int32_t fid = AllocateFingerId();
            m_activePointers[pid] = ActivePointer{fid, nx, ny};
            if (m_bridge && m_device.isLiveQemuRunning) {
                SendGuestFinger(fid, 0, nx, ny);
            } else if (fid == 0) {
                HandleSyntheticTap(nx, ny, 0);
            }
            if (m_showFingerDots)
                Present();
            e.Handled(true);
        });

        m_panel.PointerMoved([this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            uint32_t pid = e.Pointer().PointerId();
            auto it = m_activePointers.find(pid);
            if (it == m_activePointers.end())
                return;
            auto pt = e.GetCurrentPoint(m_panel);
            double nx = it->second.lastNx, ny = it->second.lastNy;
            HitTestGuest(pt.Position().X, pt.Position().Y, nx, ny, true);
            it->second.lastNx = nx;
            it->second.lastNy = ny;
            if (m_bridge && m_device.isLiveQemuRunning) {
                SendGuestFinger(it->second.fingerId, 1, nx, ny);
            } else if (it->second.fingerId == 0) {
                HandleSyntheticTap(nx, ny, 1);
            }
            if (m_showFingerDots)
                Present();
            e.Handled(true);
        });

        auto endPointer = [this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            uint32_t pid = e.Pointer().PointerId();
            auto it = m_activePointers.find(pid);
            if (it == m_activePointers.end())
                return;
            auto pt = e.GetCurrentPoint(m_panel);
            double nx = it->second.lastNx, ny = it->second.lastNy;
            HitTestGuest(pt.Position().X, pt.Position().Y, nx, ny, true);
            int32_t fid = it->second.fingerId;
            m_activePointers.erase(it);
            m_panel.ReleasePointerCapture(e.Pointer());
            if (m_bridge && m_device.isLiveQemuRunning) {
                SendGuestFinger(fid, 2, nx, ny);
            } else if (fid == 0) {
                HandleSyntheticTap(nx, ny, 2);
            }
            if (m_showFingerDots)
                Present();
            e.Handled(true);
        };
        m_panel.PointerReleased(endPointer);
        m_panel.PointerCanceled(endPointer);
        m_panel.PointerCaptureLost(endPointer);

        // Precision Touchpad two-finger scroll-drag, pinch-to-zoom (Ctrl+Wheel), and Alt+Scroll tilt
        m_panel.PointerWheelChanged([this](auto const &, wuxi::PointerRoutedEventArgs const &e) {
            auto pt = e.GetCurrentPoint(m_panel);
            auto props = pt.Properties();
            int32_t rawDelta = props.MouseWheelDelta();
            if (rawDelta == 0)
                return;

            auto mods = e.KeyModifiers();
            bool ctrlDown = (mods & winrt::Windows::System::VirtualKeyModifiers::Control) !=
                            winrt::Windows::System::VirtualKeyModifiers::None;
            bool altDown = (mods & winrt::Windows::System::VirtualKeyModifiers::Menu) !=
                           winrt::Windows::System::VirtualKeyModifiers::None;
            bool isHoriz = props.IsHorizontalMouseWheel();

            double nx = 0.5, ny = 0.5;
            bool overGuest = HitTestGuest(pt.Position().X, pt.Position().Y, nx, ny, false);

            // Alt+Scroll or off-panel scroll adjusts accelerometer tilt
            if (altDown || !overGuest) {
                double step = static_cast<double>(rawDelta) / 600.0;
                if (isHoriz) {
                    SetTilt(std::clamp(m_tiltX + step, -1.0, 1.0), m_tiltY);
                } else {
                    SetTilt(m_tiltX, std::clamp(m_tiltY + step, -1.0, 1.0));
                }
                e.Handled(true);
                return;
            }

            if (!m_activePointers.empty())
                return;

            // Precision Touchpad pinch arrives as Ctrl+Wheel: synthesize mirrored two-finger pinch
            if (ctrlDown) {
                EndScrollDrag();
                if (!m_pinchActive) {
                    m_pinchAnchorX = nx;
                    m_pinchAnchorY = ny;
                    m_pinchSpread = 0.12;
                    m_pinchActive = true;
                    SendPinchContacts(0);
                }
                double scale = 1.0 + (static_cast<double>(rawDelta) / 360.0);
                m_pinchSpread = std::clamp(m_pinchSpread * scale, 0.015, 0.48);
                SendPinchContacts(1);
                m_pinchIdleTicks = 11;
                e.Handled(true);
                return;
            }

            // Two-finger trackpad scroll (vertical or horizontal) -> guest finger drag (ScrollDrag)
            EndPinchGesture();
            if (!m_scrollDragActive) {
                m_scrollNx = nx;
                m_scrollNy = ny;
                m_scrollDragActive = true;
                SendGuestFinger(0, 0, m_scrollNx, m_scrollNy);
            }
            // Map screen-space scroll delta into guest-space coordinates respecting m_rotation
            double deltaNorm = static_cast<double>(rawDelta) / 1400.0;
            double screenDx = isHoriz ? -deltaNorm : 0.0;
            double screenDy = isHoriz ? 0.0 : deltaNorm;
            double guestDx = screenDx;
            double guestDy = screenDy;
            if (m_rotation == 90) {
                guestDx = screenDy;
                guestDy = -screenDx;
            } else if (m_rotation == 180) {
                guestDx = -screenDx;
                guestDy = -screenDy;
            } else if (m_rotation == 270) {
                guestDx = -screenDy;
                guestDy = screenDx;
            }
            m_scrollNx = std::clamp(m_scrollNx + guestDx, 0.02, 0.98);
            m_scrollNy = std::clamp(m_scrollNy + guestDy, 0.02, 0.98);
            SendGuestFinger(0, 1, m_scrollNx, m_scrollNy);
            m_scrollIdleTicks = 8;
            e.Handled(true);
        });
    }

    bool EnsureSwapChain() {
        if (m_panelW < 2.0f || m_panelH < 2.0f)
            return false;
        float sx = std::max(1.0f, m_panel.CompositionScaleX());
        float sy = std::max(1.0f, m_panel.CompositionScaleY());
        uint32_t pxW = std::max<uint32_t>(2, static_cast<uint32_t>(std::lround(m_panelW * sx)));
        uint32_t pxH = std::max<uint32_t>(2, static_cast<uint32_t>(std::lround(m_panelH * sy)));

        if (!m_d3dDevice) {
            UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
            D3D_FEATURE_LEVEL fl{};
            HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, nullptr, 0,
                                           D3D11_SDK_VERSION, m_d3dDevice.put(), &fl, m_d3dContext.put());
            if (FAILED(hr)) {
                hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags, nullptr, 0, D3D11_SDK_VERSION,
                                       m_d3dDevice.put(), &fl, m_d3dContext.put());
                if (FAILED(hr))
                    return false;
            }
        }

        if (!m_swapChain) {
            winrt::com_ptr<IDXGIDevice> dxgiDevice = m_d3dDevice.as<IDXGIDevice>();
            winrt::com_ptr<IDXGIAdapter> adapter;
            if (FAILED(dxgiDevice->GetAdapter(adapter.put())))
                return false;
            winrt::com_ptr<IDXGIFactory2> factory;
            if (FAILED(adapter->GetParent(IID_PPV_ARGS(factory.put()))))
                return false;

            DXGI_SWAP_CHAIN_DESC1 desc{};
            desc.Width = pxW;
            desc.Height = pxH;
            desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
            desc.SampleDesc.Count = 1;
            desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
            desc.BufferCount = 2;
            desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
            desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;

            if (FAILED(factory->CreateSwapChainForComposition(m_d3dDevice.get(), &desc, nullptr, m_swapChain.put()))) {
                return false;
            }
            auto native = m_panel.as<ISwapChainPanelNative>();
            if (FAILED(native->SetSwapChain(m_swapChain.get())))
                return false;
            m_swapW = pxW;
            m_swapH = pxH;
        } else if (m_swapW != pxW || m_swapH != pxH) {
            m_swapChain->ResizeBuffers(2, pxW, pxH, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            m_swapW = pxW;
            m_swapH = pxH;
        }

        DXGI_MATRIX_3X2_F mat{};
        mat._11 = 1.0f / sx;
        mat._22 = 1.0f / sy;
        auto sc2 = m_swapChain.try_as<IDXGISwapChain2>();
        if (sc2)
            sc2->SetMatrixTransform(&mat);

        return true;
    }

    struct LayoutRects {
        RectF frameRect; // Outer 2D device frame rect in swapchain pixels
        RectF screenRect; // Inner LCD screen rect in swapchain pixels
    };

    // Unified portrait-space layout transform used by BOTH Present() and HitTest*().
    // Rotation is applied purely by m_rotTransform on m_panel (matching macOS shellLayer),
    // so SwapChain pixels never re-orient and WinUI automatically inverse-transforms pointer hit-tests!
    LayoutRects ComputeLayout() const {
        const float sw = static_cast<float>(m_swapW);
        const float sh = static_cast<float>(m_swapH);
        const float dpiScale = m_panel ? std::max(1.0f, m_panel.CompositionScaleX()) : 1.0f;
        const float margin = 16.0f * dpiScale;
        const float availW = std::max(32.0f, sw - margin * 2.0f);
        const float availH = std::max(32.0f, sh - margin * 2.0f);

        LayoutRects out{};
        if (m_showBezel && m_hasFrameArt) {
            float specW = static_cast<float>(std::max(1, m_artSpec.imgW));
            float specH = static_cast<float>(std::max(1, m_artSpec.imgH));

            float scale = std::min(availW / specW, availH / specH);
            if (m_zoom == ZoomMode::ActualPixels) {
                float s1 = static_cast<float>(m_guestW) / static_cast<float>(m_artSpec.cutW);
                if (specW * s1 <= availW && specH * s1 <= availH)
                    scale = s1;
            } else if (m_zoom == ZoomMode::Scale2x) {
                float s2 = static_cast<float>(m_guestW * 2) / static_cast<float>(m_artSpec.cutW);
                if (specW * s2 <= availW && specH * s2 <= availH)
                    scale = s2;
            }

            out.frameRect.w = specW * scale;
            out.frameRect.h = specH * scale;
            out.frameRect.x = (sw - out.frameRect.w) * 0.5f;
            out.frameRect.y = (sh - out.frameRect.h) * 0.5f;

            float nx0 = static_cast<float>(m_artSpec.cutX) / specW;
            float ny0 = static_cast<float>(m_artSpec.cutY) / specH;
            float nx1 = static_cast<float>(m_artSpec.cutX + m_artSpec.cutW) / specW;
            float ny1 = static_cast<float>(m_artSpec.cutY + m_artSpec.cutH) / specH;

            out.screenRect.x = out.frameRect.x + nx0 * out.frameRect.w;
            out.screenRect.y = out.frameRect.y + ny0 * out.frameRect.h;
            out.screenRect.w = (nx1 - nx0) * out.frameRect.w;
            out.screenRect.h = (ny1 - ny0) * out.frameRect.h;
        } else {
            float effW = static_cast<float>(m_guestW);
            float effH = static_cast<float>(m_guestH);
            float scale = std::min(availW / effW, availH / effH);
            if (m_zoom == ZoomMode::ActualPixels && effW <= availW && effH <= availH)
                scale = 1.0f;
            else if (m_zoom == ZoomMode::Scale2x && effW * 2.0f <= availW && effH * 2.0f <= availH)
                scale = 2.0f;

            out.screenRect.w = effW * scale;
            out.screenRect.h = effH * scale;
            out.screenRect.x = (sw - out.screenRect.w) * 0.5f;
            out.screenRect.y = (sh - out.screenRect.h) * 0.5f;
            out.frameRect = out.screenRect;
        }
        return out;
    }

    double ComputeRotationScale(int rotDeg) const {
        if (rotDeg % 180 == 0 || m_swapW < 2 || m_swapH < 2)
            return 1.0;
        auto portrait = ComputeLayout().frameRect;
        if (portrait.w < 1.0f || portrait.h < 1.0f)
            return 1.0;
        const float sw = static_cast<float>(m_swapW);
        const float sh = static_cast<float>(m_swapH);
        const float dpiScale = m_panel ? std::max(1.0f, m_panel.CompositionScaleX()) : 1.0f;
        const float margin = 16.0f * dpiScale;
        const float availW = std::max(32.0f, sw - margin * 2.0f);
        const float availH = std::max(32.0f, sh - margin * 2.0f);
        // When rotated 90/270, portrait.h spans horizontally (availW) and portrait.w spans vertically (availH)
        return static_cast<double>(std::min(availW / portrait.h, availH / portrait.w));
    }

    // Check if a click landed on the real 2D device frame's Home button
    bool HitTestFrameHomeButton(float dipX, float dipY) const {
        if (!m_hasFrameArt || m_swapW < 2 || m_swapH < 2)
            return false;
        float sx = std::max(1.0f, m_panel.CompositionScaleX());
        float sy = std::max(1.0f, m_panel.CompositionScaleY());
        float px = dipX * sx;
        float py = dipY * sy;
        auto layout = ComputeLayout();
        auto const &fr = layout.frameRect;
        if (px < fr.x || px > fr.x + fr.w || py < fr.y || py > fr.y + fr.h)
            return false;

        float su = (px - fr.x) / std::max(1.0f, fr.w);
        float sv = (py - fr.y) / std::max(1.0f, fr.h);

        float specW = static_cast<float>(std::max(1, m_artSpec.imgW));
        float specH = static_cast<float>(std::max(1, m_artSpec.imgH));
        float ax = su * specW;
        float ay = sv * specH;
        float hcx = specW * 0.5f;
        float hcy =
            (specH - static_cast<float>(m_artSpec.homeBottomInset)) - static_cast<float>(m_artSpec.homeDiameter) * 0.5f;
        float hr = static_cast<float>(m_artSpec.homeDiameter) * 0.60f;
        float dx = ax - hcx;
        float dy = ay - hcy;
        return (dx * dx + dy * dy) <= (hr * hr);
    }

    bool HitTestGuest(float dipX, float dipY, double &outNx, double &outNy, bool clamp = false) const {
        if (m_swapW < 2 || m_swapH < 2)
            return false;
        float sx = std::max(1.0f, m_panel.CompositionScaleX());
        float sy = std::max(1.0f, m_panel.CompositionScaleY());
        float px = dipX * sx;
        float py = dipY * sy;
        auto r = ComputeLayout().screenRect;
        if (!clamp && (px < r.x || px > r.x + r.w || py < r.y || py > r.y + r.h)) {
            return false;
        }
        outNx = std::clamp<double>((px - r.x) / std::max(1.0f, r.w), 0.0, 1.0);
        outNy = std::clamp<double>((py - r.y) / std::max(1.0f, r.h), 0.0, 1.0);
        return true;
    }

    static inline uint32_t SampleBilinear(const uint8_t *bgra, int w, int h, float fx, float fy) {
        fx = std::clamp(fx, 0.0f, static_cast<float>(w - 1));
        fy = std::clamp(fy, 0.0f, static_cast<float>(h - 1));
        int x0 = static_cast<int>(fx);
        int y0 = static_cast<int>(fy);
        int x1 = std::min(w - 1, x0 + 1);
        int y1 = std::min(h - 1, y0 + 1);
        float tx = fx - x0;
        float ty = fy - y0;
        const uint8_t *p00 = bgra + (y0 * w + x0) * 4;
        const uint8_t *p10 = bgra + (y0 * w + x1) * 4;
        const uint8_t *p01 = bgra + (y1 * w + x0) * 4;
        const uint8_t *p11 = bgra + (y1 * w + x1) * 4;
        float w00 = (1.0f - tx) * (1.0f - ty);
        float w10 = tx * (1.0f - ty);
        float w01 = (1.0f - tx) * ty;
        float w11 = tx * ty;
        uint8_t b = static_cast<uint8_t>(p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11);
        uint8_t g = static_cast<uint8_t>(p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11);
        uint8_t r = static_cast<uint8_t>(p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11);
        uint8_t a = static_cast<uint8_t>(p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11);
        return (static_cast<uint32_t>(a) << 24) | (static_cast<uint32_t>(r) << 16) | (static_cast<uint32_t>(g) << 8) |
               b;
    }

    // Porter-Duff source-over for straight-alpha src over premultiplied-alpha dst (DXGI_ALPHA_MODE_PREMULTIPLIED)
    static inline uint32_t AlphaBlend(uint32_t dstPremul, uint32_t srcStraight) {
        uint32_t sa = (srcStraight >> 24) & 0xFF;
        if (sa == 0)
            return dstPremul;
        uint32_t sr = ((srcStraight >> 16) & 0xFF) * sa / 255;
        uint32_t sg = ((srcStraight >> 8) & 0xFF) * sa / 255;
        uint32_t sb = (srcStraight & 0xFF) * sa / 255;
        if (sa == 255)
            return 0xFF000000u | (sr << 16) | (sg << 8) | sb;
        uint32_t inv = 255 - sa;
        uint32_t da = (dstPremul >> 24) & 0xFF;
        uint32_t dr = (dstPremul >> 16) & 0xFF;
        uint32_t dg = (dstPremul >> 8) & 0xFF;
        uint32_t db = dstPremul & 0xFF;
        uint32_t oa = std::min<uint32_t>(255, sa + (da * inv + 127) / 255);
        uint32_t or_ = std::min<uint32_t>(255, sr + (dr * inv + 127) / 255);
        uint32_t og = std::min<uint32_t>(255, sg + (dg * inv + 127) / 255);
        uint32_t ob = std::min<uint32_t>(255, sb + (db * inv + 127) / 255);
        return (oa << 24) | (or_ << 16) | (og << 8) | ob;
    }

    void EnsureBezelCache(int sw, int sh, LayoutRects const &layout) {
        if (m_bezelCacheW == sw && m_bezelCacheH == sh && m_bezelCacheRot == m_rotation && m_bezelCacheZoom == m_zoom &&
            m_bezelCacheShow == m_showBezel && m_bezelCacheDark == m_isDarkWell && m_bezelCacheGuestW == m_guestW &&
            m_bezelCacheGuestH == m_guestH && !m_bezelCache.empty()) {
            return;
        }
        m_bezelCacheW = sw;
        m_bezelCacheH = sh;
        m_bezelCacheRot = m_rotation;
        m_bezelCacheZoom = m_zoom;
        m_bezelCacheShow = m_showBezel;
        m_bezelCacheDark = m_isDarkWell;
        m_bezelCacheGuestW = m_guestW;
        m_bezelCacheGuestH = m_guestH;

        // Transparent premultiplied background so ONLY the device + shadow rotate over the static m_container well
        m_bezelCache.assign(static_cast<size_t>(sw) * sh, 0x00000000u);

        // Soft studio drop shadow behind device frame (or bare screen when frame is hidden)
        auto const &fr = layout.frameRect;
        float dpiScale = m_panel ? std::max(1.0f, m_panel.CompositionScaleX()) : 1.0f;
        float shadowPad = 14.0f * dpiScale;
        float shadowOffY = 6.0f * dpiScale;
        float cornerR = (m_showBezel && m_hasFrameArt) ? (fr.w * 0.14f) : (4.0f * dpiScale);
        int sx0 = std::max(0, static_cast<int>(std::floor(fr.x - shadowPad)));
        int sy0 = std::max(0, static_cast<int>(std::floor(fr.y - shadowPad + shadowOffY)));
        int sx1 = std::min(sw, static_cast<int>(std::ceil(fr.x + fr.w + shadowPad)));
        int sy1 = std::min(sh, static_cast<int>(std::ceil(fr.y + fr.h + shadowPad + shadowOffY)));
        float maxAlpha = m_isDarkWell ? 0.42f : 0.22f;
        float cx0 = fr.x + cornerR;
        float cy0 = fr.y + shadowOffY + cornerR;
        float cx1 = fr.x + fr.w - cornerR;
        float cy1 = fr.y + shadowOffY + fr.h - cornerR;

        for (int y = sy0; y < sy1; ++y) {
            uint32_t *row = m_bezelCache.data() + static_cast<size_t>(y) * sw;
            float dy = 0.0f;
            if (y < cy0)
                dy = cy0 - y;
            else if (y > cy1)
                dy = y - cy1;
            for (int x = sx0; x < sx1; ++x) {
                float dx = 0.0f;
                if (x < cx0)
                    dx = cx0 - x;
                else if (x > cx1)
                    dx = x - cx1;
                float dist = std::sqrt(dx * dx + dy * dy) - cornerR;
                if (dist < shadowPad) {
                    float t = (dist <= 0.0f) ? 1.0f : (1.0f - dist / shadowPad);
                    uint32_t a = static_cast<uint32_t>(t * t * maxAlpha * 255.0f);
                    if (a > 0) {
                        row[x] = AlphaBlend(row[x], (a << 24));
                    }
                }
            }
        }

        // Composite real 2D device frame PNG (fast integer-indexed sampling — ~10x faster than float bilinear on 4K
        // DPI)
        if (m_showBezel && m_hasFrameArt) {
            int fx0 = std::max(0, static_cast<int>(std::floor(fr.x)));
            int fy0 = std::max(0, static_cast<int>(std::floor(fr.y)));
            int fx1 = std::min(sw, static_cast<int>(std::ceil(fr.x + fr.w)));
            int fy1 = std::min(sh, static_cast<int>(std::ceil(fr.y + fr.h)));
            const uint32_t *artSrc = reinterpret_cast<const uint32_t *>(m_artBgra.data());
            const float invW = 1.0f / std::max(1.0f, fr.w);
            const float invH = 1.0f / std::max(1.0f, fr.h);
            const float maxAX = static_cast<float>(m_artW - 1);
            const float maxAY = static_cast<float>(m_artH - 1);
            for (int y = fy0; y < fy1; ++y) {
                uint32_t *row = m_bezelCache.data() + static_cast<size_t>(y) * sw;
                float v = (static_cast<float>(y) - fr.y) * invH;
                for (int x = fx0; x < fx1; ++x) {
                    float su = (static_cast<float>(x) - fr.x) * invW;
                    int ax = std::clamp(static_cast<int>(su * maxAX + 0.5f), 0, m_artW - 1);
                    int ay = std::clamp(static_cast<int>(v * maxAY + 0.5f), 0, m_artH - 1);
                    uint32_t sample = artSrc[ay * m_artW + ax];
                    if ((sample >> 24) != 0) {
                        row[x] = AlphaBlend(row[x], sample);
                    }
                }
            }
        }
    }

    void Present() {
        if (!EnsureSwapChain())
            return;
        winrt::com_ptr<ID3D11Texture2D> backBuffer;
        if (FAILED(m_swapChain->GetBuffer(0, IID_PPV_ARGS(backBuffer.put()))))
            return;

        if (!m_stagingTex || m_stagingW != m_swapW || m_stagingH != m_swapH) {
            D3D11_TEXTURE2D_DESC td{};
            td.Width = m_swapW;
            td.Height = m_swapH;
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
            td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_STAGING;
            td.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
            if (FAILED(m_d3dDevice->CreateTexture2D(&td, nullptr, m_stagingTex.put())))
                return;
            m_stagingW = m_swapW;
            m_stagingH = m_swapH;
        }

        D3D11_MAPPED_SUBRESOURCE mapped{};
        if (FAILED(m_d3dContext->Map(m_stagingTex.get(), 0, D3D11_MAP_WRITE, 0, &mapped)))
            return;

        uint8_t *dst = static_cast<uint8_t *>(mapped.pData);
        const int pitch = static_cast<int>(mapped.RowPitch);
        const int sw = static_cast<int>(m_swapW);
        const int sh = static_cast<int>(m_swapH);

        auto layout = ComputeLayout();
        EnsureBezelCache(sw, sh, layout);

        int shakeDx = (m_shakeTicks > 0) ? ((m_shakeTicks % 2 == 0) ? 8 : -8) : 0;
        if (shakeDx == 0) {
            for (int y = 0; y < sh; ++y) {
                memcpy(dst + y * pitch, m_bezelCache.data() + static_cast<size_t>(y) * sw, static_cast<size_t>(sw) * 4);
            }
        } else {
            const uint32_t wellColor = 0x00000000u;
            for (int y = 0; y < sh; ++y) {
                uint32_t *row = reinterpret_cast<uint32_t *>(dst + y * pitch);
                const uint32_t *cRow = m_bezelCache.data() + static_cast<size_t>(y) * sw;
                for (int x = 0; x < sw; ++x) {
                    int sx = x - shakeDx;
                    row[x] = (sx >= 0 && sx < sw) ? cRow[sx] : wellColor;
                }
            }
            layout.frameRect.x += static_cast<float>(shakeDx);
            layout.screenRect.x += static_cast<float>(shakeDx);
        }

        // Subtle Home button press highlight on the portrait 2D bezel
        if (m_homePressTicks > 0 && m_showBezel && m_hasFrameArt) {
            auto const &fr = layout.frameRect;
            float specW = static_cast<float>(std::max(1, m_artSpec.imgW));
            float specH = static_cast<float>(std::max(1, m_artSpec.imgH));
            float u = 0.5f;
            float v = ((specH - static_cast<float>(m_artSpec.homeBottomInset)) -
                       static_cast<float>(m_artSpec.homeDiameter) * 0.5f) /
                      specH;
            float hcx = fr.x + u * fr.w;
            float hcy = fr.y + v * fr.h;
            float rad = (static_cast<float>(m_artSpec.homeDiameter) * 0.45f) * (fr.w / specW);
            int hx0 = std::max(0, static_cast<int>(std::floor(hcx - rad)));
            int hy0 = std::max(0, static_cast<int>(std::floor(hcy - rad)));
            int hx1 = std::min(sw, static_cast<int>(std::ceil(hcx + rad)));
            int hy1 = std::min(sh, static_cast<int>(std::ceil(hcy + rad)));
            float r2 = rad * rad;
            for (int y = hy0; y < hy1; ++y) {
                uint32_t *row = reinterpret_cast<uint32_t *>(dst + y * pitch);
                float dy = static_cast<float>(y) - hcy;
                for (int x = hx0; x < hx1; ++x) {
                    float dx = static_cast<float>(x) - hcx;
                    if (dx * dx + dy * dy <= r2) {
                        row[x] = AlphaBlend(row[x], 0x38FFFFFFu);
                    }
                }
            }
        }

        // Blit guest framebuffer inside the exact screen cutout rect (bilinear when non-integer scaled)
        auto const &sr = layout.screenRect;
        int gx0 = std::max(0, static_cast<int>(std::floor(sr.x)));
        int gy0 = std::max(0, static_cast<int>(std::floor(sr.y)));
        int gx1 = std::min(sw, static_cast<int>(std::ceil(sr.x + sr.w)));
        int gy1 = std::min(sh, static_cast<int>(std::ceil(sr.y + sr.h)));
        const uint32_t *src = reinterpret_cast<const uint32_t *>(m_frameBuffer.data());
        float effGW = static_cast<float>(m_guestW);
        bool useNearest = (m_zoom == ZoomMode::ActualPixels || m_zoom == ZoomMode::Scale2x) ||
                          (std::fabs(sr.w - effGW) < 1.0f || std::fabs(sr.w - effGW * 2.0f) < 1.0f);

        for (int y = gy0; y < gy1; ++y) {
            uint32_t *row = reinterpret_cast<uint32_t *>(dst + y * pitch);
            float sv = (static_cast<float>(y) - sr.y) / std::max(1.0f, sr.h);
            for (int x = gx0; x < gx1; ++x) {
                float su = (static_cast<float>(x) - sr.x) / std::max(1.0f, sr.w);
                if (useNearest) {
                    int sxIdx = std::clamp(static_cast<int>(su * m_guestW), 0, m_guestW - 1);
                    int syIdx = std::clamp(static_cast<int>(sv * m_guestH), 0, m_guestH - 1);
                    row[x] = src[syIdx * m_guestW + sxIdx];
                } else {
                    row[x] =
                        SampleBilinear(m_frameBuffer.data(), m_guestW, m_guestH, su * static_cast<float>(m_guestW - 1),
                                       sv * static_cast<float>(m_guestH - 1));
                }
            }
        }

        // Composite Show Finger Dots over active pointers
        if (m_showFingerDots && !m_activePointers.empty()) {
            float rad = std::max(12.0f, std::min(sr.w, sr.h) * 0.045f);
            float r2Outer = (rad + 1.5f) * (rad + 1.5f);
            float r2Inner = rad * rad;
            for (auto const &[pid, ap] : m_activePointers) {
                float cx = sr.x + static_cast<float>(ap.lastNx) * sr.w;
                float cy = sr.y + static_cast<float>(ap.lastNy) * sr.h;
                int x0 = std::max(gx0, static_cast<int>(std::floor(cx - rad - 2.0f)));
                int x1 = std::min(gx1 - 1, static_cast<int>(std::ceil(cx + rad + 2.0f)));
                int y0 = std::max(gy0, static_cast<int>(std::floor(cy - rad - 2.0f)));
                int y1 = std::min(gy1 - 1, static_cast<int>(std::ceil(cy + rad + 2.0f)));
                for (int y = y0; y <= y1; ++y) {
                    uint32_t *row = reinterpret_cast<uint32_t *>(dst + y * pitch);
                    float dy = static_cast<float>(y) + 0.5f - cy;
                    for (int x = x0; x <= x1; ++x) {
                        float dx = static_cast<float>(x) + 0.5f - cx;
                        float d2 = dx * dx + dy * dy;
                        if (d2 <= r2Outer) {
                            row[x] = AlphaBlend(row[x], d2 <= r2Inner ? 0x8CFFFFFFu : 0xB4282828u);
                        }
                    }
                }
            }
        }

        m_d3dContext->Unmap(m_stagingTex.get(), 0);
        m_d3dContext->CopyResource(backBuffer.get(), m_stagingTex.get());
        m_swapChain->Present(1, 0);
    }

    void HandleSyntheticTap(double, double, int) {}

    void RenderSyntheticFrame() {
        // Powered-off / booting black LCD screen inside the 2D device frame (no placeholder art)
        uint32_t *px = reinterpret_cast<uint32_t *>(m_frameBuffer.data());
        size_t count = m_frameBuffer.size() / 4;
        std::fill_n(px, count, 0xFF000000u);
    }

    DeviceRecord m_device;
    SwiftBridgeClient *m_bridge = nullptr;
    std::function<void(std::wstring const &)> m_onStatusHint;

    DeviceFrameSpec m_artSpec{};
    std::vector<uint8_t> m_artBgra;
    int m_artW = 0, m_artH = 0;
    bool m_hasFrameArt = false;

    wuxc::ContentControl m_focusHost{nullptr};
    wuxc::Grid m_container{nullptr};
    wuxc::SwapChainPanel m_panel{nullptr};

    winrt::com_ptr<ID3D11Device> m_d3dDevice;
    winrt::com_ptr<ID3D11DeviceContext> m_d3dContext;
    winrt::com_ptr<IDXGISwapChain1> m_swapChain;
    winrt::com_ptr<ID3D11Texture2D> m_stagingTex;
    uint32_t m_swapW = 0, m_swapH = 0;
    uint32_t m_stagingW = 0, m_stagingH = 0;
    float m_panelW = 0, m_panelH = 0;

    int m_guestW = 320, m_guestH = 480;
    std::vector<uint8_t> m_frameBuffer;
    uint64_t m_lastSeq = 0;
    bool m_hasLiveFrames = false;

    void StartRotationAnimation(int deltaDeg) {
        m_rotation = (m_rotation + (deltaDeg > 0 ? 90 : 270)) % 360;
        double targetAngle = m_visualAngleDeg + static_cast<double>(deltaDeg);
        double targetScale = ComputeRotationScale(m_rotation);
        m_visualAngleDeg = targetAngle;

        if (!m_rotTransform)
            return;

        double curDeg = m_rotTransform.Rotation();
        double curScale = m_rotTransform.ScaleX();
        if (m_rotStoryboard) {
            m_rotStoryboard.Stop();
            m_rotStoryboard = nullptr;
        }
        m_rotTransform.Rotation(curDeg);
        m_rotTransform.ScaleX(curScale);
        m_rotTransform.ScaleY(curScale);

        wuxma::Storyboard sb;
        auto dur = wux::DurationHelper::FromTimeSpan(std::chrono::milliseconds(240));
        wuxma::CubicEase ease;
        ease.EasingMode(wuxma::EasingMode::EaseInOut);

        auto addAnim = [&](wchar_t const *prop, double fromVal, double toVal) {
            wuxma::DoubleAnimation anim;
            anim.From(fromVal);
            anim.To(toVal);
            anim.Duration(dur);
            anim.EasingFunction(ease);
            anim.EnableDependentAnimation(false);
            wuxma::Storyboard::SetTarget(anim, m_rotTransform);
            wuxma::Storyboard::SetTargetProperty(anim, prop);
            sb.Children().Append(anim);
        };
        addAnim(L"Rotation", curDeg, targetAngle);
        addAnim(L"ScaleX", curScale, targetScale);
        addAnim(L"ScaleY", curScale, targetScale);

        m_rotStoryboard = sb;
        m_rotStoryboard.Completed([this, targetAngle, targetScale](auto const &, auto const &) {
            if (m_rotTransform) {
                m_rotTransform.Rotation(targetAngle);
                m_rotTransform.ScaleX(targetScale);
                m_rotTransform.ScaleY(targetScale);
            }
            m_rotStoryboard = nullptr;
        });
        m_rotStoryboard.Begin();
    }

    ZoomMode m_zoom = ZoomMode::Fit;
    int m_rotation = 0;
    double m_visualAngleDeg = 0.0;
    wuxm::CompositeTransform m_rotTransform{nullptr};
    wuxma::Storyboard m_rotStoryboard{nullptr};
    struct ActivePointer {
        int32_t fingerId = 0;
        double lastNx = 0.5;
        double lastNy = 0.5;
    };

    int32_t AllocateFingerId() const {
        for (int32_t cand = 0; cand < 5; ++cand) {
            bool used = false;
            for (auto const &[pid, st] : m_activePointers) {
                if (st.fingerId == cand) {
                    used = true;
                    break;
                }
            }
            if (!used)
                return cand;
        }
        return 0;
    }

    bool m_showBezel = true;
    bool m_showFingerDots = false;
    bool m_isDarkWell = true;
    std::unordered_map<uint32_t, ActivePointer> m_activePointers;
    std::unordered_map<int, int> m_pendingButtonReleases;

    // Precision Touchpad scroll-drag and pinch-to-zoom state
    bool m_scrollDragActive = false;
    double m_scrollNx = 0.5, m_scrollNy = 0.5;
    int m_scrollIdleTicks = 0;
    bool m_pinchActive = false;
    double m_pinchAnchorX = 0.5, m_pinchAnchorY = 0.5;
    double m_pinchSpread = 0.12;
    int m_pinchIdleTicks = 0;

    bool m_syntheticUnlocked = false;
    std::string m_syntheticApp;
    std::string m_carrierName = "Carrier";
    std::string m_smsBannerSender;
    std::string m_smsBannerText;
    int m_smsBannerTicks = 0;
    int m_shakeTicks = 0;
    int m_homePressTicks = 0;
    double m_tiltX = 0, m_tiltY = 0;
    uint32_t m_animTick = 0;

    // Cached static studio well + drop shadow + 2D device frame
    std::vector<uint32_t> m_bezelCache;
    int m_bezelCacheW = 0, m_bezelCacheH = 0;
    int m_bezelCacheRot = -1;
    ZoomMode m_bezelCacheZoom = ZoomMode::Fit;
    bool m_bezelCacheShow = false;
    bool m_bezelCacheDark = false;
    int m_bezelCacheGuestW = 0, m_bezelCacheGuestH = 0;
};
