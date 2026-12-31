#!/bin/bash
# The connection notifier (netcore/notify.ml) against a fake clock, in the
# test unikernel under QEMU (--mode=notify; no network is used): one PASS or
# FAIL line per scenario. The notifier's wiring to the driver and DHCP is
# checked by the raw suite (scripts/rawpeer.py, NOTIFY lines).
# Usage: scripts/test-notify.sh
set -uo pipefail
Q="$(dirname "$(realpath "$0")")"
IMG="$Q/../test-virtio/dist/igc-test.virtio"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
cd "$W" || exit 1
echo "workdir $W"
rm -f console.log qemu.pid
cleanup() { [ -f qemu.pid ] && kill "$(cat qemu.pid)" 2>/dev/null; }
trap 'r=$?; cleanup; leave_workdir $r' EXIT

qemu-system-x86_64 -M pc -m 128 -nodefaults -no-reboot -display none \
  -serial file:console.log -pidfile "$PWD/qemu.pid" -daemonize \
  -netdev user,id=n0,restrict=on -device igb,netdev=n0 \
  -netdev user,id=n1,restrict=on -device virtio-net-pci,netdev=n1,disable-legacy=off,disable-modern=on \
  -kernel "$IMG" -append "--mode=notify" || exit 1

for i in $(seq 1 120); do
  grep -q 'TEST notify-done' console.log 2>/dev/null && break
  grep -q -E 'Solo5: (abort|Halted)|exited|Fatal' console.log 2>/dev/null && break
  sleep 1
done
cat console.log
echo "----------------------------------------------------------------"
fail=0
grep -q 'TEST notify-done' console.log || { echo "FAIL the scenarios did not finish"; fail=1; }
n=0
while IFS= read -r l; do
  n=$((n + 1))
  case "$l" in
    *"TEST notify ok "*) echo "PASS ${l#*TEST notify ok }" ;;
    *) echo "FAIL ${l#*TEST notify FAIL }"; fail=1 ;;
  esac
done < <(grep -a -E 'TEST notify (ok|FAIL) ' console.log)
[ "$n" -eq 17 ] || { echo "FAIL $n scenario results, want 17"; fail=1; }
grep -q -E 'Fatal error|exception|Solo5: abort' console.log && { echo "FAIL exception/abort in console"; fail=1; }
exit $fail
