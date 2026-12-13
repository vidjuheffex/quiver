"""Strict, real desktop smoke test for the standalone Win32 probe."""
# SPDX-License-Identifier: GPL-3.0-or-later
import ctypes as C
from ctypes import wintypes as W
import json
from pathlib import Path
import subprocess
import sys
import time

from PIL import ImageGrab, Image


user = C.WinDLL("user32", use_last_error=True)
dwm = C.WinDLL("dwmapi")
HWND = W.HWND
user.SetProcessDpiAwarenessContext.argtypes = [C.c_void_p]
user.SetProcessDpiAwarenessContext.restype = W.BOOL
user.GetForegroundWindow.restype = HWND
user.GetClientRect.argtypes = [HWND, C.POINTER(W.RECT)]
user.GetClientRect.restype = W.BOOL
user.ClientToScreen.argtypes = [HWND, C.POINTER(W.POINT)]
user.ClientToScreen.restype = W.BOOL
user.GetDpiForWindow.argtypes = [HWND]
user.GetDpiForWindow.restype = W.UINT
user.SetForegroundWindow.argtypes = [HWND]
user.SetForegroundWindow.restype = W.BOOL
user.WindowFromPoint.argtypes = [W.POINT]
user.WindowFromPoint.restype = HWND
user.GetAncestor.argtypes = [HWND, W.UINT]
user.GetAncestor.restype = HWND
user.IsWindow.argtypes = [HWND]
user.IsWindow.restype = W.BOOL
user.IsWindowVisible.argtypes = [HWND]
user.IsWindowVisible.restype = W.BOOL
user.SetCursorPos.argtypes = [C.c_int, C.c_int]
user.SetCursorPos.restype = W.BOOL
user.mouse_event.argtypes = [W.DWORD, W.DWORD, W.DWORD, W.DWORD, C.c_size_t]
user.GetWindow.argtypes = [HWND, W.UINT]
user.GetWindow.restype = HWND
user.GetSystemMetrics.argtypes = [C.c_int]
user.GetSystemMetrics.restype = C.c_int
user.PostMessageW.argtypes = [HWND, W.UINT, W.WPARAM, W.LPARAM]
user.PostMessageW.restype = W.BOOL
user.GetWindowLongW.argtypes = [HWND, C.c_int]
user.GetWindowLongW.restype = W.LONG


def wait_for(predicate, message, seconds=12):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            result = predicate()
        except (OSError, ValueError):
            result = None
        if result:
            return result
        time.sleep(.08)
    raise AssertionError(message)


def screen_point(hwnd, x, y):
    p = W.POINT(x, y)
    assert user.ClientToScreen(hwnd, C.byref(p)), "ClientToScreen failed"
    return p.x, p.y


def park(hwnd):
    rect = W.RECT()
    assert user.GetClientRect(hwnd, C.byref(rect))
    assert user.SetCursorPos(*screen_point(hwnd, rect.right-20, rect.bottom-30))
    time.sleep(.25)


def screenshot(path, bounds):
    dwm.DwmFlush()
    time.sleep(.25)
    image = ImageGrab.grab(bbox=bounds, all_screens=True).convert("RGB")
    image.save(path)
    return image


def click(hwnd, local):
    assert user.GetForegroundWindow() == hwnd, "Emacs is not foreground"
    x, y = screen_point(hwnd, *local)
    assert user.SetCursorPos(x, y)
    time.sleep(.2)
    user.mouse_event(0x0002, 0, 0, 0, 0)
    time.sleep(.08)
    user.mouse_event(0x0004, 0, 0, 0, 0)


def assert_point(out, bounds):
    wait_for(lambda: bounds[0] <= int((out / "point.txt").read_text()) < bounds[1],
             f"Physical click missed buffer range {bounds}")


def probe_ready(process, out):
    if process.poll() is not None:
        raise RuntimeError(f"Helper exited: {(out / 'helper.log').read_text()}")
    for line in (out / "helper.log").read_text().splitlines():
        if line.startswith("ready "):
            return list(map(int, line.split()[1:]))


def compare(out, before, painted, raw):
    width, height = before.size
    assert len(raw) == width * height * 4
    bg, fg = before.load(), painted.load()
    stroke = partial = incorrect = unrelated = max_error = 0
    ink_point = None
    for y in range(height):
        for x in range(width):
            i = (y*width+x)*4
            b, g, r, a = raw[i:i+4]
            assert max(r, g, b) <= a, "Backing surface is not premultiplied"
            expected = tuple(round(c + v*(255-a)/255)
                             for c, v in zip((r, g, b), bg[x,y]))
            error = max(abs(u-v) for u, v in zip(expected, fg[x,y]))
            if a:
                stroke += 1
                partial += a < 150
                incorrect += error > 4
                max_error = max(max_error, error)
                if a >= 150 and ink_point is None:
                    ink_point = (x, y)
            else:
                unrelated += error != 0
    assert sum(min(p) > 160 for p in before.getdata()) > 100, "No visible parent text"
    print(f"Win32 alpha: {stroke} stroke pixels, {partial} antialiased, "
          f"{incorrect} blend differences, {unrelated} background changes, "
          f"max stroke error {max_error}", flush=True)
    assert stroke > 100 and partial > 30 and ink_point is not None
    assert incorrect <= 8, "Incorrect desktop source-over composition"
    assert unrelated <= 80, "Unrelated background changed"
    return ink_point


def main(emacs, helper, out):
    out.mkdir(parents=True, exist_ok=True)
    # A real GUI desktop is required; a session-zero or locked runner
    # must fail, not silently substitute an offscreen bitmap test.
    assert user.SetProcessDpiAwarenessContext(C.c_void_p(-4)), "Cannot set PMv2 DPI context"
    print("Screen:", user.GetSystemMetrics(0), user.GetSystemMetrics(1), flush=True)
    import os
    env = dict(os.environ, QUIVER_PROBE_OUTPUT=str(out))
    with (out / "emacs.log").open("wb") as log:
        editor = subprocess.Popen(
            [str(emacs), "-Q", "-L", ".", "-l", "dev/windows/fixture.el"],
            env=env, stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        worker = None
        try:
            geometry_path = out / "geometry.json"
            def geometry_ready():
                if (out / "emacs-error.txt").exists():
                    raise RuntimeError((out / "emacs-error.txt").read_text())
                if editor.poll() is not None:
                    raise RuntimeError(f"Emacs exited with {editor.returncode}")
                return json.loads(geometry_path.read_text())
            geom = wait_for(geometry_ready, "Native Emacs fixture did not start", 45)
            hwnd = geom["hwnd"]
            assert user.IsWindow(hwnd), "Fixture did not supply real HWND"
            assert user.GetDpiForWindow(hwnd) == 96, "Initial probe requires 96 DPI"
            user.SetForegroundWindow(hwnd)
            wait_for(lambda: user.GetForegroundWindow() == hwnd,
                     "No active interactive Emacs desktop")
            x, y, w, h = geom["clip"]
            sx, sy = screen_point(hwnd, x, y)
            bounds = (sx, sy, sx+w, sy+h)
            print("Frame geometry:", geom, "capture:", bounds, flush=True)
            click(hwnd, geom["target_click"])
            assert_point(out, geom["target"])
            click(hwnd, geom["source_click"])
            assert_point(out, geom["source"])
            park(hwnd)
            before = screenshot(out / "before.png", bounds)
            raw = out / "surface.bgra"
            with (out / "helper.log").open("wb") as helper_log:
                worker = subprocess.Popen(
                    [str(helper), *map(str, [hwnd, geom["pid"], *geom["clip"],
                                             *geom["curve"], *geom["style"]]), str(raw)],
                    stdout=helper_log, stderr=subprocess.STDOUT,
                    creationflags=subprocess.CREATE_NO_WINDOW,
                )
                overlay, ox, oy, ow, oh = wait_for(
                    lambda: probe_ready(worker, out), "Layered window did not become ready"
                )
                assert (ox, oy, ow, oh) == (sx, sy, w, h), "Layered window offset"
                assert user.GetWindow(overlay, 4) == hwnd, "Wrong popup owner"
                exstyle = user.GetWindowLongW(overlay, -20)
                assert exstyle & 0x00080000 and exstyle & 0x00000020
                assert exstyle & 0x08000000 and not exstyle & 0x00000008
                assert user.IsWindowVisible(overlay)
                assert user.GetForegroundWindow() == hwnd, "Overlay stole activation"
                painted = screenshot(out / "overlay.png", bounds)
                ix, iy = compare(out, before, painted, raw.read_bytes())
                # Hit-test a genuinely painted (nonzero alpha) point as
                # well as clicking the real target token through the popup.
                hit = user.WindowFromPoint(W.POINT(sx+ix, sy+iy))
                assert user.GetAncestor(hit, 2) == hwnd, "Stroke intercepts hit testing"
                click(hwnd, geom["target_click"])
                assert_point(out, geom["target"])
                click(hwnd, geom["source_click"])
                assert_point(out, geom["source"])
                park(hwnd)
                assert user.PostMessageW(overlay, 0x0010, 0, 0), "Could not close popup"
                worker.wait(timeout=8)
                assert worker.returncode == 0
                assert not user.IsWindow(overlay), "Native window survived clear"
                after = screenshot(out / "after.png", bounds)
                remaining = sum(a != b for a,b in zip(before.getdata(), after.getdata()))
                assert remaining <= 80, f"Clear left {remaining} changed pixels"
                print(f"Real Win32 layered-window probe passed: {remaining} after clear", flush=True)
        finally:
            if worker is not None and worker.poll() is None:
                worker.terminate()
                worker.wait(timeout=8)
            if editor.poll() is None:
                editor.terminate()
                editor.wait(timeout=8)


if __name__ == "__main__":
    main(*(Path(x).resolve() for x in sys.argv[1:]))
