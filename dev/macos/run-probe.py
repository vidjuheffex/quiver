"""Launch an actual graphical Emacs, fail on timeout or missing evidence."""
# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import subprocess
import sys

def main():
    emacs, out = sys.argv[1:]
    out = Path(out)
    root = Path(__file__).resolve().parents[2]
    with (out / "emacs.log").open("w") as log:
        subprocess.run(
            [emacs, "-Q", "-L", str(root), "-l",
             str(root / "tests/quiver-ns-ci.el")],
            cwd=root, stdout=log, stderr=subprocess.STDOUT, check=True,
            timeout=240, env=os.environ.copy(),
        )
    for marker in ("ns-pixels-passed.txt", "frame-smoke-passed.txt"):
        if not (out / marker).is_file():
            raise RuntimeError(f"Graphical Emacs exited without {marker}")
    subprocess.run([sys.executable, str(root / "dev/macos/pixels.py"),
                    "--compare", str(out)], check=True)

if __name__ == "__main__":
    main()
