(in-package #:cl-stack-web-worker)

;;; The shape of the contract. The brief is cl-stack docs/capabilities/web-worker.md.

(defclass worker-event-backend (event-protocol:event-backend)
  ()
  (:documentation "The event loop of a web worker: Lisp runs one message to
completion; deferred work runs when the message is answered, a timer in a
later message."))

(defclass console-log-backend (log-protocol:log-backend)
  ()
  (:documentation "Writes each record to the JavaScript console through the bridge."))

(defvar *default-log-level* :info
  "The level SETUP-LOGGING sets when none is given.")
