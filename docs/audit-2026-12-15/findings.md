# Audit of 2026-12-15

Three code reviews by AI agents (Claude Fable, read-only, run separately from
the session that wrote the code) of the 11 commits after 34391fa up to
afb4c04: idle polling, offloaded client checksums, EEE off, short link
flaps, the DHCP xid, the RX ring of 1024, RX checksum offload, the
netback upgrade to mirage-net-xen 2.1.9 and mirage-xen 9.0.1, TSO, client
GSO and GRO. Not an outside audit. 16 findings, two of them duplicates.
Each was checked against the code by the session that fixed them, not by
a second reviewer. Nothing here has run on Xen or an I226.

| id | severity | configuration | status |
|---|---|---|---|
| clients-1 | important | all | fixed in part: warnings and errors of the netback's sources are limited (netcore/log_limit.ml), README corrected; a client is still not disconnected after repeated ring faults (its own traffic stops) |
| clients-2 | important | all | fixed: each frame's handler runs on its own, at most 256 of a client's waiting at once (above the 64 ARP and 64 TX-descriptor waits, so a LAN scan cannot reach it), the rest dropped and counted (client_busy_drops; unikernel/clients.ml) |
| clients-3 | important | all | fixed: the callback sleeps again since R1's fix (while the NIC's TX ring is short of room), so patches/mirage-net-xen-2.1.9-close.patch checks the device is open before each frame and after the callbacks, and passes Netback_shutdown and Lwt.Canceled on (found by reading the code). Since observed natively (scripts/test-netback.sh, the vendored netback built with stand-ins for mirage-xen): with only the GSO patch the netback writes the TX ring after the close and handles the next frames, and the cancel is swallowed; with the close patch neither happens |
| clients-4 | important | all | fixed: patches/shared-memory-ring-3.2.1-indices.patch |
| driver-1 | important | all | fixed: patches/mirage-xen-9.0.1-sleepers.patch, and the same for the QEMU image (patches/mirage-solo5-0.10.0-sleepers.patch) with a self-test that fails without it |
| driver-2 | minor | all | fixed: link_flaps in liteqube.NetStatus; README names missed and no_desc |
| driver-3 | minor | all | fixed: igc/nic.ml check_link reports the down too (untested: QEMU cannot flap at another speed) |
| driver-4 | nit | all | fixed: nic.ml's header |
| router-1 | important | all | same as clients-2 |
| router-2 | important | all | same as clients-1 |
| router-3 | minor | client-gso | fixed: transmit_uplink sends a GSO frame the plain way only when its payload is at most the client's segment size and it fits a frame; anything else goes to Nic.write_tso, which Uplink.write_tso_frame now always uses (fill_tso's partial checksum cannot go as it is). The router suite's gso_echo(1000, 500) wants tso_frames 1 and tso_segments 2, and fails without the fix |
| router-4 | minor | client-gso | fixed: Nic.write refuses a fill of 14 bytes or fewer (Ethernet.write's header for a payload fill that returned 0) with Invalid_length, counted by Uplink.send_ipv4 in uplink_write_errors; Uplink.write_tso_frame returns Invalid_length for a fill of 0. Tests: write-validation's fill 14 case, and the router suite's gso_echo(8000, 100) wants exactly one uplink_write_errors (fails without the fix) |
| router-5 | minor | all | fixed: test-virtio's verify_unit calls the router's two checks (Router.verify_from_uplink and verify_from_client) with 17 cases; it fails for the fragment guard removed, the verdict trusted for other protocols, sender_offload on the uplink, and the verdict wired on |
| router-6 | minor | plain | fixed: a router-plain suite runs the router checks with --client-gro off |
| router-7 | nit | client-gro | fixed: gro_unit has two more cases, the same ports with another source and with another destination address, each wanting no merge; both fail with a flow key of ports only |
| router-8 | nit | all | fixed: with sender_offload the one-word test comes first (netcore/verify.ml), the same packets taken |

## clients: client links, netback 2.1.9 and mirage-xen 9.0.1

### clients-1 (important, all): One client qube can make the netback log an error per packet, unthrottled; console writes are synchronous, so this stalls the whole netvm

Status: fixed in part: warnings and errors of the netback's sources are limited (netcore/log_limit.ml), README corrected; a client is still not disconnected after repeated ring faults (its own traffic stops).

File: `netcore/log_limit.ml` 9-11, 20-21 (with unikernel/duniverse/mirage-net-xen/lib/netif.ml:354, 853, 859, 873; assemble.ml:145-231; unikernel/clients.ml:186-188; README.md:314, 326-330)

**Claim.** The rate limiter no longer covers the netback. Log_limit names the source "net-xen backend", which existed in 2.1.6 (backend.ml:25) but not in 2.1.9, whose sources are "net-xen channel" (netif.ml:29) and "assemble" (assemble.ml:18). Log_limit also passes every Error message at any rate, and the new per-packet messages are Log.err. In 2.1.6 the same client faults raised out of listen (backend.ml:161 `e.TX.Request.impossible`, :183 `failwith m`), so conf_vif disconnected the client once. In 2.1.9 rx_poll catches them, logs and carries on, so the client is never disconnected. README:326-330 (netback messages limited), README:314 ("a client that breaks its netback ring loses its own link only") and the comment at clients.ml:186-188 ("Netback.listen raises on a malformed request") are now untrue.

**Evidence.** log_limit.ml:10 `[ "ARP"; "ethernet"; "ipv4"; "ipv4-fragments"; "icmpv4"; "udp"; "net-xen backend"; "nat"; "nat-rewrite";` and :21 `| (Logs.Info | Logs.Warning) when List.mem (Logs.Src.name src) packet_sources ->`, with :36 passing everything else. netif.ml:29 `Logs.Src.create "net-xen channel"`. netif.ml:539-541 `| Error (`Msg m) -> Lwt.fail_with m`, caught at :872-875 `Log.err (fun f -> f "[%s-RX] Callback FAILED with exception: %s"`. netif.ml:354 `Log.err ... "[Backend-TX] grant copy failed for id %d: %s"`. netif.ml:859 `Log.warn ... "Dropping unassembled packet"`. assemble.ml:231 `Log.warn ... "Dropping packet with inconsistent sizes"`. The stub refuses len > PAGE_SIZE without a hypercall: mirage-xen gnttab.c `|| len > PAGE_SIZE || remote_off + len > PAGE_SIZE`. Console: solo5 0.9.3 (the version in unikernel/mirage/qubes-net-xen.opam.locked:101) bindings/xen/console.c console_write: `while (ACCESS_ONCE(console_ring->out_cons) != console_ring->out_prod) hypercall_yield();`. Default level is Info (unikernel/mirage/main.ml:53).

**Failure.** A hostile or broken client fills its TX ring with one-slot requests that have a bad gref or size > 4096 (256 per ring fill), or posts RX requests with bad grefs and sends itself ARP requests. Each one produces an Error line ("Callback FAILED with exception: Failure(grant copy failed ...)" or "grant copy failed for id"). Each line blocks the single-threaded unikernel until xenconsoled has consumed it, so the uplink poller and every other client stop while it does. The same lines appear, harmlessly but confusingly, if grant copy simply does not work on first boot.

**On Xen.** guest-core-net-u.log fills with `[Backend-RX] Callback FAILED with exception: Failure("grant copy failed with status ...")` or `[Backend-TX] grant copy failed for id N` at console speed. All clients see stalls and loss; rx_busy_drops and hw missed counters rise; the dom0 console log grows. The text "Callback FAILED" points at the router, but the cause is a grant copy.

**Reproducible.** Not in QEMU as a traffic test (the netback never runs). A build-time or unit check can catch the root cause: every Logs.Src name under duniverse/mirage-net-xen/lib (grep Logs.Src.create) must be in Log_limit.packet_sources, and an Error from those sources must be limited too. The flood itself needs Xen.

**Proposed fix.** Add "net-xen channel" and "assemble" to packet_sources and limit Error as well as Info and Warning for them (fixing the names alone does not help: the worst lines are Log.err). Better still, count ring faults per client in clients.ml or in the netback patch and disconnect the client after a few, restoring what 2.1.6 did. Correct README:314, 326-330 and the clients.ml:186-188 comment.

### clients-2 (important, all): 2.1.9 awaits the listen callback, so one client packet waiting for ARP or a dsthost lookup freezes that client's whole upstream for up to about 8 s

Status: fixed: each frame's handler runs on its own, at most 256 of a client's waiting at once (above the 64 ARP and 64 TX-descriptor waits, so a LAN scan cannot reach it), the rest dropped and counted (client_busy_drops; unikernel/clients.ml).

File: `unikernel/clients.ml` 172-181 (with unikernel/duniverse/mirage-net-xen/lib/netif.ml:857-881; netcore/uplink.ml:224-237; README.md:69-72, 289-296)

**Claim.** 2.1.6 started each frame's handler detached (old backend.ml:188 `Lwt.async (fun () -> fn data)`). 2.1.9 awaits it, frame after frame, and pushes the TX responses only after the whole batch is done. clients.ml hands it Router.client_handle_ipv4, which sleeps in Uplink.send_ipv4 while ARP resolves an unknown on-link next hop (six probes, about 8 s), in the driver's TX-descriptor wait, and in a dsthost= DNS lookup. During that sleep nothing else from that vif is read and no TX slot is returned to its netfront. README:69-72 ("netback hands each to its own thread, as in qubes-mirage-firewall") and README:289-296 (64 packets waiting for ARP, a client keeping 64 lookups going) describe the old behaviour.

**Evidence.** netif.ml:868-871 `(* Lwt.async here would let the next frame start before this one has finished ... *) callback data packet.Assemble.gso_size` inside `packets |> Lwt_list.iter_s` (:857). netif.ml:879-881 `rx_poll nf callback >>= fun () -> Unified_RX_Ops.post_receive nf >>= fun () -> Unified_RX_Ops.notify_if_needed nf;`. uplink.ml:228-233 `let* r = Lwt.finalize (fun () -> Lwt.pick [ Lwt.map (...) (Lwt.no_cancel q); ...`. uplink.ml:212-213 `broadcasts for it (six times over about 8 s)`. arp.ml:51 `probe_repeat_delay = Duration.of_ms 1500`. router.ml:354 `rules annotated_packet >>= fun action ->`. Old code: (an older build tree)/unikernel/duniverse/mirage-net-xen/lib/backend.ml:188.

**Failure.** A qube behind the client vif (for core-net usually the one firewall or Tor qube that carries everyone) sends a packet to an on-link LAN address that does not answer ARP: a NAS that is off, a printer, a scan. The callback sleeps about 8 s. Every other packet from that vif (DNS, TCP ACKs, every other qube behind it) waits, and the batch's completed TX requests are not acknowledged. The next retry to the dead address blocks again. With a 1 Hz ping to a dead LAN host the vif's upstream is stalled almost continuously. Downloads keep arriving but their ACKs do not leave. It is per client vif, not cross-client.

**On Xen.** In client qubes: all outgoing traffic freezes for several seconds whenever anything addresses an absent LAN host, with TCP retransmits and DNS timeouts. NetStatus shows nothing: arp_drops stays 0 (only one packet per client can wait now), there are no write errors and no log line. The owner would suspect the driver or the idle polling.

**Reproducible.** Not with the current QEMU suites, where the test client link detaches each handler. Reproducible in QEMU if test-virtio's client listener awaits Router.client_handle_ipv4 as 2.1.9 does (it already does at test-virtio/unikernel.ml:950-961 if Client.listen awaits; otherwise wrap it): send one packet to a dead on-link address, then one to a live host, and measure the second one's delay (about 8 s against none).

**Proposed fix.** In conf_vif's callback, do not await the router. Run Router.client_handle_ipv4 and client_handle_arp detached with a per-client in-flight cap (for example 64; when full, await or drop), with exceptions caught and rate-limited. A handler that never sleeps still runs to completion in order, so ordering on the fast path is unchanged. Alternatively make the ARP-pending and DNS-pending branches detach themselves. Then correct README:69-72 and 289-296.

### clients-3 (important, all): A callback that sleeps across the client's close lets the listen loop touch the unmapped rings, and it swallows the listener's cancel

Status: fixed: the callback sleeps again since R1's fix (while the NIC's TX ring is short of room), so patches/mirage-net-xen-2.1.9-close.patch checks the device is open before each frame and after the callbacks, and passes Netback_shutdown and Lwt.Canceled on (found by reading the code). Since observed natively (scripts/test-netback.sh, the vendored netback built with stand-ins for mirage-xen): with only the GSO patch the netback writes the TX ring after the close and handles the next frames, and the cancel is swallowed; with the close patch neither happens.

File: `unikernel/duniverse/mirage-net-xen/lib/netif.ml` 429-430, 535-538, 546-548, 578-584, 757, 857-881 (with unikernel/clients.ml:185; netcore/router.ml:247-250)

**Claim.** The backend checks `closed` only at the start of rx_poll. Now that the callback is awaited (clients-2), the frontend can close while it sleeps: the cleanup sets closed and unmaps both rings at once. When the callback returns, the loop continues without another check. For the next packet of the batch it writes a TX response into tx_ring, then post_receive reads rx_ring and writes req_event, then notify_if_needed writes rsp_prod, all on pages that are unmapped and whose address the grant-map allocator may already have given to another mapping. The library's own comment calls this a use after free. In 2.1.6 the loop had no sleep between its ring checks and its ring accesses. Separately, `Lwt.cancel listener` (clients.ml:185) now lands inside the sleeping callback, is caught there and turned into a log line, and the listener is not cancelled.

**Evidence.** netif.ml:77-78 `(* Set once the rings have been unmapped. The backend rings are the peer's pages and touching them after that is a use after free. *)`. :429-430 `let read_packets nf = check_open nf.t;` is the only check. :535-538 `let slot = Ring.Rpc.Back.(slot tx_ring (next_res_id tx_ring)) in ... TX.Response.write {...} slot`. :581 `Ring.Rpc.Back.ack_requests rx_ring (fun slot ->`. :547 `if Ring.Rpc.Back.push_responses_and_check_notify tx_ring then`. :631 and :635 push the unmaps, :757 `Cleanup.push cleanup (fun () -> transport.closed <- true; Lwt.return_unit)`. mirage-xen gnttab.c:338 `bmap_free(gnttab_alloc, mapping->start_addr, mapping->count);` frees the address for reuse. Cancel: router.ml:247-250 `(fun ex -> Log.msg (level_for "uplink send") (fun f -> f "Failed to send to %a on the uplink: %s" ...); Lwt.return_unit)` and netif.ml:872-875 both catch Lwt.Canceled. Checked safe: a cancel reaching the driver's wait_slots (igc/nic.ml:521-529) only leaves the wait; tx_waiters is restored by finalize and no descriptor is claimed.

**Failure.** A client qube is shut down, killed or has its vif detached while one of its packets waits for ARP (up to about 8 s), for a TX descriptor (up to 100 ms under upload load), for a dsthost lookup, or while its ARP reply waits for its RX ring. wait_for_frontend_closing turns the switch off, and the rings are unmapped. The callback then returns (by itself or through the swallowed cancel) and the loop reads and writes the dead mappings. Inference, not tested: on HVM a read of an unpopulated guest frame returns all-ones or faults. All-ones as req_prod sends Ring.Rpc.Back.ack_requests into the loop of clients-4. If the address was reused for the next client's ring (the restarted qube), a stale response and rsp_prod are written into it.

**On Xen.** Around a client qube's shutdown or restart: either the netvm hangs or dies (a solo5 trap in the console log, every qube loses its network), or the restarted client's vif never works (in the client, netfront complains about bad responses). On an ordinary shutdown with a packet in flight: one misleading line, `Failed to send to X on the uplink: Lwt.Canceled` (warning) or `[Backend-RX] Callback FAILED with exception: Lwt.Canceled` (error).

**Reproducible.** Xen only for the ring access. The ordering can be shown without Xen by a unit test with a fake netback: a callback that sleeps, close during the sleep, then assert that no ring access follows. On Xen: ping a dead LAN address from a client and `qvm-kill` the client within 8 s, repeatedly.

**Proposed fix.** Same change as clients-2: with a callback that never sleeps there is no window between check_open and the ring accesses, and the listener's cancel reaches Activations.after as before. As defence in depth, extend patches/mirage-net-xen-2.1.9-client-gso.patch to call check_open after the awaited callback and before post_receive and notify_if_needed in listen_gso, and re-raise Lwt.Canceled in rx_poll's handler.

### clients-4 (important, all): Ring indices from the client are never bounded or masked: a hostile req_prod hangs the netvm, and an honest vif hangs it after 2^32 requests (pre-existing, not from these commits)

Status: fixed: patches/shared-memory-ring-3.2.1-indices.patch.

File: `unikernel/duniverse/shared-memory-ring/lib/ring.ml` 213-215, 271-279 (callers: mirage-net-xen netif.ml:181-184, 436, 581-584)

**Claim.** Not introduced in the span: the ring library is byte-identical in the 2.1.6 tree, and qubes-mirage-firewall has the same code. It is still the direct answer to task 2. Back.ack_requests reads req_prod from the page the client owns and loops `while t.req_cons != req_prod` with no check that the distance fits the ring. req_cons is an OCaml int that is never reduced to 32 bits, while req_prod is a uint32. (a) A hostile frontend writes a req_prod far ahead: the loop runs up to 2^32 times without yielding, appending a message per iteration (TX: `messages := msg :: !messages`; RX: Lwt_dllist.add_r into rx_grants). (b) An honest frontend's req_prod wraps to 0 after 2^32 requests while req_cons becomes 2^32: they are never equal again, so the loop does not end.

**Evidence.** ring.ml:213-215 `mutable rsp_prod_pvt: int; mutable req_cons: int;`. ring.ml:271-279 `let req_prod = sring_req_prod t.sring in while t.req_cons != req_prod do ... t.req_cons <- t.req_cons + 1; fn slot; done; if check_for_requests t then ack_requests t fn`. barrier_stubs.c:42-43 `uint32_t *data = ...; CAMLreturn (Val_int(data[ofs / sizeof(uint32_t)]));`. The only mask in the file is ring.ml:125 `let idx = idx land (sring.nr_ents - 1)` (slot lookup). `diff -q` of ring.ml against (an older build tree)/unikernel/duniverse/shared-memory-ring/lib/ring.ml reports no difference. netif.ml:852-855 catches any exception from the TX read, logs at error level and continues, so the next event starts the loop again.

**Failure.** (a) Any client qube writes 0xFFFFFFFF (or req_cons - 1) to req_prod of its TX or RX ring and sends an event. The unikernel spins inside ack_requests, allocating until the heap is exhausted (inference: Out_of_memory caught at netif.ml:852 with an error line and repeated, or a fatal out-of-memory exit). Every client and the uplink stop. (b) After 4,294,967,296 TX requests from one vif, or as many RX requests consumed for it (about 6.4 TB of full-size frames through that vif without a reconnect; fewer bytes with small packets), the same loop starts by itself.

**On Xen.** The netvm stops answering: no status lines, qrexec `status` times out, the CPU is pegged, then possibly `[Backend-RX] Failed to read the ring: Out of memory` or the qube dies. Nothing names the client that did it.

**Reproducible.** Without Xen or QEMU, in a native OCaml test of shared-memory-ring alone: build a ring on a Cstruct page, write 0xFFFFFFFF to req_prod, call Ring.Rpc.Back.ack_requests and count iterations. For (b), write req_prod = 5 with the back end's req_cons at 2^32 - 16 (it needs a test hook, or 2^32 iterations).

**Proposed fix.** Patch the vendored ring (a patch file applied by Makefile.user, as the netback patch is): compute the distance as (req_prod - req_cons) land 0xFFFFFFFF, treat a distance above nr_ents as a fatal error for that device (raise, so clients.ml disconnects the client), and keep the private indices reduced to 32 bits. Report it upstream to mirage/shared-memory-ring.

### Checked and found correct

- Old and new versions: config.ml at 690ac8a only had minimums (`mirage-net-xen ~min:"2.1.4"`, `mirage-xen ~min:"8.0.0"`); the tracked tree has no lock file at that commit. The sibling build tree (an older build tree)/unikernel/duniverse holds mirage-net-xen 2.1.6 and mirage-xen 9.0.0, which I used as 'old' (inference that this is what 690ac8a built with). The duniverse at HEAD is 2.1.9 with the patch applied (`patch -R --dry-run` succeeds) and mirage-xen 9.0.1.
- mirage-xen 9.0.0 to 9.0.1 (diff -ru of lib/): only additions, namely the grant-copy stub in bindings/gnttab.c, hypercall_gnttab_copy in hypercall.h, and Import.copy_from/copy_to in xen.ml and xen_os.mli. Nothing in boot, memory, event channels, Activations, XenStore or the existing map/unmap/grant_access paths changed, so the upgrade adds no new first-boot risk outside the netback's use of GNTTABOP_copy.
- Grant-copy stub: checks len, both offsets, the local buffer bound and local page crossing before the hypercall; local frame = address >> 12, the same identity-map assumption gnttab_grant_access already relies on (used at boot by the qrexec and QubesDB vchans); a non-zero per-op status comes back as an error. The backend calls it with page-aligned Io_page sources: tx_scratch for frames up to 4096 bytes, a fresh zeroed Io_page.get above that (io-page stub_alloc_pages.c:78 memset), one page per copy.
- XenStore features the backend writes with both offloads off (xenstore.ml write_features, netif.ml:734): feature-sg=1, feature-gso-tcpv4=0 (accept_gso false), feature-rx-copy=1, feature-rx-flip=0, feature-rx-notify=1, feature-smart-poll=0. These are the same keys and values as 2.1.6 (Features.supported had gso_tcpv4=false there). feature-no-csum-offload, feature-ipv6-csum-offload, feature-gso-tcpv6, multi-queue and split event channels are written by neither version. State sequence (InitWait, read frontend at Initialised/Connected, Connected) is unchanged.
- MTU: 2.1.7+ reads <frontend>/mtu (xenstore.ml:86-95), where 2.1.6 hard-wired 1500. libxl_nic.c in Xen 4.17.0 and 4.19.0 (fetched from GitHub) has `#define LIBXL_DEVICE_NIC_MTU_DEFAULT 1500` and `flexarray_append(ro_front, "mtu")`, so an honest default vif still gives 1500 and a missing or unparseable key falls back to 1500. No change for the first run.
- With both offloads off the backend never sends a frame over the MTU or a GSO extra. may_aggregate is true for any Linux client (its netfront writes feature-gso-tcpv4=1), so max_frame_size is 65549, but the only large writer is write_ipv4, called only from Router.send_coalesced when Gro is on (router.gro is None by default). Everything else goes through ClientEth.write, which caps at the MTU (ethernet.ml:98-104).
- With accept_gso false, with_extras is false and Assemble never parses extra_info slots; Linux netfront sends a GSO extra only when the backend advertises feature-gso-tcpv4, so an honest client never sends one in the default configuration.
- RX responses toward a client: one response per consumed request, in request order (netif.ml:169-174 take fix), offset 0, size at most 4096, id echoed, flags rx_data_validated (bit 0) plus more_data; a failed copy gives status -1 in the same position. Flag bit values in flags.ml match io/netif.h (TX: csum_blank bit 0, data_validated bit 1; RX the reverse). TX responses: one OKAY or ERROR per fragment with the fragment's id, NULL (value 1) for an extra slot; no duplicate ids on any path I traced.
- Offloaded client checksums (073e0b1): the backend drops the TX flags, so Verify.transport_ok ~sender_offload:true accepts a TCP or UDP checksum field equal to the folded pseudo-header sum only for packets from clients (verify.ml:62-70; uplink_ipv4 calls it without sender_offload). Every client packet that reaches the uplink has been translated (send_from_client requires the uplink source address, router.ml:260) and re-marshalled by Nat_packet.into_cstruct, which computes full TCP and UDP checksums over the pseudo-header and payload (nat_packet.ml:162-183). This covers the DNS redirect (NAT_to), reassembled fragments (verified whole, re-fragmented after marshalling) and UDP sent with checksum 0. No path sends a client's blank checksum to the wire with the offloads off.
- data_validated toward clients: every packet to a client has passed Verify (software sum, or the NIC's verdict for unfragmented TCP and UDP) and is then re-marshalled with a fresh checksum, so the flag is true as far as the netvm can know. A client would accept a corrupted frame only if the driver's l4_ok were wrong (the driver area, not mine). README:354-355 says the flag is set.
- clients.ml write_ipv4 and large_pending: incremented before self#send and decremented in Lwt.finalize on every exit (dropped because pending is full, client gone, exception from fill, Netback error, Lwt.Canceled). send_coalesced calls write_ipv4 synchronously, so max_ipv4 and the count cannot drift apart: at most 4 large packets (256 KB) wait per client. pending is restored the same way. A synchronous exception from write () is inside Lwt.catch.
- Client disconnect mid-write: iface#shutdown resolves `gone`; each send's Lwt.pick then cancels its write, whether it waits for tx_mutex (Lwt_mutex.lock is cancelable) or in backend_get_n_grefs (Activations.after waits on a Lwt_condition, cancelable). with_lock releases the mutex. A writer woken after close hits check_open before touching the ring (netif.ml:177). `gone` is Lwt.wait, so a pick that loses does not cancel it. Later sends return at once.
- tx_scratch and rx_scratch are per backend (netif.ml:641-642) and only used synchronously or under tx_mutex; only `len` bytes are copied to the peer. One client's frame bytes cannot reach another client through them.
- A hostile client's TX sizes: total_size is a uint16, so at most 65535 bytes are allocated per packet, serially per client; negative first-fragment sizes are rejected (assemble.ml:230); offset+size past the page is refused by the copy stub. Fragment cache is 256 KB per client. Memory per client stays bounded apart from clients-4.
- GSO extra from a hostile client with --client-gso: size 0 is ignored (assemble.ml:248 `e.Extra.gso_size > 0`); below 256 it is refused by the router (min_gso_mss); above what fits a 1514-byte frame it is refused by the driver (igc/nic.ml:640 `14 + iplen + l4len + mss > max_tx_frame`), counted in tso_refused and uplink_write_errors. Non-GSO extra types yield gso_size None.
- Prior GSO review fixes (de034e2): the netback error-path gap is documented in the patch header and README:408; refused GSO frames are counted (tso_refused, uplink_write_errors in the status line, unikernel.ml:186-194). GRO review fixes (46c3e32) on the client-link side: takes_large reads link#max_ipv4 at flush time and write_ipv4 counts synchronously, so the 256 KB bound is strict.
- Makefile.user: included at Makefile:3, before the generated build:: rule at :58, so the patch is applied or verified before dune runs; a patch that neither applies nor is applied fails the recipe.
- Cancel reaching the uplink driver through an awaited callback: igc/nic.ml wait_slots restores tx_waiters in Lwt.finalize and claims no descriptor before the non-yielding section; Uplink.send_ipv4 restores pending_arp in finalize and protects the ARP query with Lwt.no_cancel. The shared uplink state is not damaged.

### Not checked

- GNTTABOP_copy itself on Xen from this HVM guest booted through hvmboot: with 2.1.9 every byte in both directions goes through it (2.1.6 mapped grants), and it has never run here. If it fails, the owner sees per-frame `[Backend-TX] grant copy failed for id N` or `[Backend-RX] Callback FAILED ... grant copy failed with status N` at error level (which then feeds clients-1), clients attach ('Client ... ready') but no traffic passes.
- Linux xen-netfront source was not fetched. From memory only: its response validation (a response for an inactive id disables the device), the 18-slot limit per RX packet, the handling of RSP_NULL, and the absence of a TX watchdog. I did not base a finding on any of these.
- xenconsoled's rate limit and how long one console line blocks solo5 on a real dom0 (clients-1's magnitude). The blocking loop in solo5 0.9.3's console.c is verified; the drain rate is not.
- Whether a guest can change or remove the read-only frontend `mtu` node (xenstored permissions of libxl's ro_front entries were not read), and whether Qubes' libvirt template sets a non-default vif MTU. If a client could set it: a huge value makes every frame to that client allocate and zero (mtu+14)/4096 pages (netif.ml:796-801), and a value of 0 or below makes every write to it raise.
- What an access to an unmapped grant-map address does in this HVM guest (fault, all-ones, or a reused mapping): clients-3's consequence is inference from the code order, not observed.
- How ocaml-solo5 behaves when the heap is exhausted inside ack_requests (exception or fatal exit): clients-4's end state.
- The --client-gro path on Xen end to end: the GSO descriptor slot accounting toward a real netfront (netif.ml:321-331, 378-381) and whether netfront accepts a 17-slot frame plus descriptor. Read and found consistent with io/netif.h as I remember it, not verified against Linux source.
- A mirage firewall as a client: its frontend version decides whether it asks for large frames; not traced beyond the feature flags.
- hvmboot, the igc driver, Gro's merge rules, fill_tso and the dom0 script: outside this area, read only where the client path calls into them.

## driver: the driver against FreeBSD igc and iflib

### driver-1 (important, all): A sleep started while every main-loop iteration has a paused thread or a pending event channel is never armed: the uplink poller and all new timers can stall

Status: fixed: patches/mirage-xen-9.0.1-sleepers.patch, and the same for the QEMU image (patches/mirage-solo5-0.10.0-sleepers.patch) with a self-test that fails without it.

File: `unikernel/duniverse/mirage-xen/lib/main.ml (consumers: igc/nic.ml)` main.ml:34-58; time.ml:75-81; nic.ml:520-526, 867-878

**Claim.** Mechanism (source-backed): Mirage_sleep.ns only appends to a list (mirage-sleep/solo5/mirage_sleep.ml:9-13). The only code that moves that list into the timer heap is Time.select_next (mirage-xen/lib/time.ml:75-81; grep finds no other caller of new_sleepers or select_next than main.ml:53). The main loop calls it only on an iteration with no pending event channel AND no paused thread: main.ml:40 `if evtchn_demux_pending () then (... Activations.run evtchn; ... aux ())`, main.ml:50-53 `if Lwt.paused_count () > 0 then 0L else match Time.select_next () with`. Time.restart_threads (run every iteration) only looks at the heap. So a sleep created during a run of such iterations does not fire until the first 'clean' iteration, however long that takes.

Who is exposed in the driver: (a) the poller's own short sleeps, nic.ml:871 `let* () = sleep t fast_poll_us in` and :874 `let* () = sleep t poll_us in` have no waker (only long_sleep has one), so if they are not armed the uplink is not polled; (b) wait_slots, nic.ml:524 `let* () = Hw.sleep_us 50 in` (its bound is 2000 tries, not time); (c) every other timer made meanwhile (DHCP wait_ack/sleep_or_relink, notify debounce, ARP ticks).

Triggers (INFERENCE, never observed): (1) the uplink ring never empties (a LAN flood, or a download that saturates the single vCPU): nic.ml:867-869 `if n > 0 then let* () = Lwt.pause () in loop fast` keeps paused_count > 0 on every iteration, so no new timer anywhere in the unikernel fires for as long as that lasts; the poller itself keeps running. (2) Xen only: an event channel pending on every iteration. Activations.run unmasks the port, and evtchn.c:156-170 forces a new upcall if it is already pending again, so a client qube whose kernel calls evtchn_send on its vif port in a tight loop (roughly one hypercall per loop iteration, a few microseconds) keeps evtchn_demux_pending true; then the poller, once it enters a 50 us or 1 ms sleep, is not resumed and uplink receive stops for every client until one clean iteration happens. That would be a cheap denial of service by one hostile client qube against all others. Whether one vCPU can really keep it pending on each iteration I could not test.

History: the poller already used Lwt.pause on n > 0 and unwakeable sleeps before the span (34391fa nic.ml listen), and mirage-xen's CHANGES.md dates the paused branch to v8.0.1, so this is probably inherited, not introduced by 4636fdf's move to 9.0.1 (8.x source is not on disk). It is the same loop qubes-mirage-firewall runs on, but that has no polled device, so there only timers are delayed.

**Evidence.** unikernel/duniverse/mirage-xen/lib/main.ml:50-53 `if Lwt.paused_count () > 0 then 0L / else / match Time.select_next () with`; main.ml:40-48 pending branch calls `aux ()` without select_next. unikernel/duniverse/mirage-xen/lib/time.ml:75-81 `let select_next () = ... List.iter (fun e -> SleepQueue.add sleep_queue e) (Mirage_sleep.new_sleepers ());`. unikernel/duniverse/mirage-sleep/solo5/mirage_sleep.ml:12 `sleepers := sleeper :: !sleepers;`. `grep -rn new_sleepers unikernel/duniverse test-virtio/duniverse` -> only time.ml:80 (xen) and mirage-solo5/lib/time.ml:93. mirage-solo5/lib/main.ml has the same `if Lwt.paused_count () > 0 then 0L else match Time.select_next ()`. Xen_os (xen_os.ml) does not export Time, so the unikernel cannot call select_next itself. Not observed in tests: in (scratch)/main-all/*/console.log the 2 s 'debug' timer never came later than 2005 ms, but the busiest interval was 17668 frames in 2 s (paced), far from a ring that never empties.

**Failure.** (1) Owner runs iperf3 -R (or a LAN host floods) so that every rx_poll returns frames: for that whole time no newly created timer fires: a writer in wait_slots hangs holding one of the 64 waiter slots, DHCP's 4 s/10 s waits and the notify debounce do not expire, periodic work stops; all resumes at the first empty poll. (2) Hostile client qube spams its vif event channel: core-net-u spins at 100% CPU, the uplink is no longer polled, all other clients lose connectivity, DHCP renewal times out later.

**On Xen.** Case 1: nothing in NetStatus points at it; `poll=[sleeps=...]` stops growing during a saturated download while rx_pkts grows, and timed log lines arrive late in a bunch. Case 2: clients lose all traffic, rx_pkts flat, `hw=[missed=..., no_desc=...]` growing (ring full, nobody polling), `sleeps` flat, the qube at 100% CPU, while `status` itself still answers (qrexec is event driven).

**Reproducible.** Paused-thread trigger: yes in QEMU, mirage-solo5's loop has the same branch. Deterministic self-test in the test unikernel: run a thread that loops on Lwt.pause for 3 s by Mirage_mtime, start `Mirage_sleep.ns 100 ms` just after it starts, and check when it returns (expected today: after about 3 s). An unpaced flood from the peer would also do it but QEMU paces. Event-channel trigger: Xen only (a client kernel module looping on evtchn_send for its vif port; watch `sleeps` and ping from another client).

**Proposed fix.** Make sleepers reach the heap on every iteration: in the vendored mirage-xen main loop, call the transfer (Time.select_next, result ignored) at the top of each iteration before the pending/paused decision, and use its result only on the blocking path; carry it as a file in patches/ like the netback patch, do the same in test-virtio's mirage-solo5 so the QEMU self-test covers it, and report it upstream (mirage-xen and mirage-solo5). Independently, give the poller's 50 us / 1 ms sleeps a time-based fallback: if Mirage_mtime shows the intended sleep already overdue when another fiber (for example write) runs, wake the poller as long_sleep's waker does.

### driver-2 (minor, all): README sends the owner to `link_flaps` in `hw=[...]`, which NetStatus does not print; ring overflow is attributed to `no_desc` only

Status: fixed: link_flaps in liteqube.NetStatus; README names missed and no_desc.

File: `README.md` 913-916, 445-449; igc/nic.ml:387-388, 375, 392-394; unikernel/unikernel.ml:186-192

**Claim.** README says a short flap is counted as `link_flaps` in `hw=[...]`. `hw=[...]` is pp_counters (crcerrs, missed, no_desc, undersize, oversize); `link_flaps` and `link_checks` are printed only by pp_state, which only the test unikernel calls. On Xen a short flap is visible only as the log line `the link went down and came back since the last sample (ICR.LSC)`, and there is no counter the owner can read with `status`. Second, README line 447-448 says frames lost past the RX ring's 1024 show as `no_desc`. INFERENCE (no I226 datasheet on disk): on this MAC family RNBC counts arrivals with no free descriptor, which may still be held in the packet buffer, while frames actually dropped are counted in MPC (`missed`); nic.ml's own comments make that distinction (`mpc (* missed: no room in the FIFO *)`, `rnbc (* arrived with no free descriptor *)`). QEMU's igb never counts either (RNBC appears only in the register read table, igb_core.c:3295), so neither counter has ever moved in a test.

**Evidence.** README.md:913-914 `is seen through ICR's latched link change (`link_flaps` in `hw=[...]`)`. igc/nic.ml:387-388 `Fmt.pf ppf "crcerrs=%d missed=%d no_desc=%d undersize=%d oversize=%d"`. unikernel/unikernel.ml:186 `hw=[%a] offload=[%a] poll=[%a]` with pp_counters, pp_offload, pp_poller (:192); none prints link_flaps. `grep -n link_flaps unikernel/*.ml` -> no match. nic.ml:776 is the only print, in pp_state, used at test-virtio/unikernel.ml:471 and :971. README.md:447-448 `the frames past the RX ring's 1024 are lost (`no_desc` in `hw=[...]`...`.

**Failure.** On the first run the owner unplugs the cable briefly or the switch renegotiates, looks for link_flaps in `status` as the README says, finds none and concludes flap detection (A9, never run on an I226) does not work, or cannot tell a false LSC latch from a real flap. After a burst loss, they read no_desc=0 or a small number and miss that `missed` is the loss count.

**On Xen.** `status` output has no link_flaps field anywhere; only the [igc] warning in `logs`. After an overflow both `missed` and `no_desc` may be nonzero, in unknown proportion.

**Reproducible.** link_flaps: by reading the status format, or in QEMU's router suite by grepping the NetStatus string after the 50 ms flap test. RNBC versus MPC: real hardware only.

**Proposed fix.** Print link_flaps (and link_checks) in NetStatus, for example in pp_poller or next to `link=`, and correct README line 914 to wherever it lands. In the Polling paragraph name both `missed` and `no_desc` as the overflow counters.

### driver-3 (minor, all): A flap that comes back at another speed or duplex inside one sample is reported as up to up, so neither the ARP flush nor the DHCP confirmation runs

Status: fixed: igc/nic.ml check_link reports the down too (untested: QEMU cannot flap at another speed).

File: `igc/nic.ml` 793-816; igc/dhcp.ml:79-87; netcore/uplink.ml:97-112

**Claim.** check_link reads the LSC latch but uses it only when STATUS is unchanged. If the link dropped and returned at a different speed or duplex between two samples, `l <> t.link` is true, so the first branch runs: it clears LSC and calls `report l` with Some new-speed, without the `report None` the flap branch issues. The hooks key on None: Uplink's hook does its work only for `None` (uplink.ml:98-111, `| Some _ -> ()`), and Dhcp.link_hook relinks only on an up after a down (dhcp.ml:83 `if up && not !was_up`). So the ARP cache is kept and the lease is not confirmed although the cable may now be in another network, the exact case the flap handling was added for. INFERENCE on likelihood: autonegotiation normally takes longer than the 1 s sample, so this needs a fast renegotiation (for example a 2.5G link falling back to 1G quickly); it is a gap in new code, not a first-boot risk.

**Evidence.** igc/nic.ml:806-810 `if l <> t.link then begin ... wr t.hw (icr t.hw) Regs.icr_lsc; report l end` versus :811-816 `else if flapped && l <> None then begin ... report None; report l end`. igc/dhcp.ml:83 `if up && not !was_up then begin`. netcore/uplink.ml:111 `| Some _ -> ());`.

**Failure.** Cable moved between two switch ports or networks with different speeds and link returns within a second: log shows `link up, 1000 Mb/s full-duplex` directly after an earlier `link up, 2500 Mb/s ...` with no `link down`; the old lease and ARP entries stay until T1 or ARP expiry; clients have no connectivity on the new network until then.

**On Xen.** Two consecutive `link up, ...` log lines with different speeds and no `link down` or flap warning between them; no `link up again: confirming the lease` from [dhcp].

**Reproducible.** Real hardware only in practice; QEMU's igb reports one fixed speed, so set_link cannot change it. Could be unit-tested by faking STATUS.

**Proposed fix.** In the `l <> t.link` branch, when flapped is set and both the old and the new state are up, report None before reporting the new state (same as the flap branch), and count it in link_flaps.

### driver-4 (nit, all): nic.ml's header does not name the TSO code's sources and still says 'RX checksum offload only'

Status: fixed: nic.ml's header.

File: `igc/nic.ml` 1-17; LICENSE.freebsd-igc:1-6

**Claim.** The file header lists what was transcribed from where, but for the span's additions names only 'the RX checksum verdict from igc_txrx.c'. write_tso (after igc_tso_setup and igc_isc_txd_encap, igc_txrx.c) and prepare_tso_headers (after iflib_parse_header, sys/net/iflib.c) are attributed only in comments further down (nic.ml:605-611, 621-630) and in LICENSE.freebsd-igc items 3 and 4. The header's '(both BSD-2-Clause)' covers if_igc.c and igc_txrx.c; iflib.c carries a different notice (two clauses: source retention and no-endorsement) that the header does not mention. The header also says 'RX checksum offload only' although the file now implements TSO. The notices themselves are complete: LICENSE item 4 is identical to iflib.c:2-25 and item 3 to igc_txrx.c:4-27.

**Evidence.** igc/nic.ml:6-10 `firmware handover from if_igc.c, and the RX checksum verdict from igc_txrx.c (both BSD-2-Clause); the notices are in LICENSE.freebsd-igc. One RX and one TX queue, advanced descriptors, 2 KB buffers copied in both directions, RX checksum offload only, no interrupts`. Mechanical diff in (scratch)/audit2/driver: iflib_notice.txt vs lic4.txt -> identical (IFLIB_SAME); txrx.txt vs lic3.txt -> identical after trimming one trailing blank line.

**Failure.** A reader checking provenance from the file header alone does not learn that TSO code derives from igc_txrx.c and iflib.c, or that a fourth notice applies.

**On Xen.** None (documentation).

**Reproducible.** By reading the header.

**Proposed fix.** Extend the header: the TSO context and data descriptors after igc_tso_setup and igc_isc_txd_encap (igc_txrx.c), the TSO header preparation after iflib_parse_header (sys/net/iflib.c, its own notice, item 4 of LICENSE.freebsd-igc); replace 'RX checksum offload only' with 'RX checksum offload and TSO (write_tso)'.

### Checked and found correct

- TSO context descriptor (nic.ml:654-662) against igc_txrx.c igc_tso_setup (lines ~121-170): vlan_macip_lens = MACLEN<<9 | IPLEN (regs advtxd_maclen_shift 9 = igc_base.h:67), seqnum_seed 0, type_tucmd = TUCMD_IPV4 0x400 | DEXT | DTYP_CTXT 0x00200000 | L4T_TCP 0x800 (igc_base.h:45,51,69,72), mss_l4len_idx = MSS<<16 | L4LEN<<8 with IDX 0 (igc_base.h:79-80; FreeBSD sets no IDX either). MSS <= 1460 and L4LEN <= 60 fit their fields.
- TSO data descriptors (nic.ml:663-680) against igc_isc_txd_encap: DTYP_DATA | IFCS | DEXT | TSE on every descriptor, buffer length in the low bits, EOP | RS on the last only; olinfo_status = (IXSM|TXSM)<<8 | paylen<<14 with paylen = len - 14 - iplen - l4len, as igc_tso_setup computes it (igc_defines.h:310-311, igc_base.h:53,64). Values fit 32 bits (max paylen 65495 << 14 < 2^31).
- TSO header preparation (nic.ml:612-619) against iflib.c:3727-3733 and if_igc.c:325-326 (IFLIB_TSO_INIT_IP | IFLIB_NEED_ZERO_CSUM): IPv4 checksum 0, IPv4 total length = iplen + l4len + segment size, TCP checksum field = folded sum of source, destination and protocol 6 without length, not complemented (= in_pseudo(src, dst, htons(IPPROTO_TCP))). The only deviation, seg = min mss paylen for a single-segment frame, gives that frame's true length and is harmless.
- TSO limits against FreeBSD: frame <= 14 + 65535 (IGC_TSO_SIZE 65535, if_igc.h:212, if_igc.c:603), at most 33 data buffers of 2048 bytes plus one context descriptor (FreeBSD allows 40 segments of up to 4096, if_igc.h:210,213); whole header (<= 134 bytes) always in the first buffer; a segment with headers <= 1514 enforced (nic.ml:640); tso_headers rejects non-IPv4, non-TCP, fragments, and a total length that is not the rest of the frame.
- TX ring accounting with multi-descriptor packets: wait_slots/free_slots require 1 + n_data free with one slot kept empty; tx_eop is set at the packet's first (context) descriptor and tx_reclaim advances packet by packet on the last descriptor's DD; every descriptor's dword 3 is rewritten before reuse so a stale DD cannot be read; a plain write after a TSO packet carries no TSE/POPTS so the old context is not used.
- RX checksum verdict (nic.ml:706-714) against igc_rx_checksum (igc_txrx.c) and igc_defines.h:84-88,96-97,102-103: IXSM 0x04, UDPCS 0x10, TCPCS 0x20, IPCS 0x40, TCPE/L4E 0x20000000, IPE 0x40000000 all match. The code is stricter than FreeBSD (also requires IPCS, so IPv6 is never trusted) and no path drops a frame because of a NIC verdict: an error or missing bit only sends the packet to the software check.
- Use of the verdict (netcore/verify.ml:111-114): trusted only for IPv4 TCP/UDP that is not a fragment (`land 0x3fff = 0`), the IPv4 header is still verified in software, so even if the I226 set UDPCS on fragments (RXCSUM.IPPCSE) or TCPCS for SCTP (CRCOFL) the bit would not be used. The driver sets neither IPPCSE nor CRCOFL (nic.ml:468), unlike FreeBSD (if_igc.c:2615-2621), which is the conservative choice here. VLAN-tagged, LLC/SNAP and IPv6 frames never reach the trusting code.
- EEE off (nic.ml:1011-1016) against igc_set_eee_i225's disable branch (igc_i225.c:1200-1209) and Linux igc_i225.c:511-548: same two registers (IPCNFG 0x0E38, EEER 0x0E30), same bits (igc_defines.h:801-806), IPCNFG then EEER, no PHY access in either reference. FreeBSD's default is disable (if_igc.c:286 `igc_eee_setting = 1`, :669). Here it is written after the device reset and before autonegotiation is restarted (nic.ml:1020), and the driver performs no later reset that would restore the defaults.
- ICR.LSC (nic.ml:793-816): I225 ICR 0x1500 / IMC 0x150C (igc_regs.h:29,32), LSC 0x04 (igc_defines.h:466); only reset and check_link read ICR, so nothing else swallows the latch; the bit is also written back (W1C), covering both read-to-clear behaviours; all causes are masked in reset (IMC all ones) and PCI INTx is disabled. Traced: first link-up (no false flap), down seen at a sample, down-up between samples, a change racing the read (stays latched for the next sample).
- RX ring of 1024: RDLEN 16384 bytes (multiple of 128; FreeBSD's default is also 1024, max 4096, if_igc.h:128-129), ring and 2 MB of buffers page-aligned from one allocation each, RDT = n-1 at start and = last processed index afterwards, rx_post zeroes the status so a stale DD is never re-read, indices wrap with mod 1024. TX ring unchanged at 256.
- Poll loop (nic.ml:845-881): cannot spin without frames (every empty round sleeps), keeps sampling the link by the clock in every phase, survives listener exceptions (Lwt.catch inside Lwt.async) and hook exceptions (try in check_link), ends long sleeps on write (wake uses Lwt.wait + wakeup_later, so the poller does not run on the writer's stack and Lwt.pick's cancel cannot invalidate the waker), stops cleanly on disconnect. Link loss, a full RX ring and a DHCP restart do not stop it.
- Xen timer behaviour: mirage-xen blocks with hypercall_set_timer_op(deadline) then halts (evtchn.c:327-345); Xen delays a timer to at least now + timer_slop, 50 us by default (xen-timer-4.19/timer.c:28, :534), so each 50 us sleep takes roughly 50-100 us or more and wait_slots' 'up to 100 ms' (2000 x 50 us) is at least 200 ms on Xen. Lwt.pause costs no hypercall (deadline 0 returns at once). Cancelled sleepers are dropped from the heap lazily (time.ml:53-55).
- DHCP xid (dhcp.ml:140-153) against charrua dhcp_client.ml:189-221: the xid is the only gate on input (:195), a late OFFER for an earlier DISCOVER is accepted by the re-created client in Selecting (:198-206), a late ACK in Selecting is ignored (:214); restart after expiry or NAK takes a fresh xid; renewals use the lease's xid. link_hook relinks only on an up after a down, matching the driver's None-then-Some flap report.
- Counters against README: offload=[csum_good csum_ip csum_bad csum_none tso_frames tso_segments tso_refused] and poll=[sleeps woken idle_ms] are printed as README lines 352-353, 372, 401, 450-452 say; tso_refused counts only frames write_tso rejects for shape or MSS (not link down or ring full, which go to uplink_write_errors); csum_* count verdicts on delivered frames only; README's expected mask bits (FIN 0x01, PSH 0x08; first 0-11 and middle 16-27 in DTXTCPFLGL 0x359C, last in DTXTCPFLGH 0x35A0) match igc_regs.h:148-149 and FreeBSD's sysctl handler (if_igc.c:3721-3733); 'Linux's igc_regs.h does not name them' is true for the copy on disk.
- Provenance: LICENSE.freebsd-igc item 4 is byte-identical to the notice in freebsd-iflib-5d9f991/iflib.c:2-25, and item 3 to igc_txrx.c:4-27 (apart from one trailing blank line); regs.ml's header names igc_base.h and igc_defines.h for the TSO constants; nic.ml's comment that FreeBSD sets EEE at the end of igc_if_init is right (if_igc.c:958).
- Prior review's driver-side fix (de034e2): tso_refused is counted on both refusal paths (nic.ml:634, 641) and printed in pp_offload and pp_state.

### Not checked

- I226 reset values: RXCSUM (FreeBSD never sets IPOFL/TUOFL itself, if_igc.c:2615-2628, so they are presumably set at reset; PCSD/IPPCSE unknown), DTXTCPFLGL/H, IPCNFG/EEER. No I225/I226 datasheet on disk and I did not fetch one.
- Exact meaning of advanced RX status bits 0x04 and 0x10/0x20 on the I226 for odd frames (IPv4 options, UDP checksum 0, padded short frames, VLAN-tagged with VME clear): compared with FreeBSD's use only; Linux igc_main.c and igc_defines.h are not on disk. The code errs towards the software check in every case I could construct.
- Whether ICR.LSC can latch more than once around a single link-up on real hardware (would show as one spurious 'went down and came back' warning, an ARP flush and a lease confirmation after boot), and whether a read clears ICR with IMS = 0 on the I226.
- Whether IPCNFG/EEER written before the autonegotiation restart take effect on the I226's PHY without a further PHY reset (FreeBSD and Linux write them after link setup; neither touches the PHY).
- Hardware limits for TSO on the I226 (minimum MSS, maximum header length, descriptors per packet) beyond FreeBSD's software limits; TSO header preparation was compared with iflib only (Linux igc_main.c not on disk).
- RNBC versus MPC behaviour on a full ring on real hardware; QEMU's igb counts neither.
- driver-1's triggers: I did not run anything; the QEMU logs show the condition was never reached in the suites. Whether mirage-xen 8.x (used before 4636fdf) had the same loop: its source is not on disk, only CHANGES.md.
- Router-side handling of write_tso (fill_tso, the 256-byte minimum MSS, single-frame fallback in uplink.ml write_tso_frame), Gro.batch as rx_batch (an exception from it would end the receive loop), netback and the dom0 script: outside this area, read only where the driver's contract touches them.
- Memory headroom for the extra 1.5 MB of RX buffers plus up to 1024 in-flight frame copies against the qube's configured RAM.

## router: router, GRO, verify and uplink

### router-1 (important, all): Netback 2.1.9 awaits the listen callback, so one client packet waiting for ARP stalls all of that client's uplink traffic

Status: same as clients-2.

File: `unikernel/duniverse/mirage-net-xen/lib/netif.ml (called from unikernel/clients.ml)` netif.ml:857-871, 877-888; clients.ml:172-181; netcore/uplink.ml:224-237; README.md:69-70

**Claim.** Since commit 4636fdf (netback 2.1.9) each client's frames are handled strictly one after another, and the router's callback only completes after its uplink wait. The old netback (2.1.x backend.ml) spawned a thread per frame: `Lwt.async (fun () -> fn data)`. 2.1.9 runs the callback inside `Lwt_list.iter_s` and comments that `Lwt.async` was deliberately not used. The callback's promise includes the ARP wait in `Uplink.send_ipv4` (about 8 s for an on-link address that does not answer: 5 retries, 1.5 s apart), the TX-descriptor wait, and an unbounded `dsthost=` lookup. TX responses for that poll are also pushed only after `rx_poll` returns. This crosses into the Xen glue area but was introduced in the audited span; the router code was written for the old per-frame behaviour (the 64-packet ARP queue, README's Memory section).

**Evidence.** netif.ml:857 `packets |> Lwt_list.iter_s (function` ... :868-871 `(* Lwt.async here would let the next frame start before this one has finished ... *) callback data packet.Assemble.gso_size`; :879-881 `rx_poll nf callback >>= fun () -> Unified_RX_Ops.post_receive nf >>= fun () -> Unified_RX_Ops.notify_if_needed nf`. Old netback (/rw~/devel/.qmn-fixcopy/unikernel/duniverse/mirage-net-xen/lib/backend.ml:188): `Lwt.async (fun () -> fn data)`. clients.ml:180 returns `Router.client_handle_ipv4 ...` as the callback's promise; router.ml:270 -> transmit_uplink -> uplink.ml:228-233 `let* r = Lwt.finalize (fun () -> Lwt.pick [ ... (Lwt.no_cancel q); ... ])`. README.md:69-70 still says `Frames from clients have no such cap (netback hands each to its own thread, as in qubes-mirage-firewall)`. The QEMU test client is mirage-net-solo5, which does spawn per frame (test-virtio/duniverse/mirage-net-solo5/src/netif.ml:144 `Lwt.async (fun () -> fn buf)`), so the check "200 unanswered ARP queries do not block traffic to a resolved next hop" passes there and cannot fail for this.

**Failure.** A client qube sends one packet to an on-link LAN address that is powered off (a printer, a NAS, a stale gateway). That client's listen loop waits about 8 s for ARP before reading its next frame. Linux retries the SYN at 1, 3, 7, 15 s, and each retry waits again, so the stall repeats. If the client is sys-firewall, every AppVM behind it loses its uplink direction for those periods. A hostile AppVM can keep this up indefinitely with a trickle of packets to dead LAN addresses. A slow `dsthost=` lookup or a full TX ring has the same effect.

**On Xen.** Traffic from one client (or everything behind sys-firewall) freezes for about 8 s at a time while other clients and the downlink keep working. No counter moves: `arp_drops` stays 0 because only one packet per client is ever waiting, and nothing is logged at info level (`ARP for ...: no answer` is debug).

**Reproducible.** Xen only with the real netback. In QEMU it would need a test client whose listen awaits its callback (a wrapper around the virtio netif that serialises `fn`); the existing ARP-probe check would then fail.

**Proposed fix.** In clients.ml do not return the router's promise to the netback: start the handler with Lwt.async inside a Lwt.catch, with a per-client in-flight cap (as the driver's rx_inflight does for the uplink), and return Lwt.return_unit. Lwt.async runs to the first yield synchronously, so order is kept on the fast path. Then correct README's Memory paragraph to match.

### router-2 (important, all): Log rate limit no longer covers the netback: 2.1.9 logs under new source names and logs per-packet errors

Status: same as clients-1.

File: `netcore/log_limit.ml` 9-11; unikernel/duniverse/mirage-net-xen/lib/netif.ml:29,355,853,859,873; assemble.ml:18,145-231; README.md:325-330

**Claim.** Log_limit throttles library messages by log source name and lists `"net-xen backend"`. mirage-net-xen 2.1.9 (commit 4636fdf) has no such source: its netback logs under `"net-xen channel"` and `"assemble"`. Seven client-triggerable per-packet warnings are therefore unthrottled. In addition, Log_limit passes every Error through, and 2.1.9 logs client-triggerable per-packet errors where the old netback raised (and the client lost its link). Adding the two names to the list fixes only the warnings.

**Evidence.** log_limit.ml:10 `[ "ARP"; "ethernet"; "ipv4"; "ipv4-fragments"; "icmpv4"; "udp"; "net-xen backend"; "nat"; "nat-rewrite";`. netif.ml:29 `Logs.Src.create "net-xen channel"`; assemble.ml:18 `Logs.Src.create "assemble"`. Old backend.ml:25 `Logs.Src.create "net-xen backend"`. Warnings a client controls: assemble.ml:145, 160, 168, 175, 193, 215, 231 (e.g. `Dropping packet with inconsistent sizes`) and netif.ml:859 `Dropping unassembled packet (%d fragments)`. Errors: netif.ml:355 `[Backend-TX] grant copy failed for id %d`, :853 `Failed to read the ring`, :873 `Callback FAILED with exception` (reached through with_page's `Lwt.fail_with m` at :540). log_limit.ml:7 `errors and debug messages, and every other source, pass as they are`. README.md:326-330 claims `for the libraries on the packet path (ARP, Ethernet, IPv4 and its fragments, ICMP, UDP, netback, NAT, the DNS client) ... the first info or warning message of each and then one in 1024. solo5-xen's console writes wait for xenconsoled, so a flood of them would stall the unikernel.`

**Failure.** A hostile client fills its TX ring with requests whose sizes do not add up, or with bad grant references. Each one produces one or two console lines at ring rate. By README's own statement the console writes wait for xenconsoled, so the whole unikernel (every client and the uplink poll loop) stalls. Bad RX grants give one error line per page of every frame sent to that client.

**On Xen.** The guest console log fills with `[Backend-RX] Dropping unassembled packet`, `[TX] Dropping packet with inconsistent sizes` or `[Backend-TX] grant copy failed` lines; all clients slow down or stall while one misbehaves.

**Reproducible.** Xen only for the flood itself (it needs a netfront that writes bad requests). A guest self-test could catch the mismatch: every name in Log_limit.packet_sources should exist in Logs.Src.list (), and the netback's sources should be in the list.

**Proposed fix.** Add "net-xen channel" and "assemble" to packet_sources, and limit Error-level messages for those two sources as well (first, then one in 1024). Add the self-test above so a library upgrade cannot silently drop a source again.

### router-3 (minor, client-gso): A client GSO frame that fits 1514 bytes is sent as one segment even when its payload exceeds the client's segment size

Status: fixed: transmit_uplink sends a GSO frame the plain way only when its payload is at most the client's segment size and it fits a frame; anything else goes to Nic.write_tso, which Uplink.write_tso_frame now always uses (fill_tso's partial checksum cannot go as it is). The router suite's gso_echo(1000, 500) wants tso_frames 1 and tso_segments 2, and fails without the fix.

File: `netcore/router.ml` 223-224; netcore/uplink.ml:151-156; README.md:391-395

**Claim.** The choice between TSO and a plain write is made on whether the whole frame fits one Ethernet frame, not on whether the payload exceeds the GSO segment size. A GSO frame with mss < payload <= 1460 leaves as a single TCP segment larger than the size the client asked for. README says the segments `keep its path MTU and its peer's MSS`, which is not true for these frames.

**Evidence.** router.ml:223-224 `let whole = 14 + 20 + Gro.tcp_header_size tcp + Cstruct.length payload in let fill = if whole > Igc.Nic.max_tx_frame then fill_tso ... else fill_whole ...`. uplink.ml:152-156 `else if 14 + n <= N.max_tx_frame then N.write t.nic ~size:(14 + n) ... else N.write_tso t.nic ~mss ...`; `mss` is not consulted. The only test of this branch uses a payload below the segment size (rawpeer.py: `gso_echo(1000, 1448, 1)`, "a GSO frame that fits one frame (1000 B at 1448)"), so it passes either way.

**Failure.** A client's connection has a small MSS (a peer that advertised 536, or a path MTU the client learned to be under about 770). Linux sends a 2-segment GSO skb of 1072 bytes at gso_size 536. The router sends one 1072-byte segment. A peer that drops segments over its advertised MSS never acknowledges it. Because NAT clears DF, a small-MTU hop fragments it instead of the sender adapting. The client only recovers through RTO retransmits of single segments.

**On Xen.** With --client-gso, uploads to small-MSS peers stall or crawl. `gso_frames` rises while `tso_frames` and `tso_segments` do not, and nothing is counted as refused or as a write error.

**Reproducible.** QEMU: add a router check `gso_echo(1000, 500)` and require tso_frames == 1 and tso_segments == 2. Today it gives tso_frames 0 (slirp accepts the oversized segment, so only the counters show it).

**Proposed fix.** Decide on the payload: use TSO when Cstruct.length payload > mss (in both transmit_uplink and write_tso_frame), and a plain write only when the payload fits one segment. Nic.write_tso already accepts short frames (it needs 14+20+20+1 bytes and a segment that fits 1514).

### router-4 (minor, client-gso): A refused GSO frame (or any marshal failure) puts a 60-byte header-only frame on the LAN and is not counted as a write error

Status: fixed: Nic.write refuses a fill of 14 bytes or fewer (Ethernet.write's header for a payload fill that returned 0) with Invalid_length, counted by Uplink.send_ipv4 in uplink_write_errors; Uplink.write_tso_frame returns Invalid_length for a fill of 0. Tests: write-validation's fill 14 case, and the router suite's gso_echo(8000, 100) wants exactly one uplink_write_errors (fails without the fix).

File: `netcore/router.ml` 147-154, 231-238; unikernel/duniverse/ethernet/src/ethernet.ml:112-113; igc/nic.ml:563-565; README.md:396-399

**Claim.** When fill_packet fails it returns 0. Ethernet.write then returns 14 (its header), and Nic.write only rejects len <= 0, so it pads to 60 bytes and transmits. The code is pre-existing (fill_packet is unchanged from 34391fa), but the span adds a routine trigger: every GSO frame counted in gso_refused takes the plain path, where DF makes Nat_packet.into_cstruct fail. README says DF `drops it`; in fact a junk frame goes to the next hop each time, and the client gets no ICMP fragmentation-needed. Inference: in plain mode a client that sends a multi-slot IPv4 packet over 1500 bytes with DF reaches the same path.

**Evidence.** router.ml:149-151 `| Error e -> Log.msg (level_for "marshal") ... ; 0`. ethernet.ml:112-113 `let len = payload (Cstruct.shift frame eth_hdr_size) in eth_hdr_size + len`. nic.ml:563-565 `if len <= 0 || len > size then Lwt.return (Error `Invalid_length) else begin let len = max len min_frame in`. The path ran in the latest suite: (scratch)/main-all/router/console.log:332 `[WARNING] [router] Failed to write packet to 10.0.2.2: should send ICMP error back to src, would_fragment` (the segment-size-100 case).

**Failure.** With --client-gso, a client sends GSO frames at a segment size under 256 (or non-TCP GSO). Each one produces a 60-byte frame with ethertype IPv4 and an all-zero payload addressed to the gateway or on-link host, and the data is silently lost.

**On Xen.** `gso_refused` rises. One warning `Failed to write packet to <dst>: should send ICMP error back to src, would_fragment` appears, then one in 1024. `uplink_write_errors` stays 0 although nothing useful was sent. The gateway may count malformed IP frames.

**Reproducible.** QEMU raw-style capture only (the router suite's uplink is slirp, which the peer cannot observe). A unit check that the fill passed to Uplink.send_ipv4 returning 0 results in no Nic.write would catch it.

**Proposed fix.** Treat a fill result of 0 as nothing to send: in Uplink.send_ipv4, build the packet first (or wrap fill so that 0 aborts the write before the Ethernet layer adds its header), and count it. Adjust README's wording for gso_refused.

### router-5 (minor, all): No test can fail if the uplink side of Verify stops checking (RX checksum offload skip path has only a positive test)

Status: fixed: test-virtio's verify_unit calls the router's two checks (Router.verify_from_uplink and verify_from_client) with 17 cases; it fails for the fragment guard removed, the verdict trusted for other protocols, sender_offload on the uplink, and the verdict wired on.

File: `scripts/rawpeer.py, test-virtio/unikernel.ml` netcore/verify.ml:109-115; rawpeer.py router_suite checksum checks

**Claim.** Commit 690ac8a adds a path that skips the software TCP/UDP check for uplink frames. The router suite's uplink is QEMU's user network, so the peer cannot inject a bad frame from that side. The only check is positive (csum_by_nic >= 200). Every bad-checksum check in the router suite sends from the client side. The raw suite tests the driver's verdict bits, not Verify. So these mutants pass all 295 checks: nic_l4_ok trusted for a fragment (remove the `land 0x3fff = 0` guard), nic_l4_ok trusted for protocols other than 6 and 17, sender_offload true for the uplink (a pseudo-header-only checksum accepted from the LAN), and nic_l4_ok hard-wired true.

**Evidence.** verify.ml:111-115 `((nic_l4_ok && Cstruct.BE.get_uint16 packet 6 land 0x3fff = 0 (* not a fragment *) && (ip.proto = 6 || ip.proto = 17) && (incr nic_checked; true)) || transport_ok ~sender_offload ip transport)`. rawpeer.py: `r = udp_roundtrip(data, bad=True, timeout=1.5)` and `bad = ipv4(CIP, HOST, 6, tcp(CIP, HOST, t2.sport, 8003, 1, 0, 0x02, bad=True))` are both sent from the client (CIP). The only uplink check is `check(by_nic is not None and by_nic >= 200 and nic_good is not None and nic_good >= by_nic, ...)`.

**Failure.** A later edit to verify.ml or router.ml (for example passing ~sender_offload:true or dropping the fragment guard) would let corrupted or forged LAN packets through NAT with fresh valid checksums, and the suite would stay green.

**On Xen.** None by itself; it is a coverage gap. On hardware the only signs would be `bad_checksum` never rising for uplink corruption while `csum_bad` in offload=[...] does.

**Reproducible.** QEMU: a guest self-test like gro_unit that calls Verify.of_ipv4_packet directly with built packets: bad TCP sum with nic_l4_ok false (rejected) and true (accepted, counted); a fragment and a reassembled datagram with nic_l4_ok true and a bad sum (rejected); pseudo-header-only sum with and without sender_offload; ICMP with nic_l4_ok true and a bad sum (rejected).

**Proposed fix.** Add that self-test (a `verify_unit` in test-virtio/unikernel.ml, checked from rawpeer.py) and name it in README's Tests section.

### router-6 (minor, plain): The full router suite runs only with --client-gro=true; the default configuration forwards no TCP in any suite at HEAD

Status: fixed: a router-plain suite runs the router checks with --client-gro off.

File: `scripts/test-peer.sh` 38

**Claim.** Since c160842 the 40-check router suite always runs with GRO on. The two router suites that run without it do not forward TCP: router-hostile has 8 checks and router-idle 9, UDP and ARP only. So the configuration the owner boots first has not had TCP through NAT, fragments, DNS redirect, rules or the offloaded-checksum checks run against it at HEAD. README says the suite runs with GRO, so this is disclosed, but nothing covers the default.

**Evidence.** test-peer.sh:38 `[ "$SUITE" = router ] && ARGS="$ARGS --client-gro=true"`. (scratch)/main-all/router-idle.out and router-hostile.out list 9 and 8 PASS lines, none with TCP (e.g. `PASS UDP through NAT and back`, `PASS hostile lease: on-link host still reached through NAT`). With gro = None the router takes `| _ -> Lwt.async (fun () -> transmit_ipv4 packet (client_link :> interface))` (router.ml:306-308) and `uplink_batch` is `poll ()` (router.ml:300).

**Failure.** A regression that only shows without GRO (for example in the non-batched delivery path) would not be seen before the first boot on Xen, which is in exactly that configuration.

**On Xen.** None by itself; it is a coverage gap for the default image.

**Reproducible.** QEMU: run the router suite a second time without --client-gro=true, skipping only the GRO check (rawpeer.py can key that on a flag); the suite cost is one more run.

**Proposed fix.** Add a `router-plain` suite to test-all.sh (the router suite without --client-gro, the GRO check skipped) so the default path gets the same 39 checks.

### router-7 (nit, client-gro): gro_unit never varies the IP addresses, so a flow key without addresses would pass

Status: fixed: gro_unit has two more cases, the same ports with another source and with another destination address, each wanting no merge; both fail with a flow key of ports only.

File: `test-virtio/unikernel.ml` 725-727; netcore/gro.ml:187-191

**Claim.** Every packet the Gro self-test builds has the same source and destination address and one link; connections differ by destination port only. A mutant of same_connection that compares ports alone passes all 25 cases, although it would merge segments of two clients' connections that share ports (data of one client delivered to another).

**Evidence.** test-virtio/unikernel.ml:727 `let src = Ipaddr.V4.of_string_exn "192.0.2.1" and dst = Ipaddr.V4.of_string_exn "10.137.0.50" in` (the only addresses used by `pkt`); gro.ml:187-191 `tcp.src_port = f.tcp.src_port && tcp.dst_port = f.tcp.dst_port && Ipaddr.V4.compare ip.src f.ip.src = 0 && Ipaddr.V4.compare ip.dst f.ip.dst = 0`.

**Failure.** A later change to the flow key drops an address comparison; the suite stays green while two clients downloading from the same server port to the same local port number get each other's bytes merged.

**On Xen.** None at HEAD (the code is correct); coverage only.

**Reproducible.** QEMU: add two cases to gro_unit, same ports with a different source address and with a different destination address (second link), each expecting no merge.

**Proposed fix.** Add the two cases.

### router-8 (nit, all): Every offloaded client packet is summed in full before the one-word offload test

Status: fixed: with sender_offload the one-word test comes first (netcore/verify.ml), the same packets taken.

File: `netcore/verify.ml` 64-69

**Claim.** For packets from clients, transport_ok first computes the ones' complement sum over the whole segment (an OCaml loop, two bytes at a time) and only when that fails compares the checksum field with the pseudo-header sum. A Linux client offloads every TCP and UDP checksum, so the full sum fails for all of them (csum_offloaded counts them) and is wasted; mirage-nat then sums again. For a 64 KB GSO frame this is the pass commit afb4c04 set out to avoid, one stage earlier. Behaviour is correct; this is cost only and unmeasured.

**Evidence.** verify.ml:65-69 `let init = pseudo_header ip ~proto ~len in sum ~init transport = 0xffff || sender_offload && Cstruct.BE.get_uint16 transport field = fold init && (incr offloaded; true)`. The latest router run shows csum_offloaded=183 for the offloaded-client checks.

**Failure.** Upload throughput measured on the first run (and with --client-gso) is lower than the design implies, which could be read as a GSO or driver problem.

**On Xen.** `csum_offloaded` is close to the number of client TCP/UDP packets; CPU in the unikernel is higher on uploads than on downloads of the same size.

**Reproducible.** QEMU can time it; no functional check applies.

**Proposed fix.** When sender_offload is set, test the field against `fold init` first and fall back to the full sum only if it differs; the set of accepted packets is the same.

### Checked and found correct

- verify.ml RX checksum skip: taken only when the driver's verdict is good (no IXSM, no IPE/TCPE, IPCS set, TCPCS or UDPCS set; nic.ml:706-714 matches FreeBSD igc_rx_checksum at igc_txrx.c:562-580), the packet is not a fragment (MF and offset both zero on the raw header), and the protocol is 6 or 17. The IPv4 header checksum is always checked in software. A NIC error or no verdict falls back to the software check; it is not a drop.
- With the software length guards skipped on the NIC path, short segments are still rejected: Tcp_packet.Unmarshal checks 20 bytes and the data offset, Udp_packet.Unmarshal checks 8 bytes and the length field, Ipv4_packet.Unmarshal checks the total length against the buffer.
- sender_offload is true only for client frames (router.ml:476) and false for the uplink (router.ml:507). The accepted value is the folded pseudo-header sum including the full TCP/UDP length, which is what Linux writes for CHECKSUM_PARTIAL, also for GSO skbs; the test guest's injected GSO frame builds it the same way. UDP checksum 0 is accepted on both paths.
- Counters: csum_offloaded counts client packets accepted through the pseudo-header match only; csum_by_nic counts uplink TCP/UDP non-fragments whose software pass was skipped; both match README. The names in NetStatus match README.
- Uplink path to a client is synchronous for translated packets (E.input -> Router.uplink_ipv4 -> Verify -> translate -> send_from_uplink -> Gro.offer), so Gro's batch really ends before the driver polls again. writev and write_ipv4 both reach Netback.write's tx_mutex synchronously and Lwt_mutex hands over in FIFO order, so the order of calls is the order on the client's ring.
- A short link flap (ICR.LSC) does not reset NAT: Dhcp.maintain calls on_change only when same_config fails (dhcp.ml check). It empties the ARP cache and wakes packets waiting for ARP (dropped, uncounted).
- GSO size decision is self-consistent: Options.lenv is already padded, so Gro.tcp_header_size equals what Tcp_packet.Marshal returns; fill_tso is chosen exactly when the frame it writes exceeds 1514 bytes, so a header-only TCP checksum can never go out through Nic.write. A packet with IP options goes to fill_whole and is still segmented correctly by write_tso. Nothing is resent after write_tso refuses; the refusal is counted (tso_refused, uplink_write_errors).
- fill_tso: the header-only TCP checksum it writes is overwritten by the driver (prepare_tso_headers writes the folded pseudo-header sum of addresses and protocol without length at TCP+16, IP checksum 0, IP length of one segment); the buffer is freshly zeroed; IP id, TTL, flags and TCP options are those mirage-nat would write (tso_fill_unit compares byte for byte).
- gso_refused is counted for non-TCP GSO frames and for segment sizes under 256, gso_frames for the rest; a GSO frame cannot bypass send_from_client's checks (source must be the uplink address, destination not internal).
- Gro merge rules as coded: no IP options, not a fragment, ACK set, no SYN/FIN/RST/URG, payload present; sequence continues, same ack number, window, TTL and TCP options (structural equality), length not above the first segment's nor above the room left; a shorter or PSH segment closes the flow; a first segment with PSH is not held; total IPv4 length never exceeds 65535 (room is computed from 65535 - 20 - TCP header).
- Gro order and holding: a non-continuing packet of a connection first sends what is held of it; eviction of the ninth flow sends the oldest in order; a link that stops taking large packets mid-batch gets the held segments individually before the new one (the 46c3e32 fix is complete); flush runs in Fun.protect's finally with each flow guarded; nothing is held outside a batch. I found no way for Gro to reorder within a connection, duplicate, drop or hold a packet past its batch.
- Merged packet checksums: written by Nat_packet.into_cstruct into a zeroed buffer (Io_page.get memsets), full TCP checksum over the pseudo-header with the merged length; the router suite's test client verifies IP and TCP checksums of every coalesced packet and fails the check on any BAD.
- Linux netfront limits (xen-netfront.c v6.12, fetched): a 65549-byte frame takes 17 page-sized slots, within `int max = XEN_NETIF_NR_SLOTS_MIN + (rx->status <= RX_COPY_THRESHOLD);` (18) and MAX_SKB_FRAGS 17; a GSO skb without csum_blank is forced to CHECKSUM_PARTIAL and counted in rx_gso_checksum_fixup, as README says; data_validated maps to CHECKSUM_UNNECESSARY. The backend attaches the GSO descriptor only when the frame exceeds MTU+14, in which case the payload always exceeds the declared gso_size.
- clients.ml large_pending: incremented synchronously in write_ipv4 before the write and decremented in finalize, also when the frame is dropped at the 256-frame cap; max_ipv4 falls to the MTU at 4 pending, which Gro re-reads at every send. In plain mode nothing sends a client more than its MTU (max_ipv4 is used only by Gro and send_coalesced).
- Isolation in the span: Gro keys flows on post-NAT addresses and ports and uses the link found by Client_eth.lookup for the destination; send_from_uplink still requires a client destination and a non-client source; the GSO branch runs only after send_from_client's source and destination checks; I found no new path from client to client or from the uplink to a client without NAT.
- README Tests claims checked against rawpeer.py and the latest run (router.out): offloaded-checksum checks, the six GSO checks, gro-unit (25 cases), tso-fill (3 cases), the GRO check (largest packet 4 or more segments, all checksums ok) and csum_by_nic all ran and passed; each would fail for the bug it names, except as noted in router-3, router-5 and router-7.
- Dependencies used by the tests and by the Xen image are the same files (nat_packet.ml, tcp_packet.ml, options.ml, ipv4_packet.ml, fragments.ml, ethernet.ml compare equal between the two duniverses).

### Not checked

- What a real I226 reports in the RX descriptor for frames with IPv4 options, trailing bytes after the IP datagram, or a UDP length shorter than the IP payload (no Intel statement on disk; the router trusts the verdict as Linux igc does).
- A real netfront taking coalesced packets: the netback's GSO descriptor and the gso_size it states, which comes from the client MTU (tcpv4_mss) and not from Gro's first-segment size. I reasoned that a larger stated size is harmless for a Linux endpoint or forwarder but did not test it.
- A mirage firewall as a client with --client-gro: its frontend (mirage-net-xen 2.1.8 or later) asks for feature-gso-tcpv4 and would receive 64 KB packets; whether it can pass them on to its own clients was not examined.
- Windows PV network drivers as clients (their checksum-offload and GSO conventions against Verify's pseudo-header match).
- Memory churn with the offloads on a 64 MB guest: a 17-page Io_page.get per coalesced packet (its fallback on failure is Gc.compact, io_page.ml:42-44, which memory_pressure.ml says never to call) and a 64 KB Cstruct.create per client GSO frame.
- The driver (igc/nic.ml, regs.ml), DHCP, the netback patch's ring handling, hvmboot and the dom0 script, except where the router depends on them; ICR.LSC behaviour on hardware.
- Whether solo5-xen console writes really block as fw_utils.ml and README state (router-2 relies on that statement).
- I did not build or run anything; router-3 and router-4 are from reading the code and the logs of the latest run.

## Review of the fixes (commits dcdcc8a and c6a45a7)

One more agent (Claude Fable, read-only) reviewed the two fix commits: nothing that blocks the first boot in the default configuration; 2 minor findings and 5 nits.

| id | severity | status |
|---|---|---|
| R1 | minor | fixed: the netback's callback waits for room in the NIC's TX ring (Nic.wait_room, a reserve of 64 descriptors, up to 100 ms; netcore/client_frames.ml), counted in tx_holds; the router suite's flood with the NIC paused fails without it (280 write errors, 320 of 600 at the host). The finding's "matches qubes-mirage-firewall" does not hold: the firewall's uplink write waits for ring space, and with netback 2.1.8 or later its callbacks are awaited. Room is not handed out in turn (driver-1 of the review of bf3ad35, below, open), and a frame whose wait times out is written below the reserve |
| R2 | minor | taken: patch header states it; three notification cases in scripts/test_ring.ml (unpatched, two fail) |
| R3 | nit | taken: README and the code comment |
| R4 | nit | fixed (a workaround in the netback, patches/mirage-net-xen-2.1.9-unanswered.patch): every TX response goes through one helper that keeps the count of requests taken and not answered; a fragment whose grant copy fails no longer leaves the rest of its packet unanswered; what is still owed at the end of a batch is answered NULL, which Linux's netfront and Windows' xenvif skip before looking at the id (for a request that does not parse this gives back the ring slot, not the frontend's id); a packet's extra slots are answered right after its first fragment, as Linux's netback does (Windows' xenvif asserts the order in checked builds); counted (client_tx_null, client_tx_unreadable in NetStatus). Observed natively (scripts/test-netback.sh): without the patch a bad offset, a failed copy and a GSO packet whose sizes do not add up each leave slots unanswered, and 300 bad requests leave the client 0 of 256 slots; unpatched upstream 2.1.9 does the same on the paths it has. A client that keeps sending malformed requests stays connected. The "bad extra_info" path in the finding cannot happen in 2.1.9: Extra.read never fails |
| R5 | nit | taken: header wording; the test now uses a 256-entry ring, a fresh ring per case, and takes held requests once answered |
| R6 | nit | taken in part: log_held in liteqube.NetStatus; the hidden per-client Ethernet line (pre-existing) left |
| R7 | nit | taken as wording: README states the 16 MB worst case; no byte cap |

### R1 (minor, all): Detached handlers replace upload backpressure with drops and reordering when the NIC TX ring is full (inference, not run)

Status: fixed: the netback's callback waits for room in the NIC's TX ring (Nic.wait_room, a reserve of 64 descriptors, up to 100 ms; netcore/client_frames.ml), counted in tx_holds; the router suite's flood with the NIC paused fails without it (280 write errors, 320 of 600 at the host). The finding's "matches qubes-mirage-firewall" does not hold: the firewall's uplink write waits for ring space, and with netback 2.1.8 or later its callbacks are awaited. Room is not handed out in turn (driver-1 of the review of bf3ad35, below, open), and a frame whose wait times out is written below the reserve.

**Claim.** At afb4c04 the netback waited for each frame's handler, so a client that sent faster than the wire was held back by its own TX ring. Now every handler returns to the netback at once, so a saturating upload fills the 255 usable TX descriptors plus 64 waiters, and every further frame is dropped. Waiters are not FIFO: a later frame that finds a free slot goes ahead of the sleepers, so segments of one TCP flow are reordered. This matches netback 2.1.6 and qubes-mirage-firewall, and README says a waiting frame can be overtaken, but nothing says that upload now loses packets where afb4c04 did not.

**Evidence.** clients.ml:217-218 `| `ARP -> detach (fun () -> ...)` / `| `IPv4 -> detach (fun () -> Router.client_handle_ipv4 ...)`, and detach ends `Lwt.return_unit` (line 205). nic.ml:520-521 `if has_slot () then Lwt.return true / else if t.tx_waiters >= max_tx_waiters || t.link = None then Lwt.return false`; waiters poll with `Hw.sleep_us 50` (line 528). nic.ml:551 `if not ok then Lwt.return (Error (`Hw "TX ring full"))`. nic.ml:270 `let n_tx = 256`, nic.ml:291 `let max_tx_waiters = 64`. One rx_poll hands over up to 256 one-slot frames with no yield in between (netif.ml:857-871 is synchronous now).

**Failure.** iperf3 (upload) from a Linux client qube to a LAN host on a 1 or 2.5 Gbit/s link: the client produces frames faster than the wire, the TX ring fills, and frames past ring + 64 are dropped. TCP recovers through loss and retransmission, not backpressure. A UDP sender loses whatever exceeds the wire rate.

**On Xen.** During a saturating upload: nonzero Retr in iperf3, `uplink_write_errors` rising in liteqube.NetStatus, and the rate-limited log line `uplink write: TX ring full (N so far)`. Not a hang; throughput somewhat below line rate.

**Proposed fix.** Before the boot, add a README line saying upload overload is now tail-dropped (ring + 64) and that `uplink_write_errors` is the counter to watch. Later options: make wait_slots FIFO (a newcomer queues behind existing waiters), or have the callback wait only when the cause is a TX-descriptor wait.


### R2 (minor, all): The ring patch changes when the back end notifies from the first packet, not only after 2^32; correct per Xen's macro but never run against a real frontend

Status: taken: patch header states it; three notification cases in scripts/test_ring.ml (unpatched, two fail). Correction (2026-12-15, while drafting upstream reports): the claim below that Linux netfront parks rsp_event ahead on its TX ring holds only for old kernels (v4.4 and before); v4.14 to master use RING_FINAL_CHECK_FOR_RESPONSES (rsp_event = rsp_cons + 1, xen-netfront.c:451 at 9e74372). What the unpatched check did to Linux clients was notify on every push with no new response while the frontend waited; the patch stops that. The patch header and the test label were corrected.

**Claim.** The header says only `The notification check compares wrapped distances too`. Unpatched, when the frontend's rsp_event was ahead of the new rsp_prod, the unmasked difference was negative and the back end always notified. Patched, it follows RING_PUSH_RESPONSES_AND_CHECK_NOTIFY and does not. Linux netfront parks rsp_event ahead on its TX ring (xennet_tx_buf_gc: prod + ((req_prod - prod) >> 1) + 1), so the Xen image will send fewer TX-completion events to Linux clients than any earlier build did. By my reading this is safe: the netback answers every consumed TX request in one rx_poll and pushes once (netif.ml:880-882), so new_idx always reaches rsp_event. But it is a hot-path change for honest clients that no test exercises.

**Evidence.** Variant run in WORK (patched vs reverse-patched ring.ml, rsp_event=10, one response pushed, rsp_prod 0->1): `ring: ... notify=false (Xen macro: false)` and `ring-orig: ... notify=true (Xen macro: false)`. ring.ml:245-246 `((new_idx - sring_rsp_event t.sring) land index_mask) < ((new_idx - old_idx) land index_mask)`. My simulation (WORK/ring/sim.ml, 9 runs of 200000 steps, also starting at 2^32-1000 and 2^33-1000) matched the Xen macro on every push: `ALL OK (0 failures)`.

**Failure.** None found for Linux or a mirage frontend. If a frontend depended on the old over-notification, its TX queue would stop after filling its ring until some other event arrived.

**On Xen.** If it bit (I do not expect it to): a client's upload stalls after about 256 packets and resumes on unrelated traffic, with no counter moving in NetStatus. If a client's TX stalls on the first boot, look here first.

**Proposed fix.** State the change in the patch header (notifications now follow Xen's macro from the first packet; the unpatched code over-notified whenever rsp_event was ahead). Add a notify case to scripts/test_ring.ml. On the first boot run one sustained upload from a Linux client and from the mirage firewall client.


### R3 (nit, all): "Only dsthost= lookups can reach" the 256 cap is inexact: ARP replies waiting on the client's own RX ring count too

Status: taken: README and the code comment.

**Claim.** A handler also sleeps while its ARP reply waits for room in the same client's RX ring, up to max_pending_writes = 256, the same number as max_sleeping. A client that posts no RX buffers and sends ARP requests for the gateway reaches the cap with no dsthost rule (or with 64 ARP waits + 64 TX waits + 128 such replies). README line 71 lists only three waits. It harms only that client, which is already not reading its ring.

**Evidence.** clients.ml:51-53 `Above the uplink's 64 ARP waits and the driver's 64 TX-slot waits together, so that only `dsthost=` lookups can reach it`. router.ml:464 `iface#writev `ARP (fun b ->` inside client_handle_arp, awaited. clients.ml:110 `else if pending >= max_pending_writes then begin` (a drop; below it the write waits in netif.ml backend_get_n_grefs, line 186 `else Xen_os.Activations.after t.evtchn after >>= loop`). README.md:71 `for ARP, a TX descriptor or a `dsthost=` lookup`.

**Failure.** A client stops posting RX buffers and sends more than 256 ARP requests: `client_busy_drops` counts all its further frames until its ring moves.

**On Xen.** `client_busy_drops` rising with no dsthost rule configured, which the comment and README say cannot happen.

**Proposed fix.** Reword both: "...or for room in the client's own ring (its ARP replies); a client that reads its ring reaches the cap only through dsthost= lookups".


### R4 (nit, all): With the room bound, each TX request the netback consumes without answering shrinks that ring for good; after 256 the client's ring is dead with no counter

Status: fixed (a workaround in the netback, patches/mirage-net-xen-2.1.9-unanswered.patch): every TX response goes through one helper that keeps the count of requests taken and not answered; a fragment whose grant copy fails no longer leaves the rest of its packet unanswered; what is still owed at the end of a batch is answered NULL, which Linux's netfront and Windows' xenvif skip before looking at the id (for a request that does not parse this gives back the ring slot, not the frontend's id); a packet's extra slots are answered right after its first fragment, as Linux's netback does (Windows' xenvif asserts the order in checked builds); counted (client_tx_null, client_tx_unreadable in NetStatus). Observed natively (scripts/test-netback.sh): without the patch a bad offset, a failed copy and a GSO packet whose sizes do not add up each leave slots unanswered, and 300 bad requests leave the client 0 of 256 slots; unpatched upstream 2.1.9 does the same on the paths it has. A client that keeps sending malformed requests stays connected. The "bad extra_info" path in the finding cannot happen in 2.1.9: Extra.read never fails.

**Claim.** The room is nr_ents - (req_cons - rsp_prod_pvt). Netback 2.1.9 has paths that consume a request and never write its response, so the difference grows permanently. All of them need a malformed request, so an honest Linux or mirage frontend is not affected, and only the offending client's ring stops (as README says: "stops only its own traffic"). Unpatched, the frontend leaked the same slots on its side. The effect is silent: nothing in NetStatus, and the log is limited to one line in 1024 per source.

**Evidence.** assemble.ml:160 and 168 `| Error e -> Log.warn (fun f -> f "[%s] Bad msg: %s" C.name e)` (request dropped, no fragment, no response). assemble.ml:145 `Drop bad extra_info`. netif.ml:531 `| Ok () -> read (Io_page.to_cstruct rx_scratch)` runs before the response is written at 535-538, so an exception in the blit skips it; 540 `| Error (`Msg m) -> Lwt.fail_with m` ends Lwt_list.iter_s over the packet's remaining fragments (835-839) and skips release_extra_slots. netif.ml:853 `Failed to read the ring` after ack_requests already advanced req_cons.

**Failure.** A hostile or broken client sends 256 requests with offset > 4096 (or bad grefs in multi-slot packets): room reaches 0, ack_requests takes nothing more, and its TX ring never moves again until the vif reconnects.

**On Xen.** One client's uplink traffic stops for good; other clients are unaffected; at most one `[TX] Bad msg` warning in the log; no NetStatus field changes.

**Proposed fix.** None needed for the boot. Say in the patch header that requests consumed without a response reduce the room permanently; or write an ERROR response for dropped requests in the netback patch; or add a per-client ring-fault counter (the audit's open half of clients-1).


### R5 (nit, all): Ring test and patch header wording: what fails unpatched and why, and what the test leaves out

Status: taken: header wording; the test now uses a 256-entry ring, a fresh ring per case, and takes held requests once answered.

**Claim.** (a) The header says a far-ahead req_prod made the netvm `consume up to 2^32 requests`; with req_prod behind req_cons the unpatched loop never ends at all (req_cons is an unreduced int and can never equal a 32-bit value below it). (b) "Unpatched, every case from the first hostile one fails" is true (I ran it: 6 of 8 FAIL), but `a full ring queued` is an honest case that fails unpatched only because the earlier hostile cases left req_cons running away. (c) The test never calls push_responses_and_check_notify (changed by the patch, see R2), never checks that the 3 held-back requests are taken once responses are written, and uses a 32-entry ring, not the netback's 256.

**Evidence.** Unpatched run in WORK: `FAIL req_prod a ring and one ahead: 33 taken (want 0)`, `FAIL req_prod one behind (2^32 - 1 ahead): over 100000 taken in one call`, `FAIL a full ring queued: over 100000 taken in one call`. Patched: 8 PASS, `nr_ents=32`. patches/shared-memory-ring-3.2.1-indices.patch:8 `netvm consume up to 2^32 requests in one loop that never yields`.

**Failure.** None at run time; a reader of the header underestimates the unpatched failure, and the notify change has no regression test.

**On Xen.** None.

**Proposed fix.** Header: "up to 2^32 requests, or without end when req_prod is behind". Test: add a notify case, a case that answers and then takes the 3 held requests, and build fresh state for the honest full-ring case.


### R6 (nit, all): Log limit: held () has no caller, and the first-then-1-in-1024 rule also hides the "Connected Ethernet interface" line of every client after the first (pre-existing)

Status: taken in part: log_held in liteqube.NetStatus; the hidden per-client Ethernet line (pre-existing) left.

**Claim.** The commits' change is right: every per-request message of mirage-net-xen 2.1.9 is a warning or error of source "assemble" or "net-xen channel", both now limited, and the netback's connection messages are Info of "net-xen channel", which is not limited. Two side notes. held ()'s arithmetic is right (n - ceil(n/1024)) but nothing calls it, so the number of suppressed messages is visible nowhere. And, not from these commits, "ethernet" is in packet_sources with Info limited, so mirage's `Connected Ethernet interface <mac>` appears for the first client only.

**Evidence.** log_limit.ml:53 `let held () = ...` and grep for `held ()` / `Log_limit.held` in unikernel/*.ml, netcore, test-virtio/unikernel.ml finds only the definition. log_limit.ml:13 `[ "ARP"; "ethernet"; ...` with line 21 `| Logs.Info -> List.mem name packet_sources`. unikernel/duniverse/ethernet/src/ethernet.ml:123 `Log.info (fun f -> f "Connected Ethernet interface %a" ...)`, called once per client by ClientEth.connect (clients.ml:243).

**Failure.** On the first boot with two clients the owner sees `Connected Ethernet interface` once and may think the second client's link did not come up. `[Backend] Connected to frontend` and `Client N:M (IP: ...) ready` are shown for every client.

**On Xen.** One `Connected Ethernet interface` line in the console log however many clients attach.

**Proposed fix.** Print Log_limit.held () in liteqube.NetStatus (for example `log_held=N`), or drop it. Optionally exempt that Info line, or note in README that per-client confirmation is `Client N:M (IP: ...) ready`.


### R7 (nit, all): "256 of one client's frames wait" can mean 64 KB each, in the default configuration too (inference)

Status: taken as wording: README states the 16 MB worst case; no byte cap.

**Claim.** The cap counts frames, not bytes. The netback advertises feature-sg whatever --client-gso says, and a TX request's 16-bit size lets a client announce a frame of up to 65535 bytes, for which assemble_packet allocates a buffer of that size. The router checks no length before the rules run, so with a dsthost= rule and a silent resolver a hostile client can hold 256 x 64 KB, about 16 MB, for 5 s at a time, per client. At afb4c04 it was one frame per client. The memory guard (all traffic dropped below 12% free) is the backstop and is shared by everyone.

**Evidence.** netif.ml:827 `let data = Cstruct.create packet.total_size in`. tX.ml:44 `let get_req_size c = Cstruct.LE.get_uint16 c 10`. features.ml `sg = true;` in `supported`, and netif.ml:734 overrides only gso_tcpv4: `{ Features.supported with gso_tcpv4 = accept_gso }`. clients.ml:54 `let max_sleeping = 256`. verify.ml:107 is the only size test (> 0xffff). I did not trace Rules.from_client to confirm that the dsthost lookup holds the packet for its full 5 s.

**Failure.** Several hostile clients with dsthost rules while the resolver does not answer: tens of MB held, possibly reaching the memory guard that drops everyone's traffic.

**On Xen.** `mem_free` falling in NetStatus together with `client_busy_drops` rising; in the worst case all traffic dropped while free memory is under 12%.

**Proposed fix.** State the byte bound in README (256 frames of up to 64 KB), or drop client frames longer than the uplink can carry (MTU + 14 when gso is None) in conf_vif's callback before detach.

### Checked and found correct

- No finding blocks or would mislead the first Xen boot in the default configuration; the seven findings are two minor and five nits.
- Built image is current: unikernel/dist/qubes-net.xen (mtime 14:05:24) is newer than clients.ml (14:05:15), git status is clean, and the binary contains `cmp $0x201,%rdi` in camlDune__exe__Clients.detach (cap 256), symbol camlRing.unconsumed, two calls to select_next in camlXen_os__Main.aux, and the strings `client_busy_drops` and `came back at another speed`.
- All four patches reverse-apply cleanly to the vendored trees (so they are applied); both Makefiles include Makefile.user at line 3, before their own `build::` at line 58, so the patches go in before dune runs.
- Task 1, main loop (both copies, same change): Time.select_next only moves Mirage_sleep.new_sleepers () into the heap and peeks its minimum, so calling it at the top is harmless: O(new sleeps) per iteration, canceled entries dropped at the heap top as before, wake order still by time via restart_threads.
- Task 1: the blocking path still calls select_next itself, so sleeps started by threads woken in restart_threads are armed before evtchn_block_domain; with a paused thread the timeout is 0 and the next iteration's top call arms them.
- Task 1: both driver-1 triggers are covered. The pending-event branch ends in `aux ()`, which now starts with select_next + restart_threads; a thread that keeps pausing no longer skips the transfer. I found no other path where a new sleep waits for a transfer (sleeps started in Activations.run, wakeup_paused or restart_threads all reach a select_next before any block).
- Task 1: Hw.sleep_us is Mirage_sleep.ns (igc/hw.ml:34), so the driver's waits and the poller's sleeps use this path.
- Task 2, arithmetic: unconsumed is (req_prod - req_cons) land 0xffffffff; the room uses only the two private unreduced counters; slot masks by nr_ents - 1; the C stub stores the low 32 bits and loads a non-negative int. The notify comparison equals Xen's macro (simulation: 0 mismatches).
- Task 2, honest frontends are never left with unconsumed requests. A frontend keeps req_prod - rsp_cons <= nr_ents and rsp_cons <= rsp_prod_pvt, so unconsumed <= room always. TX ring: every rx_poll answers all it consumed before the next ack_requests (with_page, discard_fragments, release_extra_slots; the callback no longer sleeps). RX ring: req_cons - rsp_prod_pvt is the banked rx_grants, and each write takes n requests and writes n responses (the GSO descriptor included).
- Task 2: simulation of an honest frontend against the patched Back in TX-like and RX-like use, starting at 0, 2^32-1000 and 2^33-1000: every ack took everything queued, the bank never exceeded nr_ents, final drain complete.
- Task 2, hostile frontend: 10^6 random req_prod/rsp_prod/rsp_event values took at most 256 requests per call, the bank stayed <= nr_ents, and more_to_do was false after each ack. more_to_do and final_check_for_requests are not used by netif.ml.
- Task 2 (inference): a second vCPU flipping req_prod between ack_requests's read and check_for_requests's reads cannot sustain the recursion: each round either consumes (bounded by the room, which only responses refill, and none are written inside ack_requests) or needs the flip to land again within nanoseconds.
- Task 2: a client that keeps its event channel firing costs one bounded rx_poll per event; rx_grants is bounded by the ring (256).
- Task 2: scripts/test_ring.ml patched gives 8 PASS; against the reverse-patched ring.ml 6 FAIL, as README and the header say.
- Task 3, Lwt semantics: Lwt.catch catches a synchronous raise from the handler; the state check and on_termination run with no yield between, so the counter cannot miss a completion; `sleeping` is per vif, `busy_drops` global.
- Task 3: nothing can sleep inside the netback's callback now. detach always returns Lwt.return_unit, the other branches return unit, and rx_poll from check_open to notify_if_needed is synchronous, so the rings cannot be unmapped in the middle of a poll.
- Task 3: each frame is a fresh buffer (netif.ml:827), not the shared rx_scratch, so a detached handler keeps its own copy.
- Task 3, fragments: client_handle_ipv4 reads and writes the fragment cache ref before anything can sleep (router.ml:476-477), so overtaking cannot lose or corrupt reassembly state.
- Task 3, ordering: handlers that do not sleep finish in order; the only reply to the same client in this path is the ARP reply; traffic between clients is dropped by rule (router.ml `traffic between client qubes`), so one client's full ring cannot hold another client's handlers.
- Task 3, cleanup: the listener's cancel now lands on Lwt_condition.wait inside Activations.after (cancelable); Canceled passes listen_gso's catch and is absorbed at clients.ml:221. A detached handler that writes after the client has gone stops at the `gone` test (clients.ml:109) or at check_open (Netback_shutdown -> Error `Disconnected); it does not touch the rings.
- Task 3, the number: ARP waits are capped at 64 over all clients (uplink.ml:63, 205) and TX waiters at 64 (nic.ml:291, 521), so 256 is above their sum; see R3 for the one other wait.
- Task 4: every Log call of mirage-net-xen 2.1.9 a client can trigger per request is Warning or Error of "assemble" (lines 145, 160, 168, 175, 193, 215, 231) or "net-xen channel" (354, 853, 859, 873), all limited now; its Info lines (627, 639, 746, 760) are connection-level and pass; "net-xen xenstore" is not per request. held () returns n - ceil(n/1024) per source.
- Task 5: t.link starts as None (nic.ml:1041) and init reads ICR (line 258), so the new branch (needs flapped, the old state up, the new state up with a different speed/duplex string) cannot fire at boot or on an ordinary link-up. The two flap branches are exclusive (one increment each), and every `report None` is followed by `report l`.
- Task 6: the NetStatus format string and its arguments line up (link_flaps after rx_busy_drops; client_busy_drops before async_errors), and both field names are in the image. Nothing in liteqube/, scripts/ or hvmboot/ parses the line by position.
- Task 6: router-plain is the router suite without `--client-gro=true` (test-peer.sh:38 adds it for `router` only); its check wants gro_frames=0, gro_segments=0 and no gro-frame line, and the log shows it passed. No other branch in rawpeer.py tests for the exact name "router".
- Task 6: the sleep-unit self-test would fail with its bug present: the spinner keeps one thread paused for 400 ms, so unpatched the blocking path never runs and the 20 ms sleep ends with the spinner (threshold 200 ms); rawpeer fails on FAIL or on a missing line. It covers the paused-thread trigger only, as README and the patch header say.
- Task 6: README's counts (16 findings, 2 duplicates, 7 fixed, 2 in part, 5 open) match the table in docs/audit-2026-12-15/findings.md; `unpatched, the 6 from the first hostile one fail` matches my run; the limits paragraph, the robustness bullet and the patch list match the code apart from R1, R3 and R7.

### Not checked

- Anything on Xen or a real I226: the mirage-xen patch in a running domain, the netback with a Linux, Windows or mirage frontend, the event-pending trigger of driver-1, check_link's new branch. All conclusions about them are from reading.
- Whether an older mirage-net-xen frontend (a mirage firewall as client) keeps the ring invariants in every path; I read only 2.1.9's frontend code in the same tree.
- Linux netfront behaviour is from memory (xennet_tx_buf_gc's rsp_event, SHARED_RING_INIT on connect, whole-packet pushes); no kernel source was read here.
- Whether a real I226 latches ICR.LSC with all interrupts masked, or shows transient speed bits in STATUS after link-up (README already marks the first as untested).
- The QEMU suites were not rerun (per the rules); I read their logs only. The total of 342 checks was not recounted.
- Rules.from_client and the dsthost lookup path were not traced (R7's 5 s hold is taken from README).
- README beyond the lines the two commits changed; the nic.ml header's provenance claims against FreeBSD sources; docs/audit-2026-12-15/findings.md beyond its table and status lines.

## Review of the R1 fix (commit bf3ad35)

Two more agents (Claude, read-only, from the commit), each finding checked by a third that tried to refute it. One looked at the netback side: the close patch against the patched netif.ml, Lwt cancellation, netcore/client_frames.ml, unikernel/clients.ml and the Makefile's patch rule. The other looked at the driver and router side and the tests: Nic.wait_room, router-8, router-5 and the new checks.

The netback side found nothing. Its reviewer built a native Lwt model of rx_poll and listen_gso that drives the real client_frames.ml. With the patch, a close or cancel while a frame waits touches nothing after the close, and a cancel ends the listener. Without the patch, the cancel is swallowed and the TX responses, post_receive and notify run after the close. It ran the patch rule on a pristine, a GSO-only and a fully patched tree, twice each: all ended fully patched, with no .orig or .rej files. Nothing was run on Xen.

| id | severity | status |
|---|---|---|
| driver-1 | minor | open: to be measured on Xen (a saturating upload from one client while another pings) before a FIFO of waiters goes into the netback's path |
| driver-2 | nit | taken as wording in README; no code change |

### driver-1 (minor, all): The room wait does not take clients in turn (inference and simulation, not run)

Status: open. Not a regression against afb4c04, whose awaited handlers polled in wait_slots with the same ordering. At 99a5242, the parent of the fix, other clients' frames were dropped instead. Nothing is dropped or hangs; the cost is latency for co-tenant qubes, up to 100 ms a frame. Whether a real netfront keeps its ring stocked so that the netback starts its next batch without yielding (the strong skew) or yields between batches (a mild skew, the lead changing hands) is what the Xen measurement decides.

File: `igc/nic.ml` 568-589 (wait_room); netcore/client_frames.ml 68-75 (dispatch); test-virtio/unikernel.ml 995-1050 (tx_flood)

**Claim.** The room wait does not take clients in turn. The first client in the timer heap gets nearly every descriptor the NIC frees, and other clients' IPv4 frames wait behind it, sometimes until the 100 ms limit. When the limit is hit, the frame is written below the reserve. The flood test uses one client, so it cannot see this. The design is not new: afb4c04's awaited handler polling in wait_slots had the same ordering. At the parent 99a5242, other clients' frames were dropped instead.

**Evidence.** From reading:
- mirage-sleep/solo5/mirage_sleep.ml stamps each sleep with the clock at the time it is armed: `let time = Int64.add (time ()) d`.
- mirage-xen/lib/time.ml restart_threads wakes every expired sleeper in deadline order with a synchronous `Lwt.wakeup thread ()`.
- Lwt's bind on a fulfilled promise runs `f v` at once (lwt.ml:1877 run_immediately_and_ensure_tail_call).
- The backend's with_page (netif.ml:506-533, a grant copy) and release_extra_slots return already-resolved promises. So do Client_frames.dispatch and the router path for an existing NAT entry.
- So the winning client's netback reads its next frame, calls dispatch, finds no room in wait_room and re-arms its 50 us sleep within the same pass. That happens before the other waiters are woken, so the winner keeps the earliest deadline.
- Across batches: ack_requests sets req_event = req_cons+1 (ring.ml:251), so a client that posts during a held batch notifies. Activations.after (activations.ml) then resolves at once, and the next batch starts with no yield.

Deterministic simulation, cf/s.ml: the real Client_frames, the mirage-xen heap and arm-time stamping, a 50 us timer slop, the wait_room logic, a ring of 255, 2 s runs. Frames sent per client, and waits ended by the limit:
- 1 Gb/s (12 us per frame), no yield between batches:
  - 2 clients: 540/166312 (CPU step 200 ns); 397/166465 with 19 waits ended by the limit (step 5 us)
  - 3 clients: 216/427/166209 with 19 limit expiries for client 0 (step 200 ns); 7460/9651/149751 with no expiries (step 5 us)
  - 4 clients: 2811/2694/2602/158749
- 2.5 Gb/s, 3 clients: 2492/6994/407354
- With a 30 us event gap between batches:
  - 1 Gb/s, 3 clients: 79376/52304/35178, waits up to 8 ms
  - 100 Mb/s, 3 clients: 1473/4147/11237, every client hit the 100 ms limit (5/2/4)

The skew (one client takes over 90% when there is no gap) holds in every no-gap run. The limit expiries depend on the model's CPU-cost parameter. A Lwt_unix model (cf/g.ml) did not show the skew; its libev timers are not stamped the same way.

**Failure.** Qube A runs a long upload (a backup) through a 1 Gb/s uplink while qube B browses. A's netback holds the first heap position, and B's IPv4 frames (TCP ACKs, SYNs, DNS to the netvm's resolver) are let through only in the gaps between A's re-arm and B's own check. Each of B's frames can wait milliseconds, or up to 100 ms, one after another in B's ring. B's downloads are throttled because its ACKs are. At 100 Mb/s with three active clients, waits reach the 100 ms limit; tx_hold_timeouts rises and those frames take descriptors from the reserve. Whether a real Linux netfront keeps its ring stocked enough to give the no-yield case is not checked.

**Proposed fix.** Hand out room in arrival order. For example, keep a FIFO of waiting clients in Nic: one poller wakes the head when room is at least tx_reserve, and the rest wait on their own promises. Or have a client yield once after each frame it forwarded while others wait. Add a two-client flood case to the test that checks both clients make progress.

**Verification.** The third agent could not refute it and kept it minor. Its limits: nothing observed on Xen, the sizes depend on the models, it needs the wire and not the netvm's CPU to be the bottleneck (R1's own premise), and each yield between batches hands the lead over.

### driver-2 (nit, all): A fully right client checksum that equals the pseudo-header sum is counted as offloaded

Status: taken as wording (README). The test's comment is about its own packets and stays true.

File: `netcore/verify.ml` 61-74 (transport_ok); README.md 678-681; test-virtio/unikernel.ml 830-836

**Claim.** Moving the one-word offload test first (router-8) accepts exactly the same packets. It does change the csum_offloaded counter: a client packet whose fully correct checksum happens to equal the folded pseudo-header sum (about 1 in 65535 correctly checksummed client TCP/UDP packets) is now counted as offloaded. README and the verify_unit comment say "a full right one taken and not counted".

**Proposed fix.** Either increment `offloaded` only when the full sum also fails (`field = fold init && (sum ~init transport <> 0xffff || true)` costs the pass this change saves), or reword the README and the test comment: a packet whose checksum field equals the pseudo-header sum is counted, whether or not it is also a full checksum.

## Review of the R4 workaround (commits cc157a7, 82b5f53)

An independent review of 9c8e314..82b5f53 on 2026-12-15 (two reviewers: the netback patch, and the test and the words; each finding then checked by a skeptic who tried to refute it, all 8 held). None important. All taken in the commit after 82b5f53.

| Id | Severity | Status |
|----|----------|--------|
| netback-1 | minor | taken: a cancel of the listener while a callback slept left the rest of the batch owed and the written responses unpushed (the close patch); a later listen on the device then answered those honest requests NULL (new with cc157a7). rx_poll now answers the rest of the batch ERROR with the requests' own ids, what is still owed NULL, and pushes, while the device is open, before the cancel goes on. Two new checks (the answers after the cancel; a listen after it answers nothing NULL); without it both fail. This unikernel cancels a listener only at a client's teardown. |
| netback-2 | minor | taken: an exception in a packet's handling before its first fragment (only a failed allocation of its buffer can raise there) left all its requests to the NULL backstop; the fragments not reached are now answered ERROR with their ids, the extra slots' NULL after the first. By reading the code only: no native case raises there. |
| netback-3, tests-docs-5 | nit | taken: "an error status" (a TX request has none: TX.Request.size cannot fail) and "a read of the ring that raised" (nothing in the TX read can raise in 2.1.9) dropped from the patch header and comments, as "bad extra_info" was. |
| tests-docs-1 | minor | taken: the close check held the first of three packets, so only rx_poll's per-packet check ever stopped the netback; a new case holds the last packet of a batch with a NULL owed, so the check at the end of the batch must stop answer_owed (moving answer_owed above it fails the case). |
| tests-docs-2 | minor | taken: 82b5f53 changed the code comment inside the solo5 sleepers patch's hunk, so a test-virtio tree patched with the published version would neither reverse nor apply it and the build would stop. The hunk is restored as published; the corrected wording is in the header. |
| tests-docs-3 | nit | taken: README's account of the run against upstream 2.1.9 (it does send GSO in the sizes case, which means nothing there) and "the next packet through" for a case with none. |
| tests-docs-4 | nit | taken: the order of an extra slot's NULL was checked only when a later fragment failed; a new case fails the first fragment (releasing the extras only after a successful copy fails it). |

Mutants (scratch scripts, not in the tree), each against pristine 2.1.9 plus the three netback patches with one part undone: no batch-end NULLs (5 of 18 fail), no continuation after a failed fragment (5), no answer on cancel (2), answer_owed before the end-of-batch check (1), extras released only after a successful copy (1); without the R4 patch 11 fail, with only the GSO patch 14.
