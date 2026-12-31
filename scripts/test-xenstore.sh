#!/bin/bash
# The vendored XenStore client (unikernel/duniverse/ocaml-xenstore as
# patched) built natively and run against a xenstored in memory
# (test-xenstore/). Needs unikernel/duniverse (make pull, or a build, which
# applies the patches). XENSTORE_DIR may name another ocaml-xenstore tree
# (a mutation check).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
XS=${XENSTORE_DIR:-$Q/../unikernel/duniverse/ocaml-xenstore}
T="$Q/../test-xenstore"
B="$W/xenstore-build"
rm -rf "${B:?}"
mkdir -p "$B"
cp "$XS"/core/xs_{protocol,handle}.ml "$XS"/core/xs_{protocol,handle}.mli \
   "$XS"/client_lwt/xs_client_lwt.ml "$XS"/client_lwt/xs_client_lwt.mli "$T"/*.ml "$B/"
cd "$B"
PKGS=lwt,lwt.unix
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a $srcs -o test_xenstore >"$W/xenstore-build.log" 2>&1 \
  || { cat "$W/xenstore-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_xenstore
