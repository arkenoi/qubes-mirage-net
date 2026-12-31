#!/bin/bash
# The vendored netback (unikernel/duniverse/mirage-net-xen as patched, with
# the patched shared-memory-ring) built natively, with test-netback/'s
# stand-ins for mirage-xen and io-page, and run against a client the test
# plays (test-netback/test_netback.ml), and against the transmit slots that
# qubes-mirage-firewall's netfront wrote (test-netback/data/fwnet-tx.cap).
# Needs unikernel/duniverse (make pull, or a build, which applies the
# patches). NETXEN_DIR may name another mirage-net-xen tree (a mutation
# check).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
NX=${NETXEN_DIR:-$Q/../unikernel/duniverse/mirage-net-xen}
SR="$Q/../unikernel/duniverse/shared-memory-ring"
T="$Q/../test-netback"
B="$W/netback-build"
mkdir -p "$B"
for f in s stats flags rX tX features extra shared_page_pool assemble netif; do
  cp "$NX/lib/$f.ml" "$B/"
  [ -f "$NX/lib/$f.mli" ] && cp "$NX/lib/$f.mli" "$B/"
done
cp "$SR/lib/ring.ml" "$SR/lib/ring.mli" "$SR/lib/barrier_stubs.c" "$SR/lib/barrier.h" \
   "$SR/lwt/lwt_ring.ml" "$SR/lwt/lwt_ring.mli" "$B/"
cp "$T/io_page.ml" "$T/xen_os.ml" "$T/xenstore.ml" "$T/fake_conf.ml" "$T/rx_peer.ml" "$T/test_netback.ml" \
   "$Q/../netcore/log_limit.ml" "$B/"
cd "$B"
# A tree without patches/mirage-net-xen-2.1.9-unanswered.patch (a mutation
# check) has no counters: report none, so the checks of what reaches the
# ring still run.
if ! grep -q 'let tx_faults' netif.ml; then
  echo 'let tx_faults () = (0, 0)' >> netif.ml
  sed -i 's/^type t$/type t\nval tx_faults : unit -> int * int/' netif.mli
fi
PKGS=lwt,lwt.unix,cstruct,logs,macaddr,lwt-dllist,mirage-net,fmt
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a barrier_stubs.c $srcs -o test_netback >"$W/netback-build.log" 2>&1 \
  || { cat "$W/netback-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_netback "$T/data/fwnet-tx.cap"
