#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
EMACS=${EMACS:-emacs}
header=${EMACS_INCLUDE:-/usr/include}
suffix=$("$EMACS" -Q --batch --eval '(princ (or module-file-suffix ""))')
if [[ -z "$suffix" || ! -r "$header/emacs-module.h" ]]; then
    echo "Need a matching Emacs module header and dynamic-module support" >&2
    exit 1
fi
pkg-config --exists gtk+-3.0 cairo
read -r -a flags <<< "$(pkg-config --cflags gtk+-3.0 cairo)"
read -r -a libs <<< "$(pkg-config --libs gtk+-3.0 cairo)"
tmp=$(mktemp -d "$PWD/.quiver-build.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -fPIC -shared \
    -I "$header" "${flags[@]}" dev/wayland/pgtk-probe.c \
    -o "$tmp/quiver-pgtk-probe$suffix" "${libs[@]}" -lm
file "$tmp/quiver-pgtk-probe$suffix"
mv -f "$tmp/quiver-pgtk-probe$suffix" "quiver-pgtk-probe$suffix"
