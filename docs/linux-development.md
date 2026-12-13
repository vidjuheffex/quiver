# Linux graphical development

The Linux X11 backend uses Cairo to rasterize Quiver's shared Bézier paths
into a shaped native child window. The window belongs to the actual inner
Emacs X window, so it moves and stacks with its parent. A separate XCB
connection uses checked requests, without installing a process-global Xlib
error handler. X Shape 1.1 gives the window an empty input region.

The shape uses binary coverage and solid stroke color for nonzero opacity.
It deliberately does not rely on ARGB child-window compositing (which
does not blend the child's pixels with its parent's). It works without
a compositor; smoother per-pixel alpha is separate future work.
For 32-bit ARGB parents, the renderer also requests a full parent damage
notification on actual map/unmap transitions when Damage 1.1 and XFixes 2
are available. This addresses a Picom/Xvfb incremental-repaint artifact
without writing into the parent's drawable or changing compositor settings.
The native diagnostics report parent depth and repaint count.

## Docker desktop

From the checkout:

```sh
docker compose -f dev/x11/compose.yaml up --build -d
```

Open [http://localhost:6080/vnc.html?autoconnect=true&resize=scale](http://localhost:6080/vnc.html?autoconnect=true&resize=scale).
The lab explicitly compiles the X11 module before starting the demo.
Move point to a local binding in the Scheme fixture. The host checkout
is read-only; the lab copies source into its own workspace, excluding
compiled host artifacts. Recreate the container after changes:

```sh
docker compose -f dev/x11/compose.yaml up --build --force-recreate -d
```

Wait for the browser desktop to appear before issuing graphical commands.
The browser is connected to the same Linux X server, not a host XQuartz
display. The VNC service is passwordless but internal to the container,
and Compose publishes noVNC on host loopback only. Do not expose the port
or mount sensitive data. If Picom/noVNC shows black rectangles, start the
desktop without the compositor:

```sh
QUIVER_COMPOSITOR=0 docker compose -f dev/x11/compose.yaml up --force-recreate -d
```

Debian's packaged Emacs 30.1 is the default. The optional 31.1 build
(`QUIVER_EMACS_VERSION=31.1`) compiles the official source archive and
requires more time and disk space; it is not required for this backend.

## Automated checks

```sh
docker compose -f dev/x11/compose.yaml run --rm x11 make test
docker compose -f dev/x11/compose.yaml run --rm x11 bash dev/x11/run-gui.sh make x11-smoke
docker compose -f dev/x11/compose.yaml run --rm x11 bash dev/x11/run-gui.sh make x11-native-smoke
```

The geometry smoke test uses a fake surface with real X11 glyph geometry.
The native smoke test builds the module, maps its shaped child window,
checks input shape and actual physical clicks, verifies cached updates,
and hides and releases the surface. CI runs the native test with
and without Picom, checks screenshots, and publishes visual evidence.

## Local agents and inspection

```sh
docker compose -f dev/x11/compose.yaml exec x11 xdotool getactivewindow getwindowname
docker compose -f dev/x11/compose.yaml exec x11 scrot -o /tmp/quiver.png
docker compose -f dev/x11/compose.yaml cp x11:/tmp/quiver.png ./quiver-test.png
```

A local agent can edit the checkout, recreate the lab, capture screenshots,
and simulate input without changing the normal macOS Emacs installation.
Use M-x quiver-renderer-diagnostics for the X11 window ID and shape details.

## SVG experiment

The development-only SVG child-frame probe demonstrated that stock Emacs
non-focusable child frames still intercept physical mouse input. The SVG
image also rendered an opaque background in the Xvfb lab. It remains in
dev/x11 for reproduction but is not used by the installed package or
required in CI.

## Remaining work

Manually validate dense bindings, scrolling, frame movement, resizing,
splits, focus and font scaling on multiple Linux desktops. Investigate
smooth alpha blending without compromising native stacking and input.
PGTK/Wayland needs a separate Wayland compositor and backend; Windows needs
a Windows GUI environment. Neither is implemented by this X11 backend.

## Smooth ARGB surface prototype (development only)

A separate root-level ARGB sibling can be composited independently of the
editor's native child hierarchy. The probe tests 65% opacity, antialiased
edges against the actual underlying pixels, clicks on the painted stroke,
stacking beneath an unrelated window, explicit repositioning and removal.

```sh
docker compose -f dev/x11/compose.yaml build
docker compose -f dev/x11/compose.yaml run --rm \
  -e QUIVER_COMPOSITOR=1 x11 bash dev/x11/run-gui.sh \
  python3 dev/x11/alpha-probe.py --output /tmp/quiver-alpha
```

This probe uses a synthetic owner on an isolated Xvfb display. It is not an
Emacs backend. A production sibling surface must track the real window-manager
ancestor, frame movement, resizing, restacking, unmap/destruction, compositor
loss and blocked Emacs event loops before it can safely replace the existing
child-window renderer. The native shaped child remains unchanged and is the
non-composited fallback. Do not distribute this probe with the package.

### Independent lifetime tracking

The companion `dev/x11/alpha-tracker.py` starts a separate X11 connection
and process, using a synthetic nested owner reparented by Openbox. It
verifies automatic movement and stacking, occlusion beneath an unrelated
window, and destruction of its surface after resize, unmap, owner destruction,
or controller EOF, without receiving any subsequent editor updates.

```sh
docker compose -f dev/x11/compose.yaml run --rm \
  -e QUIVER_COMPOSITOR=1 x11 bash dev/x11/run-gui.sh \
  python3 dev/x11/alpha-tracker.py --output /tmp/quiver-alpha-lifecycle
```

The worker polls at 25 ms for this test only, and retires its surface on
observed ancestor/size changes or compositor replacement. It is not a
production event-driven renderer. Actual Emacs-frame integration,
compositor-loss regression testing, clipping and transient restacking races
remain open; no installed behavior changes in this prototype.

### Try the native alpha integration

The draft lab now has a compiled C/Cairo helper and a private Lisp adapter.
It uses the real shared Emacs cubic geometry and independently tracks the
root-level X11 ancestor, geometry, stacking, and compositor selection. The
shaped child remains the default; the helper is compiled only for this lab.

```sh
QUIVER_X11_ALPHA=1 docker compose -f dev/x11/compose.yaml up --build --force-recreate -d
```

The browser desktop starts the same semantic fixture. `M-x
quiver-renderer-diagnostics` reports `:opacity-mode alpha` when a helper has
painted, or `binary` when the shaped child is used. Missing compositor or
helper exit falls back to the child; no installed defaults change. The
independent process closes its X connection on EOF or exit and never calls
Emacs APIs. Geometry changes can retire the helper for the current binding;
new bindings can start it again. CI runs a real Emacs GUI integration test.
The production package and build script remain unchanged in this draft.

The first native integration exposed an XRender/Picom incremental-damage
artifact after a real Emacs frame restacks under another window. The helper
now reports the intersection of its previous/new surface bounds with mapped
root siblings to XDamage on actual map, move, restack and removal transitions.
It does not change pixels in other windows. The real Emacs lifecycle test
checks every pixel of the overlapping window, not just its center. The
standalone reproduction confirms the bounded notification repairs the black
rectangle; the full native CI regression remains the acceptance gate.
