;;;; Called by run.sh. WORKER_TEST_MODE is fibers or threads, the kernel for the Rove suite,
;;;; or world, which saves the world that run.js drives.

(load (miser-sys:getenv "MISER_ASDF"))

(defpackage #:worker-world
  (:use #:cl)
  (:export #:start #:entry))
(in-package #:worker-world)

(defun work-file (name)
  (concatenate 'string (uiop:getenv "WORKER_TEST_WORK") name))

(asdf:initialize-source-registry
 `(:source-registry
   ,@(loop for directory in (uiop:split-string (uiop:getenv "WORKER_TEST_TREES") :separator ":")
           unless (string= directory "")
             collect `(:tree ,directory))
   :ignore-inherited-configuration))
(asdf:initialize-output-translations
 `(:output-translations (t (,(uiop:ensure-directory-pathname (work-file "fasl/")) :**/ :*.*.*))
                        :ignore-inherited-configuration))

(defvar *mode* (uiop:getenv "WORKER_TEST_MODE"))

(asdf:load-system (if (string= *mode* "world") "cl-stack-web-worker" "cl-stack-web-worker/tests"))

(unless (string= *mode* "world")
  (stack-concurrency:select-concurrency-kernel (intern (string-upcase *mode*) :keyword))
  (format t "~&kernel: ~(~a~)~%" (stack-concurrency:concurrency-kernel))
  (let ((passed (uiop:symbol-call '#:rove '#:run "cl-stack-web-worker/tests")))
    (finish-output)
    (uiop:quit (if passed 0 1))))

;;; The operations of run.js

(defun start (argument)
  (declare (ignore argument))
  (stack-web-worker:ensure-backends)
  (string-downcase (stack-concurrency:concurrency-kernel)))

(defun entry (text)
  (stack-web-worker:serve-message text))

(stack-js-bridge:define-operation "echo" (args) args)

(stack-js-bridge:define-operation "nap" (args)
  (stack-concurrency:thread-sleep args)
  args)

(stack-js-bridge:define-operation "nap-apart" (args)
  (stack-concurrency:thread-sleep args)
  args)
(setf (stack-web-worker:operation-order "nap-apart") :independent)

(stack-js-bridge:define-operation "ask" (args)
  (let ((arrived (stack-concurrency:make-semaphore))
        (answer nil))
    (stack-js-bridge:js-call-async "slow.double" args
                                   (lambda (value)
                                     (setf answer value)
                                     (stack-concurrency:signal-semaphore arrived)))
    (stack-concurrency:wait-on-semaphore arrived)
    answer))

(stack-js-bridge:define-operation "run" (args)
  (let* ((loop (event-protocol:make-event-loop event-protocol:*event-backend*))
         (ran '())
         (timer-rang (stack-concurrency:make-semaphore)))
    (event-protocol:sleep* event-protocol:*event-backend* loop args
                           :callback (lambda ()
                                       (push "timer" ran)
                                       (stack-concurrency:signal-semaphore timer-rang)))
    (event-protocol:submit event-protocol:*event-backend* loop
                           (lambda () (stack-concurrency:wait-on-semaphore timer-rang) "submitted")
                           :callback (lambda (value) (push value ran)))
    (event-protocol:run event-protocol:*event-backend* loop)
    (push "after" ran)
    (coerce (reverse ran) 'vector)))

(stack-js-bridge:define-operation "fail" (args)
  (stack-concurrency:thread-sleep args)
  (error "too late"))

(stack-js-bridge:define-operation "compute" (args)
  (loop with end = (+ (get-internal-real-time) (* args internal-time-units-per-second))
        while (< (get-internal-real-time) end)
        do (stack-concurrency:thread-yield))
  args)

(with-open-file (out (work-file "js-files") :direction :output)
  (dolist (module (stack-js-bridge:js-modules))
    (format out "~a~%" (namestring (truename (stack-js-bridge:js-module-pathname module))))))
(finish-output)
(miser-exe:save-the-world (work-file "world") :exit t)
