(in-package #:cl-stack-web-worker/load-policy)

;;; What a system needs from the target it is loaded on: facts for the policy.

(deftype need ()
  "A thing a system can need and a target can provide."
  '(member :native-libraries :processes :sockets :threads))

(defvar *declared-needs* (make-hash-table :test 'equal)
  "The needs DECLARE-SYSTEM-NEEDS declared, by system name.")

(defun sort-needs (needs)
  "A fresh list of NEEDS, each once, sorted by name."
  (sort (copy-list (remove-duplicates needs)) #'string<))

(defun declare-system-needs (name &rest needs)
  "Declare that the system NAME needs NEEDS, of :NATIVE-LIBRARIES, :PROCESSES,
:SOCKETS and :THREADS, in place of what was declared before; none: it needs nothing.
Returns them sorted."
  (dolist (need needs)
    (check-type need need))
  (setf (gethash (asdf:coerce-name name) *declared-needs*) (sort-needs needs)))

(defun find-system-or-nil (name)
  "The system NAME, or NIL when there is none or its definition does not load."
  (handler-case (asdf:find-system name nil)
    (error () nil)))

(defun native-library-p (component)
  "Is COMPONENT an asdf-native :NATIVE-LIBRARY? By the name of its class: a system
that has one has loaded asdf-native, this one does not depend on it."
  (let* ((class (class-name (class-of component)))
         (package (symbol-package class)))
    (and package
         (string= "NATIVE-LIBRARY" (symbol-name class))
         (string= "ASDF-NATIVE" (package-name package)))))

(defun has-native-library-p (component)
  (or (native-library-p component)
      (and (typep component 'asdf:parent-component)
           (some #'has-native-library-p (asdf:component-children component)))))

(defun system-needs (name)
  "What the system NAME needs from its target, sorted, of :NATIVE-LIBRARIES,
:PROCESSES, :SOCKETS and :THREADS: what DECLARE-SYSTEM-NEEDS said, and
:NATIVE-LIBRARIES for a system with an asdf-native library component. NIL for a system
nothing is known about."
  (let ((system (find-system-or-nil name)))
    (sort-needs (append (and system (has-native-library-p system)
                             (list :native-libraries))
                        (gethash (asdf:coerce-name name) *declared-needs*)))))

;;; The stack's systems that are known to need something. cffi and
;;; bordeaux-threads are not here: they load in a worker and fail only when used.
;;; A system on concurrency-protocol, such as cl-stack-executors, needs nothing: its
;;; threads are fibers there.

(declare-system-needs "process-backend-uiop" :processes)
(declare-system-needs "event-backend-libuv" :native-libraries :threads)
(declare-system-needs "event-backend-libev" :native-libraries :threads)
(declare-system-needs "http-backend-async" :sockets)
(declare-system-needs "usocket" :sockets)
(declare-system-needs "cl-stack-ssl" :native-libraries)
(declare-system-needs "sql-backend-sqlite3" :native-libraries)
