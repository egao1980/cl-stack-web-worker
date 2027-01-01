#!/usr/bin/env bash
# The tests on Miser, for a build that Roswell does not manage.
#
#   tests/miser/run.sh fibers|threads|wasm|wasm-threads
#
# fibers, threads: the Rove suite on the native VM, under that kernel. wasm, wasm-threads:
# run.js, a host with real timers, on the VM for a web worker without and with threads,
# under Node.js.
#
# MISER_BUILD   build directory of egao1980/miser, branch cl-stack, with miser-vm, miser.mir,
#               modules/, miser-worker.js and miser-worker-threads.js
# MISER_ASDF    Miser's port of asdf.lisp
# NODE          Node.js 22 or later (default: node)
# SYSTEMS       ":"-separated directories with the dependencies (default: what cl-repo sync
#               fetched, with js-bridge-backend-miser and dissect from its store)
set -euo pipefail

mode=${1:?fibers, threads, wasm or wasm-threads}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH= cd -- "$here/../.." && pwd)
build=${MISER_BUILD:?directory of the Miser build}
: "${MISER_ASDF:?the asdf.lisp of Miser}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ -z "${SYSTEMS:-}" ]; then
    store=${XDG_DATA_HOME:-$HOME/.local/share}/cl-repository/systems
    SYSTEMS=$(sed -n 's/.*:system "\([^"]*\)" :version "\([^"]*\)".*/\1 \2/p' "$repo/cl-repo.lock" |
        while read -r name version; do printf '%s:' "$store/$name/$version"; done)
    # cl-repo resolves for SBCL, and these are for Miser only (cl-repository#657).
    for name in js-bridge-backend-miser dissect; do
        SYSTEMS=$SYSTEMS$(printf '%s\n' "$store/$name"/* | sort -V | tail -1):
    done
fi
export MISER_ASDF WORKER_TEST_TREES="$repo:$SYSTEMS:$build/modules" WORKER_TEST_WORK="$work/"

limited() {
    perl -e 'alarm shift; exec @ARGV or die "cannot run $ARGV[0]\n"' 300 "$@" </dev/null
}
native() {
    WORKER_TEST_MODE=$1 limited "$build/miser-vm" "$build/miser.mir" -l "$here/run.lisp"
}

case "$mode" in
    fibers|threads) native "$mode" ;;
    wasm|wasm-threads)
        native world > "$work/log" 2>&1 || { tail -40 "$work/log"; exit 1; }
        limited "${NODE:-node}" "$here/run.js" "$build/miser-worker${mode#wasm}.js" "$work/world.mir" "$work/js-files" ;;
    *) printf 'unknown mode %s\n' "$mode" >&2; exit 2 ;;
esac
