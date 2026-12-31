#!/bin/bash
# The router and what it is made of (netcore/) built natively, all of it as
# it is, with the libraries it is linked with. The tests play what is around
# it: client qubes on their links, the LAN on the network card's wire, the
# clock (test-netcore/). One PASS or FAIL line for each case.
# Usage: scripts/test-netcore.sh [TEST...]  (as fragments: test_fragments.ml)
# Needs test-virtio/duniverse or unikernel/duniverse (make pull, or a build).
# NETCORE_DIR and DUNIVERSE may name others (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
D=${DUNIVERSE:-$Q/../unikernel/duniverse}
B="$W/netcore-build"
rm -rf "${B:?}"
mkdir -p "$B"
# the libraries that a build patches, or that the switch does not have
cp "$D"/arp/src/*.ml* "$D"/arp/mirage/*.ml* "$D"/mirage-tcpip/src/ipv4/*.ml* "$D"/mirage-nat/lib/*.ml* \
   "$D"/ocaml-dns/client/dns_client.ml* "$D"/ocaml-pf/lib/parse_qubes.ml "$B/"
cp "${NETCORE_DIR:-$Q/../netcore}"/*.ml* "$Q"/../test-netcore/*.{ml,c} "$B/"
cd "$B"
P=digestif.ocaml,mirage-crypto-rng,fmt,logs,logs.fmt,cstruct,ipaddr,macaddr,lru,lwt,ethernet,mirage-net
P=$P,mirage-sleep,mirage-mtime,tcpip,tcpip.tcp,tcpip.udp,tcpip.icmpv4,tcpip.checksum
P=$P,dns,dns.cache,domain-name,duration,randomconv,angstrom
fail() { cat "$W/netcore-build.log"; echo "FAIL build"; exit 1; }
tests=${*:-$(ls test_*.ml | sed 's/^test_//; s/\.ml$//')}
# The libraries know the clock by its interface only: these two are the
# tests' own.
{ ocamlfind ocamlopt -package $P -w -a -c clock.ml && for m in mirage_mtime mirage_sleep; do
  ocamlfind ocamlopt -package $P -w -a -cmi-file "$(ocamlfind query ${m/_/-})/$m.cmi" -c $m.ml || exit 1
done; } >"$W/netcore-build.log" 2>&1 || fail
srcs=$(ls *.mli *.ml | grep -v '^test_\|^clock\|^mirage_mtime\|^mirage_sleep')
srcs=$(ocamlfind ocamldep -package $P -sort $srcs)
{ ocamlfind ocamlopt -package $P -w -a -c malloc_live.c &&
  ocamlfind ocamlopt -package $P -w -a -c $srcs; } >>"$W/netcore-build.log" 2>&1 || fail
objs=$(tr ' ' '\n' <<<"$srcs" | sed -n 's/\.ml$/.cmx/p')
fail=0
for t in $tests; do
  ocamlfind ocamlopt -package $P -linkpkg -w -a malloc_live.o clock.cmx mirage_mtime.cmx mirage_sleep.cmx $objs "test_$t.ml" \
    -o "test_$t" >>"$W/netcore-build.log" 2>&1 || fail
  timeout 120 "./test_$t" || fail=1
done
exit $fail
