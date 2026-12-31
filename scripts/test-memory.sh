#!/bin/bash
# unikernel/memory_policy.ml (when the unikernel forces a full collection
# or a compaction) built natively and run against a fake clock, free
# fraction and collector, and unikernel/forced_gc.ml against OCaml's own
# (scripts/test_memory_policy.ml).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
cp "$Q"/../unikernel/{memory_policy,forced_gc}.ml "$Q/test_memory_policy.ml" "$W/"
cd "$W"
ocamlfind ocamlopt -package unix -linkpkg memory_policy.ml forced_gc.ml test_memory_policy.ml -o test_memory_policy
timeout 20 ./test_memory_policy
