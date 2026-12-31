---
system: cl-stack-web-worker
test-system: cl-stack-web-worker/tests
brief: ../lane-cl-stack-web-worker-facade-win-b52f/docs/capabilities/web-worker.md
---

# cl-stack-web-worker 0.1.0

Implement the facade the brief describes, so that `cl-stack-web-worker/tests` passes.

- Two systems: `cl-stack-web-worker` (`src/`) and `cl-stack-web-worker/load-policy` (`load-policy/`). `src/package.lisp`, `src/protocol.lisp` and `load-policy/package.lisp` hold the exported names and the shape. Keep those names. Add files and slots as needed and list them in the `.asd`. Keep each system's `:depends-on` as it is; the facade system must not depend on `policy-protocol` or a logic backend.
- Everything exported gets a definition and a docstring. Export nothing else without a reason in `notes.md`.
- Public interfaces only: no `pkg::name`, no `find-symbol`, in `src/`, `load-policy/` and anything else you write. The protocols are `js-bridge-protocol` (brief: `js-bridge.md` next to this brief), `event-protocol`, `log-protocol`, `cl-stack-config`, `policy-protocol`, `json-protocol`. If a protocol lacks a public way to do what the brief asks, stop that part, say so in `notes.md` with the export you would need, and do the rest.
- The event backend is an `event-protocol` backend for one thread: follow the protocol's own backend hooks where they fit (`with-event-loop-run`, `call-event-callback`, `run-wake-calls` and the like are exported for backends); look at their documentation in the image.
- The load rules are a `policy-protocol` `defpolicy` evaluated with `evaluate-policy`; no hand-written decision table. Needs are data the policy reads as facts.
- No threads. No reader conditionals in `src/`: portable Common Lisp (SBCL, CCL, ABCL in CI; Miser and ECL as targets). `src/` makes no ASDF or UIOP calls at run time (a stripped world has neither); `load-policy/` may, it runs on the build host.
- README: what it is, the table of what it names, a short application example (an operation, `start-app`, the entry), the event-loop table, a link to the brief.
