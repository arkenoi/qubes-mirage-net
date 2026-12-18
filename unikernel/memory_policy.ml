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
   Between [critical_below] and [ok_above], a collection that frees less
   than a point doubles the wait for the next, up to [max_interval_ns]:
   on the hardware, with the NAT table full, free memory stayed at 16% for
   hours, and a collection every 5 s freed nothing (OCaml 5 keeps the heap
   it frees for itself; only Gc.compact, not used, gives it back). One
   that frees a point or more, or memory above [ok_above], sets it back to
   [interval_ns].

   The limit is time, not packets. On real hardware, after hours of
   torrent traffic, the free fraction stayed at the threshold (25%)
   however often it collected: the heap had grown, and a collection frees
   blocks inside it without shrinking it, as far as can be told (Gc.compact
   is not used, see memory_pressure.ml). Counted in packets (once per
   256, as this was first written), that was a full collection many times
   a second under load: 70% of a vCPU then, and the receive ring not
   refilled in time (no_desc and missed in bursts). *)

type state = [ `Ok | `Memory_critical ]

type t = {
  ok_above : float;
  critical_below : float;
  interval_ns : int64;
  critical_interval_ns : int64;
  urgent_interval_ns : int64;
  max_interval_ns : int64;
  mutable wait_ns : int64;  (* the wait for the next one between the thresholds, while ok *)
  mutable state : state;
  mutable last : int64 option;  (* when the last forced collection began *)
  mutable forced : int;
  mutable forced_ns : int64;  (* time spent in them *)
  mutable before : float;  (* the last one's free fraction before and after *)
  mutable after : float;
}

let create ?(ok_above = 0.25) ?(critical_below = 0.12) ?(interval_ns = 5_000_000_000L)
    ?(critical_interval_ns = 1_000_000_000L) ?(urgent_interval_ns = 100_000_000L)
    ?(max_interval_ns = 60_000_000_000L) () =
  { ok_above; critical_below; interval_ns; critical_interval_ns; urgent_interval_ns; max_interval_ns;
    wait_ns = interval_ns; state = `Ok; last = None;
    forced = 0; forced_ns = 0L; before = 0.; after = 0. }

(* [free ()] is the free fraction now; [collect ()] collects and returns
   it after; [now ()] is a monotonic clock in ns. *)
let status t ~now ~free ~collect =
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
    let due = match t.last with None -> true | Some l -> Int64.sub t0 l >= wait in
    if due then begin
      t.last <- Some t0;
      let after = collect () in
      t.forced <- t.forced + 1;
      t.forced_ns <- Int64.add t.forced_ns (Int64.sub (now ()) t0);
      t.before <- f;
      t.after <- after;
      t.state <- (if after < t.critical_below then `Memory_critical else `Ok);
      if not urgent then
        t.wait_ns <-
          (if after -. f < 0.01 then min t.max_interval_ns (Int64.mul 2L t.wait_ns) else t.interval_ns)
    end
  end;
  t.state
