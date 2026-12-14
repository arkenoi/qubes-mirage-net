# Audit A findings (NIC driver, DHCP client, boot shim) — final

The notes of an AI reviewer (see the README's Audit section), as written,
except that one quotation of Linux driver source, in A2, is paraphrased.
Line numbers are those of the code before the fixes; the README's Audit
section says what was fixed and what was not.

Paths: D = this repository, S5 = solo5 0.9.3's bindings/xen,
FB = FreeBSD's sys/dev/igc (the source the driver was transcribed from).
"The brief" is the instructions the reviewer was given. "On disk",
"on-disk refs" and ref/... are its local copies of upstream sources
(FreeBSD's sys/dev/igc, parts of Linux's igc driver, QEMU's igb model in
hw/net, parts of Xen and the Qubes stubdomain); "not on disk" means it had
no copy to check against.

## A1 CRITICAL, CONFIRMED (reproduced) — BAR mapping page-faults on solo5-xen; first boot dies in Nic.connect
D/igc/igc_stubs.c:107-108 (caml_igc_map_mmio), :136-137 (caml_igc_pte_of); callers D/igc/nic.ml:595, :599.
Both dereference CR3's PML4 as a virtual address. On solo5-xen the live tables are not cpu_pml4 from pagetable.S:
S5/platform.c:95-196 pagetable_init() (called from platform_init before hypercall_init) rebuilds them at
PLATFORM_PAGETABLE_START 0x10000 (platform.c:57), maps 0..5 GB (4 KB up to _erodata, then 2 MB pages, W, NX, cacheable)
and leaves everything below _stext unmapped, "this includes these page tables" (platform.c:119-124).
Reproduced: real D/unikernel/dist/qubes-net.xen under QEMU via hvmboot, halted in hypercall_init: CR3=0x18000;
monitor `x /2gx 0x18000` -> "Cannot access memory" (`xp` shows PML4E 0x17023); `info mem` = 0x100000-0x3b0000 r,
0x3b0000-0x140000000 rw. So `pml4[0]` at igc_stubs.c:108 is a ring-0 #PF -> solo5 trap -> abort (SHUTDOWN_crash),
not an OCaml exception, so unikernel.ml's Lwt.catch/"degraded" path never runs.
This also corrects the brief's "established fact": on Xen the first 5 GB are already identity-mapped when OCaml runs, so
a BAR in the PCI hole needs no new mapping. The QEMU tests pass because they use the virtio binding (static, mapped tables).
Fix (smallest): in both stubs, `if ((cr3 & PTE_ADDR) < 0x100000)` (solo5-xen runtime tables) do not walk: map_mmio returns 0
when base+size <= 0x140000000 and an error otherwise; pte_of returns -1. PCD/PWT cannot be set then; the 2 MB PDE stays WB.
Under Xen EPT a passed-through BAR is direct MMIO and gets UC from the EPT memory type / guest MTRR of the PCI hole
(PLAUSIBLE, Xen source not on disk).

## A2 MEDIUM, PLAUSIBLE (hardware) / mechanism CONFIRMED in code — TX while the link is down: stall, waiter pile-up, stale frames leak onto the next network
D/igc/nic.ml:430-471 (write), :418-428, :523-549. write() never looks at link state and nothing flushes the TX ring on
link loss. e1000-family MACs stop TX DMA without link (Linux's igc_watchdog_task and igb_watchdog_task schedule a
controller reset when the carrier is down and TX descriptors are still queued, to flush them; not in on-disk refs).
QEMU's igb drains the ring regardless of link (ref/qemu-igb/igb_core.c:875-893), so the link-flap test cannot see this.
Scenario: cable out -> 255 frames queue; every later write() polls tx_reclaim every 50 us for 2000 tries (>=100 ms) then
fails "TX ring stuck full"; the number of concurrent waiters is unbounded (one per client packet / ARP reply / DHCP send),
each holding its packet closure. Cable into another network -> up to 255 queued frames (clients' NATed traffic, DNS queries,
old-network source address) are transmitted there; or TX stays wedged if the MAC needs the flush.
Fix: in write, if t.link = None return at once (drop, count it); on the down edge in check_link rewind TX
(TXDCTL.ENABLE off, TDH=TDT=0, tx_tail=tx_clean=0, re-enable) or re-run reset+setup_rings; when the ring is full, drop
instead of sleeping (or cap waiters).

## A3 MEDIUM, CONFIRMED (code trace) — link flap ignored while a renewal is backing off
D/igc/dhcp.ml:176-211. t.relinked is only waited on in `bound` (:180-182). In `renewing` the retry wait is a bare
Mirage_sleep of max 10 (remaining/2) seconds (:208-210); Lwt_condition.broadcast has no memory, so a relink during it is lost.
Scenario: T1 fires while the cable is out (or the server is down) -> "renewal unanswered, retrying in 21600s" for a 24 h
lease -> cable goes into another network -> old address/gateway/DNS kept for hours, no connectivity until expiry.
Fix: make that sleep an Lwt.pick with Lwt_condition.wait t.relinked (then renew_once / acquire as in `bound`), or latch a
`relink_pending` flag that maintain checks.

## A4 MEDIUM-LOW, CONFIRMED (code trace) — after a NAK, one lost packet leaves the client silent until lease expiry
D/igc/dhcp.ml:147-154, :195-211; charrua client/dhcp_client.ml:212-213 (NAK -> create -> Selecting), :232-233 (renew in
Selecting/Requesting = `Noop). A NAK during T1 renewal sends one DISCOVER; if the OFFER or ACK is lost, wait_ack times
out, and every later renew_once returns false immediately (`Noop), so `renewing` only sleeps (remaining/2, ...) until
remaining <= 0. No DISCOVER retransmission, and the NAKed address stays configured, for up to half the lease.
(The `Relinked` branch is fine: it falls to acquire.) Fix: when Dhcp_client.renew is `Noop (or after any NAK), go to acquire.

## A5 LOW-MEDIUM, CONFIRMED — Nic.disconnect is not reached on abnormal exits
D/unikernel/unikernel.ml:142-149: disconnect runs only after Lwt.choose resolves normally. Skipped when any chosen
promise fails (agent_listener/qrexec, Clients.wait_clients), when an Lwt.async thread raises (watch_link/maintain at
D/netcore/uplink.ml:166-170 have no catch; set_addr/on_change exceptions -> Lwt.async_exception_hook -> exit 2),
on Out_of_memory, and on any solo5 abort (including A1). Also in `degraded` after a connect that failed past nic.ml:601
(bus master on, device not reset). Impact is limited: with VT-d Xen deassigns/quarantines the device before freeing guest
RAM, and pciback resets it. Fix: Mirage_runtime.at_exit (fun () -> Uplink.disconnect uplink) right after Uplink.connect
(mirage-xen main.ml:63-65 runs exit hooks), plus Lwt.catch around the two Lwt.async bodies.
Also nic.ml:554-567 only clears enables; FreeBSD igc_if_stop (FB/if_igc.c:1632-1650) does a full igc_reset_hw
(master disable, wait, DEV_RST). Calling `reset hw` in disconnect is the stronger stop.

## A6 LOW, PLAUSIBLE — post-reset register access with no settle time; MAC taken unvalidated
D/igc/nic.ml:240-241 polls EECD immediately after CTRL.DEV_RST (10 reads, 9 ms), then :619-621 writes WUC and reads
RAL0/RAH0 as the MAC. FB/if_igc.c:1677 "Do not access device registers for at least 3 ms after DEV_RST". If AUTO_RD still
reads set from before the reset, the MAC can be read before the NVM reload: 00:00:00:00:00:00 or garbage, then used for
RAR0, ARP and DHCP. Fix: sleep 3-5 ms after the DEV_RST write; reject an all-zero/multicast MAC (retry the read, else fail).

## A7 LOW, PLAUSIBLE — DRV_LOAD not re-asserted after reset
D/igc/nic.ml:617-618 sets CTRL_EXT.DRV_LOAD before `reset`; FreeBSD sets it again at the end of init
(FB/if_igc.c:2163 before reset and :955 after). If DEV_RST clears CTRL_EXT, firmware on LM/vPro parts believes no driver
is loaded. I226-V has no manageability, so likely harmless there. Fix: set DRV_LOAD again after setup_rings.

## A8 LOW, PLAUSIBLE — bus mastering enabled before the device is quiesced
D/igc/nic.ml:600-601 turns on bus master, then spends milliseconds (seconds if a semaphore is stuck) in PHY reset/ID
reads before the MAC reset at :618. If the device arrives with RX enabled and stale ring addresses (firmware network
stack, no FLR), it DMAs to those guest-physical addresses in that window. Fix: enable only MEM first, write RCTL=0/TCTL=0/IMC,
or set bus master after `reset`.

## A9 LOW, CONFIRMED — link state is sampled, not latched
D/igc/nic.ml:539-540 samples STATUS.LU about once a second when idle; D/igc/dhcp.ml:75-85 samples that once a second.
A down/up shorter than ~1-2 s is never seen, so no lease confirmation after a quick replug/switch change.
Fix: read ICR in check_link and treat LSC (latched, set even with IMC masked) as a flap.

## A10 LOW, PLAUSIBLE — acquire uses a new xid every 4 s
D/igc/dhcp.ml:133-144 creates a fresh client (new xid) for every retry; an OFFER/ACK arriving after 4 s (relay, server
probing the address) never matches, so a slow server never yields a lease. Fix: resend the same DISCOVER while Selecting,
with back-off.

## A11 LOW, CONFIRMED — Pci.write16 rewrites the RW1C status register
D/igc/pci.ml:24-27: a 16-bit COMMAND write is a 32-bit read-modify-write of 0x04, writing the read STATUS bits back and
clearing any latched error bits (used at nic.ml:601, :565, pci.ml:76, :80). No functional effect; loses diagnostics.
Fix: 16-bit port write to 0xCFC + (off land 2).

## A12 LOW, CONFIRMED — unbounded per-frame Lwt.async in the receive path
D/igc/nic.ml:503-506: every accepted frame gets its own thread with no back-pressure; anything that blocks in the
listener (N.write waiting on a full TX ring, A.query, Lwt_mvar.put in router.ml uplink_ipv4) accumulates under a LAN flood.
The router sheds on memory pressure for IPv4 (router.ml:236) but ARP replies and the DNS-response mvar path are not covered.
Fix: cap in-flight handlers (counter; drop above N) — together with A2's "drop when ring full".

## Checked and found fine
- Register offsets/bits in regs.ml against FB/igc_regs.h, igc_defines.h, igc_base.h, igc_phy.h, if_igc.h (all match).
- SW/FW semaphore, SWFW sync, MDIC, clause-45 via MMDAC/MMDAAD, PHY reset (100 us, 150 us, PHPM.RST_COMPL), power-up,
  autoneg incl. 2.5G (reg 7.32), reset order, WUC, RAR/MTA init, SLU/PHPM.GO_LINKD: same sequence and timing as
  FB/igc_i225.c, igc_phy.c, igc_mac.c, if_igc.c. Flow control fully off and not advertised: consistent. EEE/LTR/DMAC/TIPG
  (I225 v1 only) left at defaults: non-goal / not needed for link.
- RX/TX rings: ownership, RDT/TDT arithmetic, one-slot gap, DD/EOP, multi-descriptor discard across budget boundaries,
  RXE, length bounds, mfence before every doorbell, RS on every TX descriptor, reclaim only between clean and tail,
  no stale DD, zeroed TX slot and padding. DMA targets are driver-owned bigarrays (malloc, never moved, kept alive by t),
  frames are copied both ways; nothing the device can write is handed to the stack.
- map_mmio on the virtio layout (walk, PS/PCD/PWT, pool, range checks, CR3 reload).
- PCI config under xen_pt: BARs are emulated (all-ones sizing works), COMMAND MEM/INTx emulated, bus master passed
  through (pciback allows it without permissive); scan of 256 buses is only VM exits. PLAUSIBLE, no xen_pt source on disk.
- hvmboot: header fields vs QEMU's loader (low kernel, 0x90000/0x10000, 2.03 so 0x22c is not clobbered), real-mode entry,
  A20, GDT, segments, stack, bss, ELF checks, overlap checks, PHYS32_ENTRY note, multiboot info (solo5 reads flags and
  cmdline only, before pagetable_init overwrites 0x10000-0x19000 where the shim lives), PIC and IOAPIC masks.
- solo5-xen as HVM (by reading S5): CR0/CR4/EFER are OR-ed, own GDT/IDT, LAPIC at 0xfee00000 inside the 5 GB map,
  per-vCPU upcall vector plus HVM_PARAM_CALLBACK_IRQ=1 (GSI 1, masked by the shim), console/xenstore via HVM params.
  XENMEM_memory_map for an HVM with a device model should give [1 MB, lowmem_end) as the first RAM entry (libxl builds it for
  hvmloader); not verifiable here. PLAUSIBLE.
- DHCP hostile input: parser exceptions caught; bad netmask ignored; /0, /32, off-prefix gateway, zero/huge lease and T1
  cannot spin (5 s / 10 s floors) or overflow; Lwt.pick cancels sleepers and condition waiters correctly.
