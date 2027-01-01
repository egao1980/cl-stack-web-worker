# cl-stack-web-worker

The facade for an application that runs as a Common Lisp image in a web worker (WebAssembly). The
application depends on this one system and gets the cl-stack protocols such a program needs, each with a
backend that works there. Libraries depend on the protocols only.

On [Miser](https://github.com/egao1980/miser) it depends on
[`js-bridge-backend-miser`](https://github.com/egao1980/js-bridge-backend-miser), the bridge to JavaScript, and
`ensure-backends` sets it. On any other Lisp there is no such dependency, and the facade runs against the loopback
bridge of `js-bridge-protocol`, which is how it is tested. An application in a browser:
[cl-stack-demos `harness/web-worker-app/`](https://github.com/egao1980/cl-stack-demos/tree/main/harness/web-worker-app).

Brief: [cl-stack `docs/capabilities/web-worker.md`](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/web-worker.md).

## What it names

| Concern | Protocol | Backend in a worker |
|---|---|---|
| Calls between page and Lisp, Lisp and JavaScript | `js-bridge-protocol` | `js-bridge-backend-miser` on Miser; the loopback bridge elsewhere |
| Threads, locks, waits | `concurrency-protocol` | fibers where the VM has no threads; `serve-message` drives them |
| Event loop, timers | `event-protocol` | `worker-event-backend`, here |
| Configuration | `cl-stack-config` | the application's file, then the page's values, then overrides |
| Logging | `log-protocol` | `console-log-backend`, here |
| JSON | `json-protocol` | its built-in backend |
| Files | the CL file functions, `cl-stack-pathlib` | the VM's file system, in memory |
| Files that outlive the worker | the same, below a mount | [`web-worker-storage`](https://github.com/egao1980/web-worker-storage): OPFS, or IndexedDB |
| HTTP requests | `http-protocol` | [`http-backend-fetch`](https://github.com/egao1980/http-backend-fetch): `XMLHttpRequest` and `fetch` |
| What may load | `policy-protocol` | the rules in `cl-stack-web-worker/load-policy`, a build-time check |

It calls four JavaScript functions: `timer.set` (asynchronous, `{"ms": N}`), `console.log` and `config.get`, which
come with `js-bridge-backend-miser` (`js/web-worker.js`), and `answer.post` from [`js/late-answers.js`](js/late-answers.js) here. HTTP requests need `http-fetch.js` of `http-backend-fetch`; an
application that makes none can leave the file out.

The worker's script makes the VM with `createMiser(jsBridge.vmOptions({ print, printErr }))`. That gives the bridge
the VM, so that octets (the bodies of HTTP requests) go straight between Lisp vectors and JavaScript. Without it they
travel as base64, about a hundred times slower, and the bridge warns on the console.

**Memory.** Take Miser's VM from a build of `egao1980/miser` with [#100](https://github.com/egao1980/miser/pull/100).
At the start `concurrency-protocol` tries whether the VM has threads; older builds allocate 12 MiB of thread stacks for
that, which WebAssembly never gives back (#10). The stacks of a fiber are about 0.5 MiB while it runs.

## An application

```lisp
(defpackage #:my-app
  (:use #:cl)
  (:local-nicknames (#:bridge #:js-bridge-protocol)
                    (#:worker #:cl-stack-web-worker)))
(in-package #:my-app)

;; What the page can call: (args) is the decoded JSON.
(bridge:define-operation "greet" (args)
  (format nil "Hello, ~a" (gethash "name" args)))

;; Once, when the world starts. On Miser this also sets the bridge.
(defun main ()
  (worker:start-app "app.toml" :log-level :debug))

;; The entry the VM glue calls for each message: text in, text out.
(defun entry (text)
  (worker:serve-message text))
```

`serve-message` answers the message, logs an operation that fails, and then runs what the operation left
on the event loop. It signals no `error`.

## Operations that wait

Each operation runs in a thread. It may sleep, wait for a lock, a future or an answer of JavaScript, and the
worker goes on with other messages meanwhile:

```lisp
(bridge:define-operation "report" (args)
  (let ((rows (stack-executors:executor-submit *pool* (lambda () (read-rows args)))))
    (stack-concurrency:thread-sleep 1/2)
    (summary (stack-executors:future-value rows))))
```

- `serve-message` returns `""` for a message whose operation waits. The answer comes later with the JavaScript
  function `answer.post`, which posts `{ answer: text }` to the page; set `webWorkerHost.postAnswer` for anything
  else. So the worker's script posts what the entry returns only when it is not empty, and the page finds the call
  by its `id`.
- Wait with the operations of `concurrency-protocol` (`thread-sleep`, not `cl:sleep`, which stops the image).
- A long computation is not interrupted. Call `(stack-concurrency:thread-yield)` in its loop: after
  `*turn-seconds*` the host gets its turn.
- On a VM with threads, and on SBCL, CCL and ABCL, the same code runs in native threads. A turn then waits up to
  `*turn-seconds*` for its own answer before it returns `""`. Such a thread sees global values, not what the caller
  of `serve-message` has bound.

**Order.** Operations do not overtake each other. One starts when all that the page called before it have ended,
also when one of them waits, and the answers go out in the same order. So a click is handled before the key press
that came after it, whatever the click waits for. An operation that may run beside the others says so:

```lisp
(setf (worker:operation-order "report") :independent)   ; the default is :in-order
```

It starts at once, and nothing waits for it. Make an operation `:independent` too when one that waits needs it:
if "ask" waits for the page to call "reply", "reply" must be able to pass. Results of `js-call-async` are never held;
their callbacks run at once, in the order they arrive, outside any thread: a callback does not wait, it
signals a semaphore or settles a promise.

The page's configuration `{"api": {"url": "u"}, "debug": true}` is read as `APP_API__URL=u` and
`APP_DEBUG=true`, above `app.toml` and below `:overrides`. An array is left out with the warning
`page-value-ignored`.

## Persistent files

`(worker:start-app "app.toml" :storage t)` mounts a directory whose files are there again after a reload:
`/data` in the browser's origin private file system, or what the keys `storage.mount` and `storage.kind`
(`opfs`, `idbfs`, `memory`) say. `(web-worker-storage:flush)` stores what changed; conditions, limits and the
worker's script: [web-worker-storage](https://github.com/egao1980/web-worker-storage).

## Event loop

A timer is a later message. What is ready runs in a thread of its own, one function after the other.

| `event-protocol` operation | In a worker |
|---|---|
| `make-event-loop`, `close-event-loop`, `event-loop-closed-p` | work; closing cancels what is scheduled |
| `defer`, `call-soon`, `wake-call` | the function runs, in order, when the current message has been answered, or in `run` |
| `wake` | wakes a `run` that waits |
| `sleep*` | JavaScript `timer.set`; the callback runs in a later message |
| `cancel` | works for deferred functions and timers |
| `run` | in an operation or another thread: as the protocol says, it waits for timers and submitted work. One thread at a time for a loop: `wait-promise` needs no `run`, `run-promise` makes a loop of its own. On the host's own stack, for example before the first message: with timers outstanding it signals `event-would-block`; the restart `continue` returns and leaves them to later messages |
| `stop` | as the protocol says; a stopped `run` returns without `event-would-block` |
| `register-io` | `unsupported-operation`: no descriptors |
| `submit` | the thunk runs in a new thread, or with `:executor`; its callback on the loop |

## What may load

```lisp
(asdf:load-system "cl-stack-web-worker/load-policy")   ; on the build host, not in the world

(cl-stack-web-worker/load-policy:assert-loadable "my-app")
;; T, or the error SYSTEM-NOT-LOADABLE with the reason for each refused system
(cl-stack-web-worker/load-policy:declare-system-needs "my-db" :sockets :threads)
(cl-stack-web-worker/load-policy:check-closure "my-app" :provides '(:threads))
```

A system may need `:native-libraries`, `:processes`, `:sockets` or `:threads`; the policy
`web-worker-load` forbids each one the target does not provide. `:threads` means native ones, as
bordeaux-threads makes them; a system on `concurrency-protocol` needs nothing.

## Tests

`cl-repo test`. On a build of Miser: `tests/miser/run.sh fibers|threads|wasm|wasm-threads`; the last two drive the
VM for a web worker under Node.js with a real host.

## Changes

### 0.5.1

- `js-bridge-backend-miser` 0.3.0: `jsBridge.vmOptions`, and a warning when octets go as base64.

### 0.5.0

- Operations run in threads, and `serve-message` drives the fiber scheduler of `concurrency-protocol` 0.5.0 (#8). An
  operation that waits is answered later through `answer.post`; the worker's script must not post an empty answer.
- `operation-order`: operations keep the order of the messages unless one is `:independent`. `*turn-seconds*`.
- `run` waits in a thread; `submit` makes one. `unsupported-operation` from `submit` is gone.
- `stop` in a timer callback ends the run that the callback is in, not the next one.
- `load-policy` no longer refuses `cl-stack-executors`.

License: MIT
