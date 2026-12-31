(in-package #:cl-stack-web-worker/tests)

;;; Configuration: the app's file, then the page, then explicit values.

(deftest the-page-is-the-environment
  (let ((b (page-bridge :page-config (obj "api" (obj "url" "https://page" "key" (obj "id" "k1"))
                                          "debug" t
                                          "offline" nil
                                          "retries" 3
                                          "nothing" :null))))
    (ok (equal '(("APP_API__KEY__ID" . "k1")
                 ("APP_API__URL" . "https://page")
                 ("APP_DEBUG" . "true")
                 ("APP_OFFLINE" . "false")
                 ("APP_RETRIES" . "3"))
               (worker:page-environ :bridge b)))
    (ok (equal '("MY_DEBUG" "MY_OFFLINE" "MY_RETRIES")
               (mapcar #'car (cddr (worker:page-environ :prefix "MY" :bridge b)))))
    (testing "the current bridge is the default"
      (bridge:with-js-bridge (b)
        (ok (= 5 (length (worker:page-environ))))))))

(deftest a-page-with-no-configuration
  (ok (null (worker:page-environ :bridge (page-bridge))))
  (ok (null (worker:page-environ :bridge (page-bridge :config nil)))
      "no config.get on the JavaScript side"))

(deftest an-array-is-not-carried
  (let ((b (page-bridge :page-config (obj "api" (obj "tags" (vector "a" "b")) "debug" t))))
    (ok (signals (setf *sink* (worker:page-environ :bridge b)) 'worker:page-value-ignored))
    (let* ((keys '())
           (environ (handler-bind ((worker:page-value-ignored
                                     (lambda (c)
                                       (push (worker:page-value-ignored-key c) keys)
                                       (muffle-warning c))))
                      (worker:page-environ :bridge b))))
      (ok (equal '("api.tags") keys))
      (ok (equal '(("APP_DEBUG" . "true")) environ)))))

(deftest file-then-page-then-explicit
  (let* ((file (config-file *app-toml*))
         (b (page-bridge :page-config (obj "api" (obj "url" "https://page") "extra" (obj "n" 7))))
         (cfg (worker:load-page-config file :bridge b :overrides '(("api.timeout" . 9)))))
    (ok (config:config-p cfg))
    (ok (equal "https://page" (config:get-string cfg "api.url")) "the page wins over the file")
    (ok (eql 9 (config:get-integer cfg "api.timeout")) "explicit wins over both")
    (ok (null (config:get-boolean cfg "debug")) "the file's value stays")
    (ok (eql 7 (config:get-integer cfg "extra.n")) "the page adds keys")
    (testing "with no page values the file is the configuration"
      (let ((cfg (worker:load-page-config file :bridge (page-bridge))))
        (ok (equal "https://file" (config:get-string cfg "api.url")))
        (ok (eql 5 (config:get-integer cfg "api.timeout")))))
    (testing "another prefix"
      (let ((cfg (worker:load-page-config file :prefix "MY" :bridge b)))
        (ok (equal "https://page" (config:get-string cfg "api.url")))))))

(deftest where-storage-is-mounted
  (testing "the defaults"
    (let ((settings (worker:storage-settings
                     (worker:load-page-config (config-file *app-toml*) :bridge (page-bridge)))))
      (ok (equal '(:absolute "data") (pathname-directory (getf settings :mount))))
      (ok (null (pathname-name (getf settings :mount))) "a directory")
      (ok (equal "opfs" (getf settings :kind)))))
  (testing "from the configuration"
    (let* ((file (config-file (format nil "[storage]~%mount = \"/store\"~%kind = \"idbfs\"~%")))
           (cfg (worker:load-page-config file :bridge (page-bridge))))
      (ok (equal '(:absolute "store") (pathname-directory (getf (worker:storage-settings cfg) :mount))))
      (ok (equal "idbfs" (getf (worker:storage-settings cfg) :kind)))
      (testing "the default argument is cl-stack-config's *config*"
        (let ((config:*config* cfg))
          (ok (equal "idbfs" (getf (worker:storage-settings) :kind))))))))
