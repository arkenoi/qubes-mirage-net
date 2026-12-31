#!/bin/bash
# Every QEMU test in this tree, one after another (they share ports):
# slirp (TCP/UDP/DHCP through QEMU's user network), the raw-frame driver
# suite in each RX layout, the router suite (also under a hostile lease,
# and with the uplink played too, for GRO and for clients' aggregated
# frames), the patched ring and netback built natively against a client the
# test plays, the client side's use of XenStore against one in memory, the
# qrexec agent against a dom0 the test plays, the uplink driver against a
# simulated card whose transmitter stops, the router built natively with the
# clients, the LAN and the clock played by the test, the NAT table's shim
# built natively, the connection notifier and the memory policy against a
# fake clock, the script that patches the libraries on a toy one, the boot
# shim, and the dom0 script against fake Qubes tools. Builds first.
# Prints one PASS/FAIL line per suite; exit 1 if any failed.
set -uo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
fail=0
"$Q/build.sh" test-virtio >"$W/build-test.log" 2>&1 || { echo "FAIL build test-virtio"; exit 1; }
"$Q/build.sh" unikernel >"$W/build-xen.log" 2>&1 || { echo "FAIL build unikernel"; exit 1; }
(cd "$Q/../hvmboot" && make >"$W/build-hvmboot.log" 2>&1) || { echo "FAIL build hvmboot"; exit 1; }
suite() {  # name, command...
  local name=$1 skips; shift
  mkdir -p "$W/$name"
  if WORKDIR="$W/$name" "$@" >"$W/$name.out" 2>&1; then
    skips=$(grep '^INFO SKIP' "$W/$name.out" | sed 's/^INFO SKIP //; s/:.*//' | paste -sd, -)
    echo "PASS $name: $(grep -c '^PASS' "$W/$name.out") checks${skips:+ (skipped: $skips)}"
  else echo "FAIL $name:"; grep -E '^FAIL' "$W/$name.out" | sed 's/^/    /'; fail=1; fi
}
suite slirp "$Q/test-virtio.sh" 256 pc
suite raw-none "$Q/test-peer.sh" raw none
suite raw-split "$Q/test-peer.sh" raw split
suite raw-jumbo "$Q/test-peer.sh" raw jumbo
suite router "$Q/test-peer.sh" router
suite router-plain "$Q/test-peer.sh" router-plain
suite router-hostile "$Q/test-peer.sh" router-hostile
suite router-idle "$Q/test-peer.sh" router-idle
suite router-gro "$Q/test-peer.sh" router-gro
suite router-gather "$Q/test-peer.sh" router-gather
suite router-gso "$Q/test-peer.sh" router-gso
suite ring "$Q/test-ring.sh"
suite xenstore "$Q/test-xenstore.sh"
suite clients "$Q/test-clients.sh"
suite qrexec "$Q/test-qrexec.sh"
suite igc "$Q/test-igc.sh"
suite netback "$Q/test-netback.sh"
suite gro "$Q/test-gro.sh"
suite copy-batch "$Q/test-copy-batch.sh"
suite netcore "$Q/test-netcore.sh"
suite nat "$Q/test-nat.sh"
suite notify "$Q/test-notify.sh"
suite patches "$Q/test-patch-duniverse.sh"
suite memory "$Q/test-memory.sh"
suite hvmboot "$Q/../hvmboot/test/run.sh" "$Q/../unikernel/dist/qubes-net.xen"
suite dom0-script "$Q/../liteqube/test/run.sh"
exit $fail
