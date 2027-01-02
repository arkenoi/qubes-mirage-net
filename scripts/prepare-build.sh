#!/bin/bash
# What a build of unikernel/ or test-virtio/ does to the generated tree
# before dune runs: the generated dune.build cannot name local libraries,
# so ../igc and ../netcore (symlinked there) are added to the executable's
# libraries; and the pulled duniverse is patched, each library's patches in
# the order they stack (see each patch's header; scripts/patch-duniverse.sh
# applies them once and checks them on every run). A new patch goes at the
# end of its library's list: put elsewhere, or with an old one changed, it
# needs the library as pulled.
#   prepare-build.sh unikernel|test-virtio
# Called by each directory's Makefile.user; scripts/build.sh runs it, then
# dune, with no make.
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
dir=$1
cd "$Q/../$dir"
grep -q '(libraries igc netcore ' dune.build || sed -i 's/(libraries /(libraries igc netcore /' dune.build
p() { "$Q/patch-duniverse.sh" "duniverse/$1" "${@:2}"; }
P=../patches
case $dir in
  unikernel)
    # The netback: GSO frames from clients; a stop when a client closes
    # while a callback sleeps; an answer for every request taken; a writer
    # woken when receive requests are banked; a coalesced frame's GSO
    # descriptor with its segments' size; a frame's grant copies in one
    # hypercall; a client's MTU only in 576..65535; a frame that can go
    # out at once written without Lwt; a vif that can be connected again; a
    # frame copied only if there is memory for it; a client's faults logged
    # now and then, not each time.
    p mirage-net-xen $P/mirage-net-xen-2.1.9-client-gso.patch \
      $P/mirage-net-xen-2.1.9-close.patch \
      $P/mirage-net-xen-2.1.9-unanswered.patch \
      $P/mirage-net-xen-2.1.9-rx-wake.patch \
      $P/mirage-net-xen-2.1.9-gso-size.patch \
      $P/mirage-net-xen-2.1.9-copy-batch.patch \
      $P/mirage-net-xen-2.1.9-mtu-range.patch \
      $P/mirage-net-xen-2.1.9-write-now.patch \
      $P/mirage-net-xen-2.1.9-again.patch \
      $P/mirage-net-xen-2.1.9-accept.patch \
      $P/mirage-net-xen-2.1.9-log-limit.patch \
      $P/mirage-net-xen-2.1.9-refused.patch \
      $P/mirage-net-xen-2.1.9-no-pages.patch
    # New sleeps armed on every main-loop iteration; several grant copies
    # in one hypercall; no loop for a grant the peer has just taken.
    p mirage-xen $P/mirage-xen-9.0.1-sleepers.patch \
      $P/mirage-xen-9.0.1-copy-batch.patch \
      $P/mirage-xen-9.0.1-end-access.patch
    # Bounded, wrapping ring indices; requests taken without re-arming
    # req_event; a back end that begins where the last one stopped.
    p shared-memory-ring $P/shared-memory-ring-3.2.1-indices.patch \
      $P/shared-memory-ring-3.2.1-take-requests.patch \
      $P/shared-memory-ring-3.2.1-attach.patch
    # The XenStore client forgets a watch event once it is delivered, and
    # ends a transaction whose body fails.
    p ocaml-xenstore $P/xenstore-2.4.0-watch-events.patch \
      $P/xenstore-2.4.0-transaction.patch
    # An end of a vchan that has been closed is not touched again.
    p ocaml-vchan $P/vchan-6.0.2-closed-end.patch
    # charrua-client 2.1.1 named the OFFER's siaddr as the server of its
    # DHCPREQUEST, which servers that set siaddr otherwise never answer.
    p charrua $P/charrua-client-2.1.1-server-id.patch
    # solo5 before 0.13.1 links .bss into a segment without flags, which
    # Xen's loader does not clear (hvmboot's own does). dune does not link
    # again for a changed linker script: a program linked with the old one
    # is removed. build.sh and hvmboot's kernel-dir check the image.
    "$Q/loader-clears-bss.sh" --fix-linker-script \
      "${OPAM_SWITCH_PREFIX:-$(opam var prefix)}/lib/x86_64-solo5-none-static/solo5_xen.lds"
    # solo5 does not initialise the x87 unit: with Xen 4.22 (Qubes 4.4) the
    # image stops at its first x87 instruction. Its start code is built again
    # with the fix.
    "$Q/solo5-fninit.sh" --fix-bindings \
      "${OPAM_SWITCH_PREFIX:-$(opam var prefix)}/lib/x86_64-solo5-none-static"
    m=_build/solo5/main.exe
    if [ -e $m ] && ! { "$Q/loader-clears-bss.sh" $m && "$Q/solo5-fninit.sh" $m; } \
      > /dev/null 2>&1; then rm -f $m; fi
    ;;
  test-virtio)
    # The main-loop fix the Xen image carries, so the sleep-unit self-test
    # runs on it; and the same charrua fix.
    p mirage-solo5 $P/mirage-solo5-0.10.0-sleepers.patch
    p charrua $P/charrua-client-2.1.1-server-id.patch
    ;;
  *) echo "prepare-build.sh: unikernel or test-virtio" >&2; exit 2 ;;
esac
