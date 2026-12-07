;;; esx-client.el --- JSON-lines client for esx -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Process and request handling for the esx server.  Requests are
;; newline-delimited JSON with `id', `code', and `ns'; responses carry
;; the same `id' and a `status' of "done" or "error".

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'org-id)

(defgroup esx nil
  "Emacs client for the esx ESM REPL."
  :group 'languages
  :prefix "esx-")

(defcustom esx-server-command '("esx" "--server")
  "Command used to start the esx server.
For a local checkout, use something like
  (\"node\" \"/path/to/esx/cli.ts\" \"--server\")."
  :type '(repeat string)
  :group 'esx)

(defcustom esx-request-timeout 10
  "Seconds to wait for a synchronous esx request."
  :type 'number
  :group 'esx)

(defcustom esx-eval-timeout 30
  "Seconds to wait for an asynchronous eval response."
  :type 'number
  :group 'esx)

(cl-defstruct (esx-connection (:constructor esx--make-connection))
  process
  buffer
  pending)

(defvar esx--connection nil
  "The current esx connection, or nil.")

(defvar esx-output-functions nil
  "Functions called with (TEXT IS-ERROR) for unsolicited server output.")

(defun esx-connected-p ()
  "Return non-nil when an esx server process is running."
  (and esx--connection
       (process-live-p (esx-connection-process esx--connection))))

(defun esx--terminal-p (message)
  "Return non-nil when MESSAGE terminates a request."
  (member (alist-get 'status message) '("done" "error")))

(defun esx--normalize-message (message)
  "Normalize MESSAGE to the client's response shape."
  (if (equal "done" (alist-get 'status message))
      (let ((result (assq 'result message)))
        (append (list (cons 'status "done"))
                (when result
                  (list (cons 'value (cdr result))))))
    (list (cons 'status "error")
          (cons 'ex (list (cons 'name "Error")
                          (cons 'message
                                (or (alist-get 'message message) "")))))))

(defun esx--json-text (value)
  "Return a display string for JSON VALUE."
  (cond
   ((eq value :json-null) "null")
   ((eq value :json-false) "false")
   ((eq value t) "true")
   ((stringp value) (json-encode value))
   ((numberp value) (number-to-string value))
   ((vectorp value)
    (concat "[" (mapconcat #'esx--json-text value ", ") "]"))
   ((and (listp value) (cl-every #'consp value))
    (concat "{"
            (mapconcat (lambda (pair)
                         (concat (json-encode (format "%s" (car pair)))
                                 ": "
                                 (esx--json-text (cdr pair))))
                       value ", ")
            "}"))
   ((listp value)
    (concat "[" (mapconcat #'esx--json-text value ", ") "]"))
   (t (format "%s" value))))

(defun esx--value-text (value)
  "Return a display string for an eval VALUE."
  (if (stringp value) value (esx--json-text value)))

(defun esx--error-text (error)
  "Format ERROR, an `ex' object, as a human-readable string."
  (when error
    (format "%s: %s"
            (or (alist-get 'name error) "Error")
            (or (alist-get 'message error) ""))))

(defun esx--send (connection id code ns)
  "Send an eval request to CONNECTION."
  (let ((process (esx-connection-process connection)))
    (unless (process-live-p process)
      (error "ESX server is not running"))
    (process-send-string
     process
     (concat (json-encode (list (cons "id" id)
                                (cons "code" code)
                                (cons "ns" ns)))
             "\n"))))

(defun esx-request (code ns callback &optional timeout)
  "Send CODE in NS asynchronously and call CALLBACK with each response."
  (let* ((connection (esx-ensure-connection))
         (id (org-id-uuid))
         (timer (run-at-time
                 (or timeout esx-request-timeout) nil
                 (lambda ()
                   (when (gethash id (esx-connection-pending connection))
                     (remhash id (esx-connection-pending connection))
                     (funcall callback
                              (list (cons 'status "error")
                                    (cons 'ex
                                          (list (cons 'name "TimeoutError")
                                                (cons 'message
                                                      (format "ESX request timed out: %s"
                                                              code)))))))))))
    (puthash id
             (lambda (message)
               (when (esx--terminal-p message)
                 (cancel-timer timer))
               (funcall callback message))
             (esx-connection-pending connection))
    (esx--send connection id code ns)))

(defun esx--handle-line (line)
  "Handle one stdout LINE."
  (let* ((message (ignore-errors
                    (json-parse-string line
                                       :object-type 'alist
                                       :array-type 'array
                                       :null-object :json-null
                                       :false-object :json-false)))
         (id (and (consp message)
                  (consp (car message))
                  (alist-get 'id message)))
         (pending (and id esx--connection
                       (gethash id (esx-connection-pending esx--connection)))))
    (if (and pending (esx--terminal-p message))
        (progn
          (remhash id (esx-connection-pending esx--connection))
          (funcall pending (esx--normalize-message message)))
      (run-hook-with-args 'esx-output-functions (concat line "\n") nil))))

(defun esx--filter (process chunk)
  "Process filter for the esx server PROCESS."
  (with-current-buffer (process-buffer process)
    (goto-char (point-max))
    (insert chunk)
    (goto-char (point-min))
    (while (search-forward "\n" nil t)
      (let ((line (buffer-substring-no-properties (point-min) (1- (point)))))
        (delete-region (point-min) (point))
        (esx--handle-line line)))))

(defun esx--fail-pending (connection reason)
  "Fail all pending requests in CONNECTION with REASON."
  (let ((pending (esx-connection-pending connection))
        callbacks)
    (maphash (lambda (_id callback) (push callback callbacks)) pending)
    (clrhash pending)
    (dolist (callback callbacks)
      (funcall callback
               (list (cons 'status "error")
                     (cons 'ex (list (cons 'name "ConnectionError")
                                     (cons 'message reason))))))))

(defun esx--sentinel (process event)
  "Handle PROCESS state changes with EVENT."
  (unless (process-live-p process)
    (let ((connection esx--connection))
      (when (and connection (eq process (esx-connection-process connection)))
        (esx--fail-pending connection (format "ESX server exited: %s" event))
        (unless (process-get process 'esx-stopping)
          (message "ESX server exited: %s" event))))))

(defun esx-start (&optional command)
  "Start an esx server using COMMAND.
Return the new connection."
  (when (esx-connected-p)
    (esx-stop))
  (let* ((command (or command esx-server-command))
         (process-buffer (generate-new-buffer " *esx-process*"))
         (connection (esx--make-connection
                      :buffer process-buffer
                      :pending (make-hash-table :test #'equal))))
    (setq esx--connection connection)
    (condition-case err
        (let ((process (make-process
                        :name "esx"
                        :buffer process-buffer
                        :command command
                        :connection-type 'pipe
                        :coding 'utf-8-unix
                        :noquery t
                        :filter #'esx--filter
                        :sentinel #'esx--sentinel)))
          (setf (esx-connection-process connection) process)
          connection)
      (error
       (let ((process (esx-connection-process connection)))
         (when (and process (process-live-p process))
           (process-put process 'esx-stopping t)
           (delete-process process)))
       (setq esx--connection nil)
       (when (buffer-live-p process-buffer)
         (kill-buffer process-buffer))
       (signal (car err) (cdr err))))))

(defun esx-stop ()
  "Stop the current esx server and clear the connection."
  (interactive)
  (when esx--connection
    (let ((process (esx-connection-process esx--connection))
          (buffer (esx-connection-buffer esx--connection)))
      (when (process-live-p process)
        (process-put process 'esx-stopping t)
        (delete-process process))
      (when (buffer-live-p buffer)
        (kill-buffer buffer))))
  (setq esx--connection nil))

(defun esx-ensure-connection ()
  "Return the current connection, starting a server if necessary."
  (if (esx-connected-p)
      esx--connection
    (esx-start)))

(provide 'esx-client)
;;; esx-client.el ends here
