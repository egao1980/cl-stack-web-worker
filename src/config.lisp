(in-package #:cl-stack-web-worker)

;;; The page is this target's environment: its values become the environment
;;; layer of cl-stack-config.

(define-condition page-value-ignored (warning)
  ((key :initarg :key :reader page-value-ignored-key
        :documentation "The dotted, lower-case key, as in \"api.tags\"."))
  (:report (lambda (condition stream)
             (format stream "The page's configuration value ~a is ignored: an array is not carried"
                     (page-value-ignored-key condition))))
  (:documentation "A value in the page's configuration that has no place in the
environment layer, an array. It is left out."))

(setf (documentation 'page-value-ignored-key 'function)
      "The dotted, lower-case key of the value a PAGE-VALUE-IGNORED warning is about.")

(defun page-values (bridge)
  "What the JavaScript function config.get returns, or NIL when there is none."
  (handler-case (js-bridge-protocol:js-call "config.get" :null :bridge bridge)
    (js-bridge-protocol:js-function-missing () nil)))

(defun page-environ (&key (prefix "APP") bridge)
  "The page's configuration as environment variables: an alist of name and value,
both strings, sorted by name. {\"api\": {\"url\": \"u\"}} gives PREFIX_API__URL. Numbers
are printed, true and false are those words, null is left out; an array is left out
with the warning PAGE-VALUE-IGNORED. Empty when the JavaScript side has no
config.get. BRIDGE is by default the current one."
  (let ((environ '()))
    (labels ((walk (table path)
               (maphash (lambda (key value)
                          (add value (append path (list key))))
                        table))
             (add (value path)
               (typecase value
                 (hash-table (walk value path))
                 ((eql :null))
                 (string (add-variable path value))
                 ;; JSON text does not depend on the printer variables.
                 ((or real (member t nil))
                  (add-variable path (json-protocol:encode value)))
                 (t (warn 'page-value-ignored
                          :key (format nil "~(~{~a~^.~}~)" path)))))
             (add-variable (path text)
               (push (cons (format nil "~:@(~a_~{~a~^__~}~)" prefix path) text)
                     environ)))
      (let ((values (page-values (or bridge js-bridge-protocol:*js-bridge*))))
        (when (hash-table-p values)
          (walk values '()))))
    (sort environ #'string< :key #'car)))

(defun load-page-config (file &key (prefix "APP") overrides bridge)
  "The cl-stack-config configuration of the application: FILE, then the page's
values (PAGE-ENVIRON with PREFIX and BRIDGE), then OVERRIDES, an alist of dotted key
and value. A later layer wins. The process environment is not read."
  (let ((environ (page-environ :prefix prefix :bridge bridge)))
    (cl-stack-config:load-config file
                                 :prefix prefix
                                 :environ environ
                                 ;; An empty :ENVIRON would mean the process environment.
                                 :env (and environ t)
                                 :overrides overrides)))

(defun directory-pathname (path)
  "The absolute directory the string PATH names, with / between its parts. Built
from the parts: how a host parses a namestring does not matter."
  (let ((parts (loop for start = 0 then (1+ end)
                     for end = (position #\/ path :start start)
                     for part = (subseq path start end)
                     unless (string= "" part)
                       collect part
                     while end)))
    (make-pathname :directory (cons :absolute parts) :name nil :type nil :version nil)))

(defun storage-settings (&optional (config cl-stack-config:*config*))
  "Where persistent storage is mounted, and of what kind, as a plist: :MOUNT a
directory pathname (key storage.mount, default /data) and :KIND a string (key
storage.kind, default \"opfs\"). Mounts nothing: these are the arguments of
WEB-WORKER-STORAGE:MOUNT-STORAGE, which START-APP calls with :STORAGE T."
  (list :mount (directory-pathname
                (cl-stack-config:get-string config "storage.mount" :default "/data"))
        :kind (cl-stack-config:get-string config "storage.kind" :default "opfs")))
