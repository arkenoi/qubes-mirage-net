# Audit B findings (router/firewall core, Qubes glue, dom0 script) -- working notes

The working notes of an AI reviewer (see the README's Audit section), as
written. Its final report, which repeated them in full, is not included.
Line numbers are those of the code before the fixes; `audit/B/...` and
`run1/...` were the reviewer's scratch files and are not in this
repository. The README's Audit section says what was fixed and what was
not.

## Areas 1,3,4,5 (partial, traced in code; ids provisional)
- ISO-1 HIGH CONFIRMED(trace): router.ml:70-76 classify tests uplink-ip/gateway before Client_eth; router.ml:149-153 forward_ipv4
  delivers by Client_eth.lookup dst for client-originated packets. Hostile lease gateway = client B's IP => A->B is `NetVM,
  NATed, delivered on B's vif; B's replies translate back to A. Same shape with lease resolver = B (port 53 via nat_to).
  Fix: client-originated packets must never be transmitted on a client link (forward_to_uplink only); classify clients first; sanity-check lease.
- ISO-2 MEDIUM CONFIRMED(trace): router.ml:267-268 translate fast path before rules + mirage-nat nat_rewrite.ml:194-265
  (ICMP error: lookup by INNER header, outer src untouched). Client A sends ICMP error whose inner header = "uplink_ip:xlport -> R:dport"
  (B's response mapping) => outer dst rewritten to B, delivered on B's vif with src=A. Bypasses c2c drop and A's rules.
  NAT ports predictable (Random never seeded, my_nat.ml:26/44).
- DOS-1 HIGH CONFIRMED(trace): uplink.ml:476 pending_arp>=64 check is applied before A.query even for cached hops; one client
  with packets to dead on-link IPs (7.5 s ARP timeout, arp_handler retries=5 x 1.5 s) blocks all uplink forwarding.
- DOS-2 HIGH CONFIRMED(trace): uplink.ml:438-442 set_addr -> A.set_ips -> Arp_handler.create (fresh empty cache): pending
  waiters are forgotten, never woken => Lwt.finalize in send_ipv4 (uplink.ml:484) never runs => pending_arp leaks permanently.
  64 leaked => all forwarding dead until reboot. Trigger: lease change while packets wait for ARP.
- DOS-3 MEDIUM: netback write blocks on client RX ring (backend.ml get_n_grefs), frames dispatched with Lwt.async, no per-client bound:
  a client that stops refilling its RX ring and draws replies (pings) fills memory -> memory critical -> all clients dropped.
- NAT-1 LOW (inherited): Storage.remove_connections removes only request-side entries (src = client), response mappings stay.
- NAT-2 LOW/MED: 5000 entries: 312 UDP flows, 50 ICMP ids, shared by all clients, LRU eviction per half-flow.
- RNG LOW/MED (inherited): Random never seeded: NAT ports + last_resort_port identical every boot.

## Empirical (QEMU router mode, work dir audit/B/run1, peer audit/B/peerB.py)
- DOS-1 REPRODUCED: 80 UDP packets from the client to dead on-link IPs (10.0.2.100-149) => every new UDP roundtrip to 10.0.2.2
  LOST for 8 s (8 consecutive probes), then ok; console "ARP queue full, dropping", arp_drops=24. (run1/peer-T2.log)
- ISO-2 REPRODUCED (single-client form): client sent ICMP dest-unreachable with outer dst 198.51.100.7 and inner header
  "10.0.2.15:X -> 10.0.2.2:8604", X swept; at X = NAT port the router delivered it on the client link rewritten:
  outer 10.137.0.50 -> 10.137.0.50, inner 10.137.0.50:40111 -> 10.0.2.2:8604. Delivery is keyed by the mapping, not the sender,
  so with two clients the packet lands on the mapping owner's vif. 24760 probes, 26 s. (run1/peer.log)
- Side note: each untranslatable ICMP error from a client logs a WARNING with the packet (router.ml:168): log flood.

## Area 7
- CRASH-1 MEDIUM CONFIRMED(trace): clients.ml conf_vif: listener re-raises any exception from Netback.listen, then
  Lwt.async (Lwt.pick [updater; listener]) -> Lwt.async_exception_hook default = print + exit 2 (lwt.ml:1128; never overridden).
  mirage-net-xen backend.ml listen raises on client-controlled TX ring content: assert size>0 && <= page (assemble.ml),
  failwith "Expecting more data", failwith on unmappable gref, Cstruct.blit bounds. One hostile client kills the netvm.
- set_addr forgets pending ARP (DOS-2). Stale IP entry if vif vanishes during Netback.make (inherited, narrow).
- qvm-start success != unikernel up: qrexec daemon started with QREXEC_STARTUP_NOWAIT when feature qrexec unset (qubesvm.py:2617).

## Areas 2, 6, 8 and final ordering (see final report for full text)
Order: B1 arp-bound starvation (high, reproduced) | B2 pending_arp leak on re-address (high) | B3 hostile lease gateway/resolver = client IP
breaks isolation (high) | B4 client-controlled netback ring content kills unikernel via Lwt.async hook (medium) | B5 ICMP-error fast path
delivers client A's packet on B's vif (medium, reproduced single-client) | B6 NAT table small + shared LRU (medium) | B7 unbounded writers
behind a client's RX ring (medium) | B8 dom0: re-running switch wipes state, rollback then strands clients (medium) | B9 dom0: qvm-start
success is not "unikernel up", autostart flipped before health check (medium) | B10 Random never seeded (low) | B11 remove_connections
keeps response half (low) | B12 DNS-client port check ineffective, divert by dst port only (low) | B13 dsthost resolve failure => rule skipped,
fail-open for drop rules (low) | B14 oversize reassembly up to 67 KB forwarded (low) | B15 dom0 misc: cat SHA256SUMS to terminal, check dies
early, 4.3 device id format, switch not repeatable after rollback, no trap (low) | B16 per-packet WARNING log from client input (low).
- Area 6 Verify: no bypass found; header/total-length/pseudo-header/UDP-0/odd length/fragments all traced OK. Crypto RNG is seeded
  (mirage/main.ml:76 Fortuna); only stdlib Random is not.
- dns_responses mvar: cannot block the uplink loop (igc rx_poll dispatches each frame with Lwt.async, nic.ml:501).
