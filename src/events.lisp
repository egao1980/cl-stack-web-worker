(in-package #:cl-stack-web-worker)

;;; The event backend. READY work is the loop's queue, in the order it was
;;; scheduled. A timer is OUTSTANDING from SLEEP* until its result arrives, it is
;;; canceled or the loop is closed. The protocol does the rest: closing, STOP,
;;; WAKE, what an error in a callback does.

(define-condition event-would-block (event-protocol:event-error)
  ()
  (:default-initargs
   :message "RUN would wait for a later message, which cannot arrive before this one returns")
  (:documentation "RUN was called on the thread that takes the host's messages, has
nothing ready and is not done: a timer is outstanding, or :STOP-WHEN-IDLE NIL asked it
to wait. In an operation or any other thread RUN waits instead. The restart CONTINUE
returns from RUN and leaves the timers to later messages."))

(defclass worker-event-loop (event-protocol:event-loop)
  ((lock :initform (concurrency-protocol:make-lock :name "worker event loop") :reader loop-lock
         :documentation "Guards the slots below.")
   (head :initform '() :accessor loop-head
         :documentation "The queue of ready handles, first to run first.")
   (tail :initform '() :accessor loop-tail
         :documentation "The last cons of HEAD, when HEAD is not empty.")
   (timers :initform '() :accessor loop-timers
           :documentation "The outstanding timers.")
   (stopping :initform nil :accessor loop-stopping-p
             :documentation "True: the run ends before the next ready function.")
   (runner :initform nil :accessor loop-runner
           :documentation "The thread that runs the ready work, :STARTING when one is made
for it, or NIL.")
   (waiting :initform nil :accessor loop-waiting-p
            :documentation "True while RUNNER waits on WAKEUP for work.")
   (wakeup :initform (concurrency-protocol:make-semaphore :name "worker event loop")
           :reader loop-wakeup)
   (on-work :initform nil :accessor loop-on-work
            :documentation "A function called when there is ready work and no runner. NIL: the
work waits for a RUN.")))

(defclass worker-handle (event-protocol:event-handle)
  ((function :initarg :function :reader handle-function)))

(defclass worker-timer (worker-handle)
  ((bridge :initarg :bridge :reader timer-bridge)
   (pending :initform nil :accessor timer-pending
            :documentation "The PENDING-CALL of timer.set.")))

(defun make-worker-event-backend (&key bridge)
  "An event-protocol backend for a web worker. Timers go through BRIDGE, by
default the *JS-BRIDGE* that is current when a timer is set. Make it on the thread that
takes the host's messages: there RUN does not wait."
  (make-instance 'worker-event-backend :bridge bridge))

(defmethod event-protocol:make-event-loop ((backend worker-event-backend) &key)
  (make-instance 'worker-event-loop :backend backend))

(defmacro with-loop-lock ((loop) &body body)
  `(concurrency-protocol:with-lock ((loop-lock ,loop)) ,@body))

(defun enqueue (loop handle)
  "The function of HANDLE is ready to run. Any thread."
  (let ((cell (list handle)))
    (with-loop-lock (loop)
      (if (loop-head loop)
          (setf (cdr (loop-tail loop)) cell)
          (setf (loop-head loop) cell))
      (setf (loop-tail loop) cell)))
  (notice-work loop))

(defun notice-work (loop)
  "Something changed that the runner of LOOP may wait for, or that needs one."
  (multiple-value-bind (waiting on-work)
      (with-loop-lock (loop)
        (values (shiftf (loop-waiting-p loop) nil)
                (and (loop-head loop) (null (loop-runner loop)) (loop-on-work loop))))
    (cond (waiting (concurrency-protocol:signal-semaphore (loop-wakeup loop)))
          (on-work (funcall on-work)))))

;;; Ready work

(defmethod event-protocol:defer ((backend worker-event-backend) (loop worker-event-loop)
                                 function &key)
  (event-protocol:check-event-loop-open loop)
  (let ((handle (make-instance 'worker-handle :loop loop :function function)))
    (enqueue loop handle)
    handle))

;; Any thread may DEFER here, so this is the same queue.
(defmethod event-protocol:wake-call ((backend worker-event-backend) (loop worker-event-loop)
                                     function)
  (event-protocol:defer backend loop function)
  (values))

(defmethod event-protocol:signal-event-loop ((backend worker-event-backend)
                                             (loop worker-event-loop))
  (notice-work loop))

(defmethod event-protocol:break-event-loop ((backend worker-event-backend)
                                            (loop worker-event-loop))
  (setf (loop-stopping-p loop) t))

(defun drain (loop)
  "Call the ready functions of LOOP, also those they schedule. Return true when
STOP or closing ended it, NIL when nothing is ready any more."
  (unwind-protect
       (loop
         (when (or (loop-stopping-p loop) (event-protocol:event-loop-closed-p loop))
           (return t))
         (let ((handle (with-loop-lock (loop) (pop (loop-head loop)))))
           (cond ((null handle)
                  (return nil))
                 ((not (event-protocol:event-handle-canceled-p handle))
                  (event-protocol:call-event-callback
                   loop (if (typep handle 'worker-timer) :sleep* :defer)
                   (handle-function handle))))))
    ;; A stop is used up by the run it ends.
    (setf (loop-stopping-p loop) nil)))

(defun take-loop (loop)
  "Make the calling thread the runner of LOOP. Return NIL when another thread is."
  (let ((me (concurrency-protocol:current-thread)))
    (with-loop-lock (loop)
      (when (member (loop-runner loop) (list nil :starting me))
        (setf (loop-runner loop) me)))))

(defun call-as-runner (backend loop function)
  "Call FUNCTION as a run of LOOP, after TAKE-LOOP."
  (let ((nested (event-protocol:event-loop-thread-p loop)))
    (unwind-protect (event-protocol:with-event-loop-run (backend loop)
                      (funcall function))
      (unless nested
        (with-loop-lock (loop)
          (setf (loop-runner loop) nil))
        ;; STOP can leave ready work behind.
        (notice-work loop)))))

(defun idle-p (loop)
  "Is nothing left that can call back on LOOP?"
  ;; Submitted work first: a task that has ended has queued its callback before.
  (not (or (event-protocol:event-loop-work-pending-p loop)
           (with-loop-lock (loop) (or (loop-head loop) (loop-timers loop))))))

(defun wait-for-work (backend loop stop-when-idle)
  "Wait until LOOP has work or something it waited for has ended. Return NIL when that
could never come: on the thread that takes the host's messages only the other threads of
the image can bring it."
  (flet ((wait ()
           (handler-case (concurrency-protocol:wait-on-semaphore (loop-wakeup loop))
             (concurrency-protocol:unwakeable-wait () nil)))
         (work-p ()
           (or (loop-head loop) (event-protocol:event-loop-closed-p loop))))
    (unwind-protect
         ;; First LOOP-WAITING-P: what ends after the looks signals.
         (or (with-loop-lock (loop)
               (or (work-p)
                   (not (setf (loop-waiting-p loop) t))))
             (and (event-protocol:submitted-work-p loop)
                  (wait))
             ;; No submitted work is left, and what it scheduled is there.
             (with-loop-lock (loop) (work-p))
             (and stop-when-idle (idle-p loop))
             (and (not (eq (concurrency-protocol:current-thread) (backend-host backend)))
                  (wait)))
      (with-loop-lock (loop)
        (setf (loop-waiting-p loop) nil)))))

(defun run-ready (backend loop)
  "RUN without the wait: DRAIN as a run of LOOP, unless another thread runs it."
  (when (take-loop loop)
    (call-as-runner backend loop (lambda () (drain loop)))))

(defmethod event-protocol:run ((backend worker-event-backend) (loop worker-event-loop)
                               &key (stop-when-idle t))
  (event-protocol:check-event-loop-open loop)
  (unless (take-loop loop)
    (error 'event-protocol:event-loop-error
           :backend backend :loop loop :message "event loop is in RUN on another thread"))
  (call-as-runner backend loop
                  (lambda ()
                    (loop
                      (when (or (drain loop)
                                (and stop-when-idle (idle-p loop)))
                        (return))
                      (unless (wait-for-work backend loop stop-when-idle)
                        (cerror "Return from RUN; timers fire in later messages."
                                'event-would-block :backend backend :loop loop)
                        (return)))))
  loop)

;;; Timers

(defun drop-timer (loop timer)
  "TIMER is no longer outstanding. Return true when it was."
  (with-loop-lock (loop)
    (when (member timer (loop-timers loop))
      (setf (loop-timers loop) (remove timer (loop-timers loop)))
      t)))

(defun fire-timer (backend loop timer)
  "The result of timer.set arrived: the callback is ready, once. It runs now when nobody
else will run it."
  (when (drop-timer loop timer)
    (if (handle-function timer)
        (enqueue loop timer)
        (notice-work loop))
    (unless (or (loop-on-work loop) (loop-runner loop))
      (run-ready backend loop))))

(defun cancel-js-timer (pending bridge)
  "Forget the call PENDING of timer.set, also when the JavaScript side fails to cancel it."
  (handler-case (js-bridge-protocol:cancel-js-call pending :bridge bridge)
    (js-bridge-protocol:js-bridge-error () nil)))

(defun cancel-timer (loop timer)
  "Forget TIMER here and on the JavaScript side, when it is outstanding."
  (when (drop-timer loop timer)
    (cancel-js-timer (timer-pending timer) (timer-bridge timer))
    (notice-work loop)))

(defun set-js-timer (bridge seconds callback error-callback)
  "Ask JavaScript for a message in SECONDS, which calls CALLBACK. Return what
JS-CALL-ASYNC returns."
  (let ((payload (make-hash-table :test 'equal)))
    ;; Whole milliseconds, never earlier than asked.
    (setf (gethash "ms" payload) (max 0 (ceiling (* 1000 seconds))))
    (js-bridge-protocol:js-call-async "timer.set" payload
                                      (lambda (value)
                                        (declare (ignore value))
                                        (funcall callback))
                                      :error-callback error-callback
                                      :bridge bridge)))

(defmethod event-protocol:sleep* ((backend worker-event-backend) (loop worker-event-loop)
                                  seconds &key callback)
  (check-type seconds real)
  (event-protocol:check-event-loop-open loop)
  (let* ((bridge (bridge-of backend))
         (timer (make-instance 'worker-timer :loop loop :function callback :bridge bridge)))
    (with-loop-lock (loop)
      (push timer (loop-timers loop)))
    (unwind-protect
         (let ((pending (set-js-timer bridge seconds
                                      (lambda () (fire-timer backend loop timer))
                                      ;; It will never fire: signalled inside HANDLE-MESSAGE.
                                      (lambda (condition)
                                        (when (drop-timer loop timer)
                                          (notice-work loop))
                                        (error condition)))))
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
  (with-loop-lock (loop)
    (setf (loop-head loop) '()
          (loop-tail loop) '()))
  (dolist (timer (loop-timers loop))
    (cancel-timer loop timer))
  (call-next-method))

;;; A thread of the image for SUBMIT. REGISTER-IO is refused by the protocol's default.

(defun run-in-thread (thunk)
  (concurrency-protocol:make-thread thunk :name "web worker submit"))

(defmethod event-protocol:submit ((backend worker-event-backend) (loop worker-event-loop)
                                  thunk &key callback error-callback executor)
  (call-next-method backend loop thunk
                    :callback callback :error-callback error-callback
                    :executor (or executor #'run-in-thread)))
