#!/bin/bash
# The router's software GRO towards client qubes (netcore/gro.ml) and the
# vendored netback as patched, built natively with test-netback/'s
# stand-ins for mirage-xen and io-page, mirage-nat's Nat_packet and the
# build switch's tcpip, and run against a client the test plays
# (test-netback/test_gro.ml), through Gro.write, the router's send of a
# coalesced packet, and Large_budget, the client link's cap on large
# packets waiting: what reaches the client, and what it costs per MB with
# GRO off and on. Needs unikernel/duniverse (make pull, or a
# build, which applies the patches). NETXEN_DIR may name another
# mirage-net-xen tree, GRO_ML another gro.ml and LARGE_BUDGET_ML another
# large_budget.ml (mutation checks);
# GRO_SEGMENTS the segments per stream (2000).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
D="$Q/../unikernel/duniverse"
NX=${NETXEN_DIR:-$D/mirage-net-xen}
SR="$D/shared-memory-ring"
T="$Q/../test-netback"
B="$W/gro-build"
rm -rf "${B:?}"
mkdir -p "$B"
for f in s stats flags rX tX features extra shared_page_pool assemble netif; do
  cp "$NX/lib/$f.ml" "$B/"
  [ -f "$NX/lib/$f.mli" ] && cp "$NX/lib/$f.mli" "$B/"
done
cp "$SR/lib/ring.ml" "$SR/lib/ring.mli" "$SR/lib/barrier_stubs.c" "$SR/lib/barrier.h" \
   "$SR/lwt/lwt_ring.ml" "$SR/lwt/lwt_ring.mli" "$B/"
cp "$D/mirage-nat/lib/nat_packet.ml" "$D/mirage-nat/lib/nat_packet.mli" "$B/"
cp "${GRO_ML:-$Q/../netcore/gro.ml}" "$B/gro.ml"
cp "${LARGE_BUDGET_ML:-$Q/../netcore/large_budget.ml}" "$B/large_budget.ml"
cp "$T/io_page.ml" "$T/xen_os.ml" "$T/xenstore.ml" "$T/fake_conf.ml" "$T/rx_peer.ml" "$T/fw_utils.ml" \
   "$T/test_gro.ml" "$B/"
cd "$B"
PKGS=lwt,lwt.unix,cstruct,logs,macaddr,lwt-dllist,mirage-net,fmt,tcpip,tcpip.ipv4,tcpip.tcp,tcpip.udp,tcpip.icmpv4,ethernet,unix
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -O3 -package $PKGS -linkpkg -w -a barrier_stubs.c $srcs -o test_gro >"$W/gro-build.log" 2>&1 \
  || ocamlfind ocamlopt -package $PKGS -linkpkg -w -a barrier_stubs.c $srcs -o test_gro >"$W/gro-build.log" 2>&1 \
  || { cat "$W/gro-build.log"; echo "FAIL build"; exit 1; }
timeout 600 ./test_gro
