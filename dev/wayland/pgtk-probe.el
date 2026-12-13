;;; pgtk-probe.el --- Development-only PGTK renderer adapter -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Assisted-by: ChatGPT:GPT-6.2
(require 'quiver)
(declare-function quiver-pgtk-probe-bind "quiver-pgtk-probe-native" (title))
(declare-function quiver-pgtk-probe-update "quiver-pgtk-probe-native" (clip curves style flip-y))
(declare-function quiver-pgtk-probe-hide "quiver-pgtk-probe-native" ())
(declare-function quiver-pgtk-probe-clear "quiver-pgtk-probe-native" ())
(declare-function quiver-pgtk-probe-inspect "quiver-pgtk-probe-native" ())

(defun quiver-pgtk-probe-load (frame directory)
  "Load the lab module only for a graphical PGTK FRAME."
  (unless (and (eq (window-system frame) 'pgtk) (display-graphic-p frame))
    (user-error "Need a graphical PGTK frame"))
  (unless (featurep 'quiver-pgtk-probe-native)
    (module-load (expand-file-name (concat "quiver-pgtk-probe" module-file-suffix)
                                  directory))))

(defun quiver-pgtk-probe-bind-frame (frame)
  "Bind the unique runtime GTK widget belonging to FRAME."
  (when (frame-parent frame)
    (user-error "Child frames are outside this probe's scope"))
  (let ((old-title (frame-parameter frame 'title))
        (token (format "quiver-pgtk-%d-%d" (emacs-pid) (random 1000000000))))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title token)
          (quiver-pgtk-probe-bind token))
      (when (frame-live-p frame)
        (set-frame-parameter frame 'title old-title)))))

(defconst quiver-pgtk-probe-renderer
  (quiver--renderer-create
   :name 'pgtk-probe
   :load #'quiver-pgtk-probe-load
   :bind #'quiver-pgtk-probe-bind-frame
   :update (lambda (&rest args) (apply #'quiver-pgtk-probe-update args))
   :hide (lambda () (quiver-pgtk-probe-hide))
   :clear (lambda () (quiver-pgtk-probe-clear))
   :inspect (lambda () (quiver-pgtk-probe-inspect))))

(setf (alist-get 'pgtk quiver--renderers) quiver-pgtk-probe-renderer)
(provide 'quiver-pgtk-probe)
