(* From qubes-mirage-firewall 0.9.5's memory_pressure.ml (Copyright (C)
   2015, Thomas Leonard), modified; see LICENSE.qubes-mirage-firewall.md.

   The firewall treats < 50% free as pressure (a full GC on every packet)
   and < 60% free after GC as critical (drop packets). Here, as in
   qubes-mirage-tor where those thresholds dropped traffic in a healthy VM:
   below 25% free, run a full major GC (at most once per [recheck_every]
   packets); if still below 12% free, report critical, and client and
   uplink packets are dropped until memory recovers. Under QEMU the OCaml
   heap stays near 2 MB (scripts/test-virtio.sh); the NIC's rings and
   buffers (about 1.5 MB) are bigarrays outside it. The NAT table
   (--nat-table-size) and fragment caches (256 KB per link) bound the
   rest.

   Never call Gc.compact here: on OCaml 5.3/solo5 it made the heap grow
   with every byte forwarded (measured in qubes-mirage-tor). *)

let src = Logs.Src.create "memory_pressure" ~doc:"Memory pressure monitor"

module Log = (val Logs.src_log src : Logs.LOG)

let ok_above = 0.25
let critical_below = 0.12
let recheck_every = 256

let fraction_free () =
  let { Xen_os.Memory.free_words; heap_words; _ } = Xen_os.Memory.quick_stat () in
  float free_words /. float heap_words

let init () = Gc.full_major ()
let state = ref `Ok
let countdown = ref 0

let set s =
  if s <> !state then
    Log.warn (fun f ->
        f "memory %s (%.0f%% free)"
          (match s with `Ok -> "ok again" | `Memory_critical -> "CRITICAL: dropping packets")
          (100. *. fraction_free ()));
  state := s

let status () =
  if fraction_free () > ok_above then (set `Ok; `Ok)
  else if !countdown > 0 then (decr countdown; !state)
  else begin
    Gc.full_major ();
    Xen_os.Memory.trim ();
    countdown := recheck_every;
    set (if fraction_free () < critical_below then `Memory_critical else `Ok);
    !state
  end

let ok () = status () = `Ok
