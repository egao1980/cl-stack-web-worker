(in-package #:cl-stack-web-worker/load-policy)

(defun dependency-name (spec)
  "The system the :DEPENDS-ON entry SPEC asks for on this Lisp, or NIL."
  (if (atom spec)
      (asdf:coerce-name spec)
      (ecase (first spec)
        ((:version :require) (dependency-name (second spec)))
        (:feature (and (uiop:featurep (second spec))
                       (dependency-name (third spec)))))))

(defun system-closure (system)
  "The names of SYSTEM and all it depends on, on this Lisp, sorted. A system that
is not found is in it, without dependencies."
  (let ((seen (make-hash-table :test 'equal)))
    (labels ((visit (name)
               (unless (gethash name seen)
                 (setf (gethash name seen) t)
                 (let ((found (find-system-or-nil name)))
                   (when found
                     (dolist (spec (asdf:system-depends-on found))
                       (let ((dependency (dependency-name spec)))
                         (when dependency
                           (visit dependency)))))))))
      (visit (asdf:coerce-name system)))
    (sort (loop for name being the hash-keys of seen collect name) #'string<)))

(defun check-closure (system &key provides)
  "CHECK-SYSTEM on SYSTEM and on every system it depends on, on the Lisp that runs
the check. Returns ((name . decision) ...) for the refused ones, sorted by name."
  (loop for name in (system-closure system)
        for decision = (check-system name :provides provides)
        unless (eq :permit (policy-protocol:decision-effect decision))
          collect (cons name decision)))

(define-condition system-not-loadable (error)
  ((system :initarg :system :reader system-not-loadable-system)
   (refused :initarg :refused :reader system-not-loadable-refused))
  (:report (lambda (condition stream)
             (format stream "The system ~a may not load on this target."
                     (system-not-loadable-system condition))
             (loop for (name . decision) in (system-not-loadable-refused condition)
                   do (format stream "~2%~a: ~a" name
                              (policy-protocol:policy-explain decision)))))
  (:documentation "ASSERT-LOADABLE: the policy refuses a system. The report explains
each refusal. The restart CONTINUE goes on as if all were permitted."))

(setf (documentation 'system-not-loadable-system 'function)
      "The name of the system that was checked."
      (documentation 'system-not-loadable-refused 'function)
      "The refused systems, as CHECK-CLOSURE returns them.")

(defun assert-loadable (system &key provides)
  "Return T when CHECK-CLOSURE refuses nothing for SYSTEM and PROVIDES, else signal
SYSTEM-NOT-LOADABLE; its restart CONTINUE returns T."
  (let ((refused (check-closure system :provides provides)))
    (when refused
      (cerror "Go on as if it may load." 'system-not-loadable
              :system (asdf:coerce-name system) :refused refused))
    t))
