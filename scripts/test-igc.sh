#!/bin/bash
# The uplink driver (igc/nic.ml) built natively and run against a simulated
# card (test-igc/), with a clock the test moves on: a transmitter that stands
# still is noticed and the card started again, and one that only waits is
# let be. NIC_DIR may name another directory with nic.ml, regs.ml, pci.ml and
# watchdog.ml (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
I=${NIC_DIR:-$Q/../igc}
B="$W/igc-build"
mkdir -p "$B"
cp "$I"/{nic,regs,pci,watchdog}.ml "$Q"/../test-igc/*.ml "$Q"/../test-clients/mirage_{sleep,mtime}.ml "$B/"
cd "$B"
PKGS=lwt,lwt.unix,logs,fmt,cstruct,ipaddr,macaddr,mirage-net
# memory_short.ml goes in front of the others: its Cstruct is theirs
srcs=$(ls *.ml | grep -v '^memory_short')
srcs=$(ocamlfind ocamldep -package $PKGS -sort $srcs)
{ ocamlfind ocamlopt -package $PKGS -w -a -c memory_short.ml &&
  ocamlfind ocamlopt -package $PKGS -linkpkg -w -a memory_short.cmx -open Memory_short $srcs -o test_igc; } >"$W/igc-build.log" 2>&1 \
  || { cat "$W/igc-build.log"; echo "FAIL build"; exit 1; }
timeout 120 ./test_igc
