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
