#!/usr/bin/env bash
# Xvfb is the outer capture/input transport only. Emacs never sees DISPLAY.
set -euo pipefail
test -f /checkout/quiver.el
rsync -rlt --delete \
    --exclude='.git' --exclude='*.elc' --exclude='*.eln' \
    --exclude='*.so' --exclude='*.dylib' --exclude='*.dll' \
    --exclude='quiver-x11-alpha-helper' --exclude='.quiver-build.*' \
    --exclude='quiver-autoloads.el' --exclude='quiver-pkg.el' \
    /checkout/ /work/quiver/
cd /work/quiver

bash dev/wayland/build-probe.sh
mode=${1:-desktop}
if [[ "$mode" != desktop && "$mode" != smoke ]]; then
    echo 'Usage: desktop | smoke' >&2
    exit 2
fi
export DISPLAY=:97 QUIVER_CAPTURE_DISPLAY=:97
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d /tmp/quiver-wayland.XXXXXX)
chmod 700 "$XDG_RUNTIME_DIR"
export WAYLAND_DISPLAY=wayland-quiver
pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    rm -rf "$XDG_RUNTIME_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

Xvfb "$DISPLAY" -screen 0 1440x1000x24 -nolisten tcp -ac >/tmp/quiver-xvfb.log 2>&1 &
pids+=("$!")
for ((i=0;i<100;i++)); do
    if xdpyinfo >/dev/null 2>&1; then break; fi
    sleep .1
done
xdpyinfo >/dev/null

# Weston waits for a fullscreen map/configure acknowledgement from the
# outer X11 window manager. Xvfb alone cannot provide that handshake.
openbox >/tmp/quiver-openbox.log 2>&1 &
wm_pid=$!
pids+=("$wm_pid")
wm_ready() {
    xprop -root _NET_SUPPORTED | grep -q _NET_WM_STATE_FULLSCREEN
}
for ((i=0;i<100;i++)); do
    if wm_ready; then break; fi
    if ! kill -0 "$wm_pid" 2>/dev/null; then
        cat /tmp/quiver-openbox.log
        exit 1
    fi
    sleep .1
done
if ! wm_ready; then
    echo "Outer X11 window manager did not advertise fullscreen support" >&2
    cat /tmp/quiver-openbox.log
    exit 1
fi
echo "Outer X11 window manager ready"

# Weston 14 supports a software renderer and a kiosk shell, giving a
# deterministic fullscreen output. No Xwayland server is launched.
env -u WAYLAND_DISPLAY weston --backend=x11 --renderer=pixman \
    --shell=kiosk-shell.so --no-config --idle-time=0 \
    --width=1440 --height=1000 --fullscreen --socket="$WAYLAND_DISPLAY" \
    --log=/tmp/quiver-weston.log &
weston_pid=$!
pids+=("$weston_pid")
wayland_ready() {
    [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] &&
        timeout 2s env -u DISPLAY wayland-info >/tmp/quiver-wayland-info.log 2>&1
}
for ((i=0;i<150;i++)); do
    if wayland_ready; then break; fi
    if ! kill -0 "$weston_pid" 2>/dev/null; then cat /tmp/quiver-weston.log; exit 1; fi
    sleep .1
done
if ! wayland_ready; then
    echo "Weston did not expose a usable Wayland display" >&2
    for log in /tmp/quiver-xvfb.log /tmp/quiver-openbox.log /tmp/quiver-weston.log /tmp/quiver-wayland-info.log; do
        if [[ -f "$log" ]]; then
            echo "=== $log ==="
            cat "$log"
        fi
    done
    exit 1
fi
echo "Native Wayland socket ready: $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"

if [[ "$mode" == smoke ]]; then
    if ! timeout --kill-after=5s 75s env -u DISPLAY GDK_BACKEND=wayland \
        dbus-run-session -- emacs -Q --fullscreen -L . \
        -l dev/wayland/pgtk-probe.el -l tests/quiver-pgtk-probe-smoke.el; then
        cat /tmp/quiver-weston.log
        exit 1
    fi
    exit 0
fi

# The passwordless VNC socket is confined to the container; only its
# browser endpoint is published on host loopback by Compose.
x11vnc -display "$DISPLAY" -localhost -rfbport 5900 \
    -forever -shared -nopw -noxdamage -quiet >/tmp/quiver-vnc.log 2>&1 &
pids+=("$!")
websockify --web=/usr/share/novnc 0.0.0.0:6080 localhost:5900 &
web_pid=$!
pids+=("$web_pid")
env -u DISPLAY GDK_BACKEND=wayland dbus-run-session -- \
    emacs -Q --fullscreen -L . -l dev/wayland/pgtk-probe.el \
    -l examples/quiver-mock.el --eval '(quiver-semantic-demo)' \
    >/tmp/quiver-emacs.log 2>&1 &
pids+=("$!")
wait "$web_pid"
