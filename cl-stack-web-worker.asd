;;; One system an application that runs as a Lisp image in a web worker
;;; depends on: the protocols such a program needs, each with a backend that
;;; works there.
(defsystem "cl-stack-web-worker"
  :version "0.5.1"
  :description "Facade for apps that run as a Lisp image in a web worker: the JavaScript bridge, the worker's event loop, threads whose waits leave the page its turns, configuration from the page, console logging, persistent files, and the rules for what may load"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on (;; Calls between page and Lisp, Lisp and JavaScript, and the VM glue
               ;; of each Lisp that runs in a worker.
               (:version "js-bridge-protocol" "0.2.0")
               (:feature :miser (:version "js-bridge-backend-miser" "0.3.0"))
               ;; JSON: the protocol's built-in backend, nothing to load.
               (:version "json-protocol" "0.22.0")
               ;; Threads: fibers on a VM that has none, which SERVE-MESSAGE drives.
               (:version "concurrency-protocol" "0.5.0")
               ;; Event loop and timers: the backend is in this system.
               (:version "event-protocol" "0.11.0")
               ;; Logging: the console backend is in this system.
               (:version "log-protocol" "0.4.1")
               ;; Configuration: the app's file, then the page.
               (:version "cl-stack-config" "0.3.2")
               ;; Paths and files, on the VM's file system.
               (:version "cl-stack-pathlib" "0.30.1")
               ;; A directory of it that outlives the worker, on request.
               (:version "web-worker-storage" "0.1.1")
               ;; HTTP requests, made by the browser.
               (:version "http-protocol" "0.17.0")
               (:version "http-backend-fetch" "0.2.0"))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "protocol")
               (:file "events")
               (:file "logging")
               (:file "turns")
               (:file "config")
               (:file "app"))
  :in-order-to ((test-op (test-op "cl-stack-web-worker/tests"))))

;;; What may load in a web worker, as policy-protocol rules. A build-time
;;; check on the host: a world does not carry it, or the logic stack.
(defsystem "cl-stack-web-worker/load-policy"
  :depends-on ((:version "policy-protocol" "0.9.0")
               (:version "logic-backend-datalog" "0.8.2"))
  :serial t
  :pathname "load-policy"
  :components ((:file "package")
               (:file "needs")
               (:file "policy")
               (:file "closure")))

(defsystem "cl-stack-web-worker/tests"
  :depends-on ("cl-stack-web-worker"
               "cl-stack-web-worker/load-policy"
               (:version "rove" "0.16.4"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "dependency-test")
               (:file "events-test")
               (:file "config-test")
               (:file "logging-test")
               (:file "app-test")
               (:file "turns-test")
               (:file "load-policy-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
