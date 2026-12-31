(in-package #:cl-stack-web-worker/tests)

;;; Logging: one log-protocol record is one console.log call on the bridge.

(defmacro with-console ((bridge &rest backend-arguments) &body body)
  "Run BODY with a console backend on BRIDGE as the log backend, level :info."
  `(let ((log-protocol:*log-backend* (worker:make-console-log-backend :bridge ,bridge ,@backend-arguments))
         (log-protocol:*log-level* :info)
         (log-protocol:*log-async* nil)
         (log-protocol:*log-filters* nil)
         (log-protocol:*log-redactors* nil)
         (log-protocol:*log-context* nil))
     ,@body))

(deftest a-record-is-one-console-call
  (let ((b (page-bridge)))
    (with-console (b)
      (ok (typep log-protocol:*log-backend* 'worker:console-log-backend))
      (ok (typep log-protocol:*log-backend* 'log-protocol:log-backend))
      (log-protocol:log-record :warn "my.app" "disk low" '(:free 12 :unit "MB"))
      (let ((records (calls-of b "console.log")))
        (ok (= 1 (length records)))
        (let ((record (first records)))
          (ok (equal "warn" (field record "level")))
          (ok (equal "my.app" (field record "logger")))
          (ok (equal "disk low" (field record "msg")))
          (ok (eql 12 (field (field record "fields") "free")))
          (ok (equal "MB" (field (field record "fields") "unit")))
          (ok (null (field record "page")) "not to the page unless asked"))))))

(deftest the-level-gate-is-the-protocols
  (let ((b (page-bridge)))
    (with-console (b)
      (log-protocol:log-record :debug "my.app" "detail" '())
      (ok (null (calls-of b "console.log")))
      (log-protocol:log-record :error "my.app" "broken" '())
      (ok (equal "error" (field (first (calls-of b "console.log")) "level"))))))

(deftest to-the-page-on-request
  (let ((b (page-bridge)))
    (with-console (b :page t)
      (log-protocol:log-record :info "my.app" "shown" '())
      (ok (eq t (field (first (calls-of b "console.log")) "page"))))))

(deftest a-value-json-cannot-carry-is-printed
  (let ((b (page-bridge)))
    (with-console (b)
      (log-protocol:log-record :info "my.app" "odd" (list :thing 'some-symbol :path #p"a.txt"))
      (let ((fields (field (first (calls-of b "console.log")) "fields")))
        (ok (stringp (field fields "thing")))
        (ok (stringp (field fields "path")))))))

(deftest logging-never-breaks-the-app
  (let ((b (page-bridge :console nil))
        (text nil))
    (with-console (b)
      (setf text (with-output-to-string (*error-output*)
                   (log-protocol:log-record :warn "my.app" "disk low" '(:free 12)))))
    (ok (search "disk low" text) "the record went to *error-output*")
    (ok (search "my.app" text))))

(deftest setup
  (let ((b (page-bridge))
        (log-protocol:*log-backend* nil)
        (log-protocol:*log-level* :warn)
        (log-protocol:*log-async* nil)
        (log-protocol:*log-filters* nil)
        (log-protocol:*log-redactors* nil)
        (log-protocol:*log-context* nil))
    (ok (eq :info worker:*default-log-level*))
    (worker:setup-logging :bridge b)
    (ok (typep log-protocol:*log-backend* 'worker:console-log-backend))
    (ok (eq :info log-protocol:*log-level*))
    (worker:setup-logging :bridge b :level :debug :page t)
    (ok (eq :debug log-protocol:*log-level*))
    (log-protocol:log-record :debug "my.app" "detail" '())
    (ok (eq t (field (first (calls-of b "console.log")) "page")))))
