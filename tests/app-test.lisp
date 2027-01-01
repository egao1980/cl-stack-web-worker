(in-package #:cl-stack-web-worker/tests)

;;; The application: backends filled in, the entry the VM glue calls.

(defparameter *application-state*
  '((bridge:*js-bridge*) (event:*event-backend*) (event:*event-loop*)
    (http-protocol:*http-backend*) (config:*config*)
    (log-protocol:*log-backend*) (log-protocol:*log-level* . :info)
    (log-protocol:*log-async*) (log-protocol:*log-filters*)
    (log-protocol:*log-redactors*) (log-protocol:*log-context*)
    ;; a slow machine is no late answer
    (worker:*turn-seconds* . 20))
  "The variables an application sets, each with its value before it starts.")

(defmacro with-unset-backends (&body body)
  "Run BODY with every backend variable the facade fills set to NIL. Set, not bound: an
operation runs in a thread, and a native thread does not see the bindings of this one."
  `(let ((before (loop for (name) in *application-state* collect (symbol-value name))))
     (unwind-protect
          (progn
            (loop for (name . value) in *application-state* do (setf (symbol-value name) value))
            ,@body)
       (loop for (name) in *application-state*
             for value in before
             do (setf (symbol-value name) value)))))

(defmacro with-operations ((&rest names) &body body)
  `(unwind-protect (progn ,@body)
     (dolist (name ',names) (bridge:remove-operation name))))

(deftest ensure-backends-fills-what-is-unset
  (with-unset-backends
    (let* ((b (page-bridge))
           (backends (worker:ensure-backends :bridge b)))
      (ok (eq b bridge:*js-bridge*))
      (ok (typep event:*event-backend* 'worker:worker-event-backend))
      (ok (event:event-loop-p event:*event-loop*))
      (ok (typep log-protocol:*log-backend* 'worker:console-log-backend))
      (ok (eq b (getf backends :bridge)))
      (ok (eq event:*event-backend* (getf backends :events)))
      (ok (eq log-protocol:*log-backend* (getf backends :logging)))
      (ok (equal backends (worker:backends)))
      (testing "what is set stays"
        (let ((events event:*event-backend*)
              (loop event:*event-loop*))
          (worker:ensure-backends)
          (ok (eq b bridge:*js-bridge*))
          (ok (eq events event:*event-backend*))
          (ok (eq loop event:*event-loop*)))))))

(deftest http-requests-go-over-the-bridge
  (with-unset-backends
    (let ((b (page-bridge)))
      (bridge:loopback-register b "http.send"
                                (lambda (args)
                                  (values (obj "status" 200 "url" (gethash "url" args) "headers" #())
                                          (list (map '(vector (unsigned-byte 8)) #'char-code "hello")))))
      (ok (typep (getf (worker:ensure-backends :bridge b) :http)
                 'http-backend-fetch:fetch-backend))
      (let ((response (http:get "https://example.org/a")))
        (ok (equal "https://example.org/a" (http:response-url response)))
        (ok (equalp (map 'vector #'char-code "hello") (http:response-body response))))
      (testing "what is set stays"
        (let ((mine (http-backend-fetch:make-fetch-backend)))
          (setf http-protocol:*http-backend* mine)
          (ok (eq mine (getf (worker:ensure-backends) :http))))))))

(deftest the-bridge-of-this-lisp
  (with-unset-backends
    (let ((bridge (getf (worker:ensure-backends) :bridge)))
      #+miser (ok (equal "miser" (bridge:bridge-name bridge)))
      #-miser (ok (null bridge) "no VM glue: an application on another Lisp gives its bridge"))))

(deftest the-entry-answers-then-runs-deferred-work
  (with-unset-backends
    (with-operations ("t.later")
      (let ((b (page-bridge))
            (ran '()))
        (worker:ensure-backends :bridge b)
        (bridge:define-operation "t.later" (args)
          (event:defer event:*event-backend* event:*event-loop*
                       (lambda () (push (list :deferred args) ran)))
          (push :operation ran)
          "answered")
        (let ((reply (json:decode (worker:serve-message
                                   (message "kind" "call" "id" 1 "op" "t.later" "args" 5)))))
          (ok (eq t (field reply "ok")))
          (ok (equal "answered" (field reply "value")))
          (ok (equal '(:operation (:deferred 5)) (reverse ran))
              "the deferred function ran before serve-message returned"))))))

(deftest a-timer-set-in-an-operation-fires-through-the-entry
  (with-unset-backends
    (with-operations ("t.timer")
      (let ((b (page-bridge))
            (ran '()))
        (worker:ensure-backends :bridge b)
        (bridge:define-operation "t.timer" (args)
          (declare (ignore args))
          (event:sleep* event:*event-backend* event:*event-loop* 1
                        :callback (lambda () (push :fired ran)))
          "set")
        (let ((reply (json:decode (worker:serve-message (message "kind" "call" "op" "t.timer")))))
          (ok (equal "set" (field reply "value")) "a pending timer does not disturb the answer"))
        (ok (null ran))
        (let* ((pending (first (bridge:pending-calls :bridge b)))
               (reply (json:decode (worker:serve-message
                                    (message "kind" "result" "id" (bridge:pending-call-id pending)
                                             "ok" t "value" :null)))))
          (ok (eq t (field reply "ok")))
          (ok (equal '(:fired) ran)))))))

(deftest an-error-is-answered-and-logged
  (with-unset-backends
    (with-operations ("t.fail")
      (let ((b (page-bridge)))
        (worker:ensure-backends :bridge b)
        (bridge:define-operation "t.fail" (args)
          (declare (ignore args))
          (error "no such record"))
        (let ((reply (json:decode (worker:serve-message
                                   (message "kind" "call" "id" 4 "op" "t.fail")))))
          (ok (null (field reply "ok")))
          (ok (eql 4 (field reply "id")))
          (ok (equal "SIMPLE-ERROR" (field (field reply "error") "name")))
          (ok (equal "no such record" (field (field reply "error") "message"))))
        (let ((records (calls-of b "console.log")))
          (ok (= 1 (length records)))
          (ok (equal "error" (field (first records) "level")))
          (ok (equal "cl-stack-web-worker" (field (first records) "logger")))
          (ok (search "no such record" (field (first records) "msg")))
          (ok (equal "SIMPLE-ERROR" (field (field (first records) "fields") "condition"))))
        (testing "text that is no message is answered too"
          (let ((reply (json:decode (worker:serve-message "not json"))))
            (ok (null (field reply "ok")))
            (ok (equal "BAD-MESSAGE" (field (field reply "error") "name")))))))))

(deftest start-app
  (with-unset-backends
    (let* ((b (page-bridge :page-config (obj "api" (obj "url" "https://page"))))
           (cfg (worker:start-app (config-file *app-toml*) :bridge b :log-level :debug)))
      (ok (config:config-p cfg))
      (ok (eq cfg config:*config*))
      (ok (equal "https://page" (config:get-string cfg "api.url")))
      (ok (eql 5 (config:get-integer cfg "api.timeout")))
      (ok (eq b bridge:*js-bridge*))
      (ok (typep event:*event-backend* 'worker:worker-event-backend))
      (ok (typep log-protocol:*log-backend* 'worker:console-log-backend))
      (ok (eq :debug log-protocol:*log-level*)))))

(deftest start-app-mounts-the-storage-on-request
  (with-unset-backends
    (let* ((*default-pathname-defaults* (uiop:temporary-directory)) ; for its drive
           (mount (format nil "~{/~a~}/cl-stack-web-worker-files"
                          (rest (pathname-directory *default-pathname-defaults*))))
           (web-worker-storage:*storage* nil)
           (mounted '())
           (b (page-bridge :page-config (obj "storage" (obj "mount" mount)))))
      (bridge:loopback-register b "storage.mount"
                                (lambda (args)
                                  (push (list (gethash "mount" args) (gethash "kind" args)) mounted)
                                  (obj "kind" "opfs")))
      (testing "not by default"
        (worker:start-app (config-file *app-toml*) :bridge b)
        (ok (null mounted))
        (ok (null web-worker-storage:*storage*)))
      (testing "where the configuration says"
        (ok (config:config-p (worker:start-app (config-file *app-toml*) :storage t)))
        (ok (equal (list (list mount "opfs")) mounted))
        (ok (equal (getf (worker:storage-settings) :mount)
                   (web-worker-storage:storage-mount web-worker-storage:*storage*))))
      (testing "a failure passes, with its restarts: CONTINUE has a directory in memory"
        (bridge:loopback-register b "storage.mount" (lambda (args) (declare (ignore args)) (error "no")))
        (ok (signals (worker:start-app (config-file *app-toml*) :storage t)
                     'web-worker-storage:storage-error))
        (handler-bind ((web-worker-storage:storage-error #'continue))
          (worker:start-app (config-file *app-toml*) :storage t))
        (let ((directory (web-worker-storage:storage-mount web-worker-storage:*storage*)))
          (ok (string= "memory" (web-worker-storage:storage-kind web-worker-storage:*storage*)))
          (ok (uiop:directory-exists-p directory))
          (uiop:delete-empty-directory (merge-pathnames directory)))))))
