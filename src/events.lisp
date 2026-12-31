(in-package #:cl-stack-web-worker)

;;; The event backend. READY work is the loop's queue, in the order it was
;;; scheduled. A timer is OUTSTANDING from SLEEP* until its result arrives, it is
;;; canceled or the loop is closed. The protocol does the rest: closing, STOP,
;;; WAKE, what an error in a callback does.

(define-condition event-would-block (event-protocol:event-error)
  ()
  (:default-initargs
   :message "RUN would wait for a later message, which cannot arrive before this one returns")
  (:documentation "RUN has nothing ready and is not done: a timer is outstanding,
or :STOP-WHEN-IDLE NIL asked it to wait. The restart CONTINUE returns from RUN and
leaves the timers to later messages."))

(defclass worker-event-loop (event-protocol:event-loop)
  ((head :initform '() :accessor loop-head
         :documentation "The queue of ready handles, first to run first.")
   (tail :initform '() :accessor loop-tail
         :documentation "The last cons of HEAD, when HEAD is not empty.")
   (timers :initform '() :accessor loop-timers
           :documentation "The outstanding timers.")
   (stopping :initform nil :accessor loop-stopping-p
             :documentation "True: the run ends before the next ready function.")))

(defclass worker-handle (event-protocol:event-handle)
  ((function :initarg :function :reader handle-function)))

(defclass worker-timer (worker-handle)
  ((bridge :initarg :bridge :reader timer-bridge)
   (pending :initform nil :accessor timer-pending
            :documentation "The PENDING-CALL of timer.set.")))

(defun make-worker-event-backend (&key bridge)
  "An event-protocol backend for a web worker. Timers go through BRIDGE, by
default the *JS-BRIDGE* that is current when a timer is set."
  (make-instance 'worker-event-backend :bridge bridge))

(defmethod event-protocol:make-event-loop ((backend worker-event-backend) &key)
  (make-instance 'worker-event-loop :backend backend))

;;; Ready work

(defmethod event-protocol:defer ((backend worker-event-backend) (loop worker-event-loop)
                                 function &key)
  (event-protocol:check-event-loop-open loop)
  (let* ((handle (make-instance 'worker-handle :loop loop :function function))
         (cell (list handle)))
    (if (loop-head loop)
        (setf (cdr (loop-tail loop)) cell)
        (setf (loop-head loop) cell))
    (setf (loop-tail loop) cell)
    handle))

;; On one thread there is no one to wake: the same queue as DEFER keeps the order.
(defmethod event-protocol:wake-call ((backend worker-event-backend) (loop worker-event-loop)
                                     function)
  (event-protocol:defer backend loop function)
  (values))

(defmethod event-protocol:signal-event-loop ((backend worker-event-backend)
                                             (loop worker-event-loop))
  nil)

(defmethod event-protocol:break-event-loop ((backend worker-event-backend)
                                            (loop worker-event-loop))
  (setf (loop-stopping-p loop) t))

(defun drain (loop)
  "Call the ready functions of LOOP, also those they schedule. Return true when
STOP or closing ended it, NIL when nothing is ready any more."
  (unwind-protect
       (loop
         (cond ((or (loop-stopping-p loop) (event-protocol:event-loop-closed-p loop))
                (return t))
               ((null (loop-head loop))
                (return nil)))
         (let ((handle (pop (loop-head loop))))
           (unless (event-protocol:event-handle-canceled-p handle)
             (event-protocol:call-event-callback loop :defer (handle-function handle)))))
    ;; A stop is used up by the run it ends.
    (setf (loop-stopping-p loop) nil)))

(defun run-ready (backend loop)
  "RUN without the wait: DRAIN as a run of LOOP. Same value."
  (let ((stopped nil))
    (event-protocol:with-event-loop-run (backend loop)
      (setf stopped (drain loop)))
    stopped))

(defmethod event-protocol:run ((backend worker-event-backend) (loop worker-event-loop)
                               &key (stop-when-idle t))
  (let ((stopped (run-ready backend loop)))
    (when (and (not stopped)
               (or (loop-timers loop) (not stop-when-idle)))
      (cerror "Return from RUN; timers fire in later messages."
              'event-would-block :backend backend :loop loop))
    loop))

;;; Timers

(defun drop-timer (loop timer)
  "TIMER is no longer outstanding. Return true when it was."
  (when (member timer (loop-timers loop))
    (setf (loop-timers loop) (remove timer (loop-timers loop)))
    t))

(defun fire-timer (backend loop timer)
  "The result of timer.set arrived: call the callback, once."
  (when (and (drop-timer loop timer) (handle-function timer))
    (event-protocol:with-event-loop-run (backend loop)
      (event-protocol:call-event-callback loop :sleep* (handle-function timer)))))

(defun cancel-timer (loop timer)
  "Forget TIMER here and on the JavaScript side, when it is outstanding."
  (when (drop-timer loop timer)
    ;; The call is forgotten also when the JavaScript side fails to cancel it.
    (handler-case (js-bridge-protocol:cancel-js-call (timer-pending timer)
                                                     :bridge (timer-bridge timer))
      (js-bridge-protocol:js-bridge-error () nil))))

(defmethod event-protocol:sleep* ((backend worker-event-backend) (loop worker-event-loop)
                                  seconds &key callback)
  (check-type seconds real)
  (event-protocol:check-event-loop-open loop)
  (let* ((bridge (bridge-of backend))
         (timer (make-instance 'worker-timer :loop loop :function callback :bridge bridge))
         (payload (make-hash-table :test 'equal)))
    ;; Whole milliseconds, never earlier than asked.
    (setf (gethash "ms" payload) (max 0 (ceiling (* 1000 seconds))))
    (push timer (loop-timers loop))
    (unwind-protect
         (let ((pending (js-bridge-protocol:js-call-async
                         "timer.set" payload
                         (lambda (value)
                           (declare (ignore value))
                           (fire-timer backend loop timer))
                         ;; It will never fire: signalled inside HANDLE-MESSAGE.
                         :error-callback (lambda (condition)
                                           (drop-timer loop timer)
                                           (error condition))
                         :bridge bridge)))
           ;; Not a PENDING-CALL: the restart USE-VALUE stood in for the call.
           (when (typep pending 'js-bridge-protocol:pending-call)
             (setf (timer-pending timer) pending)))
      (unless (timer-pending timer)
        (drop-timer loop timer)))
    timer))

(defmethod event-protocol:cancel :after ((backend worker-event-backend) (timer worker-timer))
  (cancel-timer (event-protocol:event-handle-loop timer) timer))

(defmethod event-protocol:cancel-event-handles ((backend worker-event-backend)
                                                (loop worker-event-loop))
  (setf (loop-head loop) '()
        (loop-tail loop) '())
  (dolist (timer (loop-timers loop))
    (cancel-timer loop timer))
  (call-next-method))

;;; What a worker cannot do. REGISTER-IO is refused by the protocol's default.

(defun call-task (thunk callback error-callback)
  "Call THUNK, then CALLBACK with its values, or ERROR-CALLBACK with its error.
Without ERROR-CALLBACK the error is the loop's to report, as for deferred work."
  (let ((values (if error-callback
                    (handler-case (multiple-value-list (funcall thunk))
                      (error (condition)
                        (return-from call-task (funcall error-callback condition))))
                    (multiple-value-list (funcall thunk)))))
    (when callback
      (apply callback values))))

(defmethod event-protocol:submit ((backend worker-event-backend) (loop worker-event-loop)
                                  thunk &key callback error-callback executor)
  (declare (ignore executor))
  (event-protocol:check-event-loop-open loop)
  (restart-case
      (error 'event-protocol:unsupported-operation
             :backend backend :loop loop
             :message "SUBMIT: a web worker has no thread to hop to")
    (continue ()
      :report "Run the thunk on the loop as deferred work, then its callback."
      (event-protocol:defer backend loop
        (lambda () (call-task thunk callback error-callback))))))
