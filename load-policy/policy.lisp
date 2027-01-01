(in-package #:cl-stack-web-worker/load-policy)

;;; The rules. A request is action "load", the system's name as resource, a fact
;;; (needs N) for each need and (provides N) for each thing the target has.

(policy-protocol:defpolicy web-worker-load ()
  (forbid :id "processes" :action "load"
          :when (and (needs processes) (not (provides processes)))
          :feedback "It starts operating-system processes; a web worker has none.")
  (forbid :id "sockets" :action "load"
          :when (and (needs sockets) (not (provides sockets)))
          :feedback "It opens sockets; a web worker reaches the network only through JavaScript.")
  (forbid :id "native-libraries" :action "load"
          :when (and (needs native-libraries) (not (provides native-libraries)))
          :feedback "It loads a native library; a WebAssembly image cannot.")
  (forbid :id "threads" :action "load"
          :when (and (needs threads) (not (provides threads)))
          :feedback "It makes native threads; a web worker has one. Threads of concurrency-protocol work.")
  (permit :id "allowed" :action "load"))

;; It names a policy (POLICY-PROTOCOL:FIND-POLICY), not a variable.
(setf (documentation 'web-worker-load 'variable)
      "The policy-protocol policy for what may load in a web worker. It forbids a
system with a need the target does not provide and permits the rest.")

(defun check-system (name &key provides)
  "The policy-protocol decision of WEB-WORKER-LOAD on loading the system NAME, by
its SYSTEM-NEEDS, on a target that has PROVIDES, a list of needs. A web worker has none
of them. The systems NAME depends on are not looked at: CHECK-CLOSURE."
  (flet ((facts (predicate things)
           (loop for thing in things collect (list predicate thing))))
    (policy-protocol:evaluate-policy
     'web-worker-load
     (list :action "load"
           :resource (asdf:coerce-name name)
           :context (append (facts :needs (system-needs name))
                            (facts :provides provides))))))
