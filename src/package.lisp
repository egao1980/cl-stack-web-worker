(defpackage #:cl-stack-web-worker
  (:nicknames #:stack-web-worker)
  (:use #:cl)
  (:export
   ;; the application
   #:start-app
   #:serve-message
   #:operation-order
   #:*turn-seconds*
   #:ensure-backends
   #:backends
   ;; event loop
   #:worker-event-backend
   #:make-worker-event-backend
   #:event-would-block
   ;; configuration
   #:load-page-config
   #:page-environ
   #:storage-settings
   #:page-value-ignored
   #:page-value-ignored-key
   ;; logging
   #:console-log-backend
   #:make-console-log-backend
   #:setup-logging
   #:*default-log-level*))
