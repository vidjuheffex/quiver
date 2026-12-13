;;; fixture.el --- Native Win32 GUI probe fixture -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'json)

(defvar quiver-win32-output (getenv "QUIVER_PROBE_OUTPUT"))
(defvar quiver-win32-buffer nil)
(defvar quiver-win32-point nil)

(defun quiver-win32-write (name content)
  "Write CONTENT atomically to NAME in the private test directory."
  (let* ((file (expand-file-name name quiver-win32-output))
         (temporary (concat file ".tmp"))
         (coding-system-for-write 'utf-8-unix))
    (with-temp-file temporary (insert content))
    (rename-file temporary file t)))

(defun quiver-win32-report-point ()
  "Report the actual editing point after a physical mouse click."
  (when (buffer-live-p quiver-win32-buffer)
    (let ((position (with-current-buffer quiver-win32-buffer (point))))
      (unless (equal position quiver-win32-point)
        (setq quiver-win32-point position)
        (quiver-win32-write "point.txt" (number-to-string position))))))

(defun quiver-win32-click-coordinate (range window edges)
  (let ((rect (quiver--range-rect range window
                                  (- (nth 2 edges) (nth 0 edges))
                                  (- (nth 3 edges) (nth 1 edges)))))
    (unless rect (error "Endpoint is not visible"))
    (vector (+ (nth 0 edges) (floor (+ (car rect) 2)))
            (+ (nth 1 edges) (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))))

(defun quiver-win32-start ()
  "Prepare a real native Emacs buffer and record shared arrow geometry."
  (condition-case err
      (progn
        (unless (and (eq window-system 'w32) (display-graphic-p)
                     (equal emacs-version "30.2"))
          (error "Expected native Windows Emacs 30.2"))
        (modify-frame-parameters
         nil '((name . "Quiver Win32 fixture") (title . "Quiver Win32 fixture")
               (left . 50) (top . 50) (width . 76) (height . 24)
               (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
               (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
               (cursor-type . nil) (background-color . "#20242c")
               (foreground-color . "#eeeeee")))
        (set-face-foreground 'quiver-stroke "#00ffff")
        (setq quiver-win32-buffer (get-buffer-create "*Quiver Win32 fixture*")
              quiver-line-width 3.0 quiver-opacity 0.65)
        (switch-to-buffer quiver-win32-buffer)
        (delete-other-windows)
        (erase-buffer)
        (setq-local mode-line-format nil cursor-type nil)
        (insert "Native Win32: layered arrow probe\n\n    ")
        (let* ((begin (point))
               (source (progn (insert "alpha") (cons begin (point)))))
          (insert "     [parent text remains visible]\n\n"
                  "       text under the curve\n\n                   ")
          (let* ((begin (point))
                 (target (progn (insert "beta") (cons begin (point))))
                 (window (selected-window)))
            (insert "     <-- physical click target\n\n"
                    "This fixture uses Quiver's shared routing.")
            (goto-char (point-min))
            (set-buffer-modified-p nil)
            (select-frame-set-input-focus (selected-frame))
            (redisplay t)
            (let* ((edges (window-inside-pixel-edges window))
                   (width (- (nth 2 edges) (nth 0 edges)))
                   (height (- (nth 3 edges) (nth 1 edges)))
                   (source-range (quiver--make-range source (current-buffer)))
                   (target-range (quiver--make-range target (current-buffer))))
              (unwind-protect
                  (let* ((rect (quiver--range-rect source-range window width height))
                         (curves (quiver--route-curves
                                  rect (quiver--visible-target-rects
                                        (list target-range) window width height)
                                  width height 1)))
                    (unless (= (length curves) 1) (error "Expected one visible arrow"))
                    (quiver-win32-report-point)
                    (quiver-win32-write
                     "geometry.json"
                     (json-serialize
                      (list :hwnd (string-to-number (frame-parameter nil 'window-id))
                            :pid (emacs-pid) :version emacs-version
                            :clip (vector (nth 0 edges) (nth 1 edges) width height)
                            :curve (car curves) :style (quiver--style (selected-frame))
                            :source (vector (car source) (cdr source))
                            :target (vector (car target) (cdr target))
                            :source_click (quiver-win32-click-coordinate source-range window edges)
                            :target_click (quiver-win32-click-coordinate target-range window edges)))))
                (quiver--free-range source-range)
                (quiver--free-range target-range)))))
        (run-at-time .1 .1 #'quiver-win32-report-point))
    (error
     (quiver-win32-write "emacs-error.txt" (error-message-string err))
     (kill-emacs 1))))

(run-at-time 2 nil #'quiver-win32-start)
