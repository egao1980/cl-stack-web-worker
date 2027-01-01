(in-package #:cl-stack-web-worker/tests)

;;; The worker's event loop: event-protocol on one thread, over the bridge.

(defmacro with-worker-loop ((bridge backend loop) &body body)
  `(let* ((,bridge (page-bridge))
          (,backend (worker:make-worker-event-backend :bridge ,bridge))
          (,loop (event:make-event-loop ,backend)))
     (unwind-protect (progn ,@body)
       (event:close-event-loop ,backend ,loop))))

(deftest the-backend
  (with-worker-loop (b eb el)
    (ok (typep eb 'worker:worker-event-backend))
    (ok (typep eb 'event:event-backend))
    (ok (equal "web-worker" (event:backend-name eb)))
    (ok (event:event-loop-p el))
    (ng (event:event-loop-closed-p el))
    (ok (null (bridge:loopback-calls b)) "making a loop calls nothing")))

(deftest closing
  (let* ((b (page-bridge))
         (eb (worker:make-worker-event-backend :bridge b))
         (el (event:make-event-loop eb))
         (ran '()))
    (event:defer eb el (lambda () (push :deferred ran)))
    (event:sleep* eb el 1 :callback (lambda () (push :timer ran)))
    (event:close-event-loop eb el)
    (ok (event:event-loop-closed-p el))
    (ok (= 0 (bridge:loopback-pump b)) "the timer was canceled")
    (ok (null ran))
    (ok (null (bridge:pending-calls :bridge b)))))

(deftest deferred-work-runs-in-order
  (with-worker-loop (b eb el)
    (let ((ran '()))
      (event:defer eb el (lambda () (push 1 ran)))
      (event:call-soon eb el (lambda ()
                               (push 2 ran)
                               (event:defer eb el (lambda () (push 4 ran)))))
      (event:wake-call eb el (lambda () (push 3 ran)))
      (ok (null ran) "nothing runs before the loop does")
      (event:run eb el)
      (ok (equal '(1 2 3 4) (reverse ran))))))

(deftest a-deferred-function-can-be-canceled
  (with-worker-loop (b eb el)
    (let* ((ran '())
           (handle (event:defer eb el (lambda () (push :no ran)))))
      (event:defer eb el (lambda () (push :yes ran)))
      (ok (event:event-handle-p handle))
      (event:cancel eb handle)
      (event:run eb el)
      (ok (equal '(:yes) ran)))))

(deftest a-timer-fires-in-a-later-message
  (with-worker-loop (b eb el)
    (let* ((ran '())
           (handle (event:sleep* eb el 1/4 :callback (lambda () (push :fired ran)))))
      (ok (event:event-handle-p handle))
      (ok (null ran))
      (let ((timers (calls-of b "timer.set")))
        (ok (= 1 (length timers)))
        (ok (eql 250 (field (first timers) "ms")) "milliseconds, an integer"))
      (ok (= 1 (bridge:loopback-pump b)))
      (ok (equal '(:fired) ran))
      (ok (null (bridge:pending-calls :bridge b))))))

(deftest a-timer-can-be-canceled
  (with-worker-loop (b eb el)
    (let* ((ran '())
           (handle (event:sleep* eb el 2 :callback (lambda () (push :fired ran)))))
      (event:cancel eb handle)
      (ok (null (bridge:pending-calls :bridge b)))
      (ok (= 0 (bridge:loopback-pump b)))
      (ok (null ran)))))

(deftest run-does-not-wait-for-timers
  (with-worker-loop (b eb el)
    (let ((ran '()))
      (event:sleep* eb el 1 :callback (lambda () (push :timer ran)))
      (event:defer eb el (lambda () (push :deferred ran)))
      (ok (signals (setf *sink* (event:run eb el)) 'worker:event-would-block))
      (ok (equal '(:deferred) ran) "what was ready ran first")
      (testing "continue returns from run; the timer fires later"
        (event:defer eb el (lambda () (push :again ran)))
        (handler-bind ((worker:event-would-block (lambda (c) (continue c))))
          (event:run eb el))
        (ok (equal '(:again :deferred) ran))
        (ok (= 1 (bridge:loopback-pump b)))
        (ok (equal '(:timer :again :deferred) ran)))
      (testing "with nothing outstanding run just returns"
        (event:run eb el)
        (ok (= 3 (length ran)))))))

(deftest event-would-block-is-an-event-error
  (with-worker-loop (b eb el)
    (event:sleep* eb el 1 :callback (lambda ()))
    (handler-case (setf *sink* (event:run eb el))
      (worker:event-would-block (c)
        (ok (typep c 'event:event-error))
        (ok (plusp (length (princ-to-string c))))))))

(deftest no-descriptors
  (with-worker-loop (b eb el)
    (ok (signals (setf *sink* (event:register-io eb el 0 :read (lambda (&rest status)
                                                                 (declare (ignore status)))))
            'event:unsupported-operation))))

(deftest submit-makes-a-thread
  (with-worker-loop (b eb el)
    (let ((ran '()))
      (event:submit eb el (lambda () (push :thunk ran) 42)
                    :callback (lambda (value) (push (list :callback value) ran)))
      (event:run eb el)
      (ok (equal '(:thunk (:callback 42)) (reverse ran)) "RUN waited for it")
      (testing "an executor is used when given"
        (event:submit eb el (lambda () (error "no")) :executor #'funcall
                                                     :error-callback (lambda (condition) (push (princ-to-string condition) ran)))
        (event:run eb el)
        (ok (equal "no" (first ran)))))))

(deftest submitted-work-that-ends-while-run-looks
  ;; The thread starts to end when RUN is about to ask whether it may wait or return.
  (with-worker-loop (b eb el)
    (let ((missed 0)
          (sink 0))
      (flet ((run-once (callback)
               (let ((gate nil))
                 (event:submit eb el (lambda ()
                                       (loop until gate do (threads:thread-yield)))
                               :callback callback)
                 (event:defer eb el (lambda ()
                                      (setf gate t)
                                      (loop repeat (random 20000)
                                            do (setf sink (logxor sink 1)))))
                 (event:run eb el))))
        (loop repeat (if (fibers-p) 20 3000)
              do (let ((ran nil))
                   (run-once (lambda (value) (declare (ignore value)) (setf ran t)))
                   (unless ran (incf missed)))
                 (run-once nil))
        (ok (= 0 missed) "RUN never blocks or leaves a callback behind")))))
