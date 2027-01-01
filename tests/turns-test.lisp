(in-package #:cl-stack-web-worker/tests)

;;; Operations that wait: late answers, the order of messages, and who runs what. The same
;;; cases run with native threads and on the fiber kernel (tests/wasm/run.sh).

(defun call-operation (id name &optional (args :null))
  "What the entry returns when the page calls the operation NAME: a text."
  (worker:serve-message (message "kind" "call" "id" id "op" name "args" args)))

(defun call-and-park (id name &optional (args :null))
  "CALL-OPERATION of an operation that is not expected to end in this turn."
  (let ((worker:*turn-seconds* 1/20))
    (call-operation id name args)))

(defun fire-timers (bridge)
  "Every timer that is set now runs out."
  (dolist (pending (bridge:pending-calls :bridge bridge))
    (when (equal "timer.set" (bridge:pending-call-function pending))
      (worker:serve-message (message "kind" "result" "id" (bridge:pending-call-id pending)
                                     "ok" t "value" :null)))))

(defun page-goes-on (bridge done-p)
  "Messages and timers come until DONE-P is true. Return its value, NIL after ten seconds."
  (loop with end = (+ (get-internal-real-time) (* 10 internal-time-units-per-second))
        for done = (funcall done-p)
        when (or done (> (get-internal-real-time) end))
          return done
        do (let ((worker:*turn-seconds* 1/100))
             (worker:serve-message (message "kind" "result" "id" 0 "ok" t "value" :null))
             (fire-timers bridge))
           (sleep 1/500)))

(defun late-answers (bridge)
  (mapcar #'json:decode (calls-of bridge "answer.post")))

(defun late-ids (bridge)
  (mapcar (lambda (answer) (field answer "id")) (late-answers bridge)))

(defun fibers-p ()
  (eq :fibers (threads:concurrency-kernel)))

(defmacro with-page ((bridge &rest operations) &body body)
  "Run BODY with an application whose page is BRIDGE, and with OPERATIONS, (NAME (ARGS)
FORM...)."
  `(with-unset-backends
     (with-operations ,(mapcar #'first operations)
       (let ((,bridge (page-bridge)))
         (worker:ensure-backends :bridge ,bridge)
         ,@(loop for (name (args) . forms) in operations
                 collect `(bridge:define-operation ,name (,args)
                            (declare (ignorable ,args))
                            ,@forms))
         ,@body))))

;;; Late answers

(deftest an-operation-that-waits-is-answered-later
  (let ((gate (threads:make-semaphore)))
    (with-page (b ("t.wait" (args) (threads:wait-on-semaphore gate) (list args "done")))
      (ok (equal "" (call-and-park 7 "t.wait" 5)) "no answer yet")
      (ok (null (late-answers b)))
      (threads:signal-semaphore gate)
      (ok (page-goes-on b (lambda () (late-answers b))))
      (let ((answers (late-answers b)))
        (ok (= 1 (length answers)))
        (ok (eql 7 (field (first answers) "id")))
        (ok (eq t (field (first answers) "ok")))
        (ok (equalp #(5 "done") (coerce (field (first answers) "value") 'vector)))))))

(deftest an-operation-may-sleep
  (with-page (b ("t.sleep" (args) (threads:thread-sleep args) "rested"))
    (ok (equal "" (call-and-park 1 "t.sleep" 1/4)))
    (ok (page-goes-on b (lambda () (late-answers b))))
    (ok (equal "rested" (field (first (late-answers b)) "value")))))

(deftest a-late-failure-is-answered-and-logged
  (let ((gate (threads:make-semaphore)))
    (with-page (b ("t.fail" (args) (threads:wait-on-semaphore gate) (error "no such record")))
      (ok (equal "" (call-and-park 3 "t.fail")))
      (threads:signal-semaphore gate)
      (ok (page-goes-on b (lambda () (late-answers b))))
      (let ((answer (first (late-answers b))))
        (ok (null (field answer "ok")))
        (ok (equal "no such record" (field (field answer "error") "message"))))
      (ok (= 1 (length (calls-of b "console.log")))))))

(deftest the-page-may-not-take-late-answers
  (let ((gate (threads:make-semaphore)))
    (with-page (b ("t.wait" (args) (threads:wait-on-semaphore gate) "done")
                  ("t.input" (args) args))
      (let ((old (page-bridge :late nil)))
        (setf bridge:*js-bridge* old)
        (ok (equal "" (call-and-park 1 "t.wait")))
        (threads:signal-semaphore gate)
        (ok (page-goes-on old (lambda () (calls-of old "console.log"))))
        (ok (search "answer.post" (field (first (calls-of old "console.log")) "msg")))
        (ok (eql 2 (field (json:decode (call-operation 2 "t.input" 2)) "value"))
            "and the next operation runs")))))

;;; Order

(deftest operations-do-not-overtake-each-other
  (let ((gate (threads:make-semaphore))
        (ran '()))
    (with-page (b ("t.wait" (args) (push :began ran) (threads:wait-on-semaphore gate) (push :ended ran))
                  ("t.input" (args) (push args ran) args))
      (ok (equal "" (call-and-park 1 "t.wait")))
      (loop for id from 2 to 4
            do (ok (equal "" (call-and-park id "t.input" id)) "held"))
      (ok (equal '(:began) ran))
      (threads:signal-semaphore gate)
      (ok (page-goes-on b (lambda () (= 4 (length (late-answers b))))))
      (ok (equal '(:began :ended 2 3 4) (reverse ran)) "in the order of the messages")
      (ok (equal '(1 2 3 4) (late-ids b)) "and so are the answers")
      (ok (eql 5 (field (json:decode (call-operation 5 "t.input" 5)) "value"))
          "then answers come at once again"))))

(deftest an-independent-operation-overtakes-and-is-overtaken
  (let ((gate (threads:make-semaphore))
        (slow-gate (threads:make-semaphore)))
    (with-page (b ("t.wait" (args) (threads:wait-on-semaphore gate) args)
                  ("t.slow" (args) (threads:wait-on-semaphore slow-gate) args)
                  ("t.input" (args) args))
      (ok (eq :in-order (worker:operation-order "t.slow")))
      (setf (worker:operation-order "t.slow") :independent)
      (unwind-protect
           (progn
             (ok (eq :independent (worker:operation-order "t.slow")))
             (ok (equal "" (call-and-park 1 "t.slow")))
             (ok (eql 2 (field (json:decode (call-operation 2 "t.input" 2)) "value"))
                 "nothing waits for it")
             (ok (equal "" (call-and-park 3 "t.wait")))
             (ok (equal "" (call-and-park 4 "t.input")))
             (loop repeat 2 do (threads:signal-semaphore slow-gate))
             (ok (page-goes-on b (lambda () (late-answers b))))
             (ok (equal '(1) (late-ids b)))
             (ok (eql 5 (field (json:decode (call-operation 5 "t.slow" 5)) "value"))
                 "it waits for nothing")
             (threads:signal-semaphore gate)
             (ok (page-goes-on b (lambda () (= 3 (length (late-answers b))))))
             (ok (equal '(1 3 4) (late-ids b))))
        (setf (worker:operation-order "t.slow") :in-order))
      (ok (eq :in-order (worker:operation-order "t.slow"))))))

(deftest an-order-is-one-of-two
  (ok (signals (setf (worker:operation-order "t.any") :sometimes) 'type-error))
  (ok (signals (setf (worker:operation-order :t.any) :independent) 'type-error)))

(deftest a-result-is-never-held
  (let ((calls '()))
    (with-page (b ("t.fetch" (args)
                    (let ((arrived (threads:make-semaphore))
                          (value nil))
                      (bridge:js-call-async "t.get" args (lambda (v)
                                                           (setf value v)
                                                           (threads:signal-semaphore arrived)))
                      (threads:wait-on-semaphore arrived)
                      value))
                  ("t.input" (args) args))
      (bridge:loopback-register b "t.get" (lambda (args emit) (declare (ignore args emit)))
                                :async t)
      (ok (equal "" (call-and-park 1 "t.fetch" "/a")))
      (ok (equal "" (call-and-park 2 "t.input" "next")))
      (setf calls (remove "t.get" (bridge:pending-calls :bridge b)
                          :key #'bridge:pending-call-function :test-not #'equal))
      (ok (= 1 (length calls)))
      (let ((reply (worker:serve-message (message "kind" "result" "ok" t "value" "body"
                                                  "id" (bridge:pending-call-id (first calls))))))
        (ok (eq t (field (json:decode reply) "ok")) "taken at once"))
      (ok (page-goes-on b (lambda () (= 2 (length (late-answers b))))))
      (ok (equal '("body" "next") (mapcar (lambda (answer) (field answer "value"))
                                          (late-answers b)))))))

(deftest a-destroyed-operation-holds-nothing-up
  (let ((gate (threads:make-semaphore))
        (thread nil))
    (with-page (b ("t.wait" (args)
                    (setf thread (threads:current-thread))
                    (threads:wait-on-semaphore gate))
                  ("t.input" (args) args))
      (ok (equal "" (call-and-park 1 "t.wait")))
      (ok (equal "" (call-and-park 2 "t.input" 2)))
      (threads:destroy-thread thread)
      (ok (page-goes-on b (lambda () (late-answers b))))
      (ok (equal '(2) (late-ids b))))))

;;; The event loop in operations

(deftest run-in-an-operation-waits-for-timers
  (let ((ran '()))
    (with-page (b ("t.run" (args)
                    (event:sleep* event:*event-backend* event:*event-loop* 1/100
                                  :callback (lambda () (push :timer ran)))
                    (event:run event:*event-backend* event:*event-loop*)
                    (push :after ran)
                    "idle"))
      (ok (equal "" (call-and-park 1 "t.run")))
      (ok (null ran))
      (ok (page-goes-on b (lambda () (late-answers b))))
      (ok (equal '(:timer :after) (reverse ran)))
      (ok (equal "idle" (field (first (late-answers b)) "value"))))))

(deftest stop-ends-the-run-of-an-operation
  (with-page (b ("t.run" (args)
                  (event:sleep* event:*event-backend* event:*event-loop* 1/100
                                :callback (lambda ()
                                            (event:stop event:*event-backend* event:*event-loop*)))
                  (event:run event:*event-backend* event:*event-loop* :stop-when-idle nil)
                  "stopped"))
    (ok (equal "" (call-and-park 1 "t.run")))
    (ok (page-goes-on b (lambda () (late-answers b))))
    (ok (equal "stopped" (field (first (late-answers b)) "value")))))

(deftest deferred-work-runs-while-the-operation-waits
  (let ((gate (threads:make-semaphore)))
    (with-page (b ("t.defer" (args)
                    (event:defer event:*event-backend* event:*event-loop*
                                 (lambda () (threads:signal-semaphore gate)))
                    (threads:wait-on-semaphore gate)
                    "went on"))
      (let ((text (call-and-park 1 "t.defer")))
        (ok (page-goes-on b (lambda () (or (plusp (length text)) (late-answers b)))))
        (ok (equal "went on" (field (if (plusp (length text))
                                        (json:decode text)
                                        (first (late-answers b)))
                                    "value")))))))

(deftest a-timer-callback-may-wait
  (let ((ran '()))
    (with-page (b ("t.timer" (args)
                    (event:sleep* event:*event-backend* event:*event-loop* 1/100
                                  :callback (lambda ()
                                              (push :began ran)
                                              (threads:thread-sleep 1/50)
                                              (push :ended ran)))
                    "set")
                  ("t.input" (args) args))
      (ok (equal "set" (field (json:decode (call-operation 1 "t.timer")) "value")))
      (ok (page-goes-on b (lambda () (= 2 (length ran)))))
      (ok (equal '(:began :ended) (reverse ran))))))

(deftest stop-in-a-timer-callback-is-used-up
  (let ((ran '()))
    (with-page (b ("t.timer" (args)
                    (event:sleep* event:*event-backend* event:*event-loop* 1/100
                                  :callback (lambda ()
                                              (event:defer event:*event-backend* event:*event-loop*
                                                           (lambda () (push :deferred ran)))
                                              (event:stop event:*event-backend* event:*event-loop*)))
                    "set"))
      (call-operation 1 "t.timer")
      (fire-timers b)
      (ok (equal '(:deferred) ran) "what the callback deferred runs in the same message"))))

(deftest submitted-work-runs-in-a-thread
  (let ((gate (threads:make-semaphore))
        (ran '()))
    (with-page (b ("t.submit" (args)
                    (event:submit event:*event-backend* event:*event-loop*
                                  (lambda () (threads:wait-on-semaphore gate) 42)
                                  :callback (lambda (value) (push value ran)))
                    "submitted")
                  ("t.input" (args) args))
      (ok (equal "submitted" (field (json:decode (call-operation 1 "t.submit")) "value")))
      (ok (eql 2 (field (json:decode (call-operation 2 "t.input" 2)) "value")))
      (ok (null ran))
      (threads:signal-semaphore gate)
      (ok (page-goes-on b (lambda () ran)))
      (ok (equal '(42) ran)))))

;;; The scheduler's timer

(defun timer-delays (bridge)
  (mapcar (lambda (args) (field args "ms")) (calls-of bridge "timer.set")))

(deftest one-timer-for-the-scheduler
  (with-page (b ("t.sleep" (args) (threads:thread-sleep args) args)
                ("t.input" (args) args))
    (setf (worker:operation-order "t.sleep") :independent)
    (unwind-protect
         (flet ((outstanding () (length (bridge:pending-calls :bridge b))))
           (call-and-park 1 "t.sleep" 1/2)
           (cond ((fibers-p)
                  (ok (= 1 (outstanding)))
                  (ok (<= 1 (first (timer-delays b)) 500))
                  (call-operation 2 "t.input")
                  (ok (= 1 (outstanding)) "a message in between sets no second one")
                  (call-and-park 3 "t.sleep" 1/5)
                  (ok (= 1 (outstanding)) "an earlier deadline replaces it")
                  (ok (<= (car (last (timer-delays b))) 200))
                  (ok (page-goes-on b (lambda () (= 2 (length (late-answers b))))))
                  (ok (equal '(3 1) (late-ids b)))
                  (ok (= 0 (outstanding)) "none when nothing waits"))
                 (t
                  (ok (= 0 (outstanding)) "native threads need none")
                  (ok (page-goes-on b (lambda () (late-answers b)))))))
      (setf (worker:operation-order "t.sleep") :in-order))))

(deftest a-computation-that-yields-leaves-the-page-its-turns
  (let ((stop nil))
    (with-page (b ("t.compute" (args)
                    (loop until stop do (threads:thread-yield))
                    "computed"))
      (ok (equal "" (call-and-park 1 "t.compute")))
      (when (fibers-p)
        (ok (equal '(0) (timer-delays b)) "to be called again at once"))
      (setf stop t)
      (ok (page-goes-on b (lambda () (late-answers b)))))))

(deftest an-answer-does-not-wait-for-a-computation
  (let ((stop nil))
    (setf (worker:operation-order "t.compute") :independent)
    (unwind-protect
         (with-page (b ("t.compute" (args)
                        (loop until stop do (threads:thread-yield))
                        "computed")
                       ("t.quick" (args) "quick"))
           (ok (equal "" (call-and-park 1 "t.compute")))
           (let ((began (get-internal-real-time))
                 (answer (let ((worker:*turn-seconds* 5))
                           (call-operation 2 "t.quick"))))
             (ok (search "quick" answer))
             (ok (< (- (get-internal-real-time) began) (* 2 internal-time-units-per-second))
                 "the turn ends with its answer"))
           (setf stop t)
           (ok (page-goes-on b (lambda () (late-answers b)))))
      (setf stop t
            (worker:operation-order "t.compute") :in-order))))

;;; The JavaScript half

(deftest the-javascript-half-is-registered
  (let ((module (bridge:find-js-module "late-answers")))
    (ok module)
    (ok (equal '("answer.post") (bridge:js-module-provides module)))
    (ok (probe-file (bridge:js-module-pathname module)))))
