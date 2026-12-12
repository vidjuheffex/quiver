;;; quiver-renderer.el --- Platform renderer interface -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of Quiver.
;;
;; Quiver is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; Quiver is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
;; or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public
;; License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with Quiver.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Private renderer contract.  The controller owns all text geometry and
;; session lifetimes; a renderer owns only its graphical resources.
;;; Code:

(require 'cl-lib)

(declare-function quiver-native-bind "quiver-native" (title))
(declare-function quiver-native-update "quiver-native" (clip curves style flip-y))
(declare-function quiver-native-hide "quiver-native" ())
(declare-function quiver-native-clear "quiver-native" ())
(declare-function quiver-native-inspect "quiver-native" ())

(cl-defstruct (quiver--renderer (:constructor quiver--renderer-create))
  "Platform drawing operations, called on the Emacs main thread.
LOAD (FRAME DIRECTORY) prepares a backend without replacing a session.
BIND (FRAME) attaches one surface to the given frame.  It may signal an
error; CLEAR must release even a partially attached surface.
UPDATE (CLIP CURVES STYLE FLIP-Y) receives a four-element vector of
frame-relative clip bounds (X Y WIDTH HEIGHT), a vector of eight-element
cubic Bezier vectors in clip-local, top-left coordinates, and RGBA plus
stroke width.  All coordinates and widths are Emacs logical pixels.
Return :unchanged for a skipped update, or non-nil for a changed surface.
HIDE () makes the surface invisible without releasing its binding.
CLEAR () releases all resources, including after a failed BIND.
INSPECT () returns backend diagnostic information.
No operation may select a window, modify the buffer or intercept input."
  name load bind update hide clear inspect)

(defun quiver--ns-load (frame directory)
  "Load the macOS module from DIRECTORY for FRAME, or signal an error."
  (unless (and (eq system-type 'darwin) (eq (window-system frame) 'ns))
    (user-error "This renderer currently requires graphical macOS NS Emacs"))
  (unless (featurep 'quiver-native)
    (unless (and (fboundp 'module-load) module-file-suffix)
      (user-error "This Emacs lacks dynamic module support"))
    (let ((file (expand-file-name (concat "quiver-native" module-file-suffix)
                                  directory)))
      (unless (file-exists-p file)
        (user-error "Native module not built: run M-x quiver-build-native (in %s)" directory))
      (module-load file)))
  (unless (and (fboundp 'quiver-native-bind)
               (fboundp 'quiver-native-update)
               (fboundp 'quiver-native-hide)
               (fboundp 'quiver-native-clear)
               (fboundp 'quiver-native-inspect))
    (user-error "Old native module loaded: rebuild and restart Emacs")))

(defun quiver--ns-bind (frame)
  "Bind the native renderer to FRAME without guessing its Cocoa identity.
Use a unique temporary title for the initial synchronous lookup, then restore
its original title.  The module keeps only a weak reference to the native view."
  (let ((old-title (frame-parameter frame 'title))
        (token (format "quiver-%d-%d-%d" (emacs-pid)
                       (random 1000000000) (random 1000000000))))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title token)
          (quiver-native-bind token))
      (when (frame-live-p frame)
        (set-frame-parameter frame 'title old-title)))))

(defconst quiver--ns-renderer
  (quiver--renderer-create
   :name 'ns :load #'quiver--ns-load :bind #'quiver--ns-bind
   :update (lambda (&rest args) (apply #'quiver-native-update args))
   :hide (lambda () (quiver-native-hide))
   :clear (lambda () (quiver-native-clear))
   :inspect (lambda () (quiver-native-inspect)))
  "Adapter for the existing CoreAnimation module ABI.")

(defvar quiver--renderers (list (cons 'ns quiver--ns-renderer))
  "Private mapping from window-system symbols to graphical renderers.
Experimental backends may register a renderer in a development checkout.
Only the NS backend is supported by the installed package today.")

(defun quiver--renderer-for-system (system)
  "Return the renderer registered for window SYSTEM, or nil."
  (cdr (assq system quiver--renderers)))

(defun quiver--prepare-renderer (frame directory)
  "Load and return the registered renderer for FRAME from DIRECTORY.
Do not touch the currently attached surface."
  (let ((renderer (quiver--renderer-for-system (window-system frame))))
    (unless renderer
      (user-error "Quiver has no graphical renderer for %s"
                  (or (window-system frame) "terminal frames")))
    (funcall (quiver--renderer-load renderer) frame directory)
    renderer))

(provide 'quiver-renderer)
;;; quiver-renderer.el ends here
