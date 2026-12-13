;;; showcase.el --- Capture real native Quiver demos -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver-eglot)
(require 'project)
(require 'json)
(require 'cl-lib)

(defvar showcase-output (getenv "QUIVER_SHOWCASE_OUTPUT"))
(defvar showcase-a nil)
(defvar showcase-b nil)
(defvar showcase-left nil)
(defvar showcase-right nil)
(defvar showcase-frame nil)
(defvar showcase-second nil)
(defvar showcase-deadline nil)
(defvar showcase-stage nil)
(defvar showcase-shots nil)

(defun showcase-log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun showcase-position (buffer text &optional last)
  (with-current-buffer buffer
    (save-excursion
      (goto-char (if last (point-max) (point-min)))
      (if last (search-backward text) (search-forward text))
      (if last (point) (- (point) (length text))))))

(defun showcase-view (window buffer token &optional last)
  (set-window-buffer window buffer)
  (set-window-start window 1)
  (set-window-point window (showcase-position buffer token last))
  (with-current-buffer buffer (font-lock-ensure)))

(defun showcase-theme-frame (frame)
  (modify-frame-parameters
   frame '((menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
           (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
           (internal-border-width . 16) (background-color . "#141c2a")
           (foreground-color . "#d8e1ee") (cursor-color . "#ffcf80")
           (undecorated . t)))
  (set-frame-font "DejaVu Sans Mono-13" nil (list frame))
  (set-face-attribute 'default frame :background "#141c2a" :foreground "#d8e1ee")
  (dolist (pair '((font-lock-keyword-face . "#c4a5ff")
                  (font-lock-function-name-face . "#9bd5ff")
                  (font-lock-string-face . "#a7d99b")
                  (font-lock-comment-face . "#91a3ba")
                  (font-lock-doc-face . "#91a3ba")
                  (font-lock-variable-name-face . "#ffcf80")
                  (font-lock-builtin-face . "#a5c7ff")))
    (set-face-foreground (car pair) (cdr pair) frame))
  (dolist (face '(mode-line mode-line-active mode-line-inactive header-line))
    (when (facep face)
      (set-face-attribute face frame :background "#26364a" :foreground "#d8e1ee"
                          :box nil)))
  (set-face-foreground 'quiver-stroke "#60f3dd" frame))

(defun showcase-ready (window source-buffer target-buffer min-curves)
  (when-let* ((state (quiver--controller-for-window window))
              (session (quiver--controller-renderer state))
              (geometry (quiver--session-last-geometry session))
              (renderer (quiver--session-renderer session))
              (info (funcall (quiver--renderer-inspect renderer))))
    (when (and (quiver--session-owned-p session)
               (quiver--controller-native-ready state)
               (not (quiver--controller-render-error state))
               (eq (quiver--range-buffer (quiver--session-source session)) source-buffer)
               (cl-some (lambda (range)
                          (eq (quiver--range-buffer range) target-buffer))
                        (quiver--session-targets session))
               (>= (length (plist-get geometry :curves)) min-curves)
               (plist-get info :mapped))
      session)))

(defun showcase-diagnostics ()
  (mapcar
   (lambda (entry)
     (let* ((state (cdr entry))
            (session (quiver--controller-renderer state)))
       (list (car entry) :query (quiver--controller-query state)
             :result (quiver--controller-result state)
             :error (quiver--controller-render-error state)
             :geometry (and session (quiver--session-last-geometry session))
             :native (and session
                          (ignore-errors
                            (funcall (quiver--renderer-inspect
                                      (quiver--session-renderer session))))))))
   quiver--controllers))

(defun showcase-shot (name title subtitle frames)
  ;; Capture actual X11 pixels.  The image packager only crops and captions.
  (message nil)
  (redisplay t)
  (unless (= 0 (call-process "scrot" nil nil nil "-o"
                             (expand-file-name (concat name ".png") showcase-output)))
    (error "scrot failed"))
  (let* ((edges (mapcar (lambda (f) (frame-edges f 'outer-edges)) frames))
         (bounds (vector (apply #'min (mapcar #'car edges))
                         (apply #'min (mapcar #'cadr edges))
                         (apply #'max (mapcar (lambda (e) (nth 2 e)) edges))
                         (apply #'max (mapcar (lambda (e) (nth 3 e)) edges)))))
    (push (list :name name :title title :subtitle subtitle :bounds bounds) showcase-shots))
  (showcase-log "Captured %s" name))

(defun showcase-focus (frame)
  (select-frame-set-input-focus frame)
  (unless (= 0 (call-process "xdotool" nil nil nil "windowactivate" "--sync"
                             (format "%s" (frame-parameter frame 'outer-window-id))))
    (error "Unable to activate frame")))

(defun showcase-next (stage)
  (setq showcase-deadline (+ (float-time) 14)
        showcase-stage stage)
  (quiver--observe)
  (redisplay t)
  (run-at-time .65 nil #'showcase-step))

(defun showcase-retry ()
  (if (< (float-time) showcase-deadline)
      (run-at-time .2 nil #'showcase-step)
    (error "Showcase timed out at %S: %S" showcase-stage (showcase-diagnostics))))

(defun showcase-step ()
  (condition-case err
      (pcase showcase-stage
        ('setup
         (unless (eq window-system 'x) (error "Expected native X11 Emacs"))
         (make-directory showcase-output t)
         (load-theme 'modus-vivendi t)
         (setq showcase-frame (selected-frame)
               quiver-frame-scope 'selected
               quiver-window-scope 'selected
               quiver-connection-scope 'window
               quiver-routing 'adaptive
               quiver-x11-rendering 'binary
               quiver-activation 'point
               quiver-idle-delay .06
               quiver-opacity .95
               quiver-line-width 3.0
               quiver-highlight-references nil
               eglot-autoshutdown t)
         (call-process "xsetroot" nil nil nil "-solid" "#0c111c")
         (showcase-theme-frame showcase-frame)
         (set-frame-size showcase-frame 108 24)
         (set-frame-position showcase-frame 45 60)
         (delete-other-windows)
         (let* ((root (make-temp-file "quiver-poster-" t))
                (files '("palette.py" "poster.py"))
                (dir (expand-file-name "dev/x11/showcase/" quiver--directory)))
           (unless (= 0 (call-process "git" nil nil nil "init" "-q" root))
             (error "Could not initialize demo project"))
           (dolist (file files)
             (copy-file (expand-file-name file dir) (expand-file-name file root) t))
           (setq showcase-a (find-file-noselect (expand-file-name (car files) root))
                 showcase-b (find-file-noselect (expand-file-name (cadr files) root)))
           (dolist (buffer (list showcase-a showcase-b))
             (with-current-buffer buffer
               (python-mode)
               (setq-local truncate-lines t
                           mode-line-format '("  " mode-line-buffer-identification
                                              "   |   Python / Eglot")
                           header-line-format
                           (concat "  " (buffer-name) "   ·   COLOR STUDIES"))
               (font-lock-ensure)))
           (setq showcase-left (selected-window)
                 showcase-right (split-window-right))
           (showcase-view showcase-left showcase-a "gamma")
           (showcase-view showcase-right showcase-b "corrected")
           (showcase-focus showcase-frame)
           (select-window showcase-left)
           (let ((eglot-sync-connect t))
             (eglot '(python-mode) (project-current t) 'eglot-lsp-server
                    (list (or (executable-find "pylsp") (error "pylsp missing")))
                    '("python"))))
         (showcase-next 'connect))
        ('connect
         (let ((a (with-current-buffer showcase-a (quiver-eglot--context)))
               (b (with-current-buffer showcase-b (quiver-eglot--context))))
           (if (not (and a (eq a b))) (showcase-retry)
             (dolist (buffer (list showcase-a showcase-b))
               (with-current-buffer buffer
                 (eldoc-mode -1)
                 (when (bound-and-true-p flymake-mode) (flymake-mode -1))
                 (quiver-eglot-enable)))
             (showcase-next 'local))))
        ('local
         (if (not (showcase-ready showcase-left showcase-a showcase-a 3))
             (showcase-retry)
           (showcase-shot "01-local-binding" "See the binding, not the spelling"
                          "One parameter, its actual references, and an unrelated gamma below."
                          (list showcase-frame))
           (showcase-view showcase-left showcase-a "gamma" t)
           (showcase-next 'shadow)))
        ('shadow
         (if (not (showcase-ready showcase-left showcase-a showcase-a 1))
             (showcase-retry)
           (showcase-shot "02-shadow-binding" "A different gamma"
                          "The language server resolves this as an independent parameter."
                          (list showcase-frame))
           (showcase-view showcase-left showcase-a "tone")
           (showcase-next 'window-scope)))
        ('window-scope
         (if (not (showcase-ready showcase-left showcase-a showcase-a 1))
             (showcase-retry)
           (showcase-shot "03-window-scope" "Window-local connections"
                          "Default scope: only references in the activation window."
                          (list showcase-frame))
           (setq quiver-connection-scope 'frame)
           (showcase-next 'cross-file)))
        ('cross-file
         (if (not (showcase-ready showcase-left showcase-a showcase-b 2))
             (showcase-retry)
           (showcase-shot "04-cross-file" "Follow bindings across files"
                          "Frame connection scope · real Python LSP references."
                          (list showcase-frame))
           (setq quiver-routing 'obstacle-aware)
           (quiver-refresh)
           (showcase-next 'routing)))
        ('routing
         (if (not (showcase-ready showcase-left showcase-a showcase-b 2))
             (showcase-retry)
           (showcase-shot "05-obstacle-aware" "Give arrows room to breathe"
                          "Obstacle-aware routing · sampled glyphs and existing curves."
                          (list showcase-frame))
           (setq quiver-connection-scope 'window
                 quiver-frame-scope 'visible
                 quiver-routing 'adaptive)
           (delete-other-windows showcase-left)
           (set-frame-size showcase-frame 55 24)
           (set-frame-position showcase-frame 45 75)
           (showcase-view showcase-left showcase-a "gamma")
           (setq showcase-second
                 (make-frame '((width . 55) (height . 24) (left . 680) (top . 75)
                               (undecorated . t) (menu-bar-lines . 0)
                               (tool-bar-lines . 0) (tab-bar-lines . 0))))
           (showcase-theme-frame showcase-second)
           (set-face-foreground 'quiver-stroke "#c4a5ff" showcase-second)
           (setq showcase-right (frame-selected-window showcase-second))
           (showcase-view showcase-right showcase-b "corrected")
           (showcase-focus showcase-second)
           (showcase-next 'two-frames)))
        ('two-frames
         (if (not (and (showcase-ready showcase-left showcase-a showcase-a 3)
                       (showcase-ready showcase-right showcase-b showcase-b 1)))
             (showcase-retry)
           (showcase-shot "06-independent-frames" "Two windows. Two live bindings."
                          "Independent top-level frames · one Emacs process."
                          (list showcase-frame showcase-second))
           (showcase-focus showcase-frame)
           (showcase-next 'handoff)))
        ('handoff
         (if (not (and (showcase-ready showcase-left showcase-a showcase-a 3)
                       (showcase-ready showcase-right showcase-b showcase-b 1)))
             (showcase-retry)
           (showcase-shot "07-focus-handoff" "Switch frames, keep the context"
                          "Both independent native drawings stay active."
                          (list showcase-frame showcase-second))
           (with-temp-file (expand-file-name "shots.json" showcase-output)
             (insert (json-serialize (vconcat (nreverse showcase-shots)))))
           (kill-emacs 0))))
    (error
     (showcase-log "Showcase failed at %S: %S" showcase-stage err)
     (ignore-errors
       (call-process "scrot" nil nil nil "-o" (expand-file-name "failure.png" showcase-output)))
     (kill-emacs 1))))

(setq showcase-stage 'setup)
(run-at-time .5 nil #'showcase-step)
