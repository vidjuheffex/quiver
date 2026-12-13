// SPDX-License-Identifier: GPL-3.0-or-later
// Assisted-by: ChatGPT:GPT-6.2
// Development probe only: an independently owned message loop and
// premultiplied ARGB popup over the documented Emacs frame HWND.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define _WIN32_WINNT 0x0A00
#include <windows.h>
// GDI+ headers use COM interfaces and PROPID even for in-memory drawing.
#include <objidl.h>
#include <propidl.h>
#include <gdiplus.h>
#include <dwmapi.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using namespace Gdiplus;
struct Surface {
    HWND owner = nullptr;
    HWND overlay = nullptr;
    DWORD pid = 0;
    HANDLE owner_process = nullptr;
    HDC dc = nullptr;
    HBITMAP dib = nullptr;
    HGDIOBJ old_bitmap = nullptr;
    void* pixels = nullptr;
    RECT original_client{};
    POINT position{};
    int x = 0, y = 0, width = 0, height = 0;
    bool visible = false;

    ~Surface() {
        if (overlay) DestroyWindow(overlay);
        if (dc && old_bitmap) SelectObject(dc, old_bitmap);
        if (dib) DeleteObject(dib);
        if (dc) DeleteDC(dc);
        if (owner_process) CloseHandle(owner_process);
    }
};

void check(bool success, const char* message) {
    if (!success) {
        fprintf(stderr, "%s (Win32 error %lu)\n", message, GetLastError());
        throw std::runtime_error(message);
    }
}

void gdip(Status status, const char* message) {
    if (status != Ok) {
        fprintf(stderr, "%s (GDI+ status %d)\n", message, static_cast<int>(status));
        throw std::runtime_error(message);
    }
}

struct GdiPlus {
    ULONG_PTR token = 0;
    GdiPlus() {
        GdiplusStartupInput input;
        gdip(GdiplusStartup(&token, &input, nullptr), "GdiplusStartup");
    }
    ~GdiPlus() { if (token) GdiplusShutdown(token); }
};

bool parent_alive(const Surface& s) {
    DWORD pid = 0;
    return WaitForSingleObject(s.owner_process, 0) == WAIT_TIMEOUT &&
           IsWindow(s.owner) &&
           GetWindowThreadProcessId(s.owner, &pid) && pid == s.pid;
}

// No global topmost style. The popup is owned by the real frame,
// cannot activate, and is transparent even over nonzero-alpha pixels.
LRESULT CALLBACK overlay_proc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_NCHITTEST) return HTTRANSPARENT;
    if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (message == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(window, message, wp, lp);
}

void hide(Surface& s) {
    if (s.visible) ShowWindow(s.overlay, SW_HIDE);
    s.visible = false;
}

bool sync_window(Surface& s) {
    if (!parent_alive(s)) {
        fprintf(stderr, "retired: frame or owner process lost\n");
        return false;
    }
    if (GetDpiForWindow(s.owner) != 96) {
        fprintf(stderr, "retired: DPI changed\n");
        return false;
    }
    RECT client{};
    if (!GetClientRect(s.owner, &client)) return false;
    // This first probe tracks movement but retires rather than drawing
    // stale glyph geometry after any size or DPI change.
    if (!IsWindowVisible(s.owner) || IsIconic(s.owner)) {
        hide(s);
        return true;
    }
    if (client.right != s.original_client.right ||
        client.bottom != s.original_client.bottom) {
        fprintf(stderr, "retired: client size changed\n");
        return false;
    }
    if (GetForegroundWindow() != s.owner) {
        hide(s);
        return true;
    }
    POINT destination{s.x, s.y};
    if (!ClientToScreen(s.owner, &destination)) return false;
    if (!s.visible || destination.x != s.position.x || destination.y != s.position.y) {
        POINT source{0, 0};
        SIZE size{s.width, s.height};
        BLENDFUNCTION blend{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        check(UpdateLayeredWindow(s.overlay, nullptr, &destination, &size,
                                  s.dc, &source, 0, &blend, ULW_ALPHA) != FALSE,
              "UpdateLayeredWindow");
        s.position = destination;
        ShowWindow(s.overlay, SW_SHOWNOACTIVATE);
        s.visible = true;
    }
    return true;
}

void draw(Surface& s, const std::array<double, 8>& a,
          const std::array<double, 5>& style) {
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = s.width;
    info.bmiHeader.biHeight = -s.height; // top-down BGRA
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    s.dc = CreateCompatibleDC(nullptr);
    check(s.dc != nullptr, "CreateCompatibleDC");
    s.dib = CreateDIBSection(s.dc, &info, DIB_RGB_COLORS, &s.pixels, nullptr, 0);
    check(s.dib != nullptr && s.pixels != nullptr, "CreateDIBSection");
    s.old_bitmap = SelectObject(s.dc, s.dib);
    check(s.old_bitmap != nullptr && s.old_bitmap != HGDI_ERROR, "SelectObject");
    memset(s.pixels, 0, static_cast<size_t>(s.width) * s.height * 4);
    {
        Bitmap bitmap(s.width, s.height, s.width * 4, PixelFormat32bppPARGB,
                      static_cast<BYTE*>(s.pixels));
        gdip(bitmap.GetLastStatus(), "Bitmap");
        Graphics graphics(&bitmap);
        gdip(graphics.GetLastStatus(), "Graphics");
        gdip(graphics.SetPageUnit(UnitPixel), "SetPageUnit");
        gdip(graphics.SetSmoothingMode(SmoothingModeAntiAlias), "SetSmoothingMode");
        gdip(graphics.SetCompositingMode(CompositingModeSourceOver), "SetCompositingMode");
        auto channel = [](double v) { return static_cast<BYTE>(std::lround(v * 255)); };
        Pen pen(Color(channel(style[3]), channel(style[0]), channel(style[1]),
                      channel(style[2])), static_cast<REAL>(style[4]));
        gdip(pen.GetLastStatus(), "Pen");
        gdip(pen.SetStartCap(LineCapRound), "SetStartCap");
        gdip(pen.SetEndCap(LineCapRound), "SetEndCap");
        gdip(pen.SetLineJoin(LineJoinRound), "SetLineJoin");
        auto p = [](double x, double y) {
            return PointF(static_cast<REAL>(x), static_cast<REAL>(y));
        };
        GraphicsPath path;
        gdip(path.AddBezier(p(a[0], a[1]), p(a[2], a[3]),
                           p(a[4], a[5]), p(a[6], a[7])), "AddBezier");
        double dx = a[6] - a[4], dy = a[7] - a[5];
        const double length = std::hypot(dx, dy);
        const double chord = std::hypot(a[6] - a[0], a[7] - a[1]);
        const double back = std::min({std::clamp(4.5 * style[4], 5., 12.),
                                      .8 * length, .55 * chord});
        if (back >= 2) {
            dx /= length; dy /= length;
            const double spread = .45 * back;
            const PointF tip = p(a[6], a[7]);
            const PointF left = p(a[6]-back*dx-spread*dy, a[7]-back*dy+spread*dx);
            const PointF right = p(a[6]-back*dx+spread*dy, a[7]-back*dy-spread*dx);
            path.StartFigure();
            gdip(path.AddLine(left, tip), "AddLine");
            gdip(path.AddLine(tip, right), "AddLine");
        }
        gdip(graphics.DrawPath(&pen, &path), "DrawPath");
        graphics.Flush(FlushIntentionSync);
        gdip(graphics.GetLastStatus(), "Flush");
    }
    GdiFlush();
}

LRESULT CALLBACK occluder_proc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    if (message == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(window, message, wp, lp);
}

int run_occluder(int argc, wchar_t** argv) {
    if (argc != 6) throw std::runtime_error("Expected --occluder X Y W H");
    check(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != FALSE,
          "Occluder DPI context");
    WNDCLASSW wc{};
    wc.lpfnWndProc = occluder_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"QuiverWin32Occluder";
    wc.hbrBackground = CreateSolidBrush(RGB(93, 37, 113));
    check(wc.hbrBackground != nullptr, "CreateSolidBrush");
    check(RegisterClassW(&wc) != 0, "Register occluder");
    HWND hwnd = CreateWindowExW(WS_EX_TOOLWINDOW, wc.lpszClassName,
                                L"Quiver independent test window", WS_POPUP,
                                std::stoi(argv[2]), std::stoi(argv[3]),
                                std::stoi(argv[4]), std::stoi(argv[5]),
                                nullptr, nullptr, wc.hInstance, nullptr);
    check(hwnd != nullptr, "Create occluder");
    check(SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | SWP_NOACTIVATE) != FALSE,
          "Show occluder");
    UpdateWindow(hwnd);
    printf("occluder %llu\n",
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(hwnd)));
    fflush(stdout);
    MSG message{};
    int result;
    while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    UnregisterClassW(wc.lpszClassName, wc.hInstance);
    DeleteObject(wc.hbrBackground);
    check(result >= 0, "Occluder GetMessage");
    return 0;
}

int run(int argc, wchar_t** argv) {
    if (argc > 1 && std::wstring(argv[1]) == L"--occluder")
        return run_occluder(argc, argv);
    // HWND PID X Y W H (8 cubic values) (5 style values) output.raw
    if (argc != 21) throw std::runtime_error("Expected HWND PID clip cubic style raw-output");
    check(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != FALSE,
          "SetProcessDpiAwarenessContext");
    GdiPlus gdiplus;
    Surface s;
    s.owner = reinterpret_cast<HWND>(static_cast<uintptr_t>(std::stoull(argv[1])));
    s.pid = static_cast<DWORD>(std::stoul(argv[2]));
    s.x = std::stoi(argv[3]); s.y = std::stoi(argv[4]);
    s.width = std::stoi(argv[5]); s.height = std::stoi(argv[6]);
    if (s.x < 0 || s.y < 0 || s.width <= 0 || s.height <= 0 ||
        s.width > 8192 || s.height > 8192 ||
        static_cast<int64_t>(s.width) * s.height > 16000000)
        throw std::runtime_error("Invalid or oversized clip");
    s.owner_process = OpenProcess(SYNCHRONIZE, FALSE, s.pid);
    check(s.owner_process != nullptr && parent_alive(s), "Invalid frame owner/PID");
    check(GetAncestor(s.owner, GA_ROOT) == s.owner, "Expected top-level frame");
    check(GetDpiForWindow(s.owner) == 96, "Probe requires real 96-DPI desktop");
    check(GetClientRect(s.owner, &s.original_client) != FALSE, "GetClientRect");
    if (s.x > s.original_client.right - s.width ||
        s.y > s.original_client.bottom - s.height)
        throw std::runtime_error("Clip exceeds frame client bounds");
    std::array<double, 8> curve{};
    std::array<double, 5> style{};
    for (size_t i = 0; i < curve.size(); ++i) {
        curve[i] = std::stod(argv[7 + i]);
        if (!std::isfinite(curve[i]) || std::abs(curve[i]) > 32768)
            throw std::runtime_error("Invalid curve coordinate");
    }
    for (size_t i = 0; i < style.size(); ++i) {
        style[i] = std::stod(argv[15 + i]);
        if (!std::isfinite(style[i]) || style[i] < 0 ||
            style[i] > (i == 4 ? 20 : 1))
            throw std::runtime_error("Invalid style");
    }
    if (style[4] <= 0) throw std::runtime_error("Invalid stroke width");
    WNDCLASSW wc{};
    wc.lpfnWndProc = overlay_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"QuiverWin32Probe";
    check(RegisterClassW(&wc) != 0, "RegisterClass");
    s.overlay = CreateWindowExW(WS_EX_LAYERED | WS_EX_TRANSPARENT |
                               WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
                               wc.lpszClassName, L"Quiver development overlay",
                               WS_POPUP, 0, 0, s.width, s.height, s.owner,
                               nullptr, wc.hInstance, nullptr);
    check(s.overlay != nullptr, "CreateWindowEx");
    check(GetWindow(s.overlay, GW_OWNER) == s.owner, "Unexpected popup owner");
    draw(s, curve, style);
    check(sync_window(s) && s.visible, "Frame is not active at initial draw");
    {
        std::ofstream raw(std::filesystem::path(argv[20]), std::ios::binary);
        raw.write(static_cast<const char*>(s.pixels),
                  static_cast<std::streamsize>(s.width) * s.height * 4);
        if (!raw) throw std::runtime_error("Could not write alpha evidence");
    }
    DwmFlush();
    printf("ready %llu %ld %ld %d %d\n",
           static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(s.overlay)),
           s.position.x, s.position.y, s.width, s.height);
    fflush(stdout);
    // A bounded timer owns tracking independently of the Lisp event loop.
    check(SetTimer(s.overlay, 1, 30, nullptr) != 0, "SetTimer");
    MSG message{};
    int result;
    while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
        if (message.hwnd == s.overlay && message.message == WM_TIMER) {
            if (!sync_window(s)) break;
        } else {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    check(result >= 0, "GetMessage");
    return 0;
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception& error) {
        fprintf(stderr, "Win32 probe: %s\n", error.what());
        return 1;
    }
}
