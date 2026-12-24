(* unikernel/memory_policy.ml against a fake clock, free fraction and
   collector, and unikernel/forced_gc.ml against the real one
   (scripts/test-memory.sh) *)
let passes = ref 0
let fails = ref 0
let ok c name = if c then (incr passes; Printf.printf "PASS %s\n" name) else (incr fails; Printf.printf "FAIL %s\n" name)
let clock = ref 0L
let free = ref 0.5
let after = ref 0.5
let compacted = ref None (* free after a compaction, if that is more *)
let collections = ref 0
let compactions = ref 0
let gc_takes = ref 0L
let now () = !clock
let collect () = incr collections; clock := Int64.add !clock !gc_takes; free := !after; !after
let compact () = incr compactions; clock := Int64.add !clock !gc_takes; Option.iter (( := ) free) !compacted; !free
let step t = Memory_policy.status t ~now ~free:(fun () -> !free) ~collect ~compact
let at_s s = clock := Int64.mul (Int64.of_float (s *. 1000.)) 1_000_000L

(* The real collector, which has to go on by itself after a forced one: the
   heap was large, most of it is let go, and then the program replaces the
   blocks it holds, one after the other. *)
let real_collector () =
  let held = 20_000 in
  let cycles () = (Gc.quick_stat ()).Gc.major_collections in
  let cycles_after gc =
    let blocks = Array.init (10 * held) (fun _ -> Bytes.create 100) in
    let blocks = Sys.opaque_identity (Array.sub blocks 0 held) in
    gc ();
    let before = cycles () in
    for i = 1 to 10 * held do blocks.(i mod held) <- Bytes.create 100 done;
    ignore (Sys.opaque_identity blocks);
    cycles () - before
  in
  let settings = Gc.get () in
  List.iter
    (fun (name, gc) ->
      let bare = cycles_after gc and forced = cycles_after (fun () -> Forced_gc.run gc) in
      ok (forced >= 3)
        (Printf.sprintf "after %s OCaml's collector goes on: %d cycles for ten times the heap (%d after a bare one)" name forced bare))
    [ ("a full collection", Gc.full_major); ("a compaction", Gc.compact) ];
  ok (Gc.get () = settings) "the collector's settings are as before"

let () =
  let t = Memory_policy.create () in
  free := 0.30;
  for _ = 1 to 1000 do ignore (step t) done;
  ok (!collections = 0 && t.state = `Ok) "above 25% free: no collection";
  free := 0.25; after := 0.25;
  let s = step t in
  ok (!collections = 1 && s = `Ok) "at 25%: one collection, ok (above 20% after it)";
  for _ = 1 to 100_000 do ignore (step t) done;
  ok (!collections = 1) "stuck at 25%, 100000 packets within the same 5 s: no other collection (was one per 256)";
  at_s 4.9; ignore (step t);
  ok (!collections = 1) "4.9 s after it: none yet";
  at_s 5.0; ignore (step t);
  ok (!collections = 1) "5 s after it: none, as it freed nothing (the next waits 10 s)";
  at_s 10.0; ignore (step t);
  ok (!collections = 2) "10 s after it: the next one";
  for i = 1 to 3600 do clock := Int64.add 10_000_000_000L (Int64.mul (Int64.of_int i) 100_000_000L); ignore (step t) done;
  ok (!collections = 9)
    "6 min of packets every 0.1 s, stuck at 25%, nothing freed: waits of 20, 40, then 60 s (at 30, 70, 130, 190, 250, 310, 370 s)";
  at_s 400.; ignore (step t); ok (!collections = 9) "30 s after the last: none (the wait is 60 s)";
  at_s 430.; after := 0.27; ignore (step t);
  ok (!collections = 10) "60 s after: one, and it frees 2 points";
  at_s 435.; free := 0.25; after := 0.25; ignore (step t);
  ok (!collections = 11) "... so the next comes 5 s later again";
  at_s 440.; free := 0.30; ignore (step t);
  at_s 441.; free := 0.25; ignore (step t);
  ok (!collections = 12) "one that freed nothing (wait 10 s), then memory above 25% for a moment: back to 5 s (6 s after the last)";
  (* critical *)
  let t = Memory_policy.create () in
  collections := 0; at_s 0.; free := 0.18; after := 0.18;
  let s = step t in
  ok (s = `Memory_critical && !collections = 1) "below 20% after a collection: critical";
  at_s 0.5; free := 0.22;
  ok (step t = `Memory_critical && !collections = 1) "critical, 0.5 s later at 22% (between 20% and 25%): still critical, no collection";
  at_s 1.0; after := 0.22;
  ok (step t = `Ok && !collections = 2) "critical, 1 s later: collects again; 22% after it: ok again";
  at_s 1.5; free := 0.18; after := 0.18;
  ok (step t = `Memory_critical && !collections = 3)
    "ok, then below 20% before any collection: critical at once, and it collects (0.5 s since the last)";
  at_s 1.55; ok (step t = `Memory_critical && !collections = 3) "50 ms later, still below 20%: critical, no collection yet";
  at_s 1.6; ok (step t = `Memory_critical && !collections = 4) "100 ms after the last: the next one";
  for i = 1 to 1000 do clock := Int64.add 1_600_000_000L (Int64.mul (Int64.of_int i) 10_000_000L); ignore (step t) done;
  ok (!collections = 4 + 100) "10 s below 20%, a packet every 10 ms: one collection per 100 ms, no more";
  at_s 12.0; free := 0.40;
  ok (step t = `Ok && !collections = 104) "memory back above 25% (dropping packets let it recover): ok at once, no collection";
  (* the hardware's crash: 25% -> 34% after a collection, then a burst used
     it all up within 4 s, while the next collection was 5 s away *)
  let t = Memory_policy.create () in
  collections := 0; at_s 0.; free := 0.25; after := 0.34;
  ok (step t = `Ok && !collections = 1) "the hardware's crash: at 25%, a collection, 34% after it";
  at_s 1.0; free := 0.21; ok (step t = `Ok && !collections = 1) "1 s later, 21%: ok, the next collection 5 s after the last";
  at_s 2.0; free := 0.11; after := 0.05;
  ok (step t = `Memory_critical && !collections = 2)
    "2 s later, 11%: critical at once (packets dropped), and a collection now, not 3 s later";
  at_s 2.05; free := 0.05; ok (step t = `Memory_critical && !collections = 2) "5%, 50 ms later: critical";
  at_s 2.1; after := 0.30; ok (step t = `Ok && !collections = 3) "100 ms after: another; 30% after it: ok again";
  at_s 2.15; free := 0.08;
  ok (step t = `Memory_critical && !collections = 3)
    "8% 50 ms after a collection that left 30%: critical at once, though the next collection is not due";
  (* what they take counts, and the next one waits from their end *)
  let t = Memory_policy.create () in
  collections := 0; compactions := 0; gc_takes := 80_000_000L; at_s 0.; free := 0.10; after := 0.11;
  ignore (step t);
  ok (!collections = 1 && !compactions = 1 && t.forced = 1 && t.forced_ns = 160_000_000L && t.before = 0.10 && t.after = 0.11)
    "counted: one collection with a compaction, 160 ms, 10% -> 11%";
  at_s 0.25; ignore (step t);
  ok (!collections = 1) "90 ms after their end: no other yet";
  at_s 0.26; ignore (step t);
  ok (!collections = 2 && !compactions = 1) "100 ms after it: a collection, no second compaction within a second";
  gc_takes := 0L;
  (* OCaml's heap filled the memory once and is empty again: a collection
     frees nothing that shows here, a compaction gives it back *)
  let t = Memory_policy.create () in
  collections := 0; compactions := 0; at_s 0.; free := 0.05; after := 0.05; compacted := Some 0.60;
  ok (step t = `Ok && !collections = 1 && !compactions = 1) "a heap that is all but empty at 5% free: compacted, 60% free, ok";
  for i = 1 to 100 do
    at_s (float i *. 0.01); free := 0.05; ignore (step t)
  done;
  ok (!compactions = 2) "at 5% again every 10 ms for a second: one more compaction, at its end";
  at_s 5.; free := 0.05; after := 0.30;
  ok (step t = `Ok && !compactions = 2) "a collection that is enough by itself: no compaction";
  at_s 10.; free := 0.21; after := 0.21;
  ok (step t = `Ok && !compactions = 3 && !free = 0.60) "at 21%, where packets still pass, and the same after a collection: compacted";
  (* the memory is really in use: the compactions get as rare as the collections *)
  let t = Memory_policy.create () in
  collections := 0; compactions := 0; compacted := None; free := 0.21; after := 0.21;
  for i = 0 to 3600 do at_s (float i *. 0.1); ignore (step t) done;
  ok (!compactions = 8 && !collections = 8 && t.state = `Ok)
    "stuck at 21% for 6 min, all of it in use: compactions at 0, 10, 30, 70, 130, 190, 250 and 310 s only";
  (* less than that left, all the rest in use: nothing passes, and it does
     not collect or compact more often than it may *)
  let t = Memory_policy.create () in
  collections := 0; compactions := 0; free := 0.16; after := 0.16;
  let passed = ref 0 in
  for i = 0 to 1000 do at_s (float i *. 0.01); if step t = `Ok then incr passed done;
  ok (!passed = 0 && !collections = 101 && !compactions = 11)
    "stuck at 16% for 10 s, all of it in use: critical all the time, 10 collections and 1 compaction a second";
  at_s 10.05; free := 0.30;
  ok (step t = `Ok) "and ok as soon as more than 25% is free";
  (* a load that keeps it at the threshold: 10,000 changes in ten minutes *)
  let said = List.filter Memory_policy.to_say (List.init 10_000 succ) in
  ok (List.length said = 94) (Printf.sprintf "of 10,000 changes of the state %d are logged" (List.length said));
  ok (List.for_all (fun n -> Memory_policy.to_say (if n land 1 = 1 then n + 1 else n - 1)) said)
    "each \"critical\" with its \"ok again\"";
  real_collector ();
  Printf.printf "SUMMARY %d passed, %d failed\n" !passes !fails;
  exit (if !fails > 0 then 1 else 0)
