#!/bin/bash
# Apply a library's patches, in the order they stack, to a pulled duniverse:
#   patch-duniverse.sh DIR PATCH...
# DIR is the library's directory (duniverse/mirage-net-xen, say); the
# patches are -p1 against it. Applied once, checked on every run: a later
# patch's context can hold lines an earlier one changes, so once it is
# applied the earlier ones no longer reverse cleanly. The list is checked
# from its end: the last patch that reverses stands for itself and every
# one before it, and only the ones after it are applied. Each is tried dry
# first, with no fuzz, so one that does not fit exactly (after a pull
# fetched another version) stops the build without touching the tree.
# Called by unikernel/Makefile.user and test-virtio/Makefile.user before
# every build; it can be run by hand the same way.
set -euo pipefail
d=$1; shift
n=$#
P=(-s -f -p1 --fuzz=0 --no-backup-if-mismatch -d "$d")
k=$n
while [ "$k" -gt 0 ]; do
  p=${!k}
  if patch "${P[@]}" -R --dry-run < "$p" >/dev/null 2>&1; then break; fi
  k=$((k - 1))
done
i=0
for p in "$@"; do
  i=$((i + 1))
  [ "$i" -le "$k" ] && continue
  echo " ↳ patch $(basename "$d"): $p"
  if ! patch "${P[@]}" --dry-run < "$p" >/dev/null; then
    echo "patch-duniverse: $p neither applies to $d nor is applied" >&2
    exit 1
  fi
  patch "${P[@]}" < "$p"
done
