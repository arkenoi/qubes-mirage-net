#!/bin/bash
# Run the test unikernel under QEMU (TCG) against scripts/rawpeer.py:
#   test-peer.sh raw [none|split|jumbo]   the igb is wired to the peer, which
#                                         plays the LAN and abuses the driver
#   test-peer.sh router                   igb on QEMU's user network (uplink),
#                                         virtio-net wired to the peer, which
#                                         plays a client qube
#   test-peer.sh router-hostile           the same, with a static lease whose
#                                         gateway and resolver are the client's
#                                         address (what a rogue DHCP server
#                                         could hand out)
#   test-peer.sh router-idle              the router polling its uplink every
#                                         1 s when idle (--idle-poll-ms)
#   test-peer.sh router-gro               --client-gro=true, the igb wired to
#                                         the peer too (UQP, UHP), which plays
#                                         the LAN and a server sending a
#                                         download with DF in bursts
#   test-peer.sh router-gather            router-gro with --rx-gather-us=250
#   test-peer.sh router-gso               wired as router-gro: an upload in
#                                         aggregated frames, as
#                                         qubes-mirage-firewall's netfront
#                                         wrote them, cut by the NIC (TSO)
# SOAK=MINUTES: router-gro and router-gather go on with random downloads.
# QMN_EXTRA_ARGS: more unikernel arguments, QMN_IMG another image (for
# negative controls).
# Frames travel between QEMU and the peer as UDP datagrams on 127.0.0.1.
set -uo pipefail
Q="$(dirname "$(realpath "$0")")"
IMG="${QMN_IMG:-$Q/../test-virtio/dist/igc-test.virtio}"
SUITE=${1:-raw}
RXT=${2:-none}
QP=${QP:-9301}; HP=${HP:-9302}; INBOUND=${INBOUND:-9208}; UQP=${UQP:-9303}; UHP=${UHP:-9304}
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
cd "$W" || exit 1
echo "workdir $W"
rm -f console.log qemu.pid
cleanup() { [ -f qemu.pid ] && kill "$(cat qemu.pid)" 2>/dev/null; }
trap 'r=$?; cleanup; leave_workdir $r' EXIT

PEER="-netdev dgram,id=peer,local.type=inet,local.host=127.0.0.1,local.port=$QP,remote.type=inet,remote.host=127.0.0.1,remote.port=$HP"
VNET="disable-legacy=off,disable-modern=on"
if [ "$SUITE" = raw ]; then
  NET="$PEER -device igb,netdev=peer -netdev user,id=n1,restrict=on -device virtio-net-pci,netdev=n1,$VNET"
  ARGS="--mode=raw --rx-test=$RXT"
elif [ "$SUITE" = router-gro ] || [ "$SUITE" = router-gather ] || [ "$SUITE" = router-gso ]; then
  UP="-netdev dgram,id=up,local.type=inet,local.host=127.0.0.1,local.port=$UQP,remote.type=inet,remote.host=127.0.0.1,remote.port=$UHP"
  NET="$UP -device igb,netdev=up $PEER -device virtio-net-pci,netdev=peer,$VNET"
  ARGS="--mode=router --logs=*:info"
  [ "$SUITE" = router-gro ] && ARGS="$ARGS --client-gro=true"
  [ "$SUITE" = router-gather ] && ARGS="$ARGS --client-gro=true --rx-gather-us=250"
  # the client that the captured frames came from
  [ "$SUITE" = router-gso ] && ARGS="$ARGS --client-ip=10.137.0.5 --client-mac=00:16:3e:5e:6c:05"
else
  NET="-netdev user,id=up,hostfwd=tcp:127.0.0.1:$INBOUND-:22 -device igb,netdev=up $PEER -device virtio-net-pci,netdev=peer,$VNET"
  ARGS="--mode=router --logs=*:info,nat-trace:debug"
  [ "$SUITE" = router ] && ARGS="$ARGS --client-gro=true"
  [ "$SUITE" = router-hostile ] && ARGS="$ARGS --uplink=hostile"
  [ "$SUITE" = router-idle ] && ARGS="$ARGS --idle-poll-ms=1000"
fi
ARGS="$ARGS ${QMN_EXTRA_ARGS:-}"
# the peer must be listening before the guest's first DHCP DISCOVER
python3 "$Q/rawpeer.py" "$SUITE" --qemu-port "$QP" --my-port "$HP" --console console.log \
  --rx-test "$RXT" --inbound-port "$INBOUND" --monitor "$PWD/mon.sock" \
  --up-qemu-port "$UQP" --up-my-port "$UHP" ${SOAK:+--soak "$SOAK"} ${SOAK_UNPACED:+--soak-unpaced} > peer.log 2>&1 &
PEERPID=$!
sleep 0.5
# shellcheck disable=SC2086
qemu-system-x86_64 -M pc -m 256 -nodefaults -no-reboot -display none \
  -serial file:console.log -pidfile "$PWD/qemu.pid" -daemonize $NET \
  -monitor "unix:$PWD/mon.sock,server,nowait" \
  -kernel "$IMG" -append "$ARGS" || exit 1
wait $PEERPID; rc=$?
cat peer.log
exit $rc
