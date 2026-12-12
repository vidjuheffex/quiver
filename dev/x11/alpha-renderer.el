;;; alpha-renderer.el --- Opt-in native ARGB lab adapter -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Assisted-by: ChatGPT:GPT-6.2
;;; Commentary:
;; This is loaded explicitly by the Linux lab, never installed by MELPA.
;; A helper owns the root sibling; the normal native child remains bound
;; and available when a helper is missing, exits, or cannot composite.
;;; Code:
(require 'quiver)
(require 'cl-lib)
(require 'subr-x)

(defvar quiver-alpha--helper
  (expand-file-name "quiver-x11-alpha-helper" quiver--directory))
(defvar quiver-alpha--process nil)
(defvar quiver-alpha--key nil)
(defvar quiver-alpha--serial 0)
(defvar quiver-alpha--info nil)
(defvar quiver-alpha--status nil)

(defun quiver-alpha--filter (process chunk)
  "Collect complete, generation-checked helper replies."
  (when (eq process quiver-alpha--process)
    (let* ((data (concat (process-get process 'fragment) chunk))
           (lines (split-string data "\n")))
      (process-put process 'fragment (car (last lines)))
      (dolist (line (butlast lines))
        (let ((parts (split-string line " " t)))
          (pcase (car parts)
            ("ready" (setq quiver-alpha--status 'ready))
            ("drawn"
             (when (and (= (length parts) 5)
                        (= (string-to-number (nth 1 parts)) quiver-alpha--serial))
               (setq quiver-alpha--status 'drawn
                     quiver-alpha--info
                     (list :window (string-to-number (nth 2 parts))
                           :mapped t :input-rectangles 0
                           :root-x (string-to-number (nth 3 parts))
                           :root-y (string-to-number (nth 4 parts))
                           :opacity-mode 'alpha))))
            ("hidden"
             (when (= (string-to-number (or (nth 1 parts) "0")) quiver-alpha--serial)
               (setq quiver-alpha--status 'hidden quiver-alpha--info nil)))))))))

(defun quiver-alpha--sentinel (process _event)
  "Retire an exited worker without letting old callbacks touch new sessions."
  (when (and (eq process quiver-alpha--process)
             (not (process-live-p process)))
    (setq quiver-alpha--process nil quiver-alpha--key nil
          quiver-alpha--info nil quiver-alpha--status 'fallback)
    ;; Redisplay and the native child update must not run in a process
    ;; sentinel.  The shared renderer will revalidate the captured session.
    (when quiver--session
      (run-at-time 0 nil #'quiver--refresh quiver--session))))

(defun quiver-alpha--stop ()
  (let ((process quiver-alpha--process))
    ;; Invalidate callbacks before closing the pipe.
    (setq quiver-alpha--process nil quiver-alpha--key nil
          quiver-alpha--info nil)
    (when (and (processp process) (process-live-p process))
      (delete-process process))))

(defun quiver-alpha--bind (frame)
  "Bind the existing child and start a compositor helper for FRAME."
  (quiver-alpha--stop)
  (quiver--x11-bind frame)
  (setq quiver-alpha--status 'fallback)
  (when (file-executable-p quiver-alpha--helper)
    (condition-case err
        (let* ((display (or (frame-parameter frame 'display) (terminal-name frame)))
               (id (frame-parameter frame 'window-id))
               (process (make-process
                         :name "quiver-x11-alpha" :buffer nil
                         :command (list quiver-alpha--helper display (format "%s" id))
                         :connection-type 'pipe :coding 'utf-8-unix
                         :noquery t :filter #'quiver-alpha--filter
                         :sentinel #'quiver-alpha--sentinel
                         :stderr (get-buffer-create " *Quiver ARGB stderr*"))))
          (setq quiver-alpha--process process quiver-alpha--status 'starting)
          (process-put process 'fragment ""))
      (error (message "Quiver ARGB helper unavailable: %s"
                      (error-message-string err))))))

(defun quiver-alpha--number (value)
  "Format numeric geometry without reader syntax or locale ambiguity."
  (format "%.12g" (float value)))

(defun quiver-alpha--update (clip curves style flip)
  "Submit shared CLIP, CURVES, STYLE and FLIP to the native helper."
  (if (not (and (processp quiver-alpha--process)
                (process-live-p quiver-alpha--process)))
      (quiver-x11-update clip curves style flip)
    (let ((key (list clip curves style flip)))
      (if (equal key quiver-alpha--key)
          :unchanged
        (condition-case nil
            (progn
              ;; Never show a binary child and a composited sibling together.
              (quiver-x11-hide)
              (cl-incf quiver-alpha--serial)
              (let ((values (append
                             (list quiver-alpha--serial
                                   (floor (aref clip 0)) (floor (aref clip 1))
                                   (ceiling (aref clip 2)) (ceiling (aref clip 3)))
                             (append style nil)
                             (list (if flip 1 0) (length curves))
                             (apply #'append (mapcar (lambda (v) (append v nil)) curves)))))
                (process-send-string quiver-alpha--process
                                     (concat "D " (mapconcat #'quiver-alpha--number values " ") "\n")))
              (setq quiver-alpha--key key quiver-alpha--info nil)
              t)
          (error
           (quiver-alpha--stop)
           (setq quiver-alpha--status 'fallback)
           (quiver-x11-update clip curves style flip)))))))

(defun quiver-alpha--hide ()
  (setq quiver-alpha--key nil quiver-alpha--info nil)
  (when (and (processp quiver-alpha--process)
             (process-live-p quiver-alpha--process))
    (condition-case nil
        (process-send-string quiver-alpha--process
                             (format "H %d\n" (cl-incf quiver-alpha--serial)))
      (error (quiver-alpha--stop))))
  (quiver-x11-hide))

(defun quiver-alpha--clear ()
  (quiver-alpha--stop)
  (setq quiver-alpha--status nil)
  (quiver-x11-clear))

(defun quiver-alpha--inspect ()
  (append (or quiver-alpha--info
              (quiver-x11-inspect))
          (list :alpha-status quiver-alpha--status)))

(defconst quiver-alpha--renderer
  (quiver--renderer-create :name 'x11-alpha-lab :load #'quiver--x11-load
                           :bind #'quiver-alpha--bind :update #'quiver-alpha--update
                           :hide #'quiver-alpha--hide :clear #'quiver-alpha--clear
                           :inspect #'quiver-alpha--inspect))
(setf (alist-get 'x quiver--renderers) quiver-alpha--renderer)

(provide 'quiver-alpha-lab)
;;; alpha-renderer.el ends here
