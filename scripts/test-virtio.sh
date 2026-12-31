#!/bin/bash
# Boot the igc test unikernel under QEMU (TCG, no KVM needed) with an
# emulated Intel 82576 ("-device igb") on user-mode networking, and check:
#   - DHCP lease from QEMU's built-in server, then a renewal
#   - 16 MB TCP download from the host, SHA-256 compared
#   - 16 MB TCP upload to the host, SHA-256 and length compared
#   - 4 MB TCP echo from the host into the unikernel (hostfwd), compared
# Usage: scripts/test-virtio.sh [RAM_MB] [q35|pc]
set -uo pipefail
Q="$(dirname "$(realpath "$0")")"
IMG="$Q/../test-virtio/dist/igc-test.virtio"
MB=${1:-256}
MACHINE=${2:-pc}
ECHO_PORT=${ECHO_PORT:-9207}
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
cd "$W" || exit 1
echo "workdir $W"

head -c 16M /dev/urandom > down.bin
DOWN_SHA=$(sha256sum down.bin | cut -d' ' -f1)
rm -f up.result console.log qemu.pid
python3 "$Q/test_host.py" serve down.bin & SERVER=$!
cleanup() {
  [ -f qemu.pid ] && kill "$(cat qemu.pid)" 2>/dev/null
  kill "$SERVER" 2>/dev/null
}
trap 'r=$?; cleanup; leave_workdir $r' EXIT

qemu-system-x86_64 -M "$MACHINE" -m "$MB" -nodefaults -no-reboot -display none \
  -serial file:console.log -pidfile "$PWD/qemu.pid" -daemonize \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:${ECHO_PORT}-:7 -device igb,netdev=n0 \
  -netdev user,id=n1,restrict=on -device virtio-net-pci,netdev=n1,disable-legacy=off,disable-modern=on \
  -kernel "$IMG" -append "--mode=slirp" || exit 1

for i in $(seq 1 600); do
  grep -q 'TEST ready-for-echo' console.log 2>/dev/null && break
  grep -q -E 'Solo5: (abort|Halted)|exited|Fatal' console.log 2>/dev/null && break
  sleep 1
done

ECHO=$(python3 "$Q/test_host.py" echo "$ECHO_PORT" $((4 * 1024 * 1024)) 2>&1)
sleep 11   # one more periodic stats/[mem] report
cat console.log
echo "----------------------------------------------------------------"
fail=0
check() { if [ "$1" = "$2" ]; then echo "PASS $3"; else echo "FAIL $3 (got '$1', want '$2')"; fail=1; fi; }
L=$(grep 'TEST dhcp-lease' console.log | head -1)
[ -n "$L" ] && echo "PASS dhcp lease: ${L#*dhcp-lease }" || { echo "FAIL dhcp lease"; fail=1; }
check "$(grep -o 'TEST dhcp-renew [a-zA-Z]*' console.log | awk '{print $3}')" ok "dhcp renew"
D=$(grep 'TEST download' console.log)
check "$(echo "$D" | grep -o 'sha256=[0-9a-f]*' | cut -d= -f2)" "$DOWN_SHA" "download sha256 ($(echo "$D" | grep -o 'MB/s=[0-9.]*'))"
U=$(grep 'TEST upload' console.log)
read -r UP_N UP_SHA < up.result 2>/dev/null || true
check "$(echo "$U" | grep -o 'sha256=[0-9a-f]*' | cut -d= -f2)" "${UP_SHA:-none}" "upload sha256 ($(echo "$U" | grep -o 'MB/s=[0-9.]*'))"
check "${UP_N:-0}" "$((16 * 1024 * 1024))" "upload length"
check "$(grep -o 'TEST write-validation [a-zA-Z]*' console.log | awk '{print $3}')" ok "write() argument validation"
grep -q -E 'Fatal error|exception|Solo5: abort' console.log && { echo "FAIL exception/abort in console"; fail=1; }
echo "$ECHO" | grep -q PASS && echo "PASS $ECHO" || { echo "FAIL $ECHO"; fail=1; }
exit $fail
