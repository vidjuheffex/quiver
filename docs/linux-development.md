# Linux graphical development

Quiver currently has a working macOS NS renderer and a highlighting fallback
on other platforms. The private renderer interface separates frame binding,
surface updates, hiding, cleanup and diagnostics from the shared Lisp
geometry and routing. No Linux or Windows drawing backend is implemented
by this change.

## Docker desktop (macOS, Linux or Windows)

From a development checkout with Docker and Compose available:

```sh
docker compose -f dev/x11/compose.yaml up --build
```

Open [http://localhost:6080/vnc.html?autoconnect=true&resize=scale](http://localhost:6080/vnc.html?autoconnect=true&resize=scale).
A Linux Emacs GUI opens the semantic demo. Until an X11 renderer is
registered, it shows the existing highlighting fallback. This is an actual
Linux X11 server running in a container, not XQuartz, and works on Apple
Silicon without forcing x86 emulation. The host checkout is read-only;
the container copies it into an isolated workspace without host bytecode
or compiled modules. Restart the desktop to pick up source changes.

The desktop is for local development only: the VNC server is passwordless,
the web port is published on 127.0.0.1, and no home directory, host display
socket, or Docker socket is mounted. Do not expose the port or run this
with sensitive data in the checkout. The optional XRender compositor logs
to /tmp/quiver-picom.log. Set QUIVER_COMPOSITOR=0 to compare an
uncomposited desktop.

## Automated checks

```sh
docker compose -f dev/x11/compose.yaml run --rm x11 make test
docker compose -f dev/x11/compose.yaml run --rm x11 bash dev/x11/run-gui.sh make x11-smoke
```

The first command runs the existing ERT suite. The second starts a real
graphical Emacs, uses its actual text-window and glyph geometry, and
checks routing and surface dispatch with a test renderer. It does not
prove native X11 overlay rendering, transparency, or click-through yet.

To run the Emacs 31.1 source build instead of Debian's packaged Emacs 30.1,
use:

```sh
QUIVER_EMACS_VERSION=31.1 docker compose -f dev/x11/compose.yaml up --build
```

The official source tarball is checked against the SHA-256 recorded by
[FreeBSD ports](https://lists.freebsd.org/archives/dev-commits-ports-branches/2026-September/015339.html).
The initial source build requires more time and disk space than the packaged
30.1 build; it is optional. The image disables native Lisp compilation for
the source build but enables dynamic modules.

## Local agents

The same test environment can be operated from a terminal or a GPTel agent
with shell tools. Edit the host checkout; restart the desktop to copy the
latest source. For live X11 inspection, run commands inside the desktop:

```sh
docker compose -f dev/x11/compose.yaml exec x11 xdotool getactivewindow getwindowname
docker compose -f dev/x11/compose.yaml exec x11 scrot -o /tmp/quiver.png
docker compose -f dev/x11/compose.yaml cp x11:/tmp/quiver.png ./quiver-test.png
```

The X server and compositor are independent of the host's GUI. A local agent
that can run Docker, inspect screenshots and interact with the desktop can
iterate on drawing and input behavior without changing the user's normal
Emacs installation. Keep changes in a development branch.

## SVG child-frame probe

In the running desktop, use a separate Emacs process to test the stock
SVG/child-frame APIs without enabling an experimental installed renderer:

```sh
docker compose -f dev/x11/compose.yaml restart x11
docker compose -f dev/x11/compose.yaml exec x11 make svg-probe
```

The fixture displays ordinary parent text and a real routed Quiver arrow
in a transparent, non-focusable child frame. F8 toggles the surface and
F9 reports the selected frame, focus, mouse position and parent point.
Check that the text underneath the overlay remains visible, the arrow
is present and aligned, and clicks on beta work exactly as when hidden.
A non-focusable frame is not necessarily a click-through surface.

For an automated comparison in a separate disposable X11 display:

```sh
docker compose -f dev/x11/compose.yaml run --rm \
  -e QUIVER_COMPOSITOR=1 -e QUIVER_PROBE_OUTPUT=/tmp/probe \
  x11 bash dev/x11/run-gui.sh make svg-probe
```

The probe tests physical clicks in an unobstructed baseline and after
showing the child frame. It reports whether the parent token was hit
and saves before/overlay/after screenshots. A baseline failure is a
test error; a blocked overlay click is a measured negative result, not
a CI failure. Inspect screenshots separately for visual transparency and
arrow placement. CI publishes these as a downloadable artifact. No
production backend is registered, and no native renderer is built.

## Next backend work

1. Check SVG/child-frame feasibility in X11 with and without compositing.
2. Implement an X11/Cairo renderer with actual parent window identity, alpha
   compositing, an empty input region, and cleanup on frame changes.
3. Verify graphical tests and manually inspect click-through, scrolling,
   resizing, font scaling, splits and focus.
4. Use a separate headless Wayland compositor with PGTK Emacs for Wayland
   tests. Xvfb exercises X11, not Wayland.
5. Use a real Windows VM or Windows runner for the Windows GUI backend.
   Linux containers on macOS are not a substitute for Windows GUI tests.
