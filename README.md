# qubes-mirage-net — EXPERIMENTAL

liteqube's **core-net** (the Qubes netvm that holds the physical NIC) as a
MirageOS unikernel, for the Intel I225/I226 2.5 GbE controller: the wired
port of an Intel NUC 14 (I226-V, `8086:125c`, assumed; `lq-mirage-net.sh
check` prints the real one).

**Status: run on real hardware for the first time on 2026-12-17 (Qubes
R4.3.2, Xen 4.19.6, an I226-V), in trials of up to an hour that rolled
back by themselves; see [First runs on real hardware](#first-runs-on-real-hardware-2026-12-17).
Everything else is tested only under QEMU (TCG) in an AppVM, and the dom0
script against fake Qubes tools.** Written with an AI coding agent (Claude) and reviewed by
separate AI reviewers, not by an outside auditor (see
[Audit](#audit-2026-12-14)).

## Layout

| dir | what | origin |
|---|---|---|
| `igc/` | polling driver for I225/I226, a `Mirage_net.S`; DHCP client (charrua) | `nic.ml`, `regs.ml` transcribed from FreeBSD `sys/dev/igc` (BSD-3 and BSD-2); the rest new |
| `netcore/` | the router: client links ↔ uplink, NAT, Qubes firewall rules, checksum checks, DNS for the virtual resolvers; connection notifications | from qubes-mirage-firewall 0.9.5 (BSD-2), except `uplink.ml` and `notify.ml` (new) and `verify.ml` (new, one function adapted from mirage-nat, ISC) |
| `unikernel/` | the Xen unikernel: QubesDB, qrexec, netback clients, igc uplink | glue from qubes-mirage-firewall 0.9.5 (BSD-2); `qrexec_agent.ml` is mirage-qubes 2.0.0's qrexec agent (BSD-2), its calls fixed |
| `hvmboot/` | boot shim: lets an HVM qube boot the solo5-xen image | new |
| `liteqube/lq-mirage-net.sh` | dom0: install, switch, status, logs, rollback; a trial that rolls back by itself (try, keep, extend), test, evidence for the build qube | new |
| `test-virtio/`, `scripts/` | QEMU test harness (solo5 virtio target, QEMU's emulated 82576 "igb") | new, except router mode's client link in `test-virtio/unikernel.ml` (from `unikernel/clients.ml`, BSD-2) |
| `docs/audit-2026-12-14/` | the code reviews' notes | |

## How it boots

PCI passthrough needs an HVM qube, but a solo5-xen unikernel is a PVH
image, and Qubes boots an HVM's kernel through QEMU in the stubdomain:
the stubdomain mounts the kernel directory's `modules.img` and runs QEMU with
`-kernel vmlinuz -initrd initramfs -append <kernelopts>` (only when
kernelopts is non-empty). So:

- `vmlinuz` = `hvmboot`: a Linux-boot-protocol image (2.03, "low kernel" at
  0x10000). Its 16-bit part masks both PICs and enters 32-bit protected mode;
  its C part masks every I/O APIC entry, checks the initrd is an ELF64 with a
  Xen `PHYS32_ENTRY` note, copies the PT_LOAD segments (≥ 1 MB, not over
  itself or the initrd), and jumps to the entry with multiboot magic in
  `eax` and a multiboot info (command line) in `ebx`. It prints `hvmboot:`
  lines to COM1 and port 0xe9 (`xl dmesg`).
- `initramfs` = the unikernel (`unikernel/dist/qubes-net.xen`).
- The NIC's BAR sits in the PCI hole below 4 GB. solo5-xen identity-maps
  0–5 GB at boot (`pagetable_init` in `bindings/xen/platform.c`), with its
  page tables below 1 MB where nothing is mapped, so the driver does not
  touch them: it checks the BAR is below 4 GB and uses solo5's mapping.
  That mapping is cacheable in the guest, and Xen gives passthrough MMIO the
  UC type in its EPT, which wins (not checked on hardware). solo5-virtio,
  used by the QEMU tests, maps only 1 GB, so there the driver adds an
  uncached mapping itself (`igc_stubs.c: caml_igc_map_mmio`). **The Xen
  branch of that function is not exercised by any test**: under QEMU the Xen
  image stops in `hypercall_init`, before the driver runs.

## Memory

| | MB |
|---|---|
| unikernel (guest) | 48 (`LQ_MIRAGE_NET_MEM`; 64 until the hardware trials) |
| stubdomain | 96 (`LQ_MIRAGE_NET_STUBDOM_MEM`, set by `install` as the qube's `stubdom_mem`; `default`: libxl's 128) |
| VGA | 0 (`video-model none`) |
| **total** | **about 144**, against about 528 for core-net today (384 + 128 + 16 VGA) |

Qubes' own accounting asks for 16 MB more for video for every HVM it
starts (`qubes/vm/qubesvm.py`), `video-model none` or not; what libxl then
gives the stubdomain for it was not measured.

On the hardware, with the first defaults (OCaml's space_overhead 120, a
16384-entry NAT table), the heap's peak grew with each burst of torrent
traffic (OCaml's heap to 29 MB, 51 of a 64 MB guest's 58.4 MB arena in
use) and stayed there; with `--gc-space-overhead=80 --nat-table-size=8192`
it stayed at 14 MB (23 MB in use) through more traffic and a night
(*First runs*, sixth trial), and a 48 MB guest settled at 48% free
(seventh). Those are now the defaults. The 32 MB recommended for
qubes-mirage-firewall was not reliable on the same machine: random
failures there went away at 64 MB. Its memory check, read in the code and
not measured, explains how a small guest gets stuck: on every packet it
reads free memory with `Xen_os.Memory.stat`, whose `mallinfo()` walks
every chunk of malloc's arena (each frame buffer and each OCaml heap pool
is one), and at or below 20% free it forces a full collection for that
packet and drops it if that frees too little (`Qubes.Misc.check_memory`,
mirage-qubes; `dispatcher.ml`). Once OCaml holds its peak, collections
free little, so after one burst past 80% use it may collect and drop on
every packet. Not reported upstream.

Under QEMU the OCaml heap stays near 2 MB; the NIC's rings and buffers
(about 2.5 MB) are allocated outside it. The rest is bounded by: the NAT
table (`netcore/nat_table.ml`; `--nat-table-size`, default 8192: 6144 TCP,
2048 UDP and 128 ICMP entries, two per connection, 1.4 MB when full); the
fragments that wait for the rest of their packet
(`netcore/fragment_cache.ml`: 64 packets and 256 KB per link, 1 MB in all,
counted with what it takes to keep each of them, for 10 seconds; and none
while the memory guard below drops traffic); the ARP cache
(`netcore/neighbours.ml`: 1024 hosts of the LAN, about 350 KB); at most
1024 frames from the
uplink in flight, 64 packets waiting for ARP (so at most 64 lookups of
addresses that have not answered before), 16 echo replies, and 256 frames
waiting on each client's ring. Each frame from a client is handled on its own thread
(`netcore/client_frames.ml`; netback 2.1.9 would wait for it, see
`unikernel/clients.ml`), held only while it waits for ARP, a TX
descriptor, a `dsthost=` lookup or room in the client's own ring (an ARP
reply to it); a frame that waits can be overtaken by the client's later
ones, as with netback 2.1.6 (qubes-mirage-firewall, built with 2.1.8 or
later, waits for each). At most 256 of one client's frames wait at once,
more than the 64 ARP and 64 TX-descriptor waits together: past that they
are dropped (`client_busy_drops`). A frame can be up to 64 KB, so a
hostile client with a `dsthost=` rule and a silent resolver can hold about
16 MB this way, until the memory guard below drops traffic. A client
sending faster than the wire is held in its own ring: while fewer than 64
of the NIC's 255 TX descriptors are free (kept for the netvm's own frames
and for frames that waited for ARP), the netback waits, for up to 100 ms,
before it hands on the client's next IPv4 frame, and answers its TX
requests only then, so the client's netfront stops its queue (`tx_holds`
and `tx_hold_timeouts` in `liteqube.NetStatus`; the router suite floods
with the NIC paused). Without that wait, frames past the TX ring and its
64 waiters, which every client and the netvm itself share, were dropped
(R1 of the review below). Room is not handed out in turn: by reading the
code and in simulations (not run), one client uploading flat out can take
most of what the NIC frees while another client's frames, its TCP
acknowledgements too, wait up to 100 ms each, and a frame whose wait
times out is written below the reserve (driver-1 in the audit notes,
open: to be measured on Xen). A qrexec
message is at most 64 KiB (its length is checked before it is read); calls
come from dom0 only, and the rings of this qube's own calls are 1 and 2
KiB, inside the one page it shares; a call's vchan that its peer keeps
mapped is not freed (*Audit*, left open).

The memory guard (`unikernel/memory_pressure.ml`, from
qubes-mirage-firewall) measures free memory as the part of the guest's
heap that malloc has not handed out. At or below 25% free it forces a full
collection, and a compaction if that is not enough, and returns freed memory
to malloc; below 20% free after them, all traffic is dropped until later ones
free more. The firewall's version, as first built here, forced one every 256 packets while at or
below 25%, and on the hardware (see *First runs*) the heap sat at exactly
25% for hours, so the collections never stopped, a cost in CPU and in
frames missed (how much of the 68 to 72% of the vCPU then is not known;
most of it was still there without them). Now
(`unikernel/memory_policy.ml`, pure, with its own test) a collection is
forced at most once every 5 s (a collection that frees less than a point
doubles the wait, up to 60 s, until one frees more or memory is above
25% again: with the NAT table full, free memory stayed at 16% for hours
and every collection freed nothing), once a second while critical; below 20%
free, even before any collection, one is forced at once, at most every 100
ms, and traffic is dropped until one has freed enough (the 5 s limit let the
third trial run out of memory, see *First runs*).

While memory is critical no frame gets a buffer: the card's driver and each
client's netback ask the guard before they copy one, and drop it
(`rx_oom_drops`, `client_oom_drops`; a client's requests are answered
`ERROR`, as Linux's netback answers when it has no memory). Before, each was
copied and dropped by the router, and those copies used up what was left
between two forced collections. In a program that fills the heap of a 48 MB
guest (ocaml-solo5's allocator) with blocks of eight kinds, at 35 and at 200
frames a millisecond, 2 of 16 runs survived with that and the limit of 12%
free that stood here before, 6 with 20%, 14 with 12% and no copies, and all
16 with 20% and no copies, the least free 15.7%. A frame from the card whose
buffer cannot be allocated all the same is dropped as well, and the guard
looked at at most every 100 ms, instead of ending the unikernel.

OCaml 5 keeps the heap space a collection frees for its own reuse, and what
it keeps is not free here: on the hardware its heap halved (2.9 to 1.6
million words) while free memory stayed at 16%. Only `Gc.compact` gives it
back. Without one, a heap that had once grown until less than 12% was left
(the limit then) had every packet dropped from then on, though it was all but empty again,
until the qube was restarted. So where a collection leaves 25% or less free,
a compaction follows, at most once a second. After a forced collection of
either kind OCaml's own collector rests until the program has allocated
several times the heap, and in qubes-mirage-tor memory ran out meanwhile;
`unikernel/forced_gc.ml` uses that rest up at once, by allocations that are
only made to be counted. With ocaml-solo5's allocator over the heap of a 48
MB guest, filled with small blocks down to about 13% free and let go: before,
at most 9% of the packets passed from then on; now all of them do 0.1 s
later, with over 80% free. With 24 MB of small blocks in use a forced
collection takes 15 ms on a developer's machine and a compaction 22 ms.
Neither has run on Xen yet as it is now.

`liteqube.NetStatus` shows their count, how many with a compaction, their
total time and the last one's free memory before and after (`gc=[...]`);
`ocaml=[...]`, OCaml's own collections since boot and the words allocated, in millions (minor,
promoted, major; and the heap's size); `arena_mb` and `free_mb` inside it, malloc's arena (OCaml's heap, its
minor heap and every Cstruct buffer) and what is free in it;
`nat=NAT{tcp:N/MAX udp:N/MAX icmp:N/MAX}`, the NAT table's entries in
use. `--gc-space-overhead=N` (default 80 here, OCaml's own
120) trades collector work for a lower peak. `--alloc-profile=RATE` (1e-5 is light)
samples OCaml's allocations (`Gc.Memprof`, `netcore/alloc_prof.ml`) and
adds `alloc=[samples=N words~W sites=[...] owners=[...]]`: the top
allocation sites, and the first frame outside Lwt and the standard
library of each. EXPERIMENTAL: on Xen, the 100 ms path and
`rx_oom_drops` held a night of torrents (no frame dropped for lack of
memory, up to 35000 frames a second in; 82 falls to 12% free, each back
to 16% within about a second); the backoff, `arena_mb`, `--alloc-profile`
and `--gc-space-overhead=80` ran in the fifth to seventh trials. The
CPU cost of the more frequent major collections at space_overhead 80 is
not measured.

## Build

Unprivileged (no sudo), with the toolchain that
[qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor)'s
`scripts/bootstrap-toolchain.sh` and `scripts/build-libseccomp.sh` set up:
opam 2.4.1, a switch `mtor` with OCaml 5.3.0 on a pinned opam-repository,
gmp and libseccomp in `~/.local`. `scripts/env.sh` selects that switch;
edit it for another. Built with mirage 4.10.1 and solo5 0.9.3. The
netback is mirage-net-xen 2.1.9, with mirage-xen 9.0.1: newer than that
opam-repository commit, so `unikernel/config.ml` pins both to their
release tags' commits and `make lock` takes them from there (nothing else
changes in the lock; the switch is not touched). `unikernel/Makefile.user`
patches the pulled sources before every build (once, then checked; the
build stops if a patch neither applies nor is applied):
`patches/mirage-net-xen-2.1.9-client-gso.patch` (GSO from clients),
`patches/mirage-net-xen-2.1.9-close.patch` (the netback stops when a
client closes while a frame's callback sleeps, and passes a cancel on),
`patches/mirage-net-xen-2.1.9-unanswered.patch` (every TX request the
netback takes is answered while the device is open, so a malformed one no
longer costs the client a ring slot for good),
`patches/mirage-net-xen-2.1.9-rx-wake.patch` (a writer waiting for a
client's receive requests is woken when the listen loop banks them, and
when the client closes),
`patches/mirage-net-xen-2.1.9-gso-size.patch` (a coalesced frame's GSO
descriptor carries its segments' size; one reused scratch for large
frames), `patches/mirage-net-xen-2.1.9-copy-batch.patch` (a frame's grant
copies in one hypercall), `patches/mirage-net-xen-2.1.9-mtu-range.patch`
(a client's MTU only in 576..65535),
`patches/mirage-net-xen-2.1.9-write-now.patch` (a frame that can go out at
once does, without Lwt), `patches/mirage-net-xen-2.1.9-again.patch` (a
vif whose client closes and comes back is connected again, no wait
outlives the vif, and our close does not wait for a client that stays
connected), `patches/mirage-net-xen-2.1.9-accept.patch` (a client's frame is
copied only if there is memory for it, else answered `ERROR`),
`patches/mirage-net-xen-2.1.9-log-limit.patch` (what a client can cause
with every frame is logged the first, the tenth, the hundredth time and so
on, not each time), `patches/mirage-net-xen-2.1.9-refused.patch` (a state
that XenStore refuses to write ends the attempt, and the next one answers a
client's close that was not answered),
`patches/mirage-net-xen-2.1.9-no-pages.patch` (a frame of several slots is
copied through two pages if there is no memory for its own 18),
`patches/mirage-xen-9.0.1-sleepers.patch` (new sleeps armed on every
main-loop iteration), `patches/mirage-xen-9.0.1-copy-batch.patch`
(`Xen.Import.copy_batch`: up to 32 grant copies in one GNTTABOP_copy
hypercall, a status each), `patches/mirage-xen-9.0.1-end-access.patch`
(the end of a grant does not wait in a loop for a peer that has just taken
the page), `patches/shared-memory-ring-3.2.1-indices.patch`
(ring indices bounded and wrapped),
`patches/shared-memory-ring-3.2.1-take-requests.patch` (requests taken
without re-arming req_event),
`patches/shared-memory-ring-3.2.1-attach.patch` (a ring that a back end has
served before is taken over where that one stopped),
`patches/xenstore-2.4.0-watch-events.patch` (a delivered watch event is
forgotten; a client can cause as many as it likes),
`patches/xenstore-2.4.0-transaction.patch` (a transaction whose body fails is
ended: xenstored keeps an open one, and allows a guest ten) and
`patches/vchan-6.0.2-closed-end.patch` (an end of a vchan that has been
closed is not touched again);
`test-virtio/Makefile.user` applies
`patches/mirage-solo5-0.10.0-sleepers.patch`, the main-loop fix, to the
test image. Each patch's header says why. The lists are in
`scripts/prepare-build.sh`, which both `Makefile.user`s call and which
applies each library's patches with no fuzz (`scripts/patch-duniverse.sh`)
and, on every build, checks the hashes of the patches and of the files they
changed, kept in the library's `.core-net-u-patches`: a library or a patch
changed since stops the build with a message
(`scripts/test-patch-duniverse.sh` tests it);
`scripts/build.sh unikernel` (or `test-virtio`) prepares the tree and runs
dune, without make.

```sh
. scripts/env.sh
R='--extra-repos=opam-overlays:https://github.com/dune-universe/opam-overlays.git#3320932b74afc1d049ceeaf60dfe501d664bb143,mirage-overlays:https://github.com/dune-universe/mirage-opam-overlays.git#797cb363df3ff763c43c8fbec5cd44de2878757e'
(cd unikernel && mirage configure -t xen "$R" && make lock &&
   opam install --no-depexts -y ./mirage/qubes-net-xen.opam --deps-only && make pull)
(cd test-virtio && mirage configure -t virtio "$R" && make lock &&
   opam install --no-depexts -y ./mirage/igc-test-virtio.opam --deps-only && make pull)
scripts/test-all.sh          # builds unikernel/, test-virtio/ and hvmboot/, then every QEMU test
make -C hvmboot kernel-dir   # hvmboot/kernel/: vmlinuz, initramfs, modules.img, SHA256SUMS
```

Do not change a file of `hvmboot/kernel/` by hand: the qube boots the copies
inside `modules.img`. `hvmboot/check-kernel-dir.sh DIR` says whether a
directory is one whole (`kernel-dir` runs it).

`scripts/loader-clears-bss.sh` corrects the linker script of solo5 before
0.13.1, whose `.bss` segment has no flags: Xen's loader does not clear such a
segment. `hvmboot`'s loader does, so the qube never depended on it; a build
and `kernel-dir` still fail for an image that has one.

`scripts/solo5-fninit.sh` corrects solo5's start code, which initialises SSE
but not the x87 unit. Xen 4.22, which Qubes 4.4 has, starts a qube with that
unit's registers marked as full: without the added `fninit` the image stops
within a second with "Solo5: trap: type=#MF". Xen 4.19 (Qubes 4.3) marks them
as empty, which hid it. A build and `kernel-dir` fail for an image without it.
QEMU's own processor does not notice such a fault; to run an image's start
code on the real one, from both of Xen's states:
`cc -O1 -o t scripts/solo5-fninit-test.c && ./t unikernel/dist/qubes-net.xen`.

Never run `make depend` and never omit `--no-depexts`: opam's depext step
runs `sudo dnf`. `make build` in `unikernel/` alone gives
`dist/qubes-net.xen`. The tests also need QEMU 8.0 or later (for
`-device igb`; tested with 10.2), Python 3 and socat; `kernel-dir` needs
`mkfs.ext4` with `-d` (e2fsprogs; `MKFS_EXT4=` if it is not in `/usr/sbin`).

The image's debug information names the directory it was built in (the
C stubs' compilation directories under `unikernel/_build/solo5`), so the
same commit built in two checkouts gives two images whose sha256
differs, and copies stripped of it (`strip -o`) that are identical. To
check a build against an image built elsewhere, compare the sha256 of
stripped copies.

## Try it in dom0 (first run on real Qubes 2026-12-17)

This trusts the qube that built it (`BUILDQUBE` below) with dom0: the
script, the kernel files and `SHA256SUMS` all come from it, so the
checksums `install` computes in dom0 only catch a broken copy. Build in a
qube you would trust with dom0. The path in the first line is where this
repository was cloned; `install BUILDQUBE DIR` takes another kernel
directory.

```sh
# dom0
qvm-run --pass-io BUILDQUBE 'cat /home/user/devel/qubes-mirage-net/liteqube/lq-mirage-net.sh' > lq-mirage-net.sh
chmod +x lq-mirage-net.sh
./lq-mirage-net.sh check            # read-only; note the candidate NIC line
./lq-mirage-net.sh install BUILDQUBE
./lq-mirage-net.sh switch           # asks first; core-net keeps its NIC assignment;
                                    # clients move only once core-net-u reports a link
                                    # and an address (90 s, LQ_MIRAGE_NET_WAIT), else rollback
                                    # (switch DEV: the NIC as qvm-pci list names it)
./lq-mirage-net.sh status           # liteqube.NetStatus (10 s and 4 KB at most, each line
                                    # marked as core-net-u's); never starts core-net-u
./lq-mirage-net.sh logs             # the ends of its logs, cut short, its lines indented
./lq-mirage-net.sh guard on         # optional: started again after a crash (below)
./lq-mirage-net.sh rollback         # back to core-net; core-net-u and its policy stay
./lq-mirage-net.sh uninstall        # after that: remove the qube, its kernel, its policy
                                    # and the saved state; asks first (--yes: does not)
```

### A trial: test a build, and come back by itself

`try` is `switch` with a way back that does not depend on you, followed
by a test. Use it for each new build:

```sh
# dom0
./lq-mirage-net.sh try BUILDQUBE    # install from BUILDQUBE, ask, switch, test;
                                    # back to core-net in 15 min (LQ_MIRAGE_NET_TRIAL)
./lq-mirage-net.sh status           # the trial's end, then NetStatus
./lq-mirage-net.sh test             # the checks again
./lq-mirage-net.sh extend 30m       # more time (no DURATION: the trial's own length again)
./lq-mirage-net.sh keep             # or: rollback. keep makes the switch for good
./lq-mirage-net.sh report           # the evidence not sent yet -> BUILDQUBE:~/QubesIncoming/dom0/
```

How it differs from `switch`:

- **Autostart stays on core-net.** After a restart of dom0, a hang
  included, core-net autostarts as before. The qubes the trial moved
  still name core-net-u as their netvm, until `rollback` moves them back.
  `status` and `check` say so (the trial's marker holds the boot it ran
  in), and `try` and `keep` refuse until then. One exception: Qubes starts
  a qube's netvm with it, so a qube that autostarts and reaches the
  network through a moved one (an AppVM on fw-net, say; liteqube's own
  autostart qubes have no netvm) starts core-net-u at boot, and core-net-u
  and core-net then race for the NIC. If core-net-u wins, the build under
  test carries the network with no watcher and no time limit (`status`
  says so). After a restart mid-trial, run `rollback` first.
- **A watcher rolls back when the time is up, or when core-net-u
  stops** (seen halted twice, 5 s apart, and still halted once the
  watcher has the lock; a qubesd that does not answer, as while a dom0
  update restarts it, is not a stop). It is started before the first
  client is disconnected, and `try` does not switch if it does not
  start. It runs in a session of its own, from a copy of the script in
  `/var/lib/qubes/lq-mirage-net/`, logging to `watch.log` there, so
  Ctrl-C, a closed terminal or a new copy of the script do not stop it.
  It rolls back with sudo and no terminal: if sudo asks for a password
  there, it does not start (`try` shows its log, and does not switch).
  Qubes sets up dom0's user with sudo that asks for none. If it ends
  before its trial does (a signal other than KILL, an error), it tells
  the desktop that nothing will roll back by itself; a kill -9 tells
  no one.
  It counts `/proc/uptime` seconds, because dom0's clock is set from
  core-tor, which is behind this network. It acts only for its own trial
  (a token), and waits for any command under way. `test` is one: it
  holds the lock while it runs (up to the probe's limit; Ctrl-C ends it
  at once), so core-net-u stopping during a `test` is rolled back when
  `test` ends. A `test` suspended with Ctrl-Z holds the lock until it is
  resumed or killed, and no rollback happens meanwhile, not even when
  the time is up. If its rollback fails, the watcher tries twice more,
  `LQ_MIRAGE_NET_RETRY` (60) seconds apart, letting go of the lock in
  between; an `extend` in between, or core-net-u running again after an
  attempt that moved no qube, ends the retries. It says on dom0's desktop
  (`notify-send`) how each attempt went (back on core-net; could not
  start, no qube moved; or FAILED), and `status` shows a rollback that is
  under way or failed, from `watch.log`. `keep` and `rollback` end the
  trial, and the watcher ends by itself. During a trial `install` is
  refused (`keep` would then make an untested build the one that
  autostarts), and `keep` and `extend` refuse a switch that did not
  finish (`try` killed half-way: `rollback`). `extend` starts a new
  watcher, if the last one is gone, before it moves the trial's end.
- **It tests, and a failed test rolls back at once**
  (`LQ_MIRAGE_NET_ON_FAIL=stay` keeps it up until the time is up).
  `test` prints one line per check:
  - liteqube.NetStatus: link and address. A WARN for each counter that
    should stay 0 and is not (`bad_checksum`, `client_tx_null`,
    `tx_hold_timeouts`, `tx_stalls` and the like), and for less than 20%
    memory free.
  - The unikernel's console since its last boot: any `[ERROR]` line (a NIC
    that stood still writes one, see `igc/watchdog.ml` below) or solo5
    abort or trap fails; warnings are counted, the most frequent shown.
  - IOMMU (DMA) faults that `xl dmesg` reports for the NIC since the trial
    started: fault lines not among those saved when it started, so old
    ones that Xen's console ring has dropped since do not hide new ones.
    A new fault whose line is the same as one of those saved, and that has
    since dropped out of the ring, is missed. `iommu=debug`'s map and unmap
    lines are not faults, nor is the first line of `xl dmesg` (once the
    ring has wrapped, the tail of an older line).
  - The mirage firewalls restarted after the move: one that did not start
    again fails, and one that runs but was not restarted.
  - A probe: a disposable, `lq-mirage-net-probe`, from the default
    disposable template (`qubes-prefs default_dispvm`;
    `LQ_MIRAGE_NET_PROBE=NAME` for another, `none` for no probe; a Whonix
    one, or a qube that is not a disposable template, is skipped),
    connected straight to core-net-u, so it is a Linux netfront client.
    It is made with no netvm, started, and then connected: Qubes starts a
    halted netvm with a qube that uses it, but will not connect a running
    qube to a halted one, so the probe never starts core-net-u (a crash
    just before would be hidden). It resolves `LQ_MIRAGE_NET_PROBE_HOST`
    (`www.qubes-os.org`), connects to its port 443, and with curl fetches
    it over HTTPS; a TCP connection whose HTTPS fetch fails points at MTU,
    checksums or offloads. It may take `LQ_MIRAGE_NET_PROBE_TIME` (300)
    seconds, a wedged one included. `LQ_MIRAGE_NET_PROBE_URL` adds a
    download and its speed (330 s more, and a download cut by the limit
    is a WARN). With `LQ_MIRAGE_NET_KILL_TEST=1` the probe then sends UDP
    to its gateway and is killed while it sends, and core-net-u must
    still answer: the netback's path for a client that goes away
    mid-transmit. The probe is removed after, and Ctrl-C ends it at once.
    A qube of that name that the script did not create is left alone. One
    it was creating when stopped (Ctrl-C in `qvm-create`, which makes the
    qube first and sets its properties after) is a disposable made while
    `probe-creating` in `/var/lib/qubes/lq-mirage-net/` named it, and is
    taken as its own.

  Not tested by `test`: a link flap (pull the cable for 10 s, then
  `link_flaps`), sustained load, core-net-u's other clients (in liteqube,
  fw-net, a mirage frontend, not a Linux one), Windows clients, suspend
  (see *Suspend*).
- **Evidence first.** Every rollback first saves NetStatus (gone once
  core-net-u stops), the console since its boot, the stubdomain's log and
  `xl dmesg` under `/var/lib/qubes/lq-mirage-net/reports/` (the last 10
  are kept). `collect` saves them at any time, and `report [QUBE]` sends
  with `qvm-copy-to-vm` those it has not sent to that qube before, one
  directory at a time, by default to the qube the last `install` came
  from. The qube refuses a file it has, and stops there, keeping what it
  unpacked: if a copy is cut, `report` names the directory to remove in
  the qube before the next `report`.
- **A rollback that cannot begin moves no qube.** If qubesd does not
  answer (`qvm-ls` fails, which must not read as "no qube uses
  core-net-u"), or not about every qube (see *Questions that fail*), or
  the list of qubes to move cannot be saved, `rollback` stops (status 3)
  before it moves any.

The probe, its kill test and the watcher have, like the rest of the
script, run only against the fake dom0 tools.

`switch` moves only the Ethernet NIC. It finds it by PCI id (lspci), so
both Qubes R4.2's device names (`dom0:57_00.0`) and R4.3's, which name a
device behind a PCIe bridge by its path (`dom0:00_1c.4-00_00.0`), work; on
R4.3 the R4.2 form is taken for the path form. It shuts core-net down, so
WiFi (if core-net holds it) is unused while core-net-u runs. The clients
have no network from the first disconnect until they are connected to
core-net-u: core-net's shutdown (`qvm-shutdown --wait`, up to its 60 s
timeout), core-net-u's start (cut after `LQ_MIRAGE_NET_START_TIME`, 180
s: `qvm-start` has no limit of its own), then up to `LQ_MIRAGE_NET_WAIT`
plus about 13 s for a link and an address. On a failure, Ctrl-C or a
closed terminal it rolls back, which adds core-net-u's shutdown (again up
to 60 s; killed if it does not shut down, since it holds the NIC) and
core-net's boot. Only the `qvm-start` client is cut: qubesd may go on
starting core-net-u. The rollback shuts it down if it is up by then; if
it comes up only later (Qubes shows a qube as halted until its domain is
created), core-net's start fails on the NIC, and the rollback then kills
core-net-u and starts core-net once more. If the switch stopped while
core-net was going down (a Ctrl-C then, or `qvm-shutdown` giving up), the
rollback first waits for core-net to halt (`qvm-shutdown --timeout`
`LQ_MIRAGE_NET_HALT_TIME`, 60 s, then killed), and starts it only then:
Qubes counts a qube that is going down as running, so `qvm-start
--skip-if-running` would leave it to halt under its clients. It does not
stop a core-net that serves a running qube (one started on it during
`switch`'s prompt makes qubesd refuse the shutdown, so core-net never went
down; or core-net was put back by hand after a rollback that died), or that
may serve one: if qubesd does not say, that attempt of the rollback ends
there. It assigns the NIC with `no-strict-reset=true`, as
liteqube does for core-net (`LQ_NET_NO_STRICT_RESET=False` to require a
reset). Once core-net-u has started, it turns ASPM L1.2 off on the NIC's
PCIe link, through dom0 Linux's `/sys/bus/pci/devices/<NIC>/link/l1_2_aspm`
(the I226 drops frames while its link wakes from L1.2; see "First runs on
real hardware"). It writes 1, then 0, every time: the file shows the
kernel's view, and when a qube that had the NIC stops, pciback restores
the NIC's config from its boot-time copy (L1.2 on) while the file still
reads 0, so a 0 alone would write nothing. A dom0 restart undoes it, and
core-net-u then autostarts without the script, so `switch` and `try` also
put a drop-in in `/etc/systemd/system/qubes-vm@core-net-u.service.d/`
that does the same once core-net-u has started at boot; `rollback`
removes it, and leaves L1.2 off until dom0 restarts (that helps a Linux
core-net too). `lq-mirage-net.sh aspm` does it by hand (core-net-u started
by hand after a dom0 restart). `LQ_MIRAGE_NET_ASPM=keep` leaves the link
alone; a dom0 without that file (`pcie_aspm=off`, or firmware keeping
ASPM control) only gets a warning; `check` shows the setting and the
drop-in. Last, it turns core-net's autostart off and then core-net-u's on
(in between, neither autostarts); if either fails, it rolls back too. A
rollback that `switch` starts, and `rollback` itself, ignore Ctrl-C and a
closed terminal (bash ignores Ctrl-\ as well: it ends only the command
running at that moment; `kill -KILL` stops the script). `rollback` moves back the
qubes that use core-net-u, and those a switch that did not finish had
moved, unless their netvm was set to something else since; it turns
core-net-u's autostart off and core-net's on. `switch` and `try`, after
the move, and `rollback`, as its last step, restart each
qube they moved that is a running mirage firewall (`provides_network`,
"mirage" in its kernel's name): on the hardware, fw-net's uplink
(a qubes-mirage-firewall) stayed dead after the way back until it was
restarted. The qubes behind it are without network for that while, and
Qubes connects them again once it is up; `LQ_MIRAGE_NET_RESTART_FW=none`
leaves it. One that does not start again changes nothing for the qubes
that were moved: `rollback` says how to start it, `switch` also names it in
its last line and exits 1, and in a trial it is a failed test. One
that an interruption or a failure left halted is noted in
`/var/lib/qubes/lq-mirage-net/fw-down`, and the next `rollback` (or
`switch`) starts it; started by hand, it goes off that list as soon as
`test`, `switch`, `try` or `rollback` sees it running. A running one whose
netvm was changed is noted in `fw-restart`, beside it, until it has been
restarted, by the script or by hand, or dom0 has. If an attempt of the
rollback fails, the script is killed, the firewall will not shut down, or
qubesd does not say whether it runs, the next attempt or command restarts it,
and `switch`'s last lines, `test` and the notice of a trial's watcher name it
until then. A
rollback that `switch` or `try` starts and that fails (qubesd does not
answer, or core-net does not start) is tried 5 times, 15 s apart; if none
goes through, the last lines name the qubes that may have no netvm (or say
that all are back, and a later step failed) and the command to run. A
`switch` that did not finish leaves its list (in
`/var/lib/qubes/lq-mirage-net`), and `switch` refuses until `rollback` has run. The NIC stays assigned to core-net-u as
well (it can only start while core-net is down), so remove that assignment
with `qvm-pci` before deleting core-net-u.

**Questions that fail.** What the script decides rests on qubesd's
answers, and dom0 restarts qubesd in an update. A question that fails is
asked again, up to 3 times, a second apart, and is never taken for a "no".
`qvm-ls` hides one: for a qube that qubesd says nothing about it prints
`-`, as for "none", and exits 0. The script tells the two apart
(`provides_network` is True or False in every answer), and asks for a netvm
or a kernel that alone is missing by itself. Without an answer about every
qube, `switch` and `try` switch nothing, `uninstall` removes nothing and
`rollback` moves no qube (status 3); without one about core-net-u, `keep`
and `extend` leave the trial as it is, and `install` leaves the qube. Each
says in one line what is not known, names the qubes, and ends with the
command to type. `switch` and `try` look at core-net's qubes again once
"Proceed?" is answered: if they are not the ones shown, nothing is switched,
and the line names both. A qube that never gets an answer (`qvm-prefs NAME`
tells more) must be repaired or removed first: until then nothing is
switched, and no rollback goes through.

**Suspend.** The unikernel cannot suspend itself, and when dom0 suspends,
qubesd's hook (`qubes-suspend.service`) suspends or pauses every running
qube. So `switch`, `try` and `keep` write
`/etc/systemd/system/lq-mirage-net-suspend.service`, in `sleep.target`
and ordered before qubesd's: its start, before dom0 suspends, halts
core-net-u (forced, so the qubes behind it keep it as their netvm); its
stop, after resume, starts core-net-u again (up to 3 tries), turns L1.2
off again (the qube's stop has given the NIC back its boot-time config,
and dom0's suspend may too) and restarts the mirage firewalls it serves,
as after `rollback`. That it runs after qubesd has resumed the other
qubes rests on systemd stopping the two units in the reverse of their
start order: not yet seen on the hardware. Only a core-net-u that was
running is started again, and not while core-net runs. If qubesd does not
say whether it runs, it is halted and noted all the same; one that would
not halt, and so kept the NIC through the suspend, is restarted after it.
During a trial,
a suspend rolls back to core-net first; the hook then stays, doing
nothing, and `check` says so. The hook waits at most 60 s
(`LQ_MIRAGE_NET_HOOK_LOCK_WAIT`) for another lq-mirage-net command, then
goes on without the lock. The unit runs the copy of the script in
`/var/lib/qubes/lq-mirage-net` (`install` refreshes it) with the
settings that matter there (the qubes' names, the state and systemd
directories, ASPM, the firewall restart, the halt and start times);
others take their defaults. `check` shows it, `rollback` removes it, and
`LQ_MIRAGE_NET_SUSPEND=none` writes none. The qubes behind core-net-u
are without network from the suspend until it is up again.
EXPERIMENTAL: never run under real systemd. Before relying on it:
`systemctl cat qubes-suspend.service` (the unit it is ordered before),
`systemd-analyze verify /etc/systemd/system/lq-mirage-net-suspend.service`,
then one deliberate suspend, and `journalctl -b -u lq-mirage-net-suspend
-u qubes-suspend` for the order.

**Recovery after a crash.** Off by default. `lq-mirage-net.sh guard on`,
once core-net-u has been kept (or switched to), writes and starts
`/etc/systemd/system/lq-mirage-net-guard.service`, which runs as your own
user and asks core-net-u for its status every 30 s. If core-net-u crashes,
or gives no answer five times in a row (about a minute and a half), the
guard saves the evidence (as `collect` does), starts it again, turns ASPM
L1.2 off again, restarts the mirage firewalls behind it, and tells the
desktop. If it does not come back, crashes again within 10 minutes, or for
a fourth time in 24 hours, the guard goes back to core-net as `rollback`
does (at most three attempts), and that turns the guard off: it cannot go
round in circles. `guard off`, `rollback` and `uninstall` remove it, and
`status` and `guard status` show it.

It leaves core-net-u alone when somebody meant it to stop. qubesd tells the
guard of every `qvm-shutdown` before it begins, dom0's own shutdown
included, and the guard then does nothing until core-net-u has been started
again. A `qvm-kill` is told to nobody, so after a stop the guard acts only
if there is a mark of a crash: the unikernel's abort, trap or non-zero exit
on its console, or Xen's line about that domain. Without one it only says
on the desktop that core-net-u has stopped. It also does nothing in a trial
(the trial's watcher does that), during a suspend, while another
lq-mirage-net command runs (it waits, then looks again), while core-net
runs, or when qubesd gives no answer. It does not notice a core-net-u that
answers but carries no traffic, nor one that failed to start with dom0.
EXPERIMENTAL: tested against stand-in dom0 tools only, never run under a
real qubesd. `journalctl -u lq-mirage-net-guard` shows what it does.

Running `install` again, with a new build, updates core-net-u's kernel,
memory and vcpus but keeps its kernelopts and autostart;
`LQ_MIRAGE_NET_KERNELOPTS=...` (not empty) sets kernelopts.

**The network's name, and Tor's state.** Without `--net-name`, core-net-u
sends core-tor no `liteqube.TorSetAP`, and Tor goes on with its state as it
is (core-tor's `rc.local` starts it). With `--net-name=NAME` it sends
`liteqube.TorSetAP+NAME` at each connection, and when dom0 asks with
`liteqube.WifiRequestAP` (core-net sends it when core-tor asks too: see
the policy below). liteqube's core-tor stops Tor and deletes its state
(`/var/lib/tor`: guards, cached directory) whenever NAME differs from the
name it has stored in `/rw/config/tor/ap`. It was meant to keep a copy per
name, but liteqube's save step never runs: its shutdown unit runs
`liteqube.SetAP`, which does not exist, and no caller sends the empty name
that saves. So give the stored name; liteqube's wired core-net stores its
interface (`eth0`, `ens6`):

```sh
# dom0; starts core-tor if it is halted. --no-gui: core-tor has no GUI
# session to wait for. head -c 64: the name is core-tor's text
LQ_MIRAGE_NET_NAME=$(qvm-run --no-gui -u root --pass-io core-tor 'cat /rw/config/tor/ap' < /dev/null | head -c 64) \
    ./lq-mirage-net.sh install BUILDQUBE
```

That puts `--net-name=NAME` in kernelopts, in place of any there (a name
that is not 1 to 31 of `A-Z a-z 0-9 _ - .`, or that is `.` or `..`, is refused,
shown without its control characters). dom0's popups then show NAME too ("Connected to
eth0"; without `--net-name`, "Connected to Ethernet").

`install` also writes the qrexec policy for core-net-u's connection
notifications (see [What it does](#what-it-does)),
`/etc/qubes/policy.d/30-lq-mirage-net.policy`. It shows the file first,
checks it with `qubes-policy-lint` (R4.2 and R4.3 have it), and renames it
into place, since a policy file that does not parse makes dom0 deny every
qrexec call. The rules: `liteqube.SignalWifi`
and `liteqube.Error` to dom0; `liteqube.TorSetAP` to core-tor
(`LQ_MIRAGE_NET_TOR`; it must match `--tor-qube`), without starting it;
`TorSetAP` to dom0 or any other qube denied without a popup. If that file
cannot be written, an earlier one stays in force; with none, dom0 refuses
the notifications, each refusal with a popup (`SignalWifi` and `Error` the
first time only, `TorSetAP` every time), and `--notify=false` stops them. While switched,
`30-lq-mirage-net-switched.policy` refuses core-tor's
`liteqube.WifiRequestAP`, which names core-net, without a popup (core-tor
here is `LQ_MIRAGE_NET_TOR` too): otherwise core-tor's boot would try to
start core-net, which cannot have the NIC while core-net-u runs. It is not
sent to core-net-u instead, because core-net-u takes qrexec calls from
dom0 only: for a call from another qube it would be the vchan client, of
rings that qube sizes (up to 2 MiB each, mapped from the pool netback maps
the clients' frames with), with no time limit. `rollback` removes that
file first; `check` and `status` warn if core-net-u stands in for core-net
without it (a policy write that failed during `switch`), or if it holds
another rule, such as the one an earlier version wrote, which sent the call
to core-net-u (core-tor's call then waits 120 s for a connection that
core-net-u refuses). `install` rewrites it then. Run liteqube's
`upgrade.sh` after `rollback`, not while switched: while that file exists,
upgrade.sh counts it as a rule for `liteqube.WifiRequestAP` and does not
add liteqube's own (core-tor to core-net) if that is missing.

### Where it can fail, in boot order

1. **Stubdomain doesn't pass the kernel** (empty kernelopts, or modules.img
   unreadable): SeaBIOS tries the empty disks. See
   `guest-core-net-u-dm.log`.
2. **Shim**: `hvmboot: ...` lines in `xl dmesg` (if Xen's guest log level
   shows them). The last line says where it stopped: bad ELF, a segment out
   of range, or `entering 0x00101000 (multiboot)`.
3. **solo5**: banner in `/var/log/xen/console/guest-core-net-u.log`. Under
   QEMU the image gets as far as `hypercall_init` (no Xen CPUID), so
   everything from the hypercall page on is untested: the console ring,
   event channels, grant tables, XenStore in an HVM (not PVH) guest.
4. **Kernel options**: an unknown option, or a non-number for
   `--nat-table-size`, stops the unikernel at once, before it can report
   anything to `status`; `logs` shows why. A bad `--ipv4`, `--net-name` or
   `--tor-qube` value does reach the degraded mode below.
5. **Driver**: `PCI ...` lines, `using ...: I226-V`, `BAR0 at ...`,
   `BAR0 mapping: solo5-xen identity map`, `PHY id ...`, `MAC ...`,
   `link up, 2500 Mb/s full-duplex`, then the DHCP lease. A BAR above 4 GB
   (a 64-bit BAR placed high) fails with "above 4 GB, which solo5-xen does
   not map for devices". Any driver failure leaves the qube up in a
   degraded mode, so `status` (`FAILED: ...`) says why.
6. **Clients**: `add client vif ...`, `Client ... ready`. Then from a client
   qube: ping, DNS (10.139.1.1 → the LAN's resolver), browsing. A client
   whose driver is loaded again (`client vif ...: closed`) is connected
   again. A Windows HVM client has not been tried: its PV network driver
   runs a close cycle before it connects, which is answered now (see
   *Clients* below), as the native test has it, not Windows itself.

Kernel options (`qvm-prefs core-net-u kernelopts -- '...'`, kept
non-empty; the `--` lets qvm-prefs take a value that starts with `--`):
`--logs=*:info` (default), `--logs=*:debug`, `--ipv4=192.168.1.10/24
--ipv4-gw=192.168.1.1 --ipv4-dns=192.168.1.1` instead of DHCP,
`--nat-table-size=N` (default 8192), `--gc-space-overhead=N` (default
80), `--net-name=NAME` (dom0 shows `Ethernet` without
it; with it core-tor gets `liteqube.TorSetAP+NAME`, see above),
`--tor-qube=QUBE` (default `core-tor`; empty: none), `--notify=false`,
`--idle-poll-ms=N` (1 to 1000, default 10; see Polling below),
`--rx-gather-us=N` (0 to 1000, default 0: off; with `--client-gro=true`,
fewer and larger packets in a download, see Polling below),
`--tx-watchdog=false` (never restart a NIC that has stopped sending, see
below), `--flow-control=false` (go on sending when the router asks for a
pause, see below), `--client-gso=true` and `--client-gro=true` (EXPERIMENTAL, below).

### Trying the offloads (after the plain image works)

Both are off by default and have never run on Xen: turn them on one at a
time, once the steps above pass.

1. With neither: the log's `TSO TCP flag masks: first ..., middle ...,
   last ...` line shows the I226's masks over the TCP flags of each TSO
   segment (bit 0 FIN, bit 3 PSH) as the chip came up: this driver does
   not set them, nor does FreeBSD's but through its
   `tso_tcp_flags_mask_*` sysctls (Linux's `igc_regs.h` does not even
   name them), and QEMU does not model them, so this
   is their first sighting. FIN and PSH should be masked off in the first and middle
   masks (as Linux's software GSO does) and kept in the last; if not,
   note the values (only `--client-gso` uses TSO). `liteqube.NetStatus`
   (`status`) shows `offload=[...]`.
2. `--client-gso=true` (a client's netfront reads the backend's features
   as its link connects, so it applies to links made after core-net
   restarts with it). In a client, `ethtool -k eth0` should show
   `tcp-segmentation-offload: on`. An upload (a large
   `scp`, `iperf3 -c`) should raise `gso_frames` and, in `offload=[...]`,
   `tso_frames` and `tso_segments`; `gso_refused`, `tso_refused` and
   `uplink_write_errors` should stay near 0. A client whose uploads stall
   with it and not without: a netback fault, `logs` first. A mirage
   firewall as the client sends such frames only when it was started with
   its own `--client-gso=true` (its perf branch has the option), and only
   for clients of its own that send them; started without, it goes on in
   1500-byte frames.
3. `--client-gro=true`. A download (`iperf3 -R`, a large file) should
   raise `gro_frames` and `gro_segments` (several segments a packet), and
   in the client `ethtool -S eth0`'s `rx_gso_checksum_fixup` (expected,
   see GRO below). A stalled or slower download with it: turn it off and
   send `logs`. Compare a download with it off and on, the same image,
   each on a freshly started core-net-u, its client a Linux qube first,
   then a mirage firewall (whose own clients then get what it cuts
   again); in the client, `tcpdump -i eth0` should show packets over
   1500 bytes and `ip -s link` no new RX errors. A mirage firewall
   before its perf branch (999b6ae) drops a DF packet over a link of its
   own that takes no GSO frames, so behind it such a client would lose
   every coalesced packet: try that pairing only with the perf branch,
   which cuts them. A mirage client of core-net-u's own (core-tor-u, if
   it is one) would get 64 KB TCP packets; that its stack takes them is
   not tested.

## First runs on real hardware (2026-12-17)

Qubes R4.3.2, Xen 4.19.6, an Intel NUC (Meteor Lake) whose I226-V
(`8086:125c`, `dom0:00_1c.0-00_00.0`) is on a 1 Gb/s port; liteqube's
core-net, fw-net and core-tor; `lq-mirage-net.sh try` from d90a06f.

- **First three trials: no lease.** The boot shim, solo5-xen and the
  driver worked at once: PCI passthrough, the BAR mapping, the PHY, a
  1000 Mb/s link 3 to 10 s after boot, frames received with the NIC's
  checksum verdicts, no IOMMU fault. But no lease: every DISCOVER had its
  OFFER, the client sent a REQUEST, and the router never answered it.
  charrua-client 2.1.1 named the OFFER's siaddr (0.0.0.0 from this
  router: BOOTP's next server) as the REQUEST's server identifier, and a
  server not named there takes the REQUEST as a decline. Found by
  counting (two frames out, one in, per 4 s cycle), confirmed by a capture
  on the LAN and by the test server above, which behaves the same. Each
  trial rolled back by itself (`switch failed ... back on core-net`), so
  the script's way back has run on real Qubes three times.
- **With the charrua patch: a lease within a second**, fw-net connected
  3 s later, and dom0's notification "connected". After about a minute:
  14026 frames in, 9063 out, no receive, checksum or write error, 80% of
  the guest's memory free.
- **Left running overnight (`extend`): no crash, no restart.** By about
  01:00, 11.3 million frames in, `no_desc` 102 (the first), `missed` 24521
  (see the next item). With ordinary use and no heavy traffic (a torrent
  client found few peers), core-net-u used 68 to 72% of its vCPU, and its
  free memory fell to 25% and stayed exactly there through the night. That
  is the threshold at or below which that build forced a full collection
  every 256 packets: the heap had reached its size (it does not shrink
  without compaction, which is not used) and the live data did not grow
  (it would have sunk on towards the 12% that drops traffic), so 64 MB
  held. `missed` went on growing in bursts, from about 38000 to 43000
  overnight. The forced collections were taken then for the cost in CPU;
  the next trial showed that most of it is not theirs (next item).
- **Second trial (2026-12-18), the memory policy above and L1.2 off:**
  after 10 million frames in, `missed` 23 and `no_desc` 0, and no forced
  collection yet (memory 54% free). Torrents running: about 6300 frames
  in and 2800 out a second, 5300 sleeps of the poller a second, and
  core-net-u at 50 to 60% of its vCPU, its stubdomain mostly idle. With
  no forced collection, and the poller's sleeps at a few µs each, that is
  about 60 µs of CPU per frame, where Linux spends a few: not yet
  understood. `ocaml=[...]` in `liteqube.NetStatus` (OCaml's own
  collections and the words allocated) is the next build's measure of
  it. The rollback at the end of the first trial left fw-net (a
  qubes-mirage-firewall) without a working uplink until it was restarted
  by hand; `rollback` now restarts such firewalls itself (see *dom0*).
- **A trial ended by the stubdomain's console**: a second Ctrl-D at the
  shell of `xl console core-net-u-dm` ended QEMU with it, and core-net-u;
  the watcher rolled back by itself. Its memory, read there: 128 MiB, of
  which about 52 MB available (the root filesystem 26 MB in RAM, QEMU 13
  MB, the kernel about 15 MB).
- **Third trial (2026-12-18, 16:03 to 19:42): out of memory.** For 3.5
  hours free memory fell in steps with each burst of traffic (80, 63, 54,
  44%) while OCaml's heap grew from 0.6 to 3.2 million words, and did not
  come back (a NAT table filling up, or a leak: not yet told apart). Then,
  in a burst with one client not reading its ring (22000 frames to it
  dropped), it fell to 25% within minutes; the first forced collection
  left 34%, and 4 s later the unikernel died: `Out of memory` from
  `Bigarray.create` for a received frame (`igc/nic.ml`). Each frame is
  copied into a buffer outside OCaml's heap, which the collector frees
  only once it reaches the frame, so a burst can use memory up faster
  than collections paced by the heap free it; the 5 s limit kept the
  next collection away. Fixed since (see *Memory*); the fourth trial
  held. The same counters show OCaml allocating about 1960 words
  (15.6 KB) per frame forwarded (18.3 thousand million words for 9.4
  million frames), the likely cause of the CPU cost per frame: not yet
  found where.
- **Fourth trial (from 2026-12-18 22:09), with those fixes:** torrents,
  the NAT table full (`tcp:12288/12288 udp:4096/4096`). In one minute 2.1
  million frames in (about 35000 a second), `rx_oom_drops` 0, `missed`
  +337, the forced collections 1.2 s of that minute; free memory then
  stayed at 15 to 16% for hours, with a collection every 5 s freeing
  nothing, while OCaml's heap halved: a plateau, not a leak, at the
  guest's peak use (see *Memory*). Ended by its deadline at 10:11, after
  12 hours: 29.7 million frames in, 10.2 million out, `rx_oom_drops` 0.
  Free memory fell to 12% 82 times (mostly 03:00 to 04:00 and 07:00 to
  08:00), dropping traffic each time for about a second until a
  collection got it back to 16%. `missed` 6669: 581 in the first 15.4
  million frames (1 in 26000), 6088 in the next 14.3 million (1 in 2300),
  once memory was at that plateau and a full collection (about 16 ms)
  ran every 5 s: the collections' pauses, not the traffic, lost those.
  fw-net did not read its ring fast enough for 219000 frames (0.7%), which
  core-net-u dropped as designed. Once: "No NAT entry, even after adding
  one!" (mirage-nat; likely a new entry's pair evicting one of its own
  halves from the full table; since the table keeps both as one record,
  they cannot be parted).
- **Fifth trial (2026-12-19 from 12:17), the allocation profiler
  (`--alloc-profile=1e-5`) and the arena's size:** after 35 minutes of
  torrents, 28.5 million frames in (about 13600 a second), the NAT table
  full, 38% free and no forced collection, `missed` 30. Of the 58.4 MB
  arena 36 MB in use: OCaml's heap 24 MB (3.2 million words), the rest
  (minor heap, frame buffers, ring pages) about 12 MB. Then, with little
  traffic for 2.5 hours (0.4 million frames), free memory fell to 24%
  while OCaml's heap fell to 16 MB, and `missed` rose from 30 to 273 (1
  in 1700) with the forced collections (153, about 17 ms each; the
  backoff held them to about one a minute). 14 minutes of torrents again:
  OCaml's heap grew by 14 MB to 29 MB, free memory fell by only 6.6 MB, to
  7.5 MB (13%): part of what it held was reused, and the peak was higher.
  The profile, over 1560 words allocated per frame (61.6 thousand million
  words for 39.5 million frames in and out), is flat: the top ten sites
  together are about a quarter of it. Frame buffers about 11%
  (`bigarray.ml`, `cstruct.ml`), Lwt's promises and callbacks about 9%
  (`lwt.ml`), mirage-nat's table only about 3% (`psq.ml`); by first frame
  outside Lwt and the standard library, the client write
  (`unikernel/clients.ml`, 7%), net-xen's write (`netif.ml`, 5%) and the
  router's (`netcore/router.ml`, 3%), each a chain of promises per
  packet. fw-net (a qubes-mirage-firewall, with no NIC driver or poller)
  was seen at about the same CPU as core-net-u: the cost is in what the
  two share, not in the driver.
- **Sixth trial (2026-12-19 from 15:59, extended into the night):
  `--gc-space-overhead=80 --nat-table-size=8192`, and the stubdomain cut
  to 96 MiB (`stubdom_mem`).** After 4 hours of torrents, 77.3 million
  frames in (about 5400 a second on average, the most of any trial), the
  NAT table full (`tcp:6144/6144 udp:2048/2048`): OCaml's heap 14 MB (1.8
  million words, 12 MB at 25 minutes), 23 MB of the arena in use, 61%
  free, no forced collection, `missed` 100 (1 in 770000). Free memory
  then stayed at 61%, moving neither way. OCaml's own major collections
  ran about twice as often (0.5 a second, against 0.2); their cost in CPU
  is not yet measured. The 96 MiB stubdomain held throughout. It ran to
  its deadline, about 20 hours: 88.3 million frames in, 35.8 million
  out, still 61% free, no forced collection, `missed` 102,
  `rx_oom_drops` 0; fw-net fell behind on its ring twice in the console's
  last 12 hours (219000 frames in the fourth trial).
- **Seventh trial (2026-12-20 12:25 to 2026-12-21 12:36), the same
  options on a 48 MB guest:** free memory settled at 48% under torrents
  and stayed there for the 24 hours: 54.9 million frames in, 21.1 million
  out, no forced collection, `missed` 74 (1 in 740000), `rx_oom_drops` 0.
  The arena was 42.4 MB (the image takes about 6 MB at any guest size),
  22 MB of it in use, the peak seen on the 64 MB guest. `tx_holds` 4, the
  first: a client's uploads waited for the NIC's TX ring, none for the
  whole 100 ms. fw-net fell behind on its ring 56 times. A 48 MB guest, a
  96 MiB stubdomain and those two options became the defaults.
- **Frames dropped by the NIC, about 1.4%: the I226's ASPM L1.2 erratum,
  worked around in dom0.** Its missed-frame counter (`missed`: no room in
  its receive FIFO, 34 KB by default) went on growing with `no_desc` at 0, so
  descriptors were free and the frames could not get to memory in time.
  dom0's `lspci -vvv` showed ASPM L1 with the L1.1 and L1.2 substates on,
  on both ends of the NIC's PCIe link. Intel's erratum (Linux 0325143b59c6;
  FreeBSD's `igc_disable_broken_l1_2`): the link takes longer to wake from
  L1.2 than the FIFO lasts at 1 Gb/s (about 280 µs). Linux's and FreeBSD's
  drivers turn L1.2 off for this NIC; a guest cannot, since the bit is in
  PCI config space above 0xFF, which Xen's QEMU refuses to guests (a Linux
  core-net's own fix does nothing either). With `echo 0` to
  `/sys/bus/pci/devices/<NIC>/link/l1_2_aspm` in dom0, during the trial:
  `missed` stopped growing (not one more frame missed), and a
  download ran 3 times faster. Turning L1.1 back on changed nothing, so
  only L1.2 matters, as in Intel's fix. `switch` and `try` now do this
  once core-net-u has started, and a drop-in does it at boot (see below).
  Not yet tried on the hardware: the script doing it (as opposed to the
  hand-typed `echo`), the boot drop-in, whether a rollback and a second
  switch leave L1.2 off at both ends of the link (`lspci -vvv`'s
  L1SubCtl1), and the driver's own part (LTR, PAUSE flow control), not
  needed for this.
- **Seen, not yet understood or fixed:** "timeout waiting for PHY reset to complete" at
  every start (the PHY works afterwards); a client's packet whose TTL runs
  out at core-net-u is dropped with a warning ("Failed to add NAT rewrite
  rule ... ttl 0", from a traceroute) and no ICMP time-exceeded, so that
  hop shows as `* * *`, as the NAT code from qubes-mirage-firewall does.
  Not tried yet: the offloads (`--client-gso`, `--client-gro`), a 2.5
  Gb/s link, `keep`, a restart of dom0 with core-net-u in place.

## What it does

- **Uplink**: DHCP (renews at T1; after a NAK, starts over; after a link
  flap, confirms the lease at once, a renewal that was waiting for its
  answer included), or a static address. Forwarded packets go to the
  destination itself if it is on the LAN, otherwise to the gateway. A next
  hop in the ARP cache is used at once; at most 64 packets wait for
  unresolved ones, and while 64 wait, only the gateway, the resolvers and
  hosts that have answered before are looked up (so a client probing dead
  addresses cannot make the router broadcast for each). Nor is it for
  addresses at which somebody answers, or for hosts of the LAN that ping
  us, each with an address it made up: addresses not known are looked up
  50 times a second at most, 100 at once, for clients' packets, and as
  often for our answers to pings, and packets beyond that are dropped
  (`arp_drops`); and of the hosts found, which are kept for 20 minutes,
  the one not used for the longest time is forgotten for the 1025th. The
  gateway and the resolvers are looked up without a limit and never
  forgotten. The cost of the 64: a client
  that keeps 64 lookups of dead addresses going (64 packets every 8 s or
  so) keeps every client from reaching LAN hosts not yet known; the
  gateway, the resolvers and known hosts still work. The cost of the 50 a
  second and the 1024, which all clients share: where somebody answers for
  every address of a LAN with more of them than that, a client that sends
  to them all has a host forgotten that nobody used for some 20 seconds,
  and takes nearly all the lookups with which it would be found again. So
  another client reaches the LAN's hosts that it keeps using, but hardly
  any other (of packets to one host, one every 30 seconds, 1 in 20 got
  there); the gateway, and with it all that is not on the LAN, and the
  resolvers still work. A new address
  empties the ARP cache and the NAT table; a link loss empties the ARP
  cache. Nothing is sent to broadcast or multicast addresses, and nothing
  while the link is down.
- **Clients**: one netback per vif, connected again when the client's
  driver closes and comes back (Linux after a kexec, Windows at every
  start), with new rings once everything of the last connection is given
  back (`unikernel/client_vif.ml`). A connection that fails (rings that
  cannot be mapped, say) is given back and the vif served again after 1 s,
  doubled each time up to 60 s, 1 s again after a connection of a minute. A
  client that stays connected when our end closes, as Windows' driver does,
  is not waited for: the next connection goes on with the rings it has. One
  that begins anew without a close has closed. A client that closes is served
  again at once, but one that has closed five times without a connection of
  a minute waits like that too: each connection costs as much as one that
  fails. A pause ends when dom0 takes the vif away. dom0 owns the vif's
  XenStore directory; it is removed here only when dom0 takes the vif
  away and waits for that, a second after our `Closed`, or when the
  frontend's `state` is gone: when dom0 destroys the client, but a
  client that removes that key itself also ends its vif, until dom0
  attaches it again. Each connected vif has two watches in XenStore, for its
  frontend's `state` and dom0's `online`, and xenstored lets a qube have
  only so many (oxenstored 100 by default, the C one 128): with some 49
  clients connected the next one's connection fails, and is tried again as
  above. (Linux's netback has three or four for each vif.) Of several vifs
  with one address (an HVM and its stub domain, a qube started again before
  its old vif is gone) the one that came last has it, to send and to
  receive; when it ends, the one that came last of the others. One that
  closes and connects again keeps its place (`unikernel/address.ml`).
  The Qubes firewall rules for each client come from QubesDB
  (`/qubes-firewall/<ip>`) and are re-read on change.
  NAT uses the uplink address. DNS sent to the virtual resolvers
  (`/qubes-netvm-primary-dns`, `-secondary-dns`) is redirected to the
  uplink's resolver, and other ports on those addresses are dropped.
  Client-to-client traffic is dropped, as in Linux netvms. A spoofed source
  address is dropped. ARP is answered for anything but the client's own
  address, as qubes-mirage-firewall does.
- **The netback's writes to clients** (patched, see *Build*): a frame of
  one page for a client with a receive request posted goes out at once,
  without Lwt (about 2.2 KB less allocated a frame than through the
  write path's mutex and joins); a larger one copies all its pages in one
  grant-copy hypercall, as does a client's packet that came in several
  slots. A writer waiting for a client's receive requests is woken when
  the listen loop banks them: the listen loop takes them without moving
  `req_event`, which the writer armed, so a client that posts them while
  the listen loop runs still notifies (ring.h's rule left that case
  without an event, and the client's downstream stopped until the next
  one); a writer for a client that closes ends at once. A client's MTU
  outside 576..65535 is taken as 1500.
- **Isolation**: forwarding is locked to direction. A client's packet goes
  only to the uplink, and only with the uplink address as its source after
  NAT; an uplink packet goes only to a client link. So neither a NAT entry
  nor a hostile DHCP lease (gateway or resolver equal to a client's address)
  can turn traffic around towards a client. An ICMP error (port unreachable,
  fragmentation needed, ...) is matched by the packet it quotes, which its
  sender writes. So a client's is believed only about a packet of one of its
  connections that was sent to it, and only toward who sent it; it leaves
  with the uplink address, any other is dropped. One from the uplink has to
  quote a packet that left with our address, of a connection we have.
- **NAT table** (`netcore/nat_table.ml`): mirage-nat's rewriting, with a
  table of our own. Its `Mirage_nat_lru` keeps the two directions of a
  connection as two entries that age apart: the way back could be evicted
  while the way out was in use, and its port be given to another client's
  connection to the same server, and removing a client's connections left
  their ways back. Here a connection is one record, made young, evicted and
  removed as one. A full table evicts the oldest connection of the client
  that has the most. A client's connections end, both ways, when its rules
  change and when its vif goes, and a packet that waits for the name in a
  rule meanwhile is dropped instead of opening another. A lookup allocates
  nothing and does not search deeper as the table fills.
- **Robustness**: a client that breaks its netback rings stops only its own
  traffic (netback 2.1.9 logs a malformed request and goes on; a ring
  index out of range is ignored, see the patches); an exception in a background thread is logged and counted, not
  fatal; a client that stops reading its ring has at most 256 frames
  queued, and holds up only those: the uplink's receive slots do not wait
  for a client's ring, and the frames still queued when a client goes are
  dropped. NAT and DNS source ports come from the seeded crypto RNG. A
  `drop` rule with a `dsthost=` whose name does not resolve drops every
  packet that reaches it with a matching protocol and port, whatever the
  destination (fail closed), and an `accept` rule with one accepts
  nothing; the other rules still apply, whereas Qubes' Linux firewall
  then blocks all of the qube's traffic. A reply to the
  router's own DNS client counts only from the resolver and the port that
  were asked, at the port the query left from, with its id and its question;
  the lookup goes on waiting after anything else. Messages a
  client or the LAN can trigger per packet are logged at debug level, or
  only the first time and then one in 1024; for the libraries on the packet
  path (ARP, Ethernet, IPv4 and its fragments, ICMP, UDP, NAT, the DNS
  client), whose messages cannot be changed here, the first info or
  warning message of each and then one in 1024. The netback counts the
  malformed requests, the pages it cannot read or write and the callbacks
  that fail, each client's apart, and logs the first, the tenth, the
  hundredth and so on. solo5-xen's console writes
  wait for xenconsoled, so a flood of them would stall the unikernel. The
  NIC's DMA is stopped when the unikernel shuts down, exits or raises; after
  a solo5 abort, a CPU fault or a kill from dom0 the driver never runs
  again, and stopping the device is left to Xen (its IOMMU confines the
  device's DMA) and to the reset when the device is next assigned.
- **Checksums**: IPv4 header, TCP, UDP and ICMP are verified (after
  reassembly) before NAT, on both sides. mirage-nat rewrites checksums
  without checking them, so without this a corrupted packet would be
  forwarded with a valid checksum. A client qube's netfront offloads its
  TCP and UDP checksums by default (Linux, TX checksum offload on): it
  sends only the folded pseudo-header sum and flags the frame for the
  netback to finish, and the vendored netback drops that flag. From
  clients, so, a TCP or UDP checksum field holding exactly that sum is
  taken as left to us (`csum_offloaded` in `liteqube.NetStatus`), and the
  forwarded copy gets a full one; from the uplink it is a wrong checksum.
  Without this, every TCP connection and UDP datagram from a Linux client
  would be dropped as `bad_checksum` (ping works either way). QEMU's test
  client is virtio, so the suite builds such packets itself. From the
  uplink, the NIC checks IPv4 header and TCP/UDP checksums as it receives
  (RX checksum offload); a TCP or UDP checksum it found right skips the
  software pass over the payload (`csum_by_nic`), anything else (a NIC
  error, a fragment, no verdict) is checked in software as before, and the
  IPv4 header always is. `offload=[...]` in `liteqube.NetStatus` counts
  the NIC's verdicts (`csum_good`, `csum_ip`, `csum_bad`, `csum_none`).
  The netback (2.1.9) marks every frame it gives a client as
  `data_validated`, so the client's kernel does not check its checksums
  again: true here only because every packet the router forwards has
  been verified, from either side, and the packets it makes itself are
  built with full checksums.
- **PAUSE frames** (802.3x flow control) are obeyed, as Linux's igc does by
  default: the driver advertises flow control, and while the router or
  switch asks for it the NIC holds, its ring fills and clients wait in
  their own rings. We send no PAUSE frames ourselves. `xoff` in
  `hw=[...]` of `liteqube.NetStatus` counts those that asked us to stop;
  `--flow-control=false` ignores them and does not advertise it, as it
  was for good until 2026-12-29. It was added because uploads on the
  hardware were slower and uneven (14 to 26 MB/s instead of 25) and
  Linux's core-net had agreed `Flow Control: RX/TX` with the same router,
  but it was not the cause: with it, on 2026-12-30, uploads went at 34 to
  40 MB/s and `xoff` stayed 0, so the router never asked for a pause. The
  slow uploads have not come back and are not explained. Tested against
  the simulated card; QEMU's igb has no flow control.
- **EEE** (Energy Efficient Ethernet) is turned off on the I225/I226, as
  FreeBSD's igc does by default: no EEE in the autonegotiation
  advertisement, no low-power idle (the boot log shows IPCNFG and EEER
  after). Not testable in QEMU.
- **TSO** (TCP segmentation offload), in the driver only, EXPERIMENTAL:
  `Nic.write_tso ~mss` hands the NIC one Ethernet + IPv4 + TCP frame of up
  to 64 KB, a context descriptor (header lengths, MSS) and the frame in
  2 KB buffers, and the NIC sends MSS-sized segments, setting in each the
  IPv4 length, id and checksum and the TCP sequence number and checksum
  (after FreeBSD's `igc_tso_setup` and `igc_isc_txd_encap`, the headers
  prepared as iflib does for igc). TX
  descriptors are now reclaimed a packet at a time, at the DD of its last
  one. The router uses it for client qubes' GSO frames (next item, off by
  default); `offload=[...]` counts `tso_frames` and `tso_segments`. The
  suite has the
  test guest send large frames this way and checks every segment on the
  wire: size, payload, sequence numbers, IP ids, options, checksums, and
  that a frame whose segments would pass 1514 bytes is refused. QEMU's igb
  differs from the I226 in what the suite cannot see: it parses the
  headers itself and recomputes the TCP checksum from nothing, so the
  header lengths in the context descriptor and the pseudo-header seed are
  checked only against FreeBSD's code; and it clears FIN and PSH on every
  segment. On the I226 the TCP flag mask registers decide which flags each
  segment keeps; they stay at their reset values, as with FreeBSD, and the
  boot log shows them (`TSO TCP flag masks`): the first and middle masks
  should drop FIN (0x01) and PSH (0x08), the last should keep them.
- **GSO from client qubes**, EXPERIMENTAL, off by default
  (`--client-gso=true`): the netback (patched, see Build) advertises
  `feature-gso-tcpv4`, and a Linux client with TSO on, its default, sends
  TCP frames of up to 64 KB with their segment size where it sent
  1500-byte ones. The router takes such a frame through the checks, the
  rules and NAT as one packet, and the I226 cuts it into segments of the
  client's own size (`Nic.write_tso`), so they keep its path MTU and its
  peer's MSS. The router writes such a packet as mirage-nat does but for
  the TCP checksum (`Router.fill_tso`): the driver seeds that field and
  the NIC completes it per segment, so a sum over up to 64 KB would be
  thrown away; one whose payload is a single segment of the client's
  size, in one frame, goes as it is, with its sum (a short frame of two
  segments or more goes to the NIC too). Like
  every packet the router forwards, they leave without
  DF: mirage-nat rewrites the flags, as in qubes-mirage-firewall. A GSO
  frame that is not TCP, or whose segment size is under 256 bytes (one
  frame would be thousands of segments), goes the plain way, where DF
  (which Linux sets) drops it: the router writes nothing, and the driver
  refuses the frame that would be the Ethernet header alone, so nothing
  goes on the wire and it counts in `uplink_write_errors` too (as does any
  packet the router cannot write). `liteqube.NetStatus` counts `gso_frames`
  and `gso_refused`; in `offload=[...]`, `tso_refused` counts frames the
  driver would not take (a segment size too large for 1514-byte frames:
  a client MTU over 1500), and `uplink_write_errors` any failed uplink
  write. QEMU's test client is virtio, so the router suite has the test
  guest inject such frames (the netfront's partial checksum included)
  into a connection of the test client's: the host's echo server must
  return them whole, cut at the client's size (counted segments). The
  netback patch itself has not run on Xen; the native netback suite runs
  the GSO path's extra slots, and reads the transmit slots that
  qubes-mirage-firewall's netfront wrote for this netvm; `test-peer.sh
  router-gso` takes the same frames from there to the wire, segment by
  segment. A client whose slot sizes do not add up, or
  whose grants cannot be copied, got no answer for some of its slots in
  2.1.9 (the extra_info slot, the fragments after a failed copy), so its
  own ring filled and its link stalled; they are answered now
  (`patches/mirage-net-xen-2.1.9-unanswered.patch`, R4 below).
- **Coalescing towards client qubes** (a software GRO), EXPERIMENTAL, off
  by default (`--client-gro=true`; it has never run on Xen). The
  download direction: consecutive TCP segments of one connection, met in
  one batch of uplink frames (at most 64), go to their client as one
  packet of up to 64 KB, if its netfront asked for such packets
  (`feature-gso-tcpv4`, as Linux's does; mirage-net-xen's backend has
  sent them with the GSO descriptor since 2.1.8): one netback write and
  one set of ring slots where there were dozens. The rules are Linux's
  tcp_gro_receive and inet_gro_receive as far as the parsed packet shows
  them: only plain data segments merge (DF and ACK set, PSH on the last;
  no SYN, FIN, RST or URG; no IP options; not a fragment), each
  continuing the last with the same acknowledgement, window, TTL and TCP
  options byte for byte, none longer than the first, the IP id counting
  up by one a segment or staying the first's for the whole packet; the
  first segment, headers included, within the client's MTU, and with 536
  bytes of payload or more (not Linux's rule: a mirage firewall takes no
  smaller size from a descriptor and tells its own client its link's
  instead, 1448 for segments of 200, and a client that forwards the packet
  into a narrower link then drops it, though the segments would have
  fitted); anything else of the connection first sends what is held of
  it, and nothing is held past its batch (`netcore/gro.ml`). The GSO descriptor
  carries the segments' own size (`patches/mirage-net-xen-2.1.9-gso-size.patch`;
  it carried the MTU less the headers, which differs from the sender's
  segments behind a smaller path MSS, so a client that cut the packet again
  cut it elsewhere). The payloads are copied once, from the frames they
  came in, into the netback's scratch (one per client, reused) and summed
  there. The packet keeps DF, so a hop that cannot carry it whole cuts
  it into segments rather than fragmenting it (a mirage firewall
  fragments a large packet without DF); Linux merges segments without DF
  too, but here they are left alone. What mirage-tcpip's records do not
  hold, the IP TOS/ECN byte and TCP's ECE and CWR, the router's plain
  path already writes as zero, and it clears DF on every packet it
  forwards (mirage-nat 3.0.2's `Nat_packet.into_cstruct`); neither is
  GRO's doing. A client whose ring
  backs up (4 coalesced packets waiting) gets segments as they came until
  it catches up, so one that stops reading holds about 256 KB of them,
  not 256 frames of 64 KB (`netcore/large_budget.ml`). The router reaches
  the client link without yielding, so a batch is done when the driver
  polls again. `liteqube.NetStatus` counts `gro_frames` and
  `gro_segments`. A Linux client counts each such packet in its
  `rx_gso_checksum_fixup` (`ethtool -S`): the backend marks them
  data_validated, not csum_blank, so the netfront sets the checksum up
  again itself, and so overwrites the full checksum the router computed
  over the whole payload (a cost a Linux client throws away; a mirage
  client may not, so it stays). The netback's side, the descriptor and a
  client cutting the packet at its size, is tested natively
  (`scripts/test-gro.sh`), and so is the receive ring it writes, slot by
  slot: with `GRO_CAPTURE=FILE` the test writes those slots and their
  page bytes to FILE, which qubes-mirage-firewall's packet-path test
  (`test/unit/gro_replay.ml`) replays into its real netfront, through
  its fast and slow paths, to a client with GSO and one without, and
  whose netback output qubes-mirage-tor's netfront test replays in turn;
  in the image, `test-peer.sh router-gro` makes the router coalesce a
  download with DF (QEMU's test client is virtio: it checks each packet
  and cuts it again itself, at the size the router passes). Measured there (natively, per
  MB of payload to one client, GRO off and on, the router's Verify and
  NAT not included): 1448-byte segments with timestamps, 736 and 60
  frames, 736 and 280 ring slots and grant copies, 736 and 60 grant-copy
  hypercalls, 1545 and 482 KB allocated; 1460-byte segments, 720 and 32
  frames; segments that cannot merge (PSH on each, or ids with gaps)
  unchanged in frames, about 17% more allocated with GRO on. Time per MB
  about halves for bulk streams there, but the host was shared and the
  runs varied by up to 2x.
- **Polling** (no interrupts): back-to-back while frames come; after
  traffic (a unicast frame received, any frame sent) every 50 µs for 8
  rounds, as an answer is likely, then every 1 ms; from a second after the
  last traffic, every 10 ms (`--idle-poll-ms`), a sleep that the next frame
  sent ends at once, so its answer is not held. Idle, that is about 100
  wake-ups a second instead of about 900 (in QEMU 97 against 870, counted
  by the guest).
  Broadcast and multicast frames are delivered but are not traffic, so a
  LAN's ARP chatter does not keep the driver at 1 ms. The cost: a frame
  that comes unprompted after a quiet second waits up to 10 ms, and of a
  burst in that time the frames past the RX ring's 1024 are lost
  (`missed` or `no_desc` in `hw=[...]`; 1024 full-size frames last 12 ms at 1 Gbit/s,
  5 ms at 2.5 Gbit/s). The link is sampled once a second, by the clock.
  `liteqube.NetStatus` shows `poll=[sleeps=N woken=N idle_ms=N]`: the
  rate of `sleeps` is the driver's wake-ups per second, `woken` counts the
  long sleeps a write ended.
- **Collecting frames** (`--rx-gather-us=N`, off by default, not yet run on
  Xen): `--client-gro` joins only segments met in one batch, and a poller
  that looks again at once finds few: on the hardware (2026-12-30, about
  65 MB/s) 4 to 5 segments a packet, where Linux's netvm with its interrupt
  throttle gave the firewall 13 to 15 KB. With N set, the driver sleeps N
  µs after a batch of 2 to 47 frames before it looks again. A batch of one
  frame (a ping, a key stroke) is followed by a look at once, as before,
  and so is one of 48 or more. The cost: up to N µs more on the way in for
  a stream's frames. At 1 Gbit/s 250 µs are about 20 full-size frames, at
  2.5 Gbit/s 51, of the RX ring's 1024. `gathers=N` in `poll=[...]` counts
  these sleeps.
- **A NIC that stops sending is started again** (`igc/watchdog.ml`), as
  Linux's igc does: with the link sample, the driver looks whether frames
  wait in the TX ring and, for 5 s, none was finished and the NIC's head
  has not moved, while the link is up and no PAUSE frame came. Then it logs
  the registers once, stops the NIC, resets it and sets it up as at the
  start. The link goes down for that (dom0 and Tor hear of it if it stays
  down 3 s) and what waited in the rings is lost. At most once a minute; in
  between a NIC that stands still again is only logged. `tx_stalls` and
  `tx_restarts` in `liteqube.NetStatus`; `--tx-watchdog=false` switches it
  off. Tested against a simulated NIC only: never seen on an I226.
- **Not done**: IPv6 (not routed, as in the firewall), WiFi, jumbo frames,
  TX checksum offload for single frames, MSI/interrupts, Wake-on-LAN.
  Lost through NAT, as in qubes-mirage-firewall (mirage-tcpip's TCP
  marshaller writes six flags and no urgent pointer): ECN's ECE and CWR,
  so no connection through the router negotiates ECN, and TCP urgent
  data.
- **Notifications**, as liteqube's core-net sends them with NetworkManager
  (its wired variant sends only `liteqube.TorSetAP+<interface>` at ifup).
  To dom0's `liteqube.SignalWifi`: `ST-0` and `AP-` once the link has been
  down 3 s (liteqube's dom0 handler, written for WiFi, shows "WiFi
  Disconnected"); `ST-30` while there is a link but no lease ("WiFi
  Connecting"); `AP-Ethernet` and `ST-100` once a lease or the static
  address is held ("Connected to Ethernet"). With `--net-name=NAME`,
  `AP-NAME` instead, then `liteqube.TorSetAP+NAME` to core-tor (NAME must
  be the name core-tor has stored, see
  [Try it in dom0](#try-it-in-dom0-not-yet-run-on-real-qubes); without
  `--net-name`, no `TorSetAP`). They come from
  the driver's link-change hook and the DHCP client's lease hook. A state
  is sent once it has held 3 s, so a glitch, or a lease confirmed at once
  after the link comes back, sends nothing. In the first 15 s only
  "connected" is sent, so a normal boot gives one popup. At most 4 states
  go back to back, then one per 15 s, the latest winning, so a flapping
  cable or a hostile DHCP server cannot flood dom0 with calls and popups.
  A dom0 service that refuses a call is not called again: dom0 shows a
  popup for a refusal by a plain `deny`, or by no rule at all. A refused
  `TorSetAP` is only logged and counted (`torsetap_refused=` in
  `liteqube.NetStatus`), and sent again with the next "connected": under
  `install`'s policy core-tor refuses it, without a popup, while it is not
  running (`autostart=no`); without that policy each refusal is a popup.
  A core-tor that starts after the announcement gets no `TorSetAP` until
  the next one, which with the name it has stored changes nothing: Tor
  runs as core-tor's `rc.local` started it. If the uplink cannot be
  brought up, `liteqube.Error` carries the reason, as much of it as fits:
  qrexec takes 63 characters of service name and argument, which leaves 48
  (`liteqube.NetStatus` and the console have all of it). `liteqube.WifiMonitor`
  (from dom0) sends the state again; `liteqube.WifiRequestAP` gets
  `TorSetAP` as soon as "connected" has been announced and still holds
  (asked during a glitch: once the state has held 3 s again), at most once
  per 10 s. Only dom0 can ask: core-net-u takes qrexec calls from dom0
  only, so core-tor's own request at its boot, addressed to core-net, is
  refused while switched (see `install` above). `--notify=false` turns
  them off. The calls go through a copy of
  mirage-qubes' qrexec agent (`unikernel/qrexec_agent.ml`): mirage-qubes
  2.0.0 cannot make one (its request id fails its own length check, its V3
  trigger carries no service name, and its connect handler cuts the request
  id out of range); 2.1.0 fixes these but speaks only qrexec V4 (Qubes
  4.3), while the copy speaks V3 (Qubes 4.2; 4.3 still accepts it). Neither
  tells dom0 when a call is over (`MSG_CONNECTION_TERMINATED`), so each
  call to dom0 would keep one of dom0's vchan ports for that qube for
  good; the copy does. **Never run on Qubes**: the notifications are tested
  against a fake clock, and with the console standing in for qrexec, the
  copy over vchans in memory (`test-qrexec.sh`).
- qrexec: `qubes.WaitForSession`, `qubes.SetDateTime` (ignored),
  `liteqube.WifiMonitor` and `liteqube.WifiRequestAP` (above), and
  `liteqube.NetStatus` (one line: link, address, counters including
  `rx_busy_drops`, `arp_drops`, `link_down_drops`, `uplink_write_errors`,
  `tx_holds`, `tx_stalls`, `tx_restarts`, `client_busy_drops`,
  `client_tx_null` (TX requests from clients that nothing else answered,
  answered NULL: malformed requests),
  `client_tx_unreadable` (client packets dropped because a fragment's
  grant copy failed), `rx_oom_drops` and `client_oom_drops` (frames from
  the card and from clients for which there was no memory), `async_errors`,
  free memory, and the notifications: last state sent, calls, failures, refused
  dom0 services, refused `TorSetAP` calls or `torsetap=off`; or
  `FAILED: why`). A service name may come with a `+argument`. Calls from
  dom0 only: one from another qube is refused without connecting (see the
  policy text under `install`).

## Tests (QEMU, `scripts/test-all.sh`)

- **slirp** (`test-virtio.sh`): DHCP from QEMU and a renew; 16 MB down and
  up with SHA-256 checks; 4 MB TCP echo; `write` argument validation
  (sizes 0, 1515, 9000, fill > size, fill 0, a fill of an Ethernet header
  alone).
- **raw** (`test-peer.sh raw none|split|jumbo`): the igb wired to
  `rawpeer.py`, which controls every byte and audits every frame the guest
  sends: at least 60 bytes, valid IP/TCP/UDP/ICMP checksums, zero padding (no
  Etherleak). Checks:
  - ARP filtering.
  - The NIC's checksum verdicts as the driver reads them from the
    descriptors: right TCP and UDP, wrong TCP, UDP and IPv4 header
    checksums, ICMP (IPv4 header only), each counted as such.
  - ICMP echo at every size 0–1472, with content checked: answered up to
    what one receive buffer holds (all of them with 2 KB buffers), dropped
    whole above that.
  - 17 oversize/jumbo frames (1515–16000 bytes) not answered, in all three
    RX layouts: 2 KB buffers; 1 KB buffers (frames span descriptors); and
    LPE on with RLPML 9018 (the MAC accepts jumbo, the driver must drop
    it). With LPE off, in the first two, QEMU's MAC model drops frames over
    1514 bytes itself, so the driver's own size check and its discard of
    spanning frames are exercised by the jumbo layout and, with 1 KB
    buffers, by legal frames that span two. The same sizes again (and the
    legal spanning frames), each frame holding a small echo request in its
    first bytes, so that its first buffer, if delivered, would be answered;
    the largest frame one buffer holds, built the same way, is answered
    (the control).
  - 802.1Q, wrong-MAC and multicast frames ignored.
  - Fragmented 4000-byte pings, in order and reversed; incomplete,
    overlapping and out-of-range fragments (not with 1 KB buffers, which
    drop full-size fragments: reported as skipped).
  - Malformed and truncated frames; 3000 random frames (including garbage at
    the DHCP client; the ARP library's message for each ARP frame that does
    not parse, about 500 of them, reaches the console at most three times);
    a 20000-frame flood (QEMU paces it: no test reaches the 1024-frame cap
    or the cap on writers waiting for TX descriptors).
  - DHCP from a server that, like busybox udhcpd, ISC dhcpd and the router
    of the first real LAN, sets siaddr to 0.0.0.0 and does not answer a
    REQUEST that names another server: the REQUEST names the OFFER's
    server (option 54) and carries the client id (option 61). Without the
    charrua patch below no lease ever comes, as on that LAN.
  - DHCP at boot from a server whose first 3 OFFERs come 5 s late (default
    layout only): the lease from the first, 5 s after the first DISCOVER,
    as the client's retries (4 s apart) keep their transaction id.
  - DHCP renewal at T1, a NAK, then a new lease.
  - Link flap via QEMU `set_link`: the lease is confirmed at once, the "new
    network" NAKs it, the client re-DISCOVERs and reports the new address.
    A flap while a renewal waits for its (withheld) answer: the lease is
    confirmed at once, not when that 10 s wait ends. A NAK, then a lost DISCOVER: DISCOVER
    again when the renewal's 10 s wait ends, not half the remaining lease
    later. Six 50 ms flaps (QEMU renegotiates for 500 ms after each, so
    550 ms outages, which the once-a-second sample alone sees about half
    of): each seen through ICR's latched link change and the lease
    confirmed at once.
  - Polling when idle (default layout only), from the debug lines' sleep
    counts and the guest's clock: about 100 sleeps a second from a second
    after the last traffic (97 here), also with an ARP broadcast for another
    host every 300 ms; the link still sampled about once a second there, by
    the clock (a check every so many poll rounds would come every 10 s).
  - Notifications, wired as in the Xen unikernel with the console standing
    in for qrexec: connected once at boot and nothing before, then nothing
    more through the renewals and flaps above; disconnected
    once the link has been down 3 s; connected again once the lease is
    confirmed; connecting while the confirmation goes unanswered, then
    connected; no call but the six core-net makes.
- **router** (`test-peer.sh router`): the igb on QEMU's user network as the
  uplink, a virtio-net wired to `rawpeer.py` as a client qube. Checks:
  - Gateway ARP.
  - UDP and TCP (256 KB echo) through NAT; a 3000-byte UDP datagram in
    fragments, reassembled, NATed and re-fragmented.
  - UDP and a 64 KB TCP echo from a client that offloads its checksums
    (the field holding the pseudo-header sum only, as Linux's netfront
    sends them): forwarded with full checksums (QEMU's user network checks
    them), and counted. The replies from the uplink: their TCP checksums
    checked by the NIC, the router's own check skipped (counted).
  - GSO from a client: frames of 30000 bytes at segment size 1448, 20000
    at 1000 and 30000 at 1448 with timestamps (a 32-byte TCP header, as
    Linux sends), injected by the test guest into connections of the test
    client's, go through NAT whole and leave cut by the NIC at the
    client's size (21, 20 and 21 segments counted); QEMU's TCP takes every
    segment and the host echoes the payload back whole. A 1000-byte one
    at 1448 goes out as it is; a 1000-byte one at 500, which fits a frame,
    goes to the NIC all the same and leaves as two segments; one at
    segment size 100 is not sent by TSO (`gso_refused`), and nothing for
    it reaches the wire (one `uplink_write_errors`); one at 1461, whose
    segments would pass 1514 bytes, is refused by the driver
    (`tso_refused`). A self-test in the guest
    checks that `fill_tso` writes mirage-nat's bytes but for the TCP
    checksum (with and without timestamps), and leaves a packet with IP
    options to mirage-nat. (QEMU ignores the checksum seed, as it ignores
    the context's header lengths, so the seed itself is checked on the
    I226 only.)
  - GRO (this suite runs with `--client-gro=true`): QEMU's user network
    sends its TCP segments without DF, which Gro leaves alone, so nothing
    is coalesced and the echoes arrive whole (before Gro required DF, the
    echoes came back coalesced, 30 and 31 packets of 230 and 209 segments
    in two runs, and the test client checked and cut each; coalescing
    through the netback is now `test-gro.sh`'s). A
    self-test in the guest runs Gro's rules on packets it builds, a batch
    a case (38): what merges; two connections on the same ports but
    another server or another client, not merged; what each of a gap,
    another acknowledgement, window or TTL, other TCP options, a longer or
    shorter segment, PSH, FIN, RST, SYN, URG, no ACK, IP options, a
    fragment, the 64 KB cap and a ninth connection sends, in order; a
    link backed up mid-batch or at the batch's end gets the segments as
    they came, in order; nothing held for a link without large packets,
    outside a batch, or past a poll that raises; every payload intact;
    the size each coalesced packet is cut at (1000-byte segments: 1000);
    a segment without DF after one with it, not merged, nor segments
    without DF whose ids count up; with DF, ids one apart merged, a gap
    not, a fixed id merged until another id comes, ids one apart until
    one repeats; a first segment over the client's MTU not held, nor one
    of 535 bytes (536 merged), while a last segment may be of 100.
  - Bad UDP, TCP and IP-header checksums dropped, not forwarded with fresh
    ones; a datagram with a spoofed source address dropped (judged at the
    host, which gets the genuine datagram sent just before it, not the
    spoofed one).
  - 300 packets with no hop left (TTL 0) of one of the client's 64 UDP
    flows to the host: none reaches it, and every flow still gets its
    answers at its own port (taken for a new flow's, as they were, they
    move that flow to other flows' ports, whose answers it then gets).
  - Firewall rule `drop tcp 8009` enforced.
  - DNS to 10.139.1.1 and 10.139.1.2 answered by QEMU's resolver, and the
    answer comes back from the virtual address; no answer to the same query
    on port 5353. These three need the host's DNS: without an answer the
    suite reports them as skipped. Either way, the nat-trace log shows a
    query to port 53 of a virtual resolver translated and one to port 5353
    not.
  - A connection from the LAN to the uplink address neither answered nor
    passed to the client (the router has no TCP stack and no port
    forwarding; QEMU's user network cannot send a packet addressed to a
    client).
  - A client ICMP error aimed (by its inner header) at a NAT entry is not
    sent back onto a client link.
  - 200 packets to dead LAN addresses (a client probing): traffic to a next
    hop already resolved still flows, and the uplink sends ARP only for the
    64 that wait (at most 424 frames from the sweep until 10 s after it;
    385 here).
  - 2000 random frames from the client.
  - The main-loop fix (`patches/mirage-solo5-0.10.0-sleepers.patch`, the
    same as the Xen image's): a self-test in the guest starts a 20 ms
    sleep while another thread keeps pausing, as the driver's poller does
    under sustained receive, and wants it to fire on time (unpatched it
    takes the whole 400 ms of pausing).
  - The test client's frames go through `Netcore.Client_frames` as a
    netback hands them over (a frame at a time, each callback awaited).
    A self-test of it with a room wait of its own: held without room,
    then handled in order; a cancel while held ends the callback with
    `Lwt.Canceled`, the frame unhandled; a handler asleep on ARP holds
    nothing; the cap of 256; a handler that fails (10 cases).
  - A client faster than the wire: the guest pauses the NIC's sending
    (TCTL.EN, a test hook) for 50 ms and sends 600 datagrams from the
    client to the host, a frame at a time: the client is held once the TX
    ring is down to its reserve, nothing is dropped, the netvm's own frame
    written meanwhile goes at once, and the host gets all 600 in order.
    Without the wait for room: 280 uplink write errors, the netvm's own
    frame refused, 320 of the 600 at the host. Then the wait's time limit:
    with the NIC paused it gives up after 100 ms, counted.
  - The router's checksum checks, called as the router calls them (17
    cases): from the uplink a wrong checksum or the pseudo-header sum
    alone is refused unless the NIC found it right, and the NIC's verdict
    counts for TCP and UDP only, never for a fragment; from a client the
    pseudo-header sum alone is taken and counted as offloaded, a full
    right one taken and not counted (unless, about once in 65535, its
    checksum equals the pseudo-header sum), a wrong one refused. It fails with
    the NIC's verdict trusted for a fragment or for ICMP, with offloaded
    checksums taken from the uplink, or with the verdict wired on.
- **ring** (`test-ring.sh`): the vendored shared-memory-ring's back end as
  patched, built natively on a 256-entry ring, each case on a fresh ring:
  against the `req_prod` a client writes (honest use, one a ring and one
  ahead, one behind, a full ring with no room to answer and then room, the
  32-bit wrap) and its notification check against Xen's macro (the
  frontend's `rsp_event` inside, ahead, just past the wrap); `take_requests`
  taking what `ack_requests` takes, within the same bounds, and leaving
  `req_event` alone; and a ring that another back end has served before,
  taken over where that one stopped, what it left unanswered first: 26
  checks; unpatched, 8 of the first 12 fail (the next 4 need
  `take_requests`), and 8 of the last 10 without `-attach`.
- **igc** (`test-igc.sh`): the driver built natively against a simulated
  I226-V (`test-igc/card.ml`: registers, PHY, both rings) and a clock the
  test moves on. A NIC that stands still is restarted after 5 s, then sends
  and receives 2500 frames each way; frames that waited, and writers that
  waited for room, are not sent later; one the reset does not help is
  restarted once a minute; none of it while frames flow, with nothing to
  send, without link, under PAUSE, or switched off; the NIC is not touched
  for 3 ms after its reset, also when the unikernel ends then, and not
  started again once it is ending. After the reset the card has neither
  its address nor a link until the driver has set it up; a frame half
  received before it is forgotten. A frame for which there is no memory is
  dropped and the next ones received; while memory is short, 3000 are
  dropped without a buffer for any; and at the end the card is quiet and
  given back to the firmware; PAUSE frames advertised, obeyed and counted,
  also after a restart, and not on a half-duplex link; with
  `rx_gather_us`, a stream's frames collected into larger batches with none
  lost at 1 Gbit/s, a single frame and a large batch not held up. 54
  checks; the driver without the watchdog fails 13 of the first 31.
- **xenstore** (`test-xenstore.sh`): the vendored XenStore client as
  patched, built natively, against a xenstored in memory
  (`test-xenstore/xs_store.ml`): 20000 writes of a client's frontend state,
  which netback watches, and 20000 late events of a watch that has ended,
  leave nothing behind (unpatched, 232 bytes each); requests are answered
  after them, and the wait ends when the state says so.
  A transaction whose body fails, raises or is given up is ended without
  its changes, and the body's exception reaches the caller, also when
  XenStore refuses that last request (without the patch xenstored keeps
  the transaction open).
- **qrexec** (`test-qrexec.sh`): `unikernel/qrexec_agent.ml`, with the
  vendored mirage-qubes' messages and vchan as patched, built natively over
  vchans in memory (`test-qrexec/`), the test playing dom0's daemon and the
  other end of each call: a call from dom0, with the longest messages there
  are; a message that does not belong into a call, or of a length that no
  message has, ends that call, with its exit code, and no other; a call
  from another qube is refused with nothing of it mapped; a call to dom0
  that is answered, refused, not answered, answered too late, or answered
  without a hello; the longest service name; the end of the vchan to dom0.
  The pages a client has unmapped are out of reach there: with vchan 6.0.2
  as it is the test ends at one, as the unikernel did at a message of an
  unknown kind; with the agent as it was, 3 of the 29 checks fail.
- **clients** (`test-clients.sh`): `unikernel/dao.ml` and
  `unikernel/client_vif.ml`, with the vendored netback, built natively
  against the same xenstored in memory, the test playing dom0: a client, or
  one of its vifs, that is removed between two of our reads takes only
  itself away; any other error of XenStore's, and a refused watch, is
  logged once, leaves the clients it is about as they are, keeps no other
  from being served, and has all looked at again each second until it is
  over (the unikernel ended before: 8 of the first 14 checks fail). And one
  vif from connection to connection, the test playing its frontend: it
  connects, sends, and is destroyed; closes and comes back 20 times, and
  again and again without a pause of its own; stays connected when our end
  closes, and goes on over the rings it has; begins anew without a close;
  goes before it has connected, or once it has closed; is detached, in each
  state it can be in, the pause after a failure and the time between two of
  our writes among them; and fails to connect again and again. What dom0 and
  the client see in XenStore at each step, the pauses, a warning for each
  connection that fails and none for others, and no ring, event channel,
  watch or sleep left over, also when a step of the teardown fails or the
  link breaks while XenStore has not answered yet (the netback without
  `-again`, connected once: 17 of 28 checks fail). And XenStore refuses each
  request in turn, alone and with the next one, while a client closes and
  comes back and while dom0 takes the vif away: the client is served, or the
  vif gone, within 3 s (of these 44 checks 15 fail with the netback without
  `-refused`, 12 with a removal that is tried once). And who has an address
  that several vifs come with (`unikernel/address.ml`). Then the
  client side as a whole: `unikernel/clients.ml` with the real `netcore/`
  on a card whose wire the test holds. A client's datagram goes to the
  LAN, a connection that ends leaves nothing in the router, of two vifs
  with one address the one that has it is heard and answered, and keeps its
  flows when the other connects again, and while memory is short a packet
  is refused before it is copied.
- **netback** (`test-netback.sh`): the vendored netback as patched
  (mirage-net-xen's library, with the patched ring) built natively, with
  stand-ins for mirage-xen (grant copy and mapping, event channels) and
  io-page in `test-netback/`, and the test playing the client's netfront:
  it writes TX requests into the shared ring and reads the responses.
  Honest traffic (one-slot, three-slot and GSO packets): delivered whole,
  each request answered once with its own id, a NULL for each extra slot
  and no other, right after its packet's first response (the order
  Linux's netback writes and Windows' xenvif asserts in checked builds),
  every slot back. A request that does not parse (an offset past the
  page), a grant copy that fails in the middle of a GSO packet or on its
  first fragment (the extra slot's NULL still right after that
  fragment's ERROR), a GSO packet whose sizes do not add up: every request
  answered, counted, the ring's 256 slots all back, and the packet sent
  after it, where there is one, through; 300 requests that do not parse,
  then a packet that still goes through. A close while a callback sleeps,
  in the middle of a batch or on its last packet with a NULL owed: nothing
  written to the rings after the teardown, the listener ends. A cancel of
  the listener while a callback sleeps: it ends with `Canceled`, the rest
  of the batch answered ERROR with its own ids and pushed, and a listen
  after it answers no honest request NULL. The receive side (the test
  posting the client's RX requests, storing `req_prod` and deciding on its
  event apart, by ring.h's rule modulo 2^32): a writer parked for want of
  receive requests while the listen loop's callback sleeps; the client
  posts one, the listen loop banks it before the client reads
  `req_event`; the writer is woken by the bank, `req_event` still covers
  the push (the client notifies), the frame arrives. Without
  `patches/mirage-net-xen-2.1.9-rx-wake.patch` the write never completes
  (3 checks fail, and a writer parked for a client that closes stays
  parked: a fourth); with only its `take_requests` half, the wake by the
  bank and the close fail; with only its condition, the notification
  check. Batched grant copies: a three-page frame to the client in one
  hypercall, a client's packet in two slots read in one (both fail
  without `patches/mirage-net-xen-2.1.9-copy-batch.patch`: 3 and 2), a
  failed copy in the middle of a frame (that slot answered with an error,
  the others and the next frame whole). A frame for a client with a
  request posted written before the write returns, data_validated (with
  no flags, as one port of this path had, it fails), and one written while
  another waits for requests going after it; a client's MTU of 48, 575,
  576, 9000 and 70000 taken as 1500, 1500, 576, 9000 and 1500 (without
  `patches/mirage-net-xen-2.1.9-mtu-range.patch` it fails). While memory is
  short, 100 frames in 250 slots: no copy, each request answered `ERROR`
  with its id, each extra slot `NULL`, and the next frame there is memory
  for delivered (without `patches/mirage-net-xen-2.1.9-accept.patch` there
  is nobody to ask). 200 malformed requests or packets of four kinds, 200
  that cannot be read, 200 small and 200 large frames for pages that cannot
  be written, and 200 callbacks that fail: at most three log lines for each
  kind (without `patches/mirage-net-xen-2.1.9-log-limit.patch` 200 to 600),
  and under `Netcore.Log_limit`, which the unikernel installs, the first
  fault of the next client is said as well.
  Then a client that is a mirage firewall: `test-netback/data/fwnet-tx.cap` holds the
  transmit slots, and the bytes they name, that qubes-mirage-firewall's
  netfront wrote (its unit test `upload_replay.exe -noblank -out FILE
  data/core-tor-tx.cap`): for a Linux client's upload in frames of up to
  45 segments; for what qubes-mirage-tor's netfront wrote of its own TCP
  stack's (bulk, cells, two connections, and up to the longest frame there
  is, 65,549 bytes in 18 slots); for other segment sizes and lengths with
  0 to 40 bytes of TCP options; and for a netvm that takes no GSO frames,
  for which the firewall cuts them. Each is put in the ring as it stood
  there: every frame handed on once, whole, with its descriptor's size or
  none; every slot answered in place, a NULL for each descriptor; no fault
  counted; a grant copy a request, a hypercall a frame. 48 checks, the
  last 10 these: with the descriptor's size lost or its bytes swapped, its
  NULL late or missing, the descriptor taken for a request or the last
  request lost, 8 or 9 of the 10 fail; with a piece copied to the wrong
  place 6 do, and none of the other 28.
  With `NETBACK_COST` set it prints the bytes allocated, copies and
  hypercalls per client packet, and per MB of an upload in frames of 45
  segments and of one. Of the first 18 checks, without the R4
  patch 11 fail (after the 300 bad requests the client has 0 of its 256
  slots; after the cancel nothing is pushed); with only the GSO patch 14
  fail (also: after the close the netback writes the TX ring and handles
  the next two frames, and the cancel is swallowed). Each part of the R4
  patch has a mutant that fails its checks. Against unpatched upstream
  2.1.9 (= main), adapted to its API and sending no GSO except in the
  sizes case (2.1.9 does not offer GSO to clients and reads the extra slot
  as a request, so that check means nothing there), 12 fail: the R4 paths
  it has, the close and the cancel. The netback's TX side, its
  close and (since the receive-side cases) its writes to a client are
  tested; XenStore and the real hypervisor are not; a packet whose handling raises before its
  first fragment (a failed allocation) is answered by reading the code
  only.
- **gro** (`test-gro.sh`, a native build): Gro as the router wires it
  (the router's send of a coalesced packet is `Gro.write`, which the test
  calls too; its link caps large packets waiting with `Large_budget`, as
  `unikernel/clients.ml`'s does), the netback as patched and mirage-nat's
  `Nat_packet`, with
  test-netback's stand-ins, and the test playing the client's netfront
  on its receive ring (requests posted, responses and the GSO descriptor
  read by ring position, as Linux's netfront does). Fifteen streams of
  segments as they arrive after NAT (1448 bytes with timestamps, 1460
  without, a path MSS of 1380, 1000-byte segments, 16 KB writes with PSH,
  three connections interleaved with window updates, no DF with ids
  counting up, DF with ids three apart, with a fixed id and on every
  other segment, 200-byte interactive writes, a client MTU of 1400 under
  1448- and 1300-byte segments, shorter segments without PSH inside a
  stream, longer segments after shorter ones) go through Gro in batches
  of 64 and the netback. A client that takes GSO frames and cuts each at its
  descriptor's size, as Linux's stack does, gets each connection's
  segments exactly as the plain path writes them (but for DF, which the
  plain path clears and a coalesced packet keeps, and for a fixed-id
  sender the id), every frame's checksums right, descriptors TCPv4, of
  536 or more, and at most 18 slots. A client that cuts a large packet at
  its own MTU whatever the descriptor says, and only with DF, as a mirage firewall
  does for a client of its own without GSO, gets each connection's bytes
  in order, nothing it would fragment. A client that does not take GSO
  frames gets the plain path's frames byte for byte; the plain path is
  the plain path. A case checks the descriptor of a 1380-byte stream says
  1380, one that segments of 535 bytes go as they came and those of 536
  merge, and one that a client that stops reading has at most 4 large
  packets waiting for it, then segments as they came, and gets them all
  in order once it reads. Then the receive ring itself, for 18 streams
  addressed as qubes-mirage-firewall's test addresses its uplink (bulk
  1448 with timestamps with GRO and without, 1460 without, a path MSS of
  1380, 200-byte segments, left alone, 536-byte ones, pairs of 600: a frame
  within the MTU with a descriptor, PSH boundaries, three interleaved
  connections, a retransmission, a segment out of order, no DF, ids three
  apart, PSH on each, a FIN, timestamps that change, two SACK blocks, the
  longest packet: 65,549 bytes in 17 data slots): every data slot
  data_validated and not csum_blank, more_data on all but the last,
  extra_info on the first of a coalesced one and its descriptor GSO
  TCPv4 with the segments' size and no more extras, offsets 0, the IPv4
  total length and checksum, the TCP checksum full and valid over the
  whole payload, DF on a coalesced packet only and its id the first
  segment's; with `GRO_CAPTURE=FILE` the slots, their bytes and the batch
  boundaries are written to FILE (the same on every run, whatever the
  length of the other streams). 81 checks (63 before the ring's 18); a
  packet size one short in `Gro.write` fails 36, a descriptor of 1 there
  26, no cap in `Large_budget` (or a count never taken off) the stalled
  client's, a shorter segment that does not end its packet, or a longer
  one merged, the two streams with such segments, and a floor of 535 or
  537 its own. It prints the cost per MB of payload, GRO off and on.
- **copy-batch** (`test-copy-batch.sh`, a native build): mirage-xen's
  batched grant copy stub, the C cut from the patched `gnttab.c`, against
  a stand-in hypercall that records what it is given: three copies out
  and two in, each in one call; the single copy's rules applied to each
  operation (across a local page, past the remote page, over a page, past
  the buffer, negative: refused alone, the rest submitted, every status
  where it belongs); Xen's own status per operation; the hypercall
  failing; 33 operations, short arrays and a negative count refused with
  nothing submitted; 32 in one call. 8 checks; with the statuses stored
  in submission order instead of by operation, 2 fail. The stub has not
  run on Xen. And the end of a grant, cut from the same file, against a
  peer that takes the page between the look at the flags and the exchange:
  "still in use" at once, and after 16 rounds whatever the flags do. 7
  checks; without `patches/mirage-xen-9.0.1-end-access.patch` 3 fail.
- **netcore** (`test-netcore.sh`, a native build): all of `netcore/` as it
  is, with the libraries it is linked with; the test plays the client qubes,
  the LAN on the NIC's wire and the clock (`test-netcore/`).
  - `fragments`: packets of 121 to 23000 bytes in fragments of 8 to 1480,
    in any order, UDP and ping, from a client and through the NAT to one;
    1600 fragments and never the rest, from the LAN, from 1, 3 and 8
    clients: at most 250 KB in use for one of them and 1 MB for all (the
    cache before kept 12 MB for one client and 97 MB for eight, since it
    counted the payload only and kept a view of each frame); 10 seconds
    later nothing, though nothing more comes; nothing kept of a fragment
    without payload, beyond the longest packet, or with a source address
    that is not the sender's; another client's packets in part and the
    server's complete all the same; nothing waits while memory is short,
    and no frame, from the LAN or from a client, is taken then.
  - `arp`: 65,000 pings from the LAN from as many addresses, each of which
    answers ARP (at most 400 KB in use for them, 10 MB before), and a client
    that sends to random addresses: 50 looked up a second, the gateway, the
    resolver and the hosts in use known all the while, neither at the
    expense of the other; which host is forgotten, never one that a packet
    waits for; one that sends to 32,000 addresses where nobody is, 400
    seconds long (2880 of them are looked for), while 40 hosts found before
    stay known; a new host is asked for once and gets the packet that
    waited, 60 at once do; answers that nobody asked for are not learned.
  - `nat`: two clients and their connections (UDP, TCP, ping). ICMP errors
    of six kinds about a client's own arrive, from it and from the uplink,
    through the redirected DNS as well, and those about another's or about
    a packet that never was go nowhere, whatever the rules; 3000 new
    connections of each protocol in a table with room for 550 push out the
    client's own only; two clients never have one port to one server; new
    rules, a client that leaves and a new uplink address end connections
    both ways. With Mirage_nat_lru and before the change to ICMP errors, 10
    of the 20 cases fail.
  - `rules`: tables of a qube's rules as dom0 writes them in QubesDB, a
    packet and the verdict, which is that of Qubes' own agent
    (`qubesagent/firewall.py`) but for names that do not resolve:
    `specialtarget=dns` with and without `proto=` and `dstports=`,
    addresses, ports, ICMP types, names, gaps in the numbers, and what
    makes the rules a refusal of everything.
  - `dns`: the lookups for rules with a name. Two that are out with one id
    each get their answer; one from another server, port or id, or about
    another question, is passed over and the right one after it still
    counts; the ports of the queries and those of the clients' UDP, up to
    where no port is free. And a packet that waits for its name while its
    client, or the client's rules, change goes nowhere. With the rules'
    verdict taken as it comes that case fails, and with the lookups as they
    were, found by id alone, 4 of the 7 others.
  - `notify`: the service names that the notifications call, for ten
    reasons why there is no uplink and for a network's name of 31
    characters: no longer than qrexec takes, and only its characters.
- **nat** (`test-nat.sh`, a native build): `netcore/nat_table.ml` against a
  plain model, a list of connections by age: 200,000 random operations on a
  small table (translated both ways, added, evicted, removed), the same
  answers and a sound table after each; keys that a client can choose spread
  over the table's buckets. And `netcore/my_nat.ml` with the
  vendored mirage-nat, for TCP, UDP and ICMP echo, two clients' flows to
  one server: a new flow's first packet, added and translated, and its
  answers; a packet with no hop left told apart from one of a flow the
  table does not have, both ways; a flow that is added again 500 times, as
  when more of its packets came while the rules waited for the DNS, keeps
  its port and every other flow its own; one added again with no hop left
  is refused. 19 checks; without the look-up before `add`, which refuses
  a flow that the table knows, 3 fail (none of the 500 is let through; no
  other flow loses its port), and with an expired packet answered as an
  unknown flow's, 3.
- **router-plain** (`test-peer.sh router-plain`): the router suite in the
  default configuration, `--client-gro` off, since the suite above runs
  with it on: the same checks, with GRO's replaced by one that nothing was
  coalesced.
- **notify** (`test-notify.sh`): `netcore/notify.ml` against a fake clock,
  17 scenarios: boot with and without a link or a lease; a 1 s flap and 10 s
  down; a minute of 1 s flaps (nothing sent); 2 minutes of 4 s changes
  (rate limited, ends connected); a refused dom0 service (not called
  again); `TorSetAP` refused once, then core-tor asks (answered), and
  refused every time (still sent with each connection); `WifiMonitor`;
  `WifiRequestAP` (rate limited; asked during a 1 s glitch, answered once
  the state has held again); no `--net-name` (no `TorSetAP`, even when
  asked); an uplink failure's message; a call that hangs (timed out at
  20 s) and slow calls (order kept). Against a notifier without its
  debounce and rate limit, 11 of the first 13 failed; the 4 added with the
  fixes below fail against the notifier before them (91a8df6).
- **memory** (`test-memory.sh`, a native build): `unikernel/memory_policy.ml`
  against a fake clock and a fake heap, 37 checks: nothing forced above 25%
  free; at 25%, one collection, then none for 5 s (100000 packets), the
  next at 5 s, one per 5 s over 6 minutes stuck there; below 20% after
  one, critical (traffic dropped); while critical between 20% and 25%,
  the next after 1 s; below 20% before any collection, critical at once
  and a collection, then one per 100 ms and no more (10 s of packets);
  the third trial's crash replayed (25% to 34%, then 11% 2 s later:
  critical and collected at once, not 3 s later); back above 25%, ok at
  once with no collection; the count, time and before/after figures kept.
  Without the 100 ms path, 9 checks fail; without "critical at once", 1.
  The backoff: stuck at 25% with nothing freed, waits of 10, 20, 40, then
  60 s over 6 minutes; a collection that frees 2 points, the next 5 s
  later; memory above 25% for a moment, back to 5 s. Without the backoff,
  8 fail; without its cap, 6; without either reset, 1 or 2.
  The compaction: only where a collection leaves 25% or less,
  one a second at most, as rare as the collections where it frees nothing,
  and the time counts from its end; without it, 9 fail. And
  `unikernel/forced_gc.ml` against OCaml's own collector, 3 checks: at least
  3 more cycles while ten times the heap is allocated, 1 or 2 after a bare
  `Gc.full_major` or `Gc.compact` (2 fail).
- **router-hostile** (`test-peer.sh router-hostile`): a second client
  (10.137.0.51, logging whatever reaches it) and a lease whose gateway and
  resolver are that client's address. Neither the first client's packet to
  that "gateway" nor its DNS reaches the second client; an on-link host is
  still reached.
- **router-idle** (`test-peer.sh router-idle`): the router with
  `--idle-poll-ms=1000`: about 1 sleep a second when idle (1.0 here); a
  client's UDP datagram sent half-way through such a sleep gets its answer
  as fast as without it (2–6 ms here, where the sleep would hold it about
  500 ms), each write having ended one.
- **router-gro** (`test-peer.sh router-gro`, `--client-gro=true`): the
  igb wired to the peer as well (UQP, UHP), which plays the LAN (DHCP,
  ARP) and a server sending a client's download with DF, its segments
  back to back in bursts, so that a burst reaches the driver in one
  batch. Without DF none is coalesced; 1448-byte segments with
  timestamps in bursts of 32 go to the client as coalesced packets (27
  packets for 767 segments here, 28 a packet), each with right IPv4 and
  TCP checksums and a gso_size of 1448, cut again by the virtio test link
  at it; PSH on every segment, none coalesced; 1380-byte segments, a
  gso_size of 1380; every byte in order each time, every frame on both
  links with right checksums and zero padding. It proves Gro, the router
  and the driver's batching in the image, not the Xen ring (`gro` and
  the firewall's replay of its output are that). 9 checks.
- **router-gather** (`test-peer.sh router-gather`): the same checks with
  `--rx-gather-us=250` as well.
- **router-gso** (`test-peer.sh router-gso`, wired as router-gro): the
  other direction. The frames that qubes-mirage-firewall's netfront wrote
  for this netvm (`test-netback/data/fwnet-tx.cap`, which the netback
  suite reads from the ring) are given to the router with their segment
  sizes, as the netback hands them on; they come from the client in pieces
  to UDP port 9002 of the gateway, as virtio carries no such frame. Each
  frame on the wire is compared with the segment that Linux's software GSO
  would cut there: addresses, the NAT's port, a TTL one less, ids counting
  up, no DF, sequence number, options, flags, window, payload, both
  checksums, and the bytes of each connection in order; `gso_frames`,
  `tso_frames`, `tso_segments` and `csum_offloaded` rise by exactly what
  was sent, and nothing is refused. 178 frames, 52 of them aggregated,
  1.06 MB, leave as 815. The server's answers come back to each
  connection's own port. The first 103 frames again, handed over at once
  with the NIC's sending paused for 50 ms: the client is held, nothing is
  lost and all of them leave in order. An aggregated frame to a port the
  rules drop: nothing on the wire. 19 checks. With the segment size
  changed or not passed on, every such frame sent the plain way, DF kept,
  the last byte lost, or one of the NIC's buffers short or overlapping,
  10 to 12 of them fail; with the ids lost 7, with the size lost only
  where a connection gets its port 4, without the wait for room in the
  NIC's ring the one for that. What it does not show: the TCP checksum's
  seed, the header lengths and the request for the IPv4 checksum in the
  descriptors (QEMU's igb works these out itself: broken, all 19 pass),
  FIN and PSH on the last segment (it clears them there too), and the
  padding of a last segment under 60 bytes, which the I226 adds
  (TCTL.PSP) and QEMU's igb does not. An aggregated frame that would fit
  the link in one piece the firewall never sends; the router suite has
  one.
- The idle-polling checks were also run against broken variants, and each
  failed the check aimed at it: with `--idle-poll-ms=1` (the old 1 ms
  polling) both rate checks (about 870 sleeps a second); with broadcasts
  counted as traffic, the broadcast check (about 880); with the link checked
  every 1000 rounds instead of by the clock, the sampling check (0.0 and 0.2
  samples a second); without the write's wake, the round-trip check
  (507–511 ms) and the wake count (none).
- Checks added for a fix were also run against the code before that fix,
  and failed there: the isolation checks (the router before the audit), the
  DHCP renewal-flap check, and the dom0 script's checks for `status`, a
  crash or Ctrl-C during `switch`, re-running `install`, and escape
  sequences. In the third review round's commit, 25 of the dom0 script's
  47 checks then failed against the script before it (R4.3 ids, `--` for
  kernelopts, the rollback list, signals, autostart, `qvm-run`'s input,
  `qvm-pci` failing); with that round's changes undone in its test
  unikernel (no log limiter, the NAK taken as no answer, every hop looked
  up, both spoofing checks and the port-53-only rule off), the raw (2 KB
  buffers) and router suites failed exactly the five checks about them
  (597 ARP messages logged, DISCOVER 20 s after the NAK, 1201 frames sent
  during the sweep, the spoofed datagram delivered, port 5353 translated)
  and passed the other 53.
- **dom0 script** (`liteqube/test/run.sh`): `lq-mirage-net.sh` against fake
  `qvm-*` tools. Like the real ones, the fake `qvm-run` starts a halted
  qube, `qvm-prefs` refuses a value that starts with `--` unless `--` came
  first, and `qvm-pci` lists devices as R4.2 does or, in a second set of
  checks, as R4.3 does (the NIC behind a bridge as
  `dom0:00_1c.4-00_00.0`, assignments only with `--assignments`), and
  assigns only an id it lists. Checked: a healthy switch (autostart cleared
  on core-net before it is set on core-net-u; `qvm-run` reading
  `/dev/null`, not the terminal); rollback after a degraded unikernel, no
  link in time, a client that will not attach, a qube that will not start,
  a qube that stops while `switch` waits (not restarted behind its back),
  Ctrl-C (sent, as a terminal does, to the process group: the command
  running dies too), a closed terminal (under `script(1)`, killed: SIGHUP,
  and every write fails), output through a pipe that breaks, a second
  Ctrl-C during the rollback, and either autostart change failing (rolled
  back; never both qubes autostarting); a rollback that cannot set
  core-net's autostart (says so, keeps its list); re-running switch;
  switching again after a rollback, and after a switch killed half-way
  (refused until `rollback`); a rollback leaving alone a qube whose netvm
  was changed since; R4.3's device ids, and R4.2's taken for them; the WiFi
  card refused; `check` and `switch` with `qvm-pci` failing; `status` on a
  halted qube, and with a NetStatus and logs of many megabytes;
  `uninstall`, and when it refuses. `install` from a build-qube directory: checksums computed in
  dom0, escape sequences planted in `SHA256SUMS` never reach the terminal,
  a damaged or oversized file refused, the temporary copies removed however
  it ends, the qube created if missing, and a second `install` keeping
  kernelopts and autostart, or setting kernelopts given (with no space,
  like `--logs=*:debug`). The notification policy `install` writes (also
  without core-tor, and the old one kept when `qubes-policy-lint` refuses
  the new one); the `WifiRequestAP` rule `switch` writes and `rollback`
  removes, absent after a failed switch. The trial (`try`): autostart
  untouched; the watcher running before the first client is disconnected,
  and no switch if it cannot start; a rollback once the time is up
  (`extend` shorter or longer moves it; a dead watcher is replaced by
  `extend`, and `status` warns of it); `keep` moving autostart, after which
  the watcher ends without rolling back; a late watcher of an earlier
  trial acting on nothing; `keep` waiting for the lock; a restart of dom0
  mid-trial (another boot id: `status` says to roll back, `keep` and `try`
  refuse); Ctrl-C during the switch (rolled back, the watcher ends); a
  failed probe rolling back at once, or not with `LQ_MIRAGE_NET_ON_FAIL=stay`;
  `test` failing on an error in this boot's console (not an earlier
  boot's), on a new DMA fault for the NIC (not another device's, not
  `iommu=debug`'s map line, not one there at the start that the ring has
  dropped since) and on a halted qube, warning on counters, skipping the
  probe without a disposable template, with a Whonix one or with a qube
  that is not one, leaving alone a qube of the probe's name it did not
  create but removing one it made and could not mark, creating no probe
  once core-net-u has stopped, stopping at once on Ctrl-C during the
  probe, a WARN for a download with no result, and the kill test; the
  evidence saved before each rollback (a failed switch's NetStatus
  included), the last 10 kept, and `report` sending only what it has not
  sent. From the reviews of the trial: `keep` and `extend` refusing a
  switch that did not finish (`status` warns; the refused `extend` leaves
  the trial's end as it was); the watcher telling the desktop that its
  rollback failed, then trying again and succeeding, or failing three
  times (never saying "back on", the lock free between attempts, `status`
  showing it), giving up its retries after an `extend`, logging the real
  status, and rolling back as soon as core-net-u stops, but not while
  qubesd does not answer, nor when core-net-u runs again by the time it
  has the lock; `rollback` given Ctrl-C or a hangup going on to the end,
  and moving no qube when `qvm-ls` fails or its list cannot be saved;
  `test` waiting for the lock; `install` refused during a trial; `extend`
  taking the trial's own length, starting a watcher when run from the
  watcher's own copy, and leaving the trial's end as it was if no watcher
  starts; `status` after a restart in which core-net-u was started as a
  netvm; the probe made with no netvm and connected once it runs (so
  core-net-u stopping just before is not hidden by the probe starting it
  again), a half-made one removed (a property failed, or Ctrl-C in
  `qvm-create`), a wedged one ended at its time limit, a Whonix template
  told by its template's name, a template without curl; the NIC's fault
  lines saved at the trial's start, a first line cut by the ring's wrap,
  a repeated new fault counted; `report` cut part-way, and a list per
  qube; Ctrl-C during a probe that goes on not leaving the lock held.
  From the third review: Ctrl-C, or `qvm-shutdown` giving up, while
  core-net goes down (the rollback waits for the halt, or kills it after
  `LQ_MIRAGE_NET_HALT_TIME`, before it starts it; a rollback run again
  does not stop it again; a qubesd that stops answering then is not taken
  for "halted"); a refused shutdown of core-net (stopped cleanly, not
  killed), or one refused because a qube started on core-net meanwhile,
  a core-net put back by hand, or a mark from an earlier boot (core-net
  not stopped under its qubes); a `qvm-start` of core-net-u that hangs
  (cut at `LQ_MIRAGE_NET_START_TIME`, or at once on Ctrl-C, its leftover
  not holding the lock) or that qubesd finishes later (killed, then
  core-net started again); a core-net-u that will not shut down killed
  before core-net starts; `status` bounded, reading no key; `check`
  running `xl info` with sudo; `try` refusing when sudo would ask the
  watcher for a password (no notice), and a watcher whose sudo fails
  later saying after its third attempt that no more will come; and a
  watcher ended by a signal telling the desktop, but not one that ends
  with its trial. ASPM L1.2: turned off on the NIC's link once
  core-net-u has started (on R4.2 and R4.3, through the bridge), left off
  by `rollback`, said so when off already, left alone with
  `LQ_MIRAGE_NET_ASPM=keep`, a switch going on with a warning when dom0
  has no per-link control or the write fails, written 1 then 0, as root
  (the fake `sudo` logs writes to sysfs), even when it reads 0 already, a
  boot drop-in (run as root, systemd reloaded) that `rollback` removes,
  `aspm`, and `check` showing it all; 15 changes that break these (no
  call, the call before the start, `keep` ignored, no address, a failed
  write ending the switch, no 1, skipped when it reads 0, no sudo, no
  drop-in, not removed, its directory left, run as the unit's user, no
  reload, no `aspm`, `check`'s hint under `keep`) each fail a check.
  A rollback that cannot begin: tried again, and what is said when it
  stays so. The restart of mirage firewalls after a switch, a try and a
  rollback: after every client is back and autostart is set; a halted one, a Linux one and a mirage qube
  that serves no qube left alone; `LQ_MIRAGE_NET_RESTART_FW=none`; one
  that does not start again (rollback done, says how); 9 changes that
  break these (no call, the call before autostart, `provides_network`,
  the kernel's name, `none` or `running` ignored, a failure ending the
  rollback, no start, no check of the setting) each fail a check. The same
  after a rollback that goes through at its second attempt only, that fails
  five times after the qubes are back, or that is killed then; and a
  firewall that does not shut down: named, and restarted later. One that
  was started by hand and then halted on purpose is left alone.
  The suspend hook (18 checks): written and enabled by `switch` (after
  autostart is moved), `try` and `keep`, before qubesd's own unit,
  in `sleep.target`, running the script's copy; `sleep-pre` halts
  core-net-u and marks it, or rolls back during a trial; `sleep-post`
  starts it again, turns L1.2 off again, then restarts the mirage
  firewall behind it, and does nothing with no mark, starts nothing while
  core-net runs, and tries 3 times; a lock another command holds is
  waited for at most `LQ_MIRAGE_NET_HOOK_LOCK_WAIT`; after a trial's
  rollback the hook stays and `check` says so; `rollback` removes the
  hook, `LQ_MIRAGE_NET_SUSPEND=none` writes none. 12 changes that break
  these (no unit, not enabled, no ordering before qubesd's, no mark, no
  L1.2, no firewall restart, the trial ignored, not removed, one try,
  core-net ignored, the lock waited for without limit, none from `try`)
  each fail a check.
  Questions that fail (43 checks; 40 fail with the script before them).
  The fake `qvm-ls`, as the real one, prints `-` for what qubesd did not
  tell it: all of a qube but its name, state and class, or its netvm or
  kernel alone. `rollback`, `switch`, `try` and `uninstall` then change
  nothing and name the qube, or ask for the missing part and go on; one
  question that fails, or two, changes nothing for any command. A qube put
  on core-net, or taken from it, while "Proceed?" stands: nothing
  switched. core-net-u seen stopped once, or three questions failing,
  before its link is up: no rollback. Neither kept nor said to be, no
  static address written over, core-net not stopped by force without an
  answer; core-net-u halted before a suspend all the same, or named and
  restarted after it.
  Of 93 changes that each break one of those properties, the 82 written
  before the third review each failed at least one check when written; on
  the final script only 26 have been run again (all fail a check: the run
  was stopped for lack of memory), and the 11 for the third review's
  findings not at all. The changes include
  autostart moved by `try`, the watcher started after the first
  disconnect, a watcher ignoring its token, the marker left by `rollback`
  or `keep`, evidence saved after the qube stops, the whole console log
  read, no boot check, no lock, and at least one for each of the reviews'
  fixes. What the fakes cannot show: how
  qubesd, qrexec and PCI passthrough behave, how long things take (qubesd
  restarting, a qube starting), and the real tools beyond their argument
  parsing, list formats and the behaviour modelled from their source (as
  read in qubesadmin 4.2.18 and 4.3.35).
- **hvmboot** (`hvmboot/test/run.sh`): a probe payload checks the multiboot
  magic, the command line, that both PICs and the I/O APIC entries are
  masked when it starts (the I/O APIC's are masked after reset already, so
  that check shows the state, not the shim's work), and that it survives
  `sti` with an empty IDT; a negative control (IRQ0 unmasked) must make
  QEMU exit by itself, not by the test's timeout.
  The real `qubes-net.xen` is loaded and reaches 64-bit solo5 code, with
  the command line copied into solo5's buffer.

## Audit (2026-12-14)

Two code reviews by AI agents (Claude, run separately from the session
that wrote the code, with the code and its references; not an outside
audit): one of the driver, DHCP client and boot shim, one of the router,
Qubes glue and dom0 script. They reported 28 findings (their notes:
`docs/audit-2026-12-14/`, ids A1-A12 and B1-B16): 22 fixed, 3 in part, 3
open. Fixed:

- **critical**: the BAR mapping read solo5-xen's page tables, which are
  unmapped: the first driver step on Xen would have page-faulted.
- **high**: one client could stop all uplink forwarding by filling the 64
  ARP slots, which also held packets for cached next hops; the slot count
  leaked for good when the uplink was re-addressed; a hostile lease naming a
  client's address as gateway or resolver let one client reach another.
- **medium**: a client ICMP error matched against another client's NAT entry
  was delivered to that client; a malformed netback request from one client
  ended the whole unikernel; nothing bounded frames queued behind a client
  that stops reading; a link flap went unnoticed during renewal back-off;
  the dom0 `switch` treated "qube started" as "works", and could overwrite
  its saved client list when run twice.
- **medium-low** (A4): after a NAK and one lost packet, DHCP waited for the
  lease to expire (at first fixed in part: after a NAK during a renewal's
  wait it started over at the next attempt, half the remaining lease later,
  not at once; fixed in the third round below).
- **low**: predictable NAT ports; DNS replies taken from any source; an
  unresolvable `dsthost=` drop rule skipped instead of failing closed;
  reassembly accepting more than 65535 bytes; per-packet warnings a client
  could trigger; a thread per frame received from the uplink, without bound
  (frames from clients still get one each: see *Memory*); no settle time
  after the MAC reset and no MAC validation; bus mastering on before the
  reset; DRV_LOAD not set again after init; COMMAND writes also clearing
  STATUS bits; in the dom0 script, checksums written by the build qube
  printed to the dom0 terminal, `check` stopping at the first problem, R4.3
  device ids not recognised, `switch` not repeatable after a rollback, and
  no handling of an interrupted run.

Fixed in part:

- **medium** (B6): the NAT table is larger (8192 entries: 6144 TCP, 2048
  UDP and 128 ICMP, where it was 5000 plus 100; 16384 for a while, halved
  after the hardware trials for memory), but it is still one LRU for all
  clients with no timeouts, as in qubes-mirage-firewall. About 3000 new
  TCP connections, 1000 UDP flows (clients' DNS queries included) or 64
  ping ids, from any client, drop every flow of every client that was idle
  meanwhile. A later flow of one client to the same server and port can
  then be given the dropped flow's uplink port, about one chance in 64511
  per new flow; the server's further packets for the first qube then reach
  the second, and the second's packets go out on the first's connection.
- **low-medium** (A5): DMA is now stopped when the unikernel exits through
  OCaml (shutdown, exit, an exception), not after a solo5 abort, a CPU
  fault or a kill.
- **medium** (A2): TX writes no longer poll for 100 ms with no link; but
  frames queued in the second before a link loss is noticed go out when the
  link returns, possibly on another network. Linux resets the MAC in that
  case; a TX ring reset could only be tested against QEMU's model, which
  sends regardless of link.

Found while checking the fixes: `install` left its copies of the kernel
files (about 40 MB) in dom0's `/tmp`, which is memory, whenever it failed,
and took files of any size from the build qube. It now removes them on every
exit and refuses a file over 64 MiB.

A second round of AI reviews, before publication (licences, documentation,
scripts), found: the BSD-2 notice of FreeBSD's `if_igc.c` and mirage-nat's
ISC notice missing (added); `status` and `switch`'s health check able to
start core-net-u (`qvm-run` autostarts; now `--no-autostart`); a second
`install` resetting kernelopts and autostart; ARP log lines a client could
trigger at info level per packet, and (found while fixing that) send
failures and exceptions logged for every packet; a link-up during a
renewal's 10 s wait being lost until half the remaining lease; and README
statements stronger than the tests behind them. All fixed; the dom0 and DHCP
fixes have the checks above, while the log changes are exercised by no test
here.

A third round of AI reviews before publication (the router, the driver
and boot shim, the documentation, the dom0 script; each finding then
checked by a separate agent) found, and this version fixes:

- in the dom0 script: qvm-prefs refuses a kernelopts value that starts
  with `--` unless `--` comes first (a second `install`, and this README's
  own example, failed); R4.3's PCI ids, paths from the root bus such as
  `dom0:00_1c.4-00_00.0`, were not understood, so `check` found no NIC and
  `switch` refused the device; rollback reconnected every qube in a saved
  list that was never cleared, so a qube taken off core-net-u meanwhile got
  core-net back, and a `switch` after an interrupted one forgot a client;
  closing the terminal during `switch` (or the pipe to a `tee` that went
  with it) did not roll back, and a second Ctrl-C stopped the rollback; autostart was set on core-net-u before it
  was cleared on core-net, so a failure between the two left both set;
  `qvm-run` read the terminal; `check` and `switch` ended silently when
  `qvm-pci` failed; the no-network window was understated;
- frames for a client waited for room in its ring while holding one of the
  uplink's 1024 receive slots, so four clients that stop reading, while
  traffic for them keeps coming, stopped all receiving from the uplink,
  DHCP included; an echo reply waiting for ARP held a slot too, for good if
  the uplink was re-addressed meanwhile (no test: QEMU's client link never
  blocks);
- with the 64 ARP slots taken, every further packet to a new LAN address
  still started a lookup, six broadcasts each, so a client could make the
  router broadcast for every address of a large LAN prefix;
- the libraries on the packet path log some per-packet events at info or
  warning level (an ARP frame that does not parse, an ARP entry that moved,
  dropped fragments, ICMP ignored); they now pass through a limiter;
- A4 was fixed only in part (above); the ARP cache was kept across a link
  loss with an unchanged lease (no test: the raw suites use a stack of
  their own and the router suite's uplink never loses its link);
  DHCPDISCOVER was logged every 4 s while no server answers, and every DHCP
  send failure while the link is down;
- README claims: B6 counted as fixed, the 1024-frame cap described as
  covering client frames, the ARP cache left out of the memory bounds;
- tests that could not fail or claimed more than they checked: the spoofed
  source, port 5353 and inbound checks (now judged at the far side, by the
  nat-trace log, and described for what they show); the hvmboot control (a
  timeout counted as a crash); a link flap kept off for a fixed 2.5 s
  whatever the driver had seen; counter lines read before the first was
  printed; the dom0 fakes accepting more than the real tools (no
  `qvm-create`, R4.2's list format only, lax argument parsing); and
  wording in the licence note and comments.

After publication, a review of the connection notifications (91a8df6:
the notifier, the qrexec calls, the dom0 script; each finding then checked
by a separate agent) found, and this version fixes:

- a `TorSetAP` refused because core-tor was not running yet (the normal
  boot order: under `install`'s `autostart=no` rule a qube still starting
  is refused, without a popup) switched `TorSetAP` off for good, so
  core-tor's own `WifiRequestAP` was never answered;
- the default name `Ethernet` differs from every name liteqube's core-net
  stores, and core-tor deletes Tor's state on a name change rather than
  keeping it per name (liteqube never saves it), so a default `switch` with
  core-tor running, and the `rollback` after it, each reset Tor's guards.
  `TorSetAP` now needs an explicit `--net-name` (`LQ_MIRAGE_NET_NAME`);
- a `WifiRequestAP` that came while the state was briefly not "connected"
  was dropped, with no announcement to follow;
- when the link came back during a renewal's 10 s wait for an answer,
  "connected" (and `TorSetAP`) went out before the lease was confirmed,
  which waited for the end of that wait; now the wait ends with the link's
  return and the lease is confirmed at once;
- `TorSetAP` to dom0 matched no rule, so a call to it (`--tor-qube=dom0`)
  showed a popup; a broken output pipe during `switch` could kill the
  policy writer, leaving no policy and a temp file behind, and nothing
  noticed the missing policy later; the qube name check followed the
  locale;
- tests: the raw suite's "connected once at boot" did not check "once";
  two dom0 checks did not test what they said (the rename into place, and
  the switched policy's removal by a rollback after it was written);
- in the qrexec copy: a message's length came from the peer's header and
  was read whole, so core-tor, as the peer of a `TorSetAP` call, could make
  core-net-u buffer up to 2 GiB, and the call's 15 s deadline did not stop
  that reader; a hello that failed or never came left the call's vchan
  open. Now a message over 64 KiB ends the stream, a hello must be 4 bytes
  and come within 15 s (or the vchan is closed and the call fails), and the
  deadline cancels the reader;
- wording: the README and the comments said every refusal shows a popup
  and that core-tor keeps guards per name. 91a8df6's commit message says
  so too, and also that `TorSetAP` anywhere else is denied without a popup
  (not to dom0) and that every call would hold a dom0 vchan port (only
  calls to dom0). Not every change in the qrexec copy carried its mark.

A check of those fixes (three reviewers, each finding then checked by a
separate agent) found, and this version fixes:

- the policy `switch` wrote sent core-tor's `WifiRequestAP` to core-net-u,
  where the qrexec copy, as the vchan client, maps rings of core-tor's
  choosing (up to 2 MiB each) with no time limit: by reading, about seven
  such calls that never send their hello fill the grant-map pool netback
  shares, and every client qube behind core-net-u loses its link. Now the
  switched policy refuses that call, without a popup, and the copy takes
  calls from dom0 only;
- with the deadline cancelling the reader, a close the reader had started
  itself (after a message of an unknown type) could be cancelled
  midway, leaving that call's grant unreleased: the reader no longer
  closes;
- the README's command to read core-tor's stored name ran with the GUI on,
  so it would wait for a session core-tor never has (`--no-gui` now), and
  a name taken from core-tor and refused was printed raw to dom0's
  terminal (now flattened, and the capture capped);
- smaller: an announcement that answered a waiting `WifiRequestAP` did not
  count toward its 10 s; with an empty `--tor-qube` the logs blamed a
  missing `--net-name`; a `--net-name` given as a prefix Cmdliner accepts
  (`--net=...`) was kept beside the new one, which stops the unikernel at
  boot; the install message for a policy that cannot be written; tests:
  the raw suite now checks that nothing more is announced until its link
  tests, and the dom0 suite the broken pipe, the qvm-create path's
  `--net-name`, and both sides of the new warning.

A last check of that (two reviewers) found only smaller things, fixed as
well: comments, a log line and the README still said core-tor asks for
the name once it runs; a setup switched by an earlier version kept that
version's switched policy, which sends the call to core-net-u (now
refused there, after a 120 s wait in core-tor; `install` rewrites it, and
`check` and `status` warn); `install`'s message for a policy it cannot
write ignored the earlier one still in force; the raw suite's last
"nothing announced" check did not wait out the debounce; the ring sizes
above; and the escape test checked for ESC only.

Left open (documented, judged not worth an untestable change):

- A9 (done, QEMU only): a flap shorter than the once-a-second link sample
  is seen through ICR's latched link change (`link_flaps` in
  `liteqube.NetStatus`; one that comes back at another speed or duplex
  too, since 2026-12-15) and reported as a down and an up, so the lease is confirmed at once. The
  bit is cleared by writing it back, not left to the read: whether a read
  clears it with no interrupt asserted is untested on an I226.
- A10 (done): DHCP DISCOVER retries keep their transaction id, so a server
  that needs longer than the 4 s between them is heard.
- B11: when a client's rules change, its NAT entries for new outbound
  packets go, but replies on existing flows still arrive until evicted
  (inherited; Linux netvms keep established flows too).
- From the third round: while the router's own lookup of a `dsthost=` name
  gets no answer (a silent resolver), every client packet that reaches the
  rule sends its own query and waits up to 5 s, at most 256 of a client's
  at once (since 2026-12-15: the cap on a client's waiting frames). A name
  that does not exist costs one query: the answer is cached. Inherited
  from qubes-mirage-firewall; below 12% free memory all traffic is dropped
  until it recovers. The QEMU suites have no `dsthost=` rule, nor a
  resolver of their own; `test-netcore.sh dns` has both.

- From the review of the notifications, in the qrexec copy: a call's vchan
  waits for its peer to connect with no time limit (`Vchan_xen.server`
  returns nothing to cancel before then, so a limit needs a copy of its
  set-up); the call itself fails at 15 s, but the shared page, the grant and
  the event channel stay. A peer that maps the page and never unmaps it
  keeps them too, with a thread retrying the unshare every 10 s, and
  `MSG_CONNECTION_TERMINATED` is sent only after that unshare (for a call to
  another qube it frees nothing in dom0 anyway). A hostile core-tor gets one
  call per "connected" announcement (it can no longer ask for one), so this
  is bounded by how often the link comes back; a cap on the calls not yet
  released would bound it in any case.

Also known: mirage-nat promotes the request and response keys of a flow
separately in its LRU, so eviction can leave a flow with only its request
key; suspend (S3) is untested (dom0's suspend: core-net-u is halted
before it and started again after, see *Suspend*).

### Second audit (2026-12-15)

Three more reviews by AI agents (Claude Fable, read-only, run separately
from the session that wrote the code) of the 11 commits since the first
audit's fixes, before the first boot on Xen: idle polling, offloaded client
checksums, EEE off, short link flaps, the DHCP xid, the larger RX ring, RX
checksum offload, the netback upgrade, TSO, client GSO and GRO. 16
findings, 2 of them duplicates (notes: `docs/audit-2026-12-15/findings.md`):
13 fixed, 1 in part, none open. Each was checked against the code by the
session that fixed it, not by a second reviewer. Fixed:

- **important**: mirage-xen's main loop armed a new sleep only on an
  iteration with no paused thread and no pending event. The driver's
  poller pauses after every poll that finds frames, so under sustained
  receive no timer started meanwhile fired (the driver's TX-slot waits,
  DHCP, the notification debounce), and, by reading the code (not
  observed), a client qube keeping its event channel pending could stop
  the poller itself
  (`patches/mirage-xen-9.0.1-sleepers.patch`; the same for the QEMU image,
  with a self-test that fails without it).
- **important**: the ring library took a client's 32-bit `req_prod` with
  no bound and no wrap: a client could make the netvm loop up to 2^32
  times without yielding, and after 2^32 requests on one ring an honest
  client hung it; its notification check missed the event due just past
  the wrap (`patches/shared-memory-ring-3.2.1-indices.patch`; the code is
  the same in qubes-mirage-firewall).
- **important**: netback 2.1.9 waits for each frame's handler, so one
  client packet waiting up to 8 s for ARP held all of that client's
  traffic, and, by reading the netback (not observed), a close in that
  time could let it touch the unmapped rings. Handlers run on their own
  again, at most 256 waiting per client (`client_busy_drops`).
- **important**: and a callback that slept across the client's close let
  the netback write the next response and touch the rings after the
  teardown unmapped them, and its catch-all swallowed the listener's
  cancel. The callback sleeps again now, while the NIC's TX ring is short
  of room (R1 below), so the netback checks the device is open before
  each frame and after the callbacks, and passes a cancel on
  (`patches/mirage-net-xen-2.1.9-close.patch`; found by reading the code,
  since observed in the native netback suite: without the patch the
  netback writes the TX ring after the close and the cancel is lost).
- **important**: the log limit named the netback's 2.1.6 source; 2.1.9's
  per-request warnings and errors reached the console unlimited, and
  console writes stall the unikernel.
- **minor**: `link_flaps` was not in `liteqube.NetStatus`; a flap that
  came back at another speed or duplex was not reported as a down; README
  named only `no_desc` for ring overflow (also `missed`); the router suite
  ran only with GRO on (`router-plain` now runs the default); `nic.ml`'s
  header did not name the TSO code's sources; no test could fail if the
  uplink side of the checksum check stopped checking (a self-test now
  calls the router's two checks, and fails for each of four broken
  versions).
- **minor**: a GSO frame that fit one Ethernet frame left as one segment
  even when its payload was larger than the client's segment size, its
  peer's MSS or its path MTU (`--client-gso`); the choice is now made on
  the payload. A frame the router could not write (a refused GSO frame,
  DF over the MTU: a hostile client could send them without
  `--client-gso`) put a 60-byte empty IPv4 frame on the LAN, not counted;
  the driver now refuses a frame of no more than an Ethernet header, and
  it counts in `uplink_write_errors`. Both with router suite checks that
  fail without the fix.
- **nit**: offloaded client packets were summed in full before the
  one-word test, which now comes first (cost only; the same packets are
  taken); the GRO self-test never varied the addresses (two cases now
  do, and fail if the connection's key drops them).

In part: a client is still not disconnected after repeated ring faults
(only its own traffic stops).

A review of these fixes by one more agent (Claude Fable, read-only) found
nothing that blocks the first boot: 2 minor findings and 5 nits (R1-R7 in
the notes). Taken: the ring patch's notification change, stated and
tested (above); the cases a client's waiting frames can reach the cap and
their 16 MB worst case, stated; `log_held` (messages the log limit held
back) in `liteqube.NetStatus`. Then R1, the one minor finding about
behaviour: with every frame's handler on its own, nothing held back a
client sending faster than the wire, so frames past the NIC's TX ring and
its 64 waiters were dropped, the other clients' and the netvm's own
included, and the review's "as in qubes-mirage-firewall" did not hold (the
firewall waits for room on its uplink). The netback's callback now waits
for room in the TX ring (see *Memory*); the router suite reproduces the
drops without the wait. R4, a request the netback takes without answering
shrinks that client's ring for good, without a counter: every request
taken is now answered (`patches/mirage-net-xen-2.1.9-unanswered.patch`):
a fragment whose grant copy fails no longer leaves the rest of its packet
unanswered, and whatever is still owed at the end of a batch (a request
that does not parse, the extra slots of a malformed packet) is answered
NULL, which Linux's netfront and Windows' xenvif skip before they look at
the id; counted in `client_tx_null` and `client_tx_unreadable`. For an
extra slot NULL is the whole answer; for a request that does not parse it
gives back the ring slot but not the frontend's id for it (Linux's
netfront never sends such a request). A packet's extra slots are now
answered right after its first fragment, as Linux's netback does, not
after its last (Windows' xenvif asserts that order in checked builds).
After the review of the patch (2026-12-15, 8 findings, none important,
all taken): a packet whose handling raises before it reaches all its
fragments has the rest answered ERROR with their ids, and a cancel of the
listener while a callback sleeps answers the rest of its batch the same
way and pushes, so that a later listen owes nothing (the close patch's
cancel used to leave that batch unanswered and unpushed; this unikernel
cancels only at a client's teardown). The native netback suite shows each
path, with and without the patch. A client that keeps sending malformed
requests stays connected (Linux's netback would disable its vif).

Two more agents (Claude, read-only) reviewed the R1 fix (commit bf3ad35),
each finding checked by a third that tried to refute it. On the netback
side (the close patch, cancellation, the patch rule) they found nothing:
a model of the netback's loop, run with the real dispatch code, touched
nothing after a close with the patch and reproduced the old hazard without
it. On the driver side, one minor finding, open: room is not handed out in
turn (see *Memory*); it is not a regression against the code before the
audit, which polled the same way, and a measurement on Xen comes before a
queue of waiters goes into the netback's path. One nit, taken as wording.
The fixes for router-3, router-4 and router-7 (commit fcd5332) have had no
review beyond their tests.

Two more agents (Claude, read-only) reviewed the dom0 trial (`try`,
`keep`, `extend`, the watcher, `test`, `collect`, `report`; 2026-12-17),
each finding checked by another that tried to refute it. Of 15 distinct
findings, 14 held: 1 important (a failed rollback by the watcher told no
one, or told the desktop it had worked, and was not retried), 5 minor
(`keep` and `extend` accepting a switch that did not finish; `test`
taking no lock, though its probe starts a halted core-net-u; `report`
sending again what the qube already has, which it refuses; a probe left
unmarked by an interruption blocking every later test; the restart race
below) and 8 nits. The fifteenth, that the watcher only watched the clock,
was judged a design choice; it now also rolls back when core-net-u stops.
A second round (three more agents, each with a refuter) read those fixes:
of 22 distinct findings 21 held, 9 minor and 12 nits, none important once
checked. Among them: the new rule for core-net-u stopping took a qubesd
restart for a stop, and a rollback during one could read a failed
`qvm-ls` as "no qube uses core-net-u" and leave them on a halted qube
while saying it had worked; the probe's ownership fix missed that
`qvm-create` makes the qube first and sets its properties after; in the
gap after the probe's check that core-net-u runs, the probe's start
would restart a crashed core-net-u and hide the crash; `report` could
not recover from a copy cut part-way; `xl dmesg` can begin mid-line once
the ring wraps; and several fixes had no check that undoing them fails.
All are fixed but one, documented above: a `test` under way holds the
lock, so the watcher's rollback waits for it to end (with no limit if
`test` is suspended). The second round's fixes have had no review beyond
their checks and the changes that break them. The one that did
not hold: after a switch whose own rollback died, the watcher still
waits for the trial's time, as it did before. Of the first round, two
remain in part: the restart race is documented and shown by `status`
(see *A trial* above) but not prevented, and a new DMA fault whose line
is the same as an old one that has left Xen's console ring is still
missed. Not checked on a real dom0: that `notify-send` is there, that
Whonix's disposable templates carry the `anon-vm` tag (their template's
name is checked too), that libxl refuses to start a second qube that has
the NIC assigned, how long qubesd is away while it restarts, and whether
`logs` shows the boot shim's lines at all (Xen 4.19 logs a guest's
port-0xe9 output at a level its default leaves out).

Before a first try on a real dom0, five more defects were fixed (Ctrl-C,
or `qvm-shutdown` giving up, while core-net went down left it to halt
under its clients after a rollback that said "back on core-net"; core-net-u's
`qvm-start` had no time limit and held the lock; `status` could hang on
NetStatus; `check` ran `xl info` without sudo, so it showed nothing; a
watcher whose sudo asked for a password died silently), and a third round
of three agents, each finding checked by a refuter, read those fixes: of
17 findings (two of them found twice) 16 held, none important once
checked, 8 minor and 8 nits.
Fixed: rollback could force-stop a core-net serving qubes (a shutdown
refused because a qube was started on it during the prompt, or a
core-net put back by hand after a rollback that died);
`LQ_MIRAGE_NET_HALT_TIME` did not reach `qvm-shutdown --timeout`; a
`qvm-start` that qubesd finished after the client was cut could take the
NIC from core-net (now killed and core-net started again); the watcher's
last failed attempt did not say to run `rollback`; `status` hid
`qvm-run`'s own error. Most of the rest were checks that a wrong fix
would have passed (the harness's fake sudo, unlike real sudo, refused
`-n` in the terminal that had just given its password; a core-net-u kill
after core-net's start passed), now checks and mutants. Left as they
are: a watcher killed with SIGKILL tells no one (no trap runs; the
header says so), a watcher keeps ignoring TERM after a rollback attempt
that failed, qubesd's `qvm-kill` waits with no limit of its own, and a
qube that is connected to core-net while core-net is already going down
makes the rollback take core-net for one that never went down: it does
not wait for the halt, and may say "back on core-net" while core-net
halts, as before these fixes (`lq rollback` again then starts it).
One did not hold (a full disk failing the watcher's last log line). The
third round's fixes have had no review beyond their checks and the
changes that break them.

## Licensing

- `igc/regs.ml`, `igc/nic.ml`: transcribed from FreeBSD's `sys/dev/igc`:
  BSD-3-Clause for the shared code, BSD-2-Clause for `if_igc.c`,
  `if_igc.h` and `igc_txrx.c`. The notices, and the FreeBSD revision:
  `LICENSE.freebsd-igc`.
- From qubes-mirage-firewall 0.9.5, BSD-2-Clause
  (`LICENSE.qubes-mirage-firewall.md`): `netcore/` except `uplink.ml` and
  `verify.ml`; in `unikernel/`, `cleanup.ml`, `clients.ml`, `command.ml`,
  `dao.ml`, `memory_pressure.ml`, parts of `unikernel.ml` and `config.ml`'s
  package list; router mode's client link in `test-virtio/unikernel.ml`.
  Each file's header says which.
- `netcore/verify.ml`'s `of_ipv4_packet`: adapted from mirage-nat 3.0.2,
  ISC (`LICENSE.mirage-nat.md`).
- `unikernel/qrexec_agent.ml`, `.mli`: mirage-qubes 2.0.0's
  `lib/rExec.ml`, `.mli`, BSD-2-Clause (`LICENSE.mirage-qubes.md`), with
  the changes marked; four of them as mirage-qubes 2.1.0 makes them (the
  request id's length check, the V3 trigger's service name, the connect
  handler's request id, and each chunk's own length in `send`).
- `patches/mirage-net-xen-2.1.9-*.patch`,
  `patches/mirage-xen-9.0.1-*.patch`,
  `patches/mirage-solo5-0.10.0-sleepers.patch`,
  `patches/shared-memory-ring-3.2.1-*.patch`,
  `patches/charrua-client-2.1.1-server-id.patch`: changes to
  mirage-net-xen 2.1.9, mirage-xen 9.0.1, mirage-solo5 0.10.0,
  shared-memory-ring 3.2.1 and charrua-client 2.1.1, all ISC, under the
  notices of the files they change. The charrua one does what upstream
  charrua 3.2.1 does (PR #157), and adds the client identifier.
- `patches/xenstore-2.4.0-watch-events.patch`,
  `patches/xenstore-2.4.0-transaction.patch`: changes to
  ocaml-xenstore 2.4.0, LGPL-2.1 with a linking exception.
- `patches/vchan-6.0.2-closed-end.patch`: a change to ocaml-vchan 6.0.2,
  ISC, under the notice of the file it changes.
- Everything else is new and has no licence chosen yet.
- Linux's igc driver and QEMU's igb model (GPL) were read as references
  only. No code was copied from them.
