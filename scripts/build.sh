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
dune build --profile release --root . ./dist
