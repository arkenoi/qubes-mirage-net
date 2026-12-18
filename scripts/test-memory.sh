#!/bin/bash
# unikernel/memory_policy.ml (when the unikernel forces a full collection)
# built natively and run against a fake clock, free fraction and collector
# (scripts/test_memory_policy.ml).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
W=${WORKDIR:-$(mktemp -d)}
cp "$Q/../unikernel/memory_policy.ml" "$Q/test_memory_policy.ml" "$W/"
cd "$W"
ocamlfind ocamlopt -package unix -linkpkg memory_policy.ml test_memory_policy.ml -o test_memory_policy
timeout 20 ./test_memory_policy
