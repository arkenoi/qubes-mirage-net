# qubes-mirage-net — EXPERIMENTAL

liteqube's **core-net** (the Qubes netvm that holds the physical NIC) as a
MirageOS unikernel, for the Intel I225/I226 2.5 GbE controller: the wired
port of an Intel NUC 14 (I226-V, `8086:125c`, assumed; `lq-mirage-net.sh
check` prints the real one).

**Status: tested only under QEMU (TCG) in an AppVM. Not yet run on Xen or on
real I225/I226 hardware.** The dom0 script has been run only against fake
Qubes tools. Written with an AI coding agent (Claude) and reviewed by
separate AI reviewers, not by an outside auditor (see
[Audit](#audit-2026-12-14)).

## Layout

| dir | what | origin |
|---|---|---|
| `igc/` | polling driver for I225/I226, a `Mirage_net.S`; DHCP client (charrua) | `nic.ml`, `regs.ml` transcribed from FreeBSD `sys/dev/igc` (BSD-3 and BSD-2); the rest new |
| `netcore/` | the router: client links ↔ uplink, NAT, Qubes firewall rules, checksum checks, DNS for the virtual resolvers | from qubes-mirage-firewall 0.9.5 (BSD-2), except `uplink.ml` (new) and `verify.ml` (new, one function adapted from mirage-nat, ISC) |
| `unikernel/` | the Xen unikernel: QubesDB, qrexec, netback clients, igc uplink | glue from qubes-mirage-firewall 0.9.5 (BSD-2) |
| `hvmboot/` | boot shim: lets an HVM qube boot the solo5-xen image | new |
| `liteqube/lq-mirage-net.sh` | dom0: install, switch, status, logs, rollback | new |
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
| unikernel (guest) | 64 (floor about 32, not measured on Xen) |
| stubdomain (libxl default) | 128 |
| VGA | 0 (`video-model none`) |
| **total** | **about 192**, against about 528 for core-net today (384 + 128 + 16 VGA) |

Under QEMU the OCaml heap stays near 2 MB; the NIC's rings and buffers
(about 1.5 MB) are allocated outside it. The rest is bounded by: the NAT
table (`--nat-table-size`, default 16384 TCP and UDP entries plus 256 for
ICMP, two per connection, about 5 MB when full by estimate); the fragment
caches (256 KB per link); at most 1024 received frames in flight, 64 waiting
for ARP, and 256 waiting on each client's ring.

## Build

Unprivileged (no sudo), with the toolchain that
[qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor)'s
`scripts/bootstrap-toolchain.sh` and `scripts/build-libseccomp.sh` set up:
opam 2.4.1, a switch `mtor` with OCaml 5.3.0 on a pinned opam-repository,
gmp and libseccomp in `~/.local`. `scripts/env.sh` selects that switch;
edit it for another. Built with mirage 4.10.1 and solo5 0.9.3.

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

Never run `make depend` and never omit `--no-depexts`: opam's depext step
runs `sudo dnf`. `make build` in `unikernel/` alone gives
`dist/qubes-net.xen`. The tests also need QEMU 8.0 or later (for
`-device igb`; tested with 10.2), Python 3 and socat; `kernel-dir` needs
`mkfs.ext4` with `-d` (e2fsprogs; `MKFS_EXT4=` if it is not in `/usr/sbin`).

## Try it in dom0 (not yet run on real Qubes)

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
./lq-mirage-net.sh check            # read-only; note the lspci Ethernet line
./lq-mirage-net.sh install BUILDQUBE
./lq-mirage-net.sh switch           # asks first; core-net keeps its NIC assignment;
                                    # clients move only once core-net-u reports a link
                                    # and an address (90 s, LQ_MIRAGE_NET_WAIT), else rollback
./lq-mirage-net.sh status           # liteqube.NetStatus; never starts core-net-u
./lq-mirage-net.sh logs
./lq-mirage-net.sh rollback         # back to core-net
```

`switch` moves only the Ethernet NIC. It shuts core-net down, so WiFi (if
core-net holds it) is unused while core-net-u runs. From its first step
until core-net-u is healthy (up to `LQ_MIRAGE_NET_WAIT` plus about 13 s),
the clients have no network; on a failure or Ctrl-C it rolls back. It
assigns the NIC with `no-strict-reset=true`, as liteqube does for core-net
(`LQ_NET_NO_STRICT_RESET=False` to require a reset), and moves autostart
from core-net to core-net-u. `rollback` turns core-net's autostart back on
and core-net-u's off; the NIC stays assigned to core-net-u as well (it can
only start while core-net is down), so remove that assignment with `qvm-pci`
before deleting core-net-u.

Running `install` again, with a new build, updates core-net-u's kernel,
memory and vcpus but keeps its kernelopts and autostart;
`LQ_MIRAGE_NET_KERNELOPTS=...` sets kernelopts.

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
   anything to `status`; `logs` shows why. A bad `--ipv4` value does reach
   the degraded mode below.
5. **Driver**: `PCI ...` lines, `using ...: I226-V`, `BAR0 at ...`,
   `BAR0 mapping: solo5-xen identity map`, `PHY id ...`, `MAC ...`,
   `link up, 2500 Mb/s full-duplex`, then the DHCP lease. A BAR above 4 GB
   (a 64-bit BAR placed high) fails with "above 4 GB, which solo5-xen does
   not map for devices". Any driver failure leaves the qube up in a
   degraded mode, so `status` (`FAILED: ...`) says why.
6. **Clients**: `add client vif ...`, `Client ... ready`. Then from a client
   qube: ping, DNS (10.139.1.1 → the LAN's resolver), browsing.

Kernel options (`qvm-prefs core-net-u kernelopts ...`, kept non-empty):
`--logs=*:info` (default), `--logs=*:debug`, `--ipv4=192.168.1.10/24
--ipv4-gw=192.168.1.1 --ipv4-dns=192.168.1.1` instead of DHCP,
`--nat-table-size=N`.

## What it does

- **Uplink**: DHCP (renews at T1; after a NAK, starts over; after a link
  flap, confirms the lease at once, or within 10 s if a renewal was waiting
  for its answer), or a static address. Forwarded packets go to the
  destination itself if it is on the LAN, otherwise to the gateway. A next
  hop in the ARP cache is used at once; at most 64 packets wait for
  unresolved ones. A new address empties the ARP cache and the NAT table.
  Nothing is sent to broadcast or multicast addresses, and nothing while the
  link is down.
- **Clients**: one netback per vif. The Qubes firewall rules for each client
  come from QubesDB (`/qubes-firewall/<ip>`) and are re-read on change.
  NAT uses the uplink address. DNS sent to the virtual resolvers
  (`/qubes-netvm-primary-dns`, `-secondary-dns`) is redirected to the
  uplink's resolver, and other ports on those addresses are dropped.
  Client-to-client traffic is dropped, as in Linux netvms. A spoofed source
  address is dropped. ARP is answered for anything but the client's own
  address, as qubes-mirage-firewall does.
- **Isolation**: forwarding is locked to direction. A client's packet goes
  only to the uplink, and only with the uplink address as its source after
  NAT; an uplink packet goes only to a client link. So neither a NAT entry
  (mirage-nat matches ICMP errors by their inner header) nor a hostile DHCP
  lease (gateway or resolver equal to a client's address) can turn traffic
  around towards a client. The cost: clients' own ICMP errors (port
  unreachable, ...) are not forwarded, since mirage-nat cannot give them
  the uplink address.
- **Robustness**: a client that breaks its netback ring loses its own link
  only; an exception in a background thread is logged and counted, not
  fatal; a client that stops reading its ring has at most 256 frames
  queued. NAT and DNS source ports come from the seeded crypto RNG. A
  `dsthost=` rule whose name does not resolve drops every packet that
  reaches it with a matching protocol and port, whatever the destination
  (fail closed); the rules before it still apply, whereas Qubes' Linux
  firewall then blocks all of the qube's traffic. Replies to the router's
  own DNS client are accepted only from its resolver's port 53. Messages a
  client or the LAN can trigger per packet are logged at debug level, or
  only the first time and then one in 1024: solo5-xen's console writes wait
  for xenconsoled, so a flood of them would stall the unikernel. The
  NIC's DMA is stopped when the unikernel shuts down, exits or raises; after
  a solo5 abort, a CPU fault or a kill from dom0 the driver never runs
  again, and stopping the device is left to Xen (its IOMMU confines the
  device's DMA) and to the reset when the device is next assigned.
- **Checksums**: IPv4 header, TCP, UDP and ICMP are verified (after
  reassembly) before NAT, on both sides. mirage-nat rewrites checksums
  without checking them, so without this a corrupted packet would be
  forwarded with a valid checksum.
- **Not done**: IPv6 (not routed, as in the firewall), WiFi, jumbo frames,
  offloads, MSI/interrupts (polled: back-to-back under load, every 1 ms when
  idle), Wake-on-LAN, EEE tuning.
- qrexec: `qubes.WaitForSession`, `qubes.SetDateTime` (ignored), and
  `liteqube.NetStatus` (one line: link, address, counters including
  `rx_busy_drops`, `arp_drops`, `link_down_drops`, `async_errors`, free
  memory; or `FAILED: why`).

## Tests (QEMU, `scripts/test-all.sh`)

- **slirp** (`test-virtio.sh`): DHCP from QEMU and a renew; 16 MB down and
  up with SHA-256 checks; 4 MB TCP echo; `write` argument validation
  (sizes 0, 1515, 9000, fill > size, fill 0).
- **raw** (`test-peer.sh raw none|split|jumbo`): the igb wired to
  `rawpeer.py`, which controls every byte and audits every frame the guest
  sends: at least 60 bytes, valid IP/TCP/UDP/ICMP checksums, zero padding (no
  Etherleak). Checks:
  - ARP filtering.
  - ICMP echo at every size 0–1472, with content checked: answered up to
    what one receive buffer holds (all of them with 2 KB buffers), dropped
    whole above that.
  - 17 oversize/jumbo frames (1515–16000 bytes) not answered, in all three
    RX layouts: 2 KB buffers; 1 KB buffers (frames span descriptors); and
    LPE on with RLPML 9018 (the MAC accepts jumbo, the driver must drop
    it). The same sizes again (and, with 1 KB buffers, legal frames that
    span two), each frame holding a small echo request in its first bytes,
    so that any part delivered would be answered; the largest frame one
    buffer holds, built the same way, is answered (the control).
  - 802.1Q, wrong-MAC and multicast frames ignored.
  - Fragmented 4000-byte pings, in order and reversed; incomplete,
    overlapping and out-of-range fragments (not with 1 KB buffers, which
    drop full-size fragments: reported as skipped).
  - Malformed and truncated frames; 3000 random frames (including garbage at
    the DHCP client); a 20000-frame flood.
  - DHCP renewal at T1, a NAK, then a new lease.
  - Link flap via QEMU `set_link`: the lease is confirmed at once, the "new
    network" NAKs it, the client re-DISCOVERs and reports the new address.
    A flap while a renewal waits for its (withheld) answer: the lease is
    confirmed when that wait ends.
- **router** (`test-peer.sh router`): the igb on QEMU's user network as the
  uplink, a virtio-net wired to `rawpeer.py` as a client qube. Checks:
  - Gateway ARP.
  - UDP and TCP (256 KB echo) through NAT; a 3000-byte UDP datagram in
    fragments, reassembled, NATed and re-fragmented.
  - Bad UDP, TCP and IP-header checksums dropped, not forwarded with fresh
    ones; spoofed source addresses dropped.
  - Firewall rule `drop tcp 8009` enforced.
  - DNS to 10.139.1.1 and 10.139.1.2 answered by QEMU's resolver, and the
    answer comes back from the virtual address; the same query to port 5353
    dropped. These three need the host's DNS: without an answer the suite
    reports them as skipped.
  - Unsolicited inbound connections from the LAN dropped.
  - A client ICMP error aimed (by its inner header) at a NAT entry is not
    sent back onto a client link.
  - 80 unanswered ARP queries (a client probing dead LAN addresses) do not
    block traffic to a next hop already resolved.
  - 2000 random frames from the client.
- **router-hostile** (`test-peer.sh router-hostile`): a second client
  (10.137.0.51, logging whatever reaches it) and a lease whose gateway and
  resolver are that client's address. Neither the first client's packet to
  that "gateway" nor its DNS reaches the second client; an on-link host is
  still reached.
- Checks added for a fix were also run against the code before that fix,
  and failed there: the isolation checks (the router before the audit), the
  DHCP renewal-flap check, and the dom0 script's checks for `status`, a
  crash or Ctrl-C during `switch`, re-running `install`, and escape
  sequences.
- **dom0 script** (`liteqube/test/run.sh`): `lq-mirage-net.sh` against fake
  `qvm-*` tools, whose `qvm-run` starts a halted qube as the real one does:
  a healthy switch; rollback after a degraded unikernel, no link in time, a
  client that will not attach, a qube that will not start, a qube that
  stops while `switch` waits (not restarted behind its back), and Ctrl-C;
  re-running switch; switching again after a rollback; `status` on a halted
  qube. `install` from a build-qube directory: checksums computed in dom0,
  escape sequences planted in `SHA256SUMS` never reach the terminal, a
  damaged or oversized file refused, the temporary copies removed however
  it ends, and a second `install` keeping kernelopts and autostart.
- **hvmboot** (`hvmboot/test/run.sh`): a probe payload checks the multiboot
  magic, the command line, the PIC and I/O APIC masks, and that it survives
  `sti` with an empty IDT; a negative control (IRQ0 unmasked) must crash.
  The real `qubes-net.xen` is loaded and reaches 64-bit solo5 code, with
  the command line copied into solo5's buffer.

## Audit (2026-12-14)

Two code reviews by AI agents (Claude, run separately from the session
that wrote the code, with the code and its references; not an outside
audit): one of the driver, DHCP client and boot shim, one of the router,
Qubes glue and dom0 script. They reported 28 findings (their notes:
`docs/audit-2026-12-14/`, ids A1-A12 and B1-B16): 23 fixed, 2 in part, 3
open. Fixed:

- **critical**: the BAR mapping read solo5-xen's page tables, which are
  unmapped: the first driver step on Xen would have page-faulted.
- **high**: one client could stop all uplink forwarding by filling the 64
  ARP slots, which also held packets for cached next hops; the slot count
  leaked for good when the uplink was re-addressed; a hostile lease naming a
  client's address as gateway or resolver let one client reach another.
- **medium**: a client ICMP error matched against another client's NAT entry
  was delivered to that client; a malformed netback request from one client
  ended the whole unikernel; the NAT table was 5000 entries for the whole
  system, with 50 ICMP ids; nothing bounded frames queued behind a client
  that stops reading; a link flap went unnoticed during renewal back-off;
  after a NAK and one lost packet, DHCP waited for the lease to expire; the
  dom0 `switch` treated "qube started" as "works", and could overwrite its
  saved client list when run twice.
- **low**: predictable NAT ports; DNS replies taken from any source; an
  unresolvable `dsthost=` drop rule skipped instead of failing closed;
  reassembly accepting more than 65535 bytes; per-packet warnings a client
  could trigger; a thread per received frame, without bound; no settle time
  after the MAC reset and no MAC validation; bus mastering on before the
  reset; DRV_LOAD not set again after init; COMMAND writes also clearing
  STATUS bits; in the dom0 script, checksums written by the build qube
  printed to the dom0 terminal, `check` stopping at the first problem, R4.3
  device ids not recognised, `switch` not repeatable after a rollback, and
  no handling of an interrupted run.

Fixed in part:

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

Left open (documented, judged not worth an untestable change):

- A9: the link is sampled about once a second, so a shorter flap is not seen
  and the lease is then confirmed at T1 as usual (latching ICR.LSC would
  need real hardware to check read-to-clear behaviour).
- A10: DHCP DISCOVER uses a fresh transaction id every 4 s, so a server that
  needs longer than that to answer is never heard.
- B11: when a client's rules change, its NAT entries for new outbound
  packets go, but replies on existing flows still arrive until evicted
  (inherited; Linux netvms keep established flows too).

Also known: mirage-nat promotes the request and response keys of a flow
separately in its LRU; suspend (S3) is untested.

## Licensing

- `igc/regs.ml`, `igc/nic.ml`: transcribed from FreeBSD's `sys/dev/igc`:
  BSD-3-Clause for the shared code, BSD-2-Clause for `if_igc.c` and
  `if_igc.h`. Both notices, and the FreeBSD revision: `LICENSE.freebsd-igc`.
- From qubes-mirage-firewall 0.9.5, BSD-2-Clause
  (`LICENSE.qubes-mirage-firewall.md`): `netcore/` except `uplink.ml` and
  `verify.ml`; in `unikernel/`, `cleanup.ml`, `clients.ml`, `command.ml`,
  `dao.ml`, `memory_pressure.ml`, parts of `unikernel.ml` and `config.ml`'s
  package list; router mode's client link in `test-virtio/unikernel.ml`.
  Each file's header says which.
- `netcore/verify.ml`'s `of_ipv4_packet`: adapted from mirage-nat 3.0.2,
  ISC (`LICENSE.mirage-nat.md`).
- Everything else is new and has no licence chosen yet.
- Linux's igc driver and QEMU's igb model (GPL) were read as references
  only. No code was copied from them.
