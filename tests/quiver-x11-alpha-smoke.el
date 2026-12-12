;;; quiver-x11-alpha-smoke.el --- Actual Emacs ARGB integration test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; The private lab adapter must have been loaded explicitly by Makefile.
(require 'quiver-alpha-lab)
(defvar quiver-test-x11-expect
  (if (equal (getenv "QUIVER_PROBE_EXPECT") "binary") 'binary 'alpha))
(load (expand-file-name "quiver-x11-native-smoke.el"
                        (file-name-directory load-file-name)) nil t)
