(in-package #:cl-stack-web-worker)

;;; One TURN for each message of the host. An operation runs in a thread, so a wait in it
;;; parks it and the turn ends without its answer, which goes out later with the JavaScript
;;; function answer.post. Results of JavaScript calls run on the host's own stack.
;;;
;;; On the fiber kernel threads run only inside a turn, and a timer makes the turn that the
;;; next deadline needs. Native threads run by themselves: a turn only waits a little, so
;;; that an answer that comes at once is returned.

(defvar *turn-seconds* nil
  "How long a turn lets threads run before the host gets control again, in seconds. NIL:
1/100 on the fiber kernel, where the next turn comes as soon as the host is free, and 1/10
with native threads, where the turn only waits for its own answer. An operation that does
not wait or yield is not interrupted.")

;;; Which operations may overtake

(defvar *independent-operations* (make-hash-table :test 'equal)
  "The names of the operations that are not :IN-ORDER.")

(defun operation-order (name)
  ":IN-ORDER, the default, or :INDEPENDENT: how calls of the operation NAME are ordered.

An :IN-ORDER operation starts when every :IN-ORDER one that the host called before it has
ended, also when that one waits. An :INDEPENDENT operation starts at once, and nothing
waits for it."
  (if (gethash name *independent-operations*) :independent :in-order))

(defun (setf operation-order) (order name)
  (check-type name string)
  (check-type order (member :in-order :independent))
  (if (eq order :independent)
      (setf (gethash name *independent-operations*) t)
      (remhash name *independent-operations*))
  order)

(defclass operation-call ()
  ((text :initarg :text :reader call-text)
   (in-order :initarg :in-order :reader call-in-order-p)
   (answer :initform nil :accessor call-answer
           :documentation "The text of the answer, when it came within the turn.")
   (late :initform nil :accessor call-late-p
         :documentation "True: the turn is over, so the answer is posted.")
   (ended :initform (concurrency-protocol:make-semaphore :name "operation ended")
          :reader call-ended))
  (:documentation "A call of the host that an operation answers."))

(defclass turns ()
  ((bridge :initarg :bridge :reader turns-bridge)
   (lock :initform (concurrency-protocol:make-lock :name "web worker turns") :reader turns-lock
         :documentation "Guards the slots below and those of the calls.")
   (held :initform '() :accessor turns-held
         :documentation "The :IN-ORDER calls that have not started, oldest first.")
   (busy :initform nil :accessor turns-busy-p
         :documentation "True while an :IN-ORDER call has started and not ended.")
   (active :initform nil :accessor turns-active-p
           :documentation "True during a turn, which sees to the ready work itself.")
   (escaped :initform nil :accessor turns-escaped
            :documentation "A serious condition, no error, that ended a thread: for the host.")
   (timer :initform nil :accessor turns-timer
          :documentation "The PENDING-CALL of the timer for the scheduler, or NIL.")
   (due :initform nil :accessor turns-due
        :documentation "When TIMER fires, in internal real time."))
  (:documentation "What goes on between the messages of one bridge."))

(defvar *turns* nil "The TURNS of the bridge that SERVE-MESSAGE used last.")

(defun current-turns ()
  (let ((bridge js-bridge-protocol:*js-bridge*))
    (if (and *turns* (eq bridge (turns-bridge *turns*)))
        *turns*
        (setf *turns* (make-instance 'turns :bridge bridge)))))

(defmacro with-turns-lock ((turns) &body body)
  `(concurrency-protocol:with-lock ((turns-lock ,turns)) ,@body))

;;; Operations

(defun handle-text (turns text)
  (let ((js-bridge-protocol:*operation-error-hook* #'log-failure))
    (js-bridge-protocol:handle-message text :bridge (turns-bridge turns))))

(defun make-turns-thread (turns name function)
  "A thread that calls FUNCTION. Its errors are logged; another serious condition is for
the host, as on its own stack."
  (concurrency-protocol:make-thread
   (lambda ()
     (handler-case (funcall function)
       (error (condition) (log-failure condition))
       (serious-condition (condition)
         (with-turns-lock (turns)
           (setf (turns-escaped turns) condition)))))
   :name name))

(defun give-answer (turns call answer)
  "ANSWER is the text for CALL: for the turn that still waits for it, else for the host."
  (when (with-turns-lock (turns)
          (setf (call-answer call) answer)
          (call-late-p call))
    (js-bridge-protocol:js-call "answer.post" answer :bridge (turns-bridge turns))))

(defun start-call (turns call)
  (make-turns-thread
   turns "web worker operation"
   (lambda ()
     ;; What ends the thread early, DESTROY-THREAD too, must not hold up the next call.
     (unwind-protect (give-answer turns call (handle-text turns (call-text call)))
       (unwind-protect
            (when (call-in-order-p call)
              (with-turns-lock (turns)
                (setf (turns-busy-p turns) nil))
              (start-next-call turns))
         (concurrency-protocol:signal-semaphore (call-ended call)))))))

(defun start-next-call (turns)
  "Start the oldest :IN-ORDER call that is held, unless one has not ended."
  (let ((call (with-turns-lock (turns)
                (when (and (turns-held turns) (not (turns-busy-p turns)))
                  (setf (turns-busy-p turns) t)
                  (pop (turns-held turns))))))
    (when call
      (start-call turns call))))

(defun admit-call (turns call)
  (cond ((call-in-order-p call)
         (with-turns-lock (turns)
           (setf (turns-held turns) (append (turns-held turns) (list call))))
         (start-next-call turns))
        (t (start-call turns call))))

;;; The event loop's ready work

(defun start-ready-work (turns backend loop)
  "Make a thread that runs the ready work of LOOP, when there is some and no thread runs
it. Return the thread or NIL."
  (when (with-loop-lock (loop)
          (when (and (loop-head loop)
                     (null (loop-runner loop))
                     (not (event-protocol:event-loop-closed-p loop)))
            (setf (loop-runner loop) :starting)))
    (make-turns-thread turns "web worker event loop" (lambda () (run-ready backend loop)))))

(defun ready-work-starter (turns)
  "A function that calls START-READY-WORK for the current event loop, when it is a
worker's: another backend's RUN could block."
  (let ((backend event-protocol:*event-backend*)
        (loop event-protocol:*event-loop*))
    (cond ((and (typep backend 'worker-event-backend) (typep loop 'worker-event-loop))
           (setf (backend-host backend) (concurrency-protocol:current-thread)
                 (loop-on-work loop) (lambda ()
                                       (unless (turns-active-p turns)
                                         (start-ready-work turns backend loop))))
           (lambda () (start-ready-work turns backend loop)))
          (t (constantly nil)))))

;;; The turn

(defun seconds-until (end)
  (max 0 (/ (- end (get-internal-real-time)) internal-time-units-per-second)))

(defun run-fibers (call start-ready-work seconds)
  "Let the threads run until none is runnable or SECONDS are over. CALL, when there is one,
ends the turn earlier: when it is answered and the event loop's ready work has ended."
  (loop with end = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        with worker = nil
        ;; A limit of 0 is one switch.
        for status = (concurrency-protocol:run-scheduler :time-limit 0)
        for new-worker = (funcall start-ready-work)
        for answered = (and call (call-answer call))
        do (when new-worker
             (setf worker new-worker))
        while (and (or new-worker (eq status :runnable))
                   (plusp (seconds-until end)))
        until (and answered
                   (not (and worker (concurrency-protocol:thread-alive-p worker))))))

(defun wait-for-threads (call start-ready-work seconds)
  "Wait until CALL, when there is one, and the event loop's ready work have ended or
SECONDS are over."
  (let ((end (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (when call
      (concurrency-protocol:wait-on-semaphore (call-ended call) :timeout (seconds-until end)))
    ;; STOP in a callback ends one thread of the loop and leaves work for the next.
    (handler-case (loop for thread = (funcall start-ready-work)
                        while thread
                        do (concurrency-protocol:join-thread thread
                                                             :timeout (seconds-until end)))
      ((or concurrency-protocol:join-timeout concurrency-protocol:thread-failed) () nil))))

(defun set-scheduler-timer (turns)
  "Have the host come back when the scheduler needs a turn: at once when a thread is
runnable, or at the next deadline. There is one timer at most. One that fires no later
than needed stays."
  (let ((due (multiple-value-bind (status seconds) (concurrency-protocol:scheduler-status)
               (case status
                 (:runnable (get-internal-real-time))
                 (:waiting (+ (get-internal-real-time)
                              (* seconds internal-time-units-per-second)))))))
    (unless (and due (turns-timer turns) (<= (turns-due turns) due))
      (when (turns-timer turns)
        (cancel-js-timer (shiftf (turns-timer turns) nil) (turns-bridge turns)))
      (when due
        (setf (turns-due turns) due
              (turns-timer turns)
              (set-js-timer (turns-bridge turns) (seconds-until due)
                            (lambda () (setf (turns-timer turns) nil))
                            (lambda (condition)
                              (setf (turns-timer turns) nil)
                              (error condition))))))))

(defun run-turn (turns call)
  "Let threads run: that of CALL, when there is one, and what else is runnable."
  (let ((start-ready-work (ready-work-starter turns)))
    (if (eq :fibers (concurrency-protocol:concurrency-kernel))
        (run-fibers call start-ready-work (or *turn-seconds* 1/100))
        (wait-for-threads call start-ready-work (or *turn-seconds* 1/10)))
    (setf (turns-active-p turns) nil)
    ;; A native thread may have deferred work after the last look.
    (funcall start-ready-work)
    (set-scheduler-timer turns)))

(defun take-answer (turns call)
  "The text of CALL's answer, or the empty string: then it is posted when it is there."
  (with-turns-lock (turns)
    (setf (call-late-p call) t)
    (or (call-answer call) "")))

(defun find-operation-call (text)
  "An OPERATION-CALL when TEXT calls an operation, NIL for a result and for anything else."
  (let* ((message (handler-case (json-protocol:decode text)
                    (json-protocol:json-error () nil)))
         (name (and (hash-table-p message)
                    (equal "call" (gethash "kind" message))
                    (gethash "op" message))))
    (when (stringp name)
      (make-instance 'operation-call :text text
                                     :in-order (eq :in-order (operation-order name))))))

(defun serve-message (text)
  "The entry the VM glue calls for each message of the host: handle the message TEXT on the
current bridge and return the text of the answer, or the empty string when the operation
waits. Its answer then goes to the JavaScript function answer.post.

Operations run in threads and do not overtake each other, unless OPERATION-ORDER says so.
The result of a JavaScript call is handled at once. Timers and the event loop's ready work
run in threads too; an application that set another event backend runs its loop itself.

An operation that fails is answered as a failure and logged at :ERROR. Signals no ERROR.
Any other serious condition in a thread is signalled here, in this turn or the next."
  (let* ((turns (current-turns))
         (call (find-operation-call text))
         (answer nil))
    (setf (turns-active-p turns) t)
    (unwind-protect
         (progn
           (unless call
             (setf answer (handle-text turns text)))
           (handler-case (progn (when call (admit-call turns call))
                                (run-turn turns call))
             (error (condition) (log-failure condition))))
      (setf (turns-active-p turns) nil))
    (let ((escaped (with-turns-lock (turns) (shiftf (turns-escaped turns) nil))))
      (when escaped
        (error escaped)))
    (if call (take-answer turns call) answer)))

(js-bridge-protocol:register-js-module
 "late-answers"
 :pathname (asdf:system-relative-pathname "cl-stack-web-worker" "js/late-answers.js")
 :provides '("answer.post"))
