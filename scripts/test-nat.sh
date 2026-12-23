#!/bin/bash
# The NAT table's shim (netcore/my_nat.ml) with the vendored mirage-nat,
# built natively with the build switch's tcpip and crypto RNG (left without
# a generator, so ports come from the standard library's): what it answers
# for a flow's packets, and that a flow keeps its port and no other flow
# loses one (scripts/test_nat.ml). Needs unikernel/duniverse (make pull, or
# a build). MY_NAT_DIR may name another directory with my_nat.ml and
# my_nat.mli (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
W=${WORKDIR:-$(mktemp -d)}
N="$Q/../unikernel/duniverse/mirage-nat/lib"
M=${MY_NAT_DIR:-$Q/../netcore}
B="$W/nat-build"
rm -rf "${B:?}"
mkdir -p "$B"
cp "$N"/*.ml "$N"/*.mli "$M/my_nat.ml" "$M/my_nat.mli" "$Q/test_nat.ml" "$B/"
cd "$B"
PKGS=digestif.ocaml,mirage-crypto-rng,fmt,logs,cstruct,ipaddr,lru,ethernet,tcpip,tcpip.ipv4,tcpip.tcp,tcpip.udp,tcpip.icmpv4
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a $srcs -o test_nat >"$W/nat-build.log" 2>&1 \
  || { cat "$W/nat-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_nat
