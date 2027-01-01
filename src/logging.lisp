(in-package #:cl-stack-web-worker)

;;; One record is one call of the JavaScript function console.log.

(defun make-console-log-backend (&key bridge page)
  "A log-protocol backend that writes to the JavaScript console through BRIDGE,
by default the *JS-BRIDGE* that is current when a record is written. With PAGE true
the JavaScript side also posts each record to the page."
  (make-instance 'console-log-backend :bridge bridge :page (and page t)))

(defun field-value (value)
  "VALUE when JSON can carry it, else its PRINC text."
  (typecase value
    ((or string integer (member t nil :null)) value)
    ((or symbol pathname character) (princ-to-string value))
    (t (handler-case (progn (json-protocol:encode value) value)
         (error () (princ-to-string value))))))

(defun field-table (fields)
  "The plist FIELDS as a JSON object with lower-case names."
  (let ((table (make-hash-table :test 'equal)))
    (loop for (name value) on fields by #'cddr
          do (setf (gethash (string-downcase name) table) (field-value value)))
    table))

(defun write-fallback-line (level logger-name message)
  "The record as a line on *ERROR-OUTPUT*, for when the console cannot be reached.
Signals no error: there is nowhere left to report one."
  (handler-case (format *error-output* "~&~:@(~a~) ~a - ~a~%" level logger-name message)
    (error () nil))
  (values))

;; Logging never breaks the application, so every ERROR ends here: a missing
;; JavaScript function, no bridge, a value that does not encode or print.
(defmethod log-protocol:backend-log ((backend console-log-backend) level logger-name message
                                     &key fields layout format)
  (declare (ignore layout format))
  (handler-case
      (let ((record (make-hash-table :test 'equal)))
        (setf (gethash "level" record) (string-downcase level)
              (gethash "logger" record) logger-name
              (gethash "msg" record) message
              (gethash "fields" record) (field-table fields)
              (gethash "page" record) (console-page-p backend))
        (js-bridge-protocol:js-call "console.log" record :bridge (bridge-of backend)))
    (error () (write-fallback-line level logger-name message)))
  (values))

(defun setup-logging (&key level page bridge)
  "Log to the JavaScript console from LEVEL up, by default *DEFAULT-LOG-LEVEL*.
BRIDGE and PAGE are those of MAKE-CONSOLE-LOG-BACKEND. Replaces the global log backend
and returns the new one. Records are written at once (LOG-PROTOCOL:*LOG-ASYNC* NIL):
a worker has no thread to write them later."
  (log-protocol:set-level (or level *default-log-level*))
  (setf log-protocol:*log-async* nil
        log-protocol:*log-backend* (make-console-log-backend :bridge bridge :page page)))

(defun log-failure (condition)
  "Log CONDITION at :ERROR. Signals no error, whatever the log backend does."
  (handler-case
      (log-protocol:log-record :error "cl-stack-web-worker"
                               (format nil "Operation failed: ~a" condition)
                               (list :condition
                                     (symbol-name (class-name (class-of condition)))))
    (error (failure)
      (write-fallback-line :error "cl-stack-web-worker"
                           (format nil "~s could not be logged: ~s"
                                   (class-name (class-of condition))
                                   (class-name (class-of failure)))))))
