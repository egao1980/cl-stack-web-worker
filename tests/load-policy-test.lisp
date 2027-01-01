(in-package #:cl-stack-web-worker/tests)

;;; What may load in a web worker: needs as facts, the rules as a policy.

(asdf:defsystem "cl-stack-web-worker-t-lib" :components ())
(asdf:defsystem "cl-stack-web-worker-t-plain" :components ())
(asdf:defsystem "cl-stack-web-worker-t-app"
  :depends-on ("cl-stack-web-worker-t-lib" "cl-stack-web-worker-t-plain")
  :components ())

(deftest needs-are-facts
  (ok (equal '(:processes) (rules:system-needs "process-backend-uiop")))
  (ok (member :native-libraries (rules:system-needs "event-backend-libuv")))
  (ok (member :sockets (rules:system-needs "http-backend-async")))
  (ok (member :threads (rules:system-needs "event-backend-libuv")))
  (ok (null (rules:system-needs "no-such-system-anywhere")))
  (ok (null (rules:system-needs "json-protocol")))
  (testing "declared, sorted, replaced"
    (ok (equal '(:sockets :threads)
               (rules:declare-system-needs "cl-stack-web-worker-t-lib" :threads :sockets)))
    (ok (equal '(:sockets :threads) (rules:system-needs "cl-stack-web-worker-t-lib")))
    (rules:declare-system-needs "cl-stack-web-worker-t-lib" :threads)
    (ok (equal '(:threads) (rules:system-needs "cl-stack-web-worker-t-lib")))
    (rules:declare-system-needs "cl-stack-web-worker-t-lib")
    (ok (null (rules:system-needs "cl-stack-web-worker-t-lib")))))

(deftest the-rules-are-a-policy
  (ok (typep (policy:find-policy 'rules:web-worker-load) 'policy:policy)))

(deftest-parametrize what-a-worker-refuses
    ((system effect)
     ("process-backend-uiop" :forbid)
     ("event-backend-libuv" :forbid)
     ("http-backend-async" :forbid)
     ("cl-stack-executors" :permit)
     ("json-protocol" :permit)
     ("no-such-system-anywhere" :permit))
  (let ((decision (rules:check-system system)))
    (ok (eq effect (policy:decision-effect decision)))
    (ok (plusp (length (policy:policy-explain decision))) "the decision explains itself")
    (when (eq effect :forbid)
      (ok (plusp (length (policy:decision-feedback decision)))))))

(deftest a-target-that-provides-it-may-load-it
  (unwind-protect
       (progn
         (rules:declare-system-needs "cl-stack-web-worker-t-lib" :threads)
         (ok (eq :forbid (policy:decision-effect (rules:check-system "cl-stack-web-worker-t-lib"))))
         (ok (eq :permit (policy:decision-effect
                          (rules:check-system "cl-stack-web-worker-t-lib" :provides '(:threads)))))
         (ok (eq :forbid (policy:decision-effect
                          (rules:check-system "cl-stack-web-worker-t-lib" :provides '(:sockets)))))
         (testing "every need must be provided"
           (rules:declare-system-needs "cl-stack-web-worker-t-lib" :threads :sockets)
           (ok (eq :forbid (policy:decision-effect
                            (rules:check-system "cl-stack-web-worker-t-lib" :provides '(:threads)))))
           (ok (eq :permit (policy:decision-effect
                            (rules:check-system "cl-stack-web-worker-t-lib"
                                                :provides '(:threads :sockets)))))))
    (rules:declare-system-needs "cl-stack-web-worker-t-lib")))

(deftest the-closure-of-an-application
  (unwind-protect
       (progn
         (ok (null (rules:check-closure "cl-stack-web-worker-t-app")))
         (ok (eq t (rules:assert-loadable "cl-stack-web-worker-t-app")))
         (rules:declare-system-needs "cl-stack-web-worker-t-lib" :processes)
         (let ((refused (rules:check-closure "cl-stack-web-worker-t-app")))
           (ok (equal '("cl-stack-web-worker-t-lib") (mapcar #'car refused)))
           (ok (eq :forbid (policy:decision-effect (cdr (first refused))))))
         (ok (null (rules:check-closure "cl-stack-web-worker-t-app" :provides '(:processes))))
         (testing "a refused system is its own closure too"
           (ok (equal '("cl-stack-web-worker-t-lib")
                      (mapcar #'car (rules:check-closure "cl-stack-web-worker-t-lib")))))
         (testing "assert-loadable signals, with the refusals; continue goes on"
           (ok (signals (setf *sink* (rules:assert-loadable "cl-stack-web-worker-t-app"))
                   'rules:system-not-loadable))
           (handler-case (setf *sink* (rules:assert-loadable "cl-stack-web-worker-t-app"))
             (rules:system-not-loadable (c)
               (ok (typep c 'error))
               (ok (equal "cl-stack-web-worker-t-app" (rules:system-not-loadable-system c)))
               (ok (equal '("cl-stack-web-worker-t-lib")
                          (mapcar #'car (rules:system-not-loadable-refused c))))
               (ok (search "cl-stack-web-worker-t-lib" (princ-to-string c)))))
           (let ((value (handler-bind ((rules:system-not-loadable (lambda (c) (continue c))))
                          (rules:assert-loadable "cl-stack-web-worker-t-app"))))
             (ok (eq t value)))))
    (rules:declare-system-needs "cl-stack-web-worker-t-lib")))
