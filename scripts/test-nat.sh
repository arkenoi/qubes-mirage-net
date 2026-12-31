#!/bin/bash
# The NAT table (netcore/nat_table.ml) and its shim (netcore/my_nat.ml) with
# the vendored mirage-nat, built natively with the build switch's tcpip and
# crypto RNG (left without a generator, so ports come from the standard
# library's): that the table does what a plain model of it does
# (scripts/test_nat_table.ml); what the shim answers for a flow's packets,
# and that a flow keeps its port and no other flow loses one
# (scripts/test_nat.ml). Needs unikernel/duniverse (make pull, or a build).
# MY_NAT_DIR may name another directory with these files (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
N="$Q/../unikernel/duniverse/mirage-nat/lib"
M=${MY_NAT_DIR:-$Q/../netcore}
B="$W/nat-build"
rm -rf "${B:?}"
mkdir -p "$B"
cp "$N"/*.ml "$N"/*.mli "$M"/{my_nat,nat_table}.ml{,i} "$Q"/test_nat{,_table}.ml "$B/"
cd "$B"
PKGS=digestif.ocaml,mirage-crypto-rng,fmt,logs,cstruct,ipaddr,lru,ethernet,tcpip,tcpip.ipv4,tcpip.tcp,tcpip.udp,tcpip.icmpv4
srcs=$(ocamlfind ocamldep -package $PKGS -sort $(ls *.mli *.ml | grep -v '^test_'))
fail=0
for t in test_nat_table test_nat; do
  ocamlfind ocamlopt -package $PKGS -linkpkg -w -a $srcs $t.ml -o $t >"$W/nat-build.log" 2>&1 \
    || { cat "$W/nat-build.log"; echo "FAIL build"; exit 1; }
  timeout 60 ./$t || fail=1
done
exit $fail
