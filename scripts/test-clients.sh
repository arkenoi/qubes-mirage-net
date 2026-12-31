#!/bin/bash
# What the unikernel does with its clients' part of XenStore (dao.ml and
# client_vif.ml of unikernel/, with the vendored netback as patched), and
# who has an address that several of them come with (address.ml), built
# natively and run against the xenstored in memory of test-xenstore/, with
# test-clients/'s and test-netback/'s stand-ins for mirage-xen, io-page,
# mirage-qubes and the clock. Then the client side as a whole: clients.ml
# with all of these, the real netcore/ and the libraries it uses, on a
# stand-in for igc/ (test-clients/whole/). Needs unikernel/duniverse (make
# pull, or a build, which applies the patches). UNIKERNEL_DIR may name
# another directory with the .ml files of unikernel/, NETXEN_DIR another
# mirage-net-xen tree (mutation checks).
set -euo pipefail
failed=0
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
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
timeout 60 ./test_clients || failed=1

# The client side as a whole; arp, tcpip's ipv4, mirage-nat and the DNS
# client come from the duniverse, as in a build
B="$W/clients-whole"
mkdir -p "$B"
cp "$W"/clients-build/*.{ml,mli,c,h} "$Q"/../test-clients/whole/*.ml "$U/clients.ml" "$Q"/../netcore/*.ml* \
   "$D"/arp/src/*.ml* "$D"/arp/mirage/*.ml* "$D"/mirage-tcpip/src/ipv4/*.ml* "$D"/mirage-nat/lib/*.ml* \
   "$D"/ocaml-dns/client/dns_client.ml* "$B/"
cd "$B"
rm test_clients.ml
for m in $(cd "$Q/../netcore" && ls *.ml); do m=${m%.ml}; echo "module ${m^} = ${m^}"; done >netcore.ml
PKGS=$PKGS,digestif.ocaml,mirage-crypto-rng,lru,ethernet,cmdliner,tcpip,tcpip.tcp,tcpip.udp,tcpip.icmpv4
PKGS=$PKGS,tcpip.checksum,dns,dns.cache,randomconv
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a barrier_stubs.c $srcs -o test_whole >"$W/clients-build.log" 2>&1 \
  || { cat "$W/clients-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_whole || failed=1
exit "$failed"
