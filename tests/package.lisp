(defpackage #:cl-stack-web-worker/tests
  (:use #:cl #:rove)
  (:local-nicknames (#:worker #:cl-stack-web-worker)
                    (#:rules #:cl-stack-web-worker/load-policy)
                    (#:bridge #:js-bridge-protocol)
                    (#:json #:json-protocol)
                    (#:event #:event-protocol)
                    (#:threads #:concurrency-protocol)
                    (#:config #:cl-stack-config)
                    (#:policy #:policy-protocol)))
(in-package #:cl-stack-web-worker/tests)

(defvar *sink* nil
  "Receives results of calls made only for their conditions.")

(defun obj (&rest plist)
  "An EQUAL hash table from PLIST (string keys): a JSON object."
  (let ((table (make-hash-table :test 'equal)))
    (loop for (key value) on plist by #'cddr
          do (setf (gethash key table) value))
    table))

(defun field (object key)
  (gethash key object))

(defun message (&rest plist)
  (json:encode (apply #'obj plist)))

(defun page-bridge (&key (page-config (obj)) (console t) (config t) (late t))
  "A loopback bridge standing in for the page: timer.set fires when the
loopback is pumped, console.log and answer.post return null, config.get returns
PAGE-CONFIG."
  (let ((b (bridge:make-loopback-bridge)))
    (bridge:loopback-register b "timer.set"
                              (lambda (args emit) (declare (ignore args)) (funcall emit :null))
                              :async t)
    (when console
      (bridge:loopback-register b "console.log" (lambda (args) (declare (ignore args)) :null)))
    (when config
      (bridge:loopback-register b "config.get" (lambda (args) (declare (ignore args)) page-config)))
    (when late
      (bridge:loopback-register b "answer.post" (lambda (args) (declare (ignore args)) :null)))
    b))

(defun calls-of (bridge name)
  "The args of each call of NAME that reached BRIDGE, oldest first."
  (loop for (called . args) in (bridge:loopback-calls bridge)
        when (equal called name) collect args))

(defun config-file (text)
  "A TOML file holding TEXT, as a pathname."
  (let ((file (merge-pathnames "cl-stack-web-worker-test.toml" (uiop:temporary-directory))))
    (with-open-file (out file :direction :output :if-exists :supersede)
      (write-string text out))
    file))

(defparameter *app-toml*
  (format nil "debug = false~%[api]~%url = \"https://file\"~%timeout = 5~%"))
