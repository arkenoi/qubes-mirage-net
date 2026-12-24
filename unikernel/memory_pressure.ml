(* From qubes-mirage-firewall 0.9.5's memory_pressure.ml (Copyright (C)
   2015, Thomas Leonard), modified; see LICENSE.qubes-mirage-firewall.md.

   The firewall treats < 50% free as pressure (a full GC on every packet)
   and < 60% free after GC as critical (drop packets). Here, as in
   qubes-mirage-tor where those thresholds dropped traffic in a healthy VM:
   at or below 25% free, run a full major GC (at most once every 5 s,
   longer, up to 60 s, while they free nothing; 1 s while critical; below
   20% free, critical at once and at most every 100 ms: see
   memory_policy.ml), and, if that leaves 25% or less free, a compaction
   (at most once a second); if then below 20% free, report critical, and
   client and uplink packets are dropped until memory recovers. Under QEMU
   the OCaml heap stays near 2 MB (scripts/test-virtio.sh); the NIC's rings
   and buffers (about 1.5 MB) are bigarrays outside it. The NAT table
   (--nat-table-size) and fragment caches (256 KB per link) bound the
   rest.

   Never call Gc.full_major or Gc.compact bare here: OCaml's own collector
   rests after either, and the heap then grew with every byte forwarded
   (measured in qubes-mirage-tor). Forced_gc.run says why, and pays that
   back. *)

let src = Logs.Src.create "memory_pressure" ~doc:"Memory pressure monitor"

module Log = (val Logs.src_log src : Logs.LOG)

let fraction_free () =
  let { Xen_os.Memory.free_words; heap_words; _ } = Xen_os.Memory.quick_stat () in
  float free_words /. float heap_words

let init () = Forced_gc.run Gc.full_major
let policy = Memory_policy.create ()
let changes = ref 0 (* of its state *)

let reclaim gc =
  Forced_gc.run gc;
  Xen_os.Memory.trim ();
  fraction_free ()

let collect () = reclaim Gc.full_major
let compact () = reclaim Gc.compact

let status () =
  let was = policy.Memory_policy.state and n = policy.forced and c = policy.compactions in
  let s = Memory_policy.status policy ~now:Mirage_mtime.elapsed_ns ~free:fraction_free ~collect ~compact in
  (* the first 16, then 1 in 256 *)
  if policy.forced <> n && (policy.forced <= 16 || policy.forced mod 256 = 0) then
    Log.info (fun f ->
        f "full collection %d%s: %.0f%% free before, %.0f%% after, %Ld ms in all" policy.forced
          (if policy.compactions <> c then " with a compaction" else "")
          (100. *. policy.before) (100. *. policy.after) (Int64.div policy.forced_ns 1_000_000L));
  if s <> was then begin
    incr changes;
    if Memory_policy.to_say !changes then
      Log.warn (fun f ->
          f "memory %s (%.0f%% free)%s"
            (match s with `Ok -> "ok again" | `Memory_critical -> "CRITICAL: dropping packets")
            (100. *. fraction_free ())
            (if !changes > 16 then Fmt.str ", time %d" ((!changes + 1) / 2) else ""))
  end;
  s

let ok () = status () = `Ok

(* NetStatus: forced collections, how many with a compaction, their time,
   the last one's effect *)
let pp_gc ppf () =
  Fmt.pf ppf "forced=%d compactions=%d ms=%Ld last=%.0f%%->%.0f%%" policy.Memory_policy.forced policy.compactions
    (Int64.div policy.forced_ns 1_000_000L) (100. *. policy.before) (100. *. policy.after)

(* OCaml's own collector, for [liteqube.NetStatus]: collections and words
   allocated since boot (millions; a word is 8 bytes), so two readings give
   the allocation per frame and the major collections per second. *)
let pp_ocaml ppf () =
  let g = Gc.quick_stat () in
  let m w = w /. 1e6 in
  (* and malloc's arena (where OCaml's heap, its minor heap and every
     Cstruct buffer live): its size and what is free in it, in MB *)
  let x = Xen_os.Memory.quick_stat () in
  let mb w = float_of_int w *. 8. /. 1048576. in
  Fmt.pf ppf "minor_gcs=%d major_gcs=%d minor_mw=%.1f promoted_mw=%.1f major_mw=%.1f heap_mw=%.1f arena_mb=%.1f free_mb=%.1f"
    g.Gc.minor_collections g.Gc.major_collections (m g.Gc.minor_words) (m g.Gc.promoted_words)
    (m g.Gc.major_words) (m (float_of_int g.Gc.heap_words)) (mb x.Xen_os.Memory.heap_words) (mb x.free_words)
