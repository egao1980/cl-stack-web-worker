(in-package #:cl-stack-web-worker)

;;; The shape of the contract. The brief is cl-stack docs/capabilities/web-worker.md.

(defclass worker-event-backend (event-protocol:event-backend)
  ((bridge :initarg :bridge :initform nil :reader backend-bridge
           :documentation "NIL: the current *JS-BRIDGE* when a timer is set.")
   (host :initform (concurrency-protocol:current-thread) :accessor backend-host
         :documentation "The thread that takes the host's messages."))
  (:default-initargs :name "web-worker")
  (:documentation "The event loop of a web worker: deferred work runs when the message
is answered, a timer in a later message. A thread that waits leaves the messages their
turn."))

(defclass console-log-backend (log-protocol:log-backend)
  ((bridge :initarg :bridge :initform nil :reader backend-bridge
           :documentation "NIL: the current *JS-BRIDGE* when a record is written.")
   (page :initarg :page :initform nil :reader console-page-p
         :documentation "True: the JavaScript side also posts the record to the page."))
  (:documentation "Writes each record to the JavaScript console through the bridge."))

(defvar *default-log-level* :info
  "The level SETUP-LOGGING sets when none is given.")

(defun bridge-of (backend)
  "The bridge BACKEND calls: its own, or the current one."
  (or (backend-bridge backend) js-bridge-protocol:*js-bridge*))
