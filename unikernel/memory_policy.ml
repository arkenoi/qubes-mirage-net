(* When to force a full collection, and whether memory is critical: no
   Xen, no clock, no GC of its own, so that scripts/test_memory_policy.ml
   runs it natively. Memory_pressure wires it to Xen_os.Memory and
   Gc.full_major.

   [status] is called for every packet. Above [ok_above] free it does
   nothing. At or below, it forces a collection, at most once per
   [interval_ns] (once per [critical_interval_ns] while critical: dropping
   packets lets memory recover, and only a collection notices). The
   collection's result decides: below [critical_below], critical. Below
   [critical_below] now, before any collection, it is critical at once,
   and collects at most once per [urgent_interval_ns]: on the hardware,
   memory went from 34% free (after a collection) to none within 4 s of a
   burst, while the next collection was still 5 s away, and the unikernel
   died (Out_of_memory allocating a receive buffer).
   [critical_below] is well above nothing, as what is free is in pieces: an
   aligned 32 KB pool of OCaml's heap takes 36 KB, so that a ninth of the
   memory can count as free and not hold one pool more, and one minor
   collection can promote 2 MB, a twentieth of a 48 MB guest's. At 12%, as
   it was, a heap that filled up fast ended the unikernel in the next minor
   collection. While it is critical no frame may take a buffer either
   (Netcore.Router.accepts_frame): what is dropped only after it has been
   copied uses up the rest before the next collection, at any limit.
   Between [critical_below] and [ok_above], a collection that frees less
   than a point doubles the wait for the next, up to [max_interval_ns]:
   on the hardware, with the NAT table full, free memory stayed at 16% for
   hours, and a collection every 5 s freed nothing (OCaml 5 keeps the heap
   it frees for itself). One that frees a point or more, or memory above
   [ok_above], sets it back to [interval_ns].

   What OCaml keeps is not free here, and only a compaction gives it back:
   without one, a heap that had once grown so far that [critical_below] was
   left had every packet dropped from then on, though it was all but empty
   again. So where a collection does not bring memory above [ok_above], a
   compaction follows, at most once per [compact_interval_ns]. Not only
   where it stays below [critical_below]: a heap that ends just above that
   lets a few packets pass after each collection and no more.

   The limit is time, not packets. On real hardware, after hours of
   torrent traffic, the free fraction stayed at the threshold (25%)
   however often it collected: the heap had grown, and a collection frees
   blocks inside it without shrinking it. Counted in packets (once per
   256, as this was first written), that was a full collection many times
   a second under load: 70% of a vCPU then, and the receive ring not
   refilled in time (no_desc and missed in bursts). The time counts from the
   end of the last collection, which with a compaction can take most of
   [urgent_interval_ns]. *)

type state = [ `Ok | `Memory_critical ]

type t = {
  ok_above : float;
  critical_below : float;
  interval_ns : int64;
  critical_interval_ns : int64;
  urgent_interval_ns : int64;
  max_interval_ns : int64;
  compact_interval_ns : int64;
  mutable wait_ns : int64;  (* the wait for the next one between the thresholds, while ok *)
  mutable state : state;
  mutable last : int64 option;  (* when the last forced collection ended *)
  mutable compacted : int64 option;  (* when the last compaction ended *)
  mutable forced : int;
  mutable compactions : int;  (* so many of them with a compaction *)
  mutable forced_ns : int64;  (* time spent in them *)
  mutable before : float;  (* the last one's free fraction before and after *)
  mutable after : float;
}

let create ?(ok_above = 0.25) ?(critical_below = 0.20) ?(interval_ns = 5_000_000_000L)
    ?(critical_interval_ns = 1_000_000_000L) ?(urgent_interval_ns = 100_000_000L)
    ?(max_interval_ns = 60_000_000_000L) ?(compact_interval_ns = 1_000_000_000L) () =
  { ok_above; critical_below; interval_ns; critical_interval_ns; urgent_interval_ns; max_interval_ns;
    compact_interval_ns; wait_ns = interval_ns; state = `Ok; last = None; compacted = None;
    forced = 0; compactions = 0; forced_ns = 0L; before = 0.; after = 0. }

(* Whether the [n]th change of the state since boot (the first is 1, and to
   critical) gets a line in the log: the first eight times that memory ran
   short, then one time in 128. Near the threshold the state can change twenty
   times a second for as long as the load lasts. Each "critical" that is said
   has its "ok again". *)
let to_say n =
  let time = (n - 1) / 2 in
  time < 8 || time mod 128 = 0

(* [free ()] is the free fraction now; [collect ()] collects and returns
   it after, [compact ()] compacts and does the same; [now ()] is a
   monotonic clock in ns. *)
let status t ~now ~free ~collect ~compact =
  let f = free () in
  if f > t.ok_above then begin
    t.state <- `Ok;
    t.wait_ns <- t.interval_ns
  end
  else begin
    let urgent = f < t.critical_below in
    if urgent then t.state <- `Memory_critical;
    let wait =
      if urgent then t.urgent_interval_ns
      else match t.state with `Memory_critical -> t.critical_interval_ns | `Ok -> t.wait_ns
    in
    let t0 = now () in
    let due last wait = match last with None -> true | Some l -> Int64.sub t0 l >= wait in
    if due t.last wait then begin
      let after = collect () in
      let compacts = after <= t.ok_above && due t.compacted t.compact_interval_ns in
      let after = if compacts then compact () else after in
      let t1 = now () in
      t.last <- Some t1;
      if compacts then begin
        t.compacted <- Some t1;
        t.compactions <- t.compactions + 1
      end;
      t.forced <- t.forced + 1;
      t.forced_ns <- Int64.add t.forced_ns (Int64.sub t1 t0);
      t.before <- f;
      t.after <- after;
      t.state <- (if after < t.critical_below then `Memory_critical else `Ok);
      if not urgent then
        t.wait_ns <-
          (if after -. f < 0.01 then min t.max_interval_ns (Int64.mul 2L t.wait_ns) else t.interval_ns)
    end
  end;
  t.state
