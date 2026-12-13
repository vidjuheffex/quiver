;;; quiver-pgtk-probe-smoke.el --- Real Wayland drawing feasibility test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'quiver-pgtk-probe)
(require 'json)

(defvar quiver-pgtk-test-output
  (or (getenv "QUIVER_PROBE_OUTPUT") (make-temp-file "quiver-pgtk-" t)))
(defvar quiver-pgtk-test-frame nil)
(defvar quiver-pgtk-test-buffer nil)
(defvar quiver-pgtk-test-source nil)
(defvar quiver-pgtk-test-target nil)
(defvar quiver-pgtk-test-click nil)
(defvar quiver-pgtk-test-paints 0)

(defun quiver-pgtk-test-log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun quiver-pgtk-test-run (program &rest args)
  ;; ONLY the external capture/input tools connect to the outer X server.
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "DISPLAY" (getenv "QUIVER_CAPTURE_DISPLAY"))
    (with-temp-buffer
      (unless (eq 0 (apply #'call-process program nil t nil args))
        (error "%s failed: %s" program (buffer-string)))
      (string-trim (buffer-string)))))

(defun quiver-pgtk-test-shot (name)
  (quiver-pgtk-test-run "scrot" "-o"
                        (expand-file-name (concat name ".png") quiver-pgtk-test-output)))

(defun quiver-pgtk-test-geometry ()
  ;; In the Weston kiosk lab the sole fullscreen toplevel is at output
  ;; origin (0,0). Assert that geometry instead of assuming screen-global
  ;; Wayland coordinates exist in the production module.
  (quiver-pgtk-probe-load quiver-pgtk-test-frame quiver--directory)
  (quiver-pgtk-probe-bind-frame quiver-pgtk-test-frame)
  (unwind-protect
      (let* ((info (quiver-pgtk-probe-inspect))
             (window (selected-window))
             (edges (window-inside-pixel-edges window))
             (range (quiver--make-range quiver-pgtk-test-target quiver-pgtk-test-buffer)))
        (unwind-protect
            (let ((rect (quiver--range-rect range window
                         (- (nth 2 edges) (nth 0 edges))
                         (- (nth 3 edges) (nth 1 edges)))))
              (quiver-pgtk-test-log "Wayland GTK geometry: %S" info)
              (unless (and (plist-get info :wayland)
                           (plist-get info :translated)
                           (= (plist-get info :scale) 1)
                           (= (plist-get info :top-width) 1440)
                           (= (plist-get info :top-height) 1000)
                           rect)
                (error "Expected a visible fullscreen scale-1 kiosk frame: %S" info))
              (setq quiver-pgtk-test-click
                    (list (+ (plist-get info :origin-x) (car edges) (floor (+ (car rect) 2)))
                          (+ (plist-get info :origin-y) (cadr edges)
                             (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))))
          (quiver--free-range range)))
    (quiver-pgtk-probe-clear)))

(defun quiver-pgtk-test-click-target ()
  (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
  (apply #'quiver-pgtk-test-run "xdotool" "mousemove"
         (append (mapcar #'number-to-string quiver-pgtk-test-click) '("click" "1"))))

(defun quiver-pgtk-test-park-pointer ()
  ;; The outer X capture includes Weston's software cursor. Keep it at
  ;; the same position, away from the fixture and arrow, in all three
  ;; screenshots so mouse movement cannot masquerade as paint damage.
  (quiver-pgtk-test-run "xdotool" "mousemove" "1300" "900"))

(defun quiver-pgtk-test-hit-p ()
  (and (eq (selected-frame) quiver-pgtk-test-frame)
       (with-current-buffer quiver-pgtk-test-buffer
         (<= (car quiver-pgtk-test-target) (point) (cdr quiver-pgtk-test-target)))))

(defun quiver-pgtk-test-refresh ()
  (when (timerp quiver--timer) (cancel-timer quiver--timer))
  (quiver--refresh)
  (unless (and quiver--session (not (quiver--session-last-error quiver--session)))
    (error "Native PGTK draw failed: %S"
           (and quiver--session (quiver--session-last-error quiver--session)))))

(defun quiver-pgtk-test-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (eq window-system 'pgtk) (display-graphic-p)
                      (not (getenv "DISPLAY"))
                      (getenv "WAYLAND_DISPLAY"))
           (error "Not a native Wayland PGTK process"))
         (make-directory quiver-pgtk-test-output t)
         (setq quiver-pgtk-test-frame (selected-frame)
               quiver-pgtk-test-buffer (get-buffer-create "*Quiver Wayland probe*")
               quiver-line-width 3.0 quiver-opacity 0.65)
         (modify-frame-parameters quiver-pgtk-test-frame
                                  '((name . "Quiver Wayland probe")
                                    (undecorated . t) (fullscreen . fullboth)
                                    (menu-bar-lines . 0) (tool-bar-lines . 0)
                                    (tab-bar-lines . 0) (cursor-type . nil)
                                    (background-color . "#20242c")
                                    (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-pgtk-test-frame)
         (switch-to-buffer quiver-pgtk-test-buffer)
         (delete-other-windows)
         (erase-buffer)
         (setq-local mode-line-format nil)
         (setq-local cursor-type nil)
         (insert "Native Wayland: PGTK draw-after probe\n\n    ")
         (let ((start (point)))
           (insert "alpha")
           (setq quiver-pgtk-test-source (cons start (point))))
         (insert "     [parent text must remain visible]\n\n"
                 "       this text sits underneath the arrow\n\n                   ")
         (let ((start (point)))
           (insert "beta")
           (setq quiver-pgtk-test-target (cons start (point))))
         (insert "     <-- physical click target\n\n"
                 "Cairo draws into GTK's final paint, not the backing store.")
         (goto-char (point-min))
         (set-buffer-modified-p nil)
         (redisplay t)
         (run-at-time 1 nil #'quiver-pgtk-test-step 'baseline))
        ('baseline
         (unless (eq (window-buffer (selected-window)) quiver-pgtk-test-buffer)
           (error "Fixture window is not displaying the test buffer"))
         (quiver-pgtk-test-geometry)
         (quiver-pgtk-test-click-target)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'draw))
        ('draw
         (unless (quiver-pgtk-test-hit-p)
           (error "Baseline physical click missed; cannot validate passthrough"))
         (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
         (quiver-pgtk-test-park-pointer)
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'capture-baseline))
        ('capture-baseline
         (quiver-pgtk-test-shot "before")
         (quiver-draw (selected-window) quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-refresh)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'inspect))
        ('inspect
         (let* ((info (quiver-pgtk-probe-inspect))
                (geometry (quiver--session-last-geometry quiver--session))
                (clip (plist-get geometry :clip))
                (curves (plist-get geometry :curves)))
           (unless (and (plist-get info :active) (> (plist-get info :paints) 0)
                        (= (length curves) 1))
             (error "GTK draw-after did not paint: %S / %S" info geometry))
           (setq quiver-pgtk-test-paints (plist-get info :paints))
           (unless (eq :unchanged
                       (quiver--paint clip curves (quiver--style quiver-pgtk-test-frame)
                                      quiver-flip-y))
             (error "Identical geometry was not deduplicated"))
           (quiver-pgtk-test-log "GTK surface %S" info)
           (with-temp-file (expand-file-name "geometry.json" quiver-pgtk-test-output)
             (insert (json-serialize
                      (list :root_x (plist-get info :origin-x)
                            :root_y (plist-get info :origin-y)
                            :clip clip :curve (car curves)
                            :style (quiver--style quiver-pgtk-test-frame))))))
         (redraw-frame quiver-pgtk-test-frame)
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'repaint))
        ('repaint
         (unless (> (plist-get (quiver-pgtk-probe-inspect) :paints)
                    quiver-pgtk-test-paints)
           (error "Overlay not reapplied on GTK redraw"))
         (quiver-pgtk-test-shot "overlay")
         (quiver-pgtk-test-click-target)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'hide))
        ('hide
         (unless (quiver-pgtk-test-hit-p)
           (error "Overlay interfered with physical pointer input"))
         (quiver-pgtk-test-log "Physical click passed through native Wayland arrow")
         (quiver-pgtk-test-park-pointer)
         (quiver--hide-surface)
         (unless (not (plist-get (quiver-pgtk-probe-inspect) :active))
           (error "Overlay did not hide"))
         (quiver-clear)
         (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'finish))
        ('finish
         (quiver-pgtk-test-shot "after")
         (when (plist-get (quiver-pgtk-probe-inspect) :bound)
           (error "GTK widget not detached"))
         ;; Same independent Cairo pixel verifier used for composited X11.
         (quiver-pgtk-test-log "%s"
           (quiver-pgtk-test-run "python3" "tests/quiver-x11-alpha-pixels.py"
                                 quiver-pgtk-test-output))
         (quiver-pgtk-test-log "Native Wayland PGTK feasibility passed (Emacs %s)" emacs-version)
         (kill-emacs 0)))
    (error
     (quiver-pgtk-test-log "Wayland probe failed: %S" err)
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time 1 nil #'quiver-pgtk-test-step 'start)
