#!/bin/bash
# check-kernel-dir.sh DIR [IMG]: is DIR (vmlinuz, initramfs, modules.img,
# SHA256SUMS) one whole? The stubdomain boots the copies inside modules.img,
# not the files beside it: a directory made by hand can hold a new initramfs
# and an old modules.img, and every checksum is still right. With IMG, the
# unikernel must be that one. Needs no root (debugfs).
set -uo pipefail
D=${1:?kernel directory}; IMG=${2:-}
DEBUGFS=${DEBUGFS:-$(command -v debugfs || echo /usr/sbin/debugfs)}
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
bad() { echo "check-kernel-dir: $D: $*" >&2; exit 1; }
(cd "$D" && sha256sum --quiet --strict -c SHA256SUMS) || bad "SHA256SUMS does not match"
[ "$(awk '{print $2}' "$D/SHA256SUMS" | sort | tr '\n' ' ')" = "initramfs modules.img vmlinuz " ] || bad "SHA256SUMS does not name the three files"
for f in vmlinuz initramfs; do
    "$DEBUGFS" -R "dump /$f $T/$f" "$D/modules.img" 2> /dev/null
    [ -s "$T/$f" ] || bad "modules.img holds no $f"
    cmp -s "$T/$f" "$D/$f" || bad "modules.img holds another $f than the directory"
done
[ -z "$IMG" ] || cmp -s "$T/initramfs" "$IMG" || bad "the unikernel in modules.img is not $IMG"
echo "$D: modules.img holds the vmlinuz and initramfs beside it"
