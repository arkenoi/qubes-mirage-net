#!/bin/bash
# The vendored shared-memory-ring's back end as patched
# (patches/shared-memory-ring-3.2.1-*.patch), built natively with the
# build switch's cstruct and run against the req_prod a client writes
# (scripts/test_ring.ml). Needs unikernel/duniverse (make pull, or a build).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
L="$Q/../unikernel/duniverse/shared-memory-ring/lib"
cp "$L/ring.ml" "$L/ring.mli" "$L/barrier_stubs.c" "$L/barrier.h" "$Q/test_ring.ml" "$W/"
cd "$W"
ocamlfind ocamlopt -package cstruct -linkpkg barrier_stubs.c ring.mli ring.ml test_ring.ml -o test_ring
timeout 20 ./test_ring
