#!/usr/bin/env bash
set -euo pipefail
make all
export QUIVER_SHOWCASE_OUTPUT=/output/raw
mkdir -p "$QUIVER_SHOWCASE_OUTPUT"
# Use the existing validated X11 laboratory, with XRender full repaint.
# No compositor workaround is applied to anyone's actual desktop.
QUIVER_COMPOSITOR=1 QUIVER_PICOM_BACKEND=xrender QUIVER_PICOM_DAMAGE=0 \
  bash dev/x11/run-gui.sh emacs -Q -L . -l dev/x11/showcase/showcase.el
python3 dev/x11/showcase/package.py /output
