;;; quiver-x11-alpha.el --- Optional composited X11 renderer -*- lexical-binding: t; -*-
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
;; Loaded lazily for an X11 session when smooth rendering is requested.
;; A helper owns the root sibling; the normal native child remains bound
;; and available when a helper is missing, exits, or cannot composite.
;;; Code:
(require 'quiver)
(require 'cl-lib)
(require 'subr-x)

(defvar quiver-alpha--helper
  (expand-file-name "quiver-x11-alpha-helper" quiver--directory)
  "Absolute path to the optional executable beside the package.")

(cl-defstruct (quiver-alpha--worker (:constructor quiver-alpha--worker-create))
  helper child process stderr (serial 0) key info status timeout failure)

(defun quiver-alpha--live-p (worker)
  "Whether WORKER's own process can accept commands."
  (let ((process (quiver-alpha--worker-process worker)))
    (and (processp process) (process-live-p process))))

(defun quiver-alpha--cancel-timeout (worker)
  "Cancel WORKER's acknowledgement deadline."
  (when (timerp (quiver-alpha--worker-timeout worker))
    (cancel-timer (quiver-alpha--worker-timeout worker)))
  (setf (quiver-alpha--worker-timeout worker) nil))

(defun quiver-alpha--stop (worker)
  "Retire only WORKER's helper and invalidate its pending callbacks."
  (quiver-alpha--cancel-timeout worker)
  (let ((process (quiver-alpha--worker-process worker))
        (stderr (quiver-alpha--worker-stderr worker)))
    (setf (quiver-alpha--worker-process worker) nil
          (quiver-alpha--worker-stderr worker) nil
          (quiver-alpha--worker-key worker) nil
          (quiver-alpha--worker-info worker) nil)
    (unwind-protect
        (when (and (processp process) (process-live-p process))
          (delete-process process))
      (when (buffer-live-p stderr)
        (when-let* ((pipe (get-buffer-process stderr)))
          (delete-process pipe))
        (kill-buffer stderr)))))

(defun quiver-alpha--fallback (worker reason)
  "Switch WORKER to its own binary child because of REASON.
The session's geometry watcher schedules any necessary redraw."
  (quiver-alpha--stop worker)
  (setf (quiver-alpha--worker-status worker) 'fallback
        (quiver-alpha--worker-failure worker) reason))

(defun quiver-alpha--timed-out (worker process serial)
  "Fall back only for WORKER's matching PROCESS and SERIAL."
  (when (and (eq process (quiver-alpha--worker-process worker))
             (= serial (quiver-alpha--worker-serial worker))
             (timerp (quiver-alpha--worker-timeout worker)))
    (quiver-alpha--fallback worker "ARGB acknowledgement timed out")))

(defun quiver-alpha--arm-timeout (worker)
  "Arm WORKER's current command deadline."
  (quiver-alpha--cancel-timeout worker)
  (setf (quiver-alpha--worker-timeout worker)
        (run-at-time 2 nil #'quiver-alpha--timed-out
                     worker (quiver-alpha--worker-process worker)
                     (quiver-alpha--worker-serial worker))))

(defun quiver-alpha--accept-line (worker line)
  "Accept LINE only for WORKER's current acknowledgement."
  (let ((parts (split-string line " " t)))
    (pcase (car parts)
      ("ready"
       (when (eq (quiver-alpha--worker-status worker) 'starting)
         (quiver-alpha--cancel-timeout worker)
         (setf (quiver-alpha--worker-status worker) 'ready)))
      ("drawn"
       (when (and (= (length parts) 5)
                  (= (string-to-number (nth 1 parts))
                     (quiver-alpha--worker-serial worker)))
         (quiver-alpha--cancel-timeout worker)
         (setf (quiver-alpha--worker-status worker) 'drawn
               (quiver-alpha--worker-info worker)
               (list :window (string-to-number (nth 2 parts))
                     :mapped t :input-rectangles 0
                     :root-x (string-to-number (nth 3 parts))
                     :root-y (string-to-number (nth 4 parts))
                     :opacity-mode 'alpha))))
      ("hidden"
       (when (and (= (length parts) 2)
                  (= (string-to-number (nth 1 parts))
                     (quiver-alpha--worker-serial worker)))
         (quiver-alpha--cancel-timeout worker)
         (setf (quiver-alpha--worker-status worker) 'hidden
               (quiver-alpha--worker-info worker) nil)))
      (_ (error "Unknown ARGB helper reply")))))

(defun quiver-alpha--filter (worker process chunk)
  "Collect WORKER's bounded replies from PROCESS in CHUNK."
  (when (eq process (quiver-alpha--worker-process worker))
    (condition-case err
        (let* ((data (concat (process-get process 'fragment) chunk))
               (lines (split-string data "\n")))
          (when (> (length data) 65536)
            (error "Oversized ARGB helper reply"))
          (process-put process 'fragment (car (last lines)))
          (dolist (line (butlast lines))
            (quiver-alpha--accept-line worker (string-trim-right line "\r"))))
      (error (quiver-alpha--fallback worker (error-message-string err))))))

(defun quiver-alpha--sentinel (worker process event)
  "Record EVENT only for WORKER's current PROCESS."
  (when (and (eq process (quiver-alpha--worker-process worker))
             (not (process-live-p process)))
    (let* ((stderr (quiver-alpha--worker-stderr worker))
           (details
            (when (buffer-live-p stderr)
              (with-current-buffer stderr
                (string-trim
                 (buffer-substring-no-properties
                  (max (point-min) (- (point-max) 2048)) (point-max)))))))
      (quiver-alpha--fallback
       worker (concat (string-trim event)
                      (if (and details (not (string-empty-p details)))
                          (concat ": " details) ""))))))

(defun quiver-alpha--bind (worker frame)
  "Bind WORKER's private child and start its optional helper for FRAME."
  (quiver-alpha--stop worker)
  (setf (quiver-alpha--worker-serial worker) 0
        (quiver-alpha--worker-status worker) 'fallback
        (quiver-alpha--worker-failure worker) nil)
  (funcall (quiver--renderer-bind (quiver-alpha--worker-child worker)) frame)
  (when (file-executable-p (quiver-alpha--worker-helper worker))
    (condition-case err
        (let* ((stderr (generate-new-buffer " *Quiver ARGB stderr*"))
               (display (or (frame-parameter frame 'display) (terminal-name frame)))
               (id (frame-parameter frame 'window-id)))
          (setf (quiver-alpha--worker-stderr worker) stderr
                (quiver-alpha--worker-status worker) 'starting
                (quiver-alpha--worker-process worker)
                (make-process
                 :name "quiver-x11-alpha" :buffer nil :stderr stderr
                 :command (list (quiver-alpha--worker-helper worker)
                                display (format "%s" id))
                 :connection-type 'pipe :coding 'utf-8-unix :noquery t
                 :filter (lambda (process chunk)
                           (quiver-alpha--filter worker process chunk))
                 :sentinel (lambda (process event)
                             (quiver-alpha--sentinel worker process event))))
          (quiver-alpha--arm-timeout worker))
      (error
       (quiver-alpha--fallback worker (error-message-string err))))))

(defun quiver-alpha--number (value)
  "Format numeric geometry without reader syntax or locale ambiguity."
  (format "%.12g" (float value)))

(defun quiver-alpha--update (worker clip curves style flip)
  "Submit shared CLIP, CURVES, STYLE and FLIP to WORKER."
  (let ((child (quiver-alpha--worker-child worker)))
    (if (not (quiver-alpha--live-p worker))
        (progn
          (unless (eq (quiver-alpha--worker-status worker) 'fallback)
            (quiver-alpha--fallback worker "ARGB helper exited"))
          (funcall (quiver--renderer-update child) clip curves style flip))
      (let ((key (list clip curves style flip)))
        (if (equal key (quiver-alpha--worker-key worker))
            (if (eq (quiver-alpha--worker-status worker) 'pending)
                :pending :unchanged)
          (condition-case err
              (progn
                ;; Never map this worker's child and sibling together.
                (funcall (quiver--renderer-hide child))
                (cl-incf (quiver-alpha--worker-serial worker))
                (setf (quiver-alpha--worker-key worker) key
                      (quiver-alpha--worker-info worker) nil
                      (quiver-alpha--worker-status worker) 'pending)
                (quiver-alpha--arm-timeout worker)
                (let ((values
                       (append
                        (list (quiver-alpha--worker-serial worker)
                              (floor (aref clip 0)) (floor (aref clip 1))
                              (ceiling (aref clip 2)) (ceiling (aref clip 3)))
                        (append style nil)
                        (list (if flip 1 0) (length curves))
                        (apply #'append (mapcar (lambda (v) (append v nil)) curves)))))
                  (process-send-string
                   (quiver-alpha--worker-process worker)
                   (concat "D " (mapconcat #'quiver-alpha--number values " ") "\n")))
                :pending)
            (error
             (quiver-alpha--fallback worker (error-message-string err))
             (funcall (quiver--renderer-update child) clip curves style flip))))))))

(defun quiver-alpha--hide (worker)
  "Hide WORKER's two possible surfaces, retaining their bindings."
  (funcall (quiver--renderer-hide (quiver-alpha--worker-child worker)))
  (if (not (quiver-alpha--live-p worker))
      t
    (if (equal (quiver-alpha--worker-key worker) '(hide))
        (if (eq (quiver-alpha--worker-status worker) 'hiding)
            :pending :unchanged)
      (condition-case err
          (progn
            (cl-incf (quiver-alpha--worker-serial worker))
            (setf (quiver-alpha--worker-key worker) '(hide)
                  (quiver-alpha--worker-info worker) nil
                  (quiver-alpha--worker-status worker) 'hiding)
            (quiver-alpha--arm-timeout worker)
            (process-send-string
             (quiver-alpha--worker-process worker)
             (format "H %d\n" (quiver-alpha--worker-serial worker)))
            :pending)
        (error
         (quiver-alpha--fallback worker (error-message-string err))
         t)))))

(defun quiver-alpha--clear (worker)
  "Release only WORKER's helper and private child."
  (unwind-protect
      (quiver-alpha--stop worker)
    (setf (quiver-alpha--worker-status worker) nil
          (quiver-alpha--worker-failure worker) nil)
    (funcall (quiver--renderer-clear (quiver-alpha--worker-child worker)))))

(defun quiver-alpha--inspect (worker)
  "Report WORKER's acknowledged sibling or its private binary child."
  (append (or (quiver-alpha--worker-info worker)
              (funcall (quiver--renderer-inspect (quiver-alpha--worker-child worker))))
          (list :alpha-status (quiver-alpha--worker-status worker)
                :serial (quiver-alpha--worker-serial worker)
                :worker (and (quiver-alpha--live-p worker)
                             (process-id (quiver-alpha--worker-process worker)))
                :failure (quiver-alpha--worker-failure worker))))

(defun quiver-alpha--geometry-key (worker)
  "Observe WORKER's own acknowledgement or fallback generation."
  (list (quiver-alpha--worker-status worker)
        (quiver-alpha--worker-serial worker)
        (quiver-alpha--worker-process worker)))

(defun quiver-alpha--instantiate (frame)
  "Create independent binary fallback and ARGB operations for FRAME."
  (let ((worker (quiver-alpha--worker-create
                 :helper quiver-alpha--helper
                 :child (quiver--x11-instantiate frame))))
    (quiver--renderer-create
     :name 'x11-alpha
     :bind (lambda (frame) (quiver-alpha--bind worker frame))
     :update (lambda (clip curves style flip)
               (quiver-alpha--update worker clip curves style flip))
     :hide (lambda () (quiver-alpha--hide worker))
     :clear (lambda () (quiver-alpha--clear worker))
     :inspect (lambda () (quiver-alpha--inspect worker))
     :geometry-key (lambda () (quiver-alpha--geometry-key worker)))))

(defconst quiver-alpha--renderer
  (quiver--renderer-create :name 'x11-alpha :load #'quiver--x11-load
                           :instantiate #'quiver-alpha--instantiate))

(defun quiver--x11-alpha-backend ()
  "Return the optional ARGB renderer descriptor."
  quiver-alpha--renderer)

(provide 'quiver-x11-alpha)
;;; quiver-x11-alpha.el ends here
