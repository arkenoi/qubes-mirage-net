#!/bin/bash
# mirage-xen's batched grant copy stub (patches/mirage-xen-9.0.1-copy-batch.patch),
# the C function itself, cut from the patched duniverse's gnttab.c and built
# natively against a stand-in hypercall (test-netback/copy_batch/): the
# rules per operation, Xen's status per operation, the hypercall failing,
# the batch's bounds. The same for the end of a grant
# (patches/mirage-xen-9.0.1-end-access.patch) against a peer that takes the
# page at that moment. Needs unikernel/duniverse (patched by a build).
# BINDINGS: another copy of mirage-xen's lib/bindings.
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
X=${BINDINGS:-"$Q/../unikernel/duniverse/mirage-xen/lib/bindings"}
T="$Q/../test-netback/copy_batch"
B="$W/copy-batch-build"
rm -rf "${B:?}"
mkdir -p "$B"
cp "$T/harness.h" "$T/harness.c" "$T/test_copy_batch.ml" "$B/"
{ echo '#include "harness.h"'; sed -n '/^ \* Patched for qubes-mirage-net: several copies in one hypercall/,$p' "$X/gnttab.c" | sed '1s/^/\/*\n/'; } > "$B/copy_batch.c"
grep -q mirage_xen_gnttab_copy_batch_bytecode "$B/copy_batch.c" || { echo "FAIL no copy_batch in gnttab.c"; exit 1; }
cd "$B"
ocamlfind ocamlopt -package unix -linkpkg -ccopt "-I$X/include -Wall -Werror" harness.c copy_batch.c test_copy_batch.ml \
  -o test_copy_batch >"$W/copy-batch-build.log" 2>&1 || { cat "$W/copy-batch-build.log"; echo "FAIL build"; exit 1; }
fail=0
./test_copy_batch || fail=1
cp "$T/end_access.c" "$B/"
{ grep '^#define END_ACCESS_ROUNDS' "$X/gnttab.c" || true
  sed -n '/^static bool gnttab_end_access/,/^}/p' "$X/gnttab.c"; } > end_access_cut.h
gcc -O2 "-I$X/include" -Wall -Werror end_access.c -o end_access >"$W/end-access-build.log" 2>&1 ||
  { cat "$W/end-access-build.log"; echo "FAIL build of the end of a grant"; exit 1; }
./end_access || fail=1
exit $fail
