(in-package #:cl-stack-web-worker/tests)

;;; What a plain (asdf:load-system "cl-stack-web-worker") brings.

(defun dependency-name (spec)
  "The system name SPEC, an entry of :depends-on, asks for on this Lisp, or NIL."
  (cond ((stringp spec) spec)
        ((symbolp spec) (string-downcase spec))
        ((eq (first spec) :version) (dependency-name (second spec)))
        ((eq (first spec) :feature)
         (and (uiop:featurep (second spec)) (dependency-name (third spec))))
        (t nil)))

(defun closure (system)
  "Names of the systems SYSTEM depends on, directly or not, on this Lisp."
  (let ((seen '()))
    (labels ((walk (name)
               (let ((found (asdf:find-system name nil)))
                 (when found
                   (dolist (spec (asdf:system-depends-on found))
                     (let ((dependency (dependency-name spec)))
                       (when (and dependency (not (member dependency seen :test #'equal)))
                         (push dependency seen)
                         (walk dependency))))))))
      (walk system))
    seen))

(deftest-parametrize a-protocol-for-every-concern
    ((name)
     ("js-bridge-protocol")
     ("json-protocol")
     ("concurrency-protocol")
     ("event-protocol")
     ("log-protocol")
     ("cl-stack-config")
     ("cl-stack-pathlib")
     ("web-worker-storage")
     ("http-protocol")
     ("http-backend-fetch"))
  (ok (member name (closure "cl-stack-web-worker") :test #'equal)))

(deftest-parametrize what-a-world-does-not-carry
    ((name)
     ("policy-protocol")
     ("logic-protocol")
     ("logic-backend-datalog")
     ("event-backend-libuv")
     ("process-backend-uiop")
     ("rove"))
  (ng (member name (closure "cl-stack-web-worker") :test #'equal)))

(deftest the-vm-glue-is-a-dependency-on-its-lisp-only
  (ok (eq (and (uiop:featurep :miser) t)
          (and (member "js-bridge-backend-miser" (closure "cl-stack-web-worker")
                       :test #'equal)
               t))))

(deftest nothing-depends-back-on-the-facade
  (dolist (name (closure "cl-stack-web-worker"))
    (ng (member "cl-stack-web-worker" (closure name) :test #'equal) name)))

(deftest the-facade-passes-its-own-load-rules
  (ok (null (rules:check-closure "cl-stack-web-worker"))))
