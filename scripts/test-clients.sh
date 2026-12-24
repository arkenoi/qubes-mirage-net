#!/bin/bash
# What the unikernel does with its clients' part of XenStore (dao.ml and
# client_vif.ml of unikernel/, with the vendored netback as patched), and
# who has an address that several of them come with (address.ml), built
# natively and run against the xenstored in memory of test-xenstore/, with
# test-clients/'s and test-netback/'s stand-ins for mirage-xen, io-page,
# mirage-qubes and the clock. Needs unikernel/duniverse (make pull, or a
# build, which applies the patches). UNIKERNEL_DIR may name another
# directory with those, NETXEN_DIR another mirage-net-xen tree
# (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
W=${WORKDIR:-$(mktemp -d)}
D="$Q/../unikernel/duniverse"
U=${UNIKERNEL_DIR:-$Q/../unikernel}
NX=${NETXEN_DIR:-$D/mirage-net-xen}
SR="$D/shared-memory-ring"
B="$W/clients-build"
mkdir -p "$B"
for f in s stats flags rX tX features extra shared_page_pool assemble xenstore netif; do
  cp "$NX/lib/$f.ml" "$B/"
  [ -f "$NX/lib/$f.mli" ] && cp "$NX/lib/$f.mli" "$B/"
done
cp "$SR/lib/ring.ml" "$SR/lib/ring.mli" "$SR/lib/barrier_stubs.c" "$SR/lib/barrier.h" \
   "$SR/lwt/lwt_ring.ml" "$SR/lwt/lwt_ring.mli" "$D/mirage-xen/lib/device_state.ml" \
   "$Q/../test-netback/io_page.ml" "$B/"
cp "$Q/../test-netback/xen_os.ml" "$B/xen_os_rings.ml"
cp "$D"/ocaml-xenstore/core/xs_{protocol,handle}.ml "$D"/ocaml-xenstore/core/xs_{protocol,handle}.mli \
   "$D"/ocaml-xenstore/client_lwt/xs_client_lwt.ml "$D"/ocaml-xenstore/client_lwt/xs_client_lwt.mli \
   "$D"/ocaml-pf/lib/parse_qubes.ml "$Q/../test-xenstore/xs_store.ml" "$Q"/../test-clients/*.ml "$U/dao.ml" "$U/client_vif.ml" "$U/address.ml" \
   "$U/cleanup.ml" "$B/"
cd "$B"
PKGS=lwt,lwt.unix,logs,fmt,ipaddr,angstrom,domain-name,duration,cstruct,macaddr,lwt-dllist,mirage-net
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a barrier_stubs.c $srcs -o test_clients >"$W/clients-build.log" 2>&1 \
  || { cat "$W/clients-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_clients
