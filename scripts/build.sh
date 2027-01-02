#!/bin/bash
# Build unikernel/ (dist/qubes-net.xen) or test-virtio/
# (dist/igc-test.virtio) as `make build` there does, without make: the
# tree prepared (scripts/prepare-build.sh), then dune. Needs the tree
# configured and pulled once (see the README's Build section); fetches
# nothing.
#   build.sh unikernel|test-virtio
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
"$Q/prepare-build.sh" "$1"
cd "$Q/../$1"
# Not dune's shared cache: it would bring back a program linked with the old
# linker script (see prepare-build.sh)
export DUNE_CACHE=disabled
dune build --profile release --root . ./dist
if [ "$1" = unikernel ]; then
  "$Q/loader-clears-bss.sh" dist/qubes-net.xen
  "$Q/solo5-fninit.sh" dist/qubes-net.xen
fi
