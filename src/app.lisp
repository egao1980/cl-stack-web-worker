(in-package #:cl-stack-web-worker)

(defun backends ()
  "The current backends: (:BRIDGE bridge :EVENTS event-backend :LOGGING log-backend
:HTTP http-backend)."
  (list :bridge js-bridge-protocol:*js-bridge*
        :events event-protocol:*event-backend*
        :logging log-protocol:*log-backend*
        :http http-protocol:*http-backend*))

(defun ensure-backends (&key bridge)
  "Give every backend variable that is NIL its value for a web worker: the bridge
(BRIDGE, else that of the VM: js-bridge-backend-miser on Miser; on a Lisp with no VM glue
it stays NIL), the event backend and its loop, the log backend, the HTTP backend. What is
set stays. Returns (BACKENDS)."
  (unless js-bridge-protocol:*js-bridge*
    (setf js-bridge-protocol:*js-bridge*
          (or bridge
              #+miser (js-bridge-backend-miser:make-miser-bridge))))
  (unless event-protocol:*event-backend*
    (setf event-protocol:*event-backend* (make-worker-event-backend)))
  (unless event-protocol:*event-loop*
    (setf event-protocol:*event-loop*
          (event-protocol:make-event-loop event-protocol:*event-backend*)))
  (unless log-protocol:*log-backend*
    (setf log-protocol:*log-backend* (make-console-log-backend)))
  (unless http-protocol:*http-backend*
    (setf http-protocol:*http-backend* (http-backend-fetch:make-fetch-backend)))
  (backends))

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

(defun run-ready-work ()
  "Run what is ready on the current event loop, when it is a worker's: another
backend's RUN could block."
  (let ((backend event-protocol:*event-backend*)
        (loop event-protocol:*event-loop*))
    (when (and (typep backend 'worker-event-backend)
               (typep loop 'worker-event-loop)
               (not (event-protocol:event-loop-closed-p loop)))
      (run-ready backend loop))))

(defun serve-message (text)
  "The entry the VM glue calls for each message of the host: handle the message
TEXT on the current bridge, run the event loop's ready work, return the text of the
answer. An operation that fails is answered as a failure and logged at :ERROR. Timers
stay outstanding for later messages. Signals no ERROR.

The ready work runs only on a WORKER-EVENT-BACKEND. An application that set another
event backend runs its loop itself."
  (let ((answer (let ((js-bridge-protocol:*operation-error-hook* #'log-failure))
                  (js-bridge-protocol:handle-message text))))
    (handler-case (run-ready-work)
      (error (condition) (log-failure condition)))
    answer))

(defun start-app (config-file &key (prefix "APP") overrides log-level page-log storage bridge)
  "Start the application: ENSURE-BACKENDS with BRIDGE, SETUP-LOGGING at LOG-LEVEL (to
the page too when PAGE-LOG), LOAD-PAGE-CONFIG of CONFIG-FILE with PREFIX and
OVERRIDES, and when STORAGE is true WEB-WORKER-STORAGE:MOUNT-STORAGE with the
STORAGE-SETTINGS. Sets CL-STACK-CONFIG:*CONFIG* to the configuration and returns it.
BRIDGE is used only when no bridge is set.

Storage that cannot be mounted is a WEB-WORKER-STORAGE:STORAGE-UNAVAILABLE; its restart
CONTINUE goes on with files in memory only."
  (ensure-backends :bridge bridge)
  (setup-logging :level log-level :page page-log)
  (setf cl-stack-config:*config*
        (load-page-config config-file :prefix prefix :overrides overrides))
  (when storage
    (apply #'web-worker-storage:mount-storage (storage-settings)))
  cl-stack-config:*config*)
