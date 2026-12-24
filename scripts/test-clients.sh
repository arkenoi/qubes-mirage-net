#!/bin/bash
# What the unikernel does with its clients' part of XenStore
# (unikernel/dao.ml), built natively and run against the xenstored in memory
# of test-xenstore/, with test-clients/'s stand-ins for mirage-xen,
# mirage-qubes and the clock. Needs unikernel/duniverse (make pull, or a
# build, which applies the patches). UNIKERNEL_DIR may name another
# directory with dao.ml (a mutation check).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
W=${WORKDIR:-$(mktemp -d)}
D="$Q/../unikernel/duniverse"
U=${UNIKERNEL_DIR:-$Q/../unikernel}
B="$W/clients-build"
mkdir -p "$B"
cp "$D"/ocaml-xenstore/core/xs_{protocol,handle}.ml "$D"/ocaml-xenstore/core/xs_{protocol,handle}.mli \
   "$D"/ocaml-xenstore/client_lwt/xs_client_lwt.ml "$D"/ocaml-xenstore/client_lwt/xs_client_lwt.mli \
   "$D"/ocaml-pf/lib/parse_qubes.ml "$Q/../test-xenstore/xs_store.ml" "$Q"/../test-clients/*.ml "$U/dao.ml" "$B/"
cd "$B"
PKGS=lwt,lwt.unix,logs,fmt,ipaddr,angstrom,domain-name,duration
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a $srcs -o test_clients >"$W/clients-build.log" 2>&1 \
  || { cat "$W/clients-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_clients
