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
| Event loop, timers | `event-protocol` | `worker-event-backend`, here |
| Configuration | `cl-stack-config` | the application's file, then the page's values, then overrides |
| Logging | `log-protocol` | `console-log-backend`, here |
| JSON | `json-protocol` | its built-in backend |
| Files | the CL file functions, `cl-stack-pathlib` | the VM's file system, in memory |
| Files that outlive the worker | the same, below a mount | [`web-worker-storage`](https://github.com/egao1980/web-worker-storage): OPFS, or IndexedDB |
| HTTP requests | `http-protocol` | [`http-backend-fetch`](https://github.com/egao1980/http-backend-fetch): `XMLHttpRequest` and `fetch` |
| What may load | `policy-protocol` | the rules in `cl-stack-web-worker/load-policy`, a build-time check |

It calls three JavaScript functions: `timer.set` (asynchronous, `{"ms": N}`), `console.log` and `config.get`.
They come with `js-bridge-backend-miser` (`js/web-worker.js`). HTTP requests need `http-fetch.js` of `http-backend-fetch`; an
application that makes none can leave the file out.

The worker's script gives the VM to the bridge, `jsBridge.attach(await createMiser(...))`, so that octets (the bodies of
HTTP requests) go straight between Lisp vectors and JavaScript. Without it they travel as base64, about a hundred times
slower.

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

The page's configuration `{"api": {"url": "u"}, "debug": true}` is read as `APP_API__URL=u` and
`APP_DEBUG=true`, above `app.toml` and below `:overrides`. An array is left out with the warning
`page-value-ignored`.

## Persistent files

`(worker:start-app "app.toml" :storage t)` mounts a directory whose files are there again after a reload:
`/data` in the browser's origin private file system, or what the keys `storage.mount` and `storage.kind`
(`opfs`, `idbfs`, `memory`) say. `(web-worker-storage:flush)` stores what changed; conditions, limits and the
worker's script: [web-worker-storage](https://github.com/egao1980/web-worker-storage).

## Event loop

A worker runs one message to completion on one thread. A timer is a later message.

| `event-protocol` operation | In a worker |
|---|---|
| `make-event-loop`, `close-event-loop`, `event-loop-closed-p` | work; closing cancels what is scheduled |
| `defer`, `call-soon`, `wake-call` | the function runs, in order, when the current message has been answered, or in `run` |
| `wake` | nothing to do on one thread |
| `sleep*` | JavaScript `timer.set`; the callback runs in a later message |
| `cancel` | works for deferred functions and timers |
| `run` | runs what is ready, also what that schedules. With timers outstanding it then signals `event-would-block`; the restart `continue` returns and leaves them to later messages |
| `stop` | as the protocol says; a stopped `run` returns without `event-would-block` |
| `register-io` | `unsupported-operation`: no descriptors |
| `submit` | `unsupported-operation`: no thread to hop to. The restart `continue` runs the thunk as deferred work, then its callback |

## What may load

```lisp
(asdf:load-system "cl-stack-web-worker/load-policy")   ; on the build host, not in the world

(cl-stack-web-worker/load-policy:assert-loadable "my-app")
;; T, or the error SYSTEM-NOT-LOADABLE with the reason for each refused system
(cl-stack-web-worker/load-policy:declare-system-needs "my-db" :sockets :threads)
(cl-stack-web-worker/load-policy:check-closure "my-app" :provides '(:threads))
```

A system may need `:native-libraries`, `:processes`, `:sockets` or `:threads`; the policy
`web-worker-load` forbids each one the target does not provide.

## Tests

`cl-repo test`

License: MIT
