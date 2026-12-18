(* unikernel/memory_policy.ml against a fake clock, free fraction and
   collector (scripts/test-memory.sh) *)
let passes = ref 0
let fails = ref 0
let ok c name = if c then (incr passes; Printf.printf "PASS %s\n" name) else (incr fails; Printf.printf "FAIL %s\n" name)
let clock = ref 0L
let free = ref 0.5
let after = ref 0.5
let collections = ref 0
let gc_takes = ref 30_000_000L
let now () = !clock
let collect () = incr collections; clock := Int64.add !clock !gc_takes; free := !after; !after
let step t = Memory_policy.status t ~now ~free:(fun () -> !free) ~collect
let at_s s = clock := Int64.mul (Int64.of_float (s *. 1000.)) 1_000_000L

let () =
  let t = Memory_policy.create () in
  free := 0.30;
  for _ = 1 to 1000 do ignore (step t) done;
  ok (!collections = 0 && t.state = `Ok) "above 25% free: no collection";
  free := 0.25; after := 0.25;
  let s = step t in
  ok (!collections = 1 && s = `Ok) "at 25%: one collection, ok (above 12% after it)";
  for _ = 1 to 100_000 do ignore (step t) done;
  ok (!collections = 1) "stuck at 25%, 100000 packets within the same 5 s: no other collection (was one per 256)";
  ok (t.forced = 1 && t.forced_ns = 30_000_000L && t.before = 0.25 && t.after = 0.25) "counted: one, 30 ms, 25% -> 25%";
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
  collections := 0; at_s 0.; free := 0.10; after := 0.10;
  let s = step t in
  ok (s = `Memory_critical && !collections = 1) "below 12% after a collection: critical";
  at_s 0.5; free := 0.15;
  ok (step t = `Memory_critical && !collections = 1) "critical, 0.5 s later at 15% (between 12% and 25%): still critical, no collection";
  at_s 1.0; after := 0.20;
  ok (step t = `Ok && !collections = 2) "critical, 1 s later: collects again; 20% after it: ok again";
  at_s 1.5; free := 0.10; after := 0.10;
  ok (step t = `Memory_critical && !collections = 3)
    "ok, then below 12% before any collection: critical at once, and it collects (0.5 s since the last)";
  at_s 1.55; ok (step t = `Memory_critical && !collections = 3) "50 ms later, still below 12%: critical, no collection yet";
  at_s 1.6; ok (step t = `Memory_critical && !collections = 4) "100 ms after the last: the next one";
  for i = 1 to 1000 do clock := Int64.add 1_600_000_000L (Int64.mul (Int64.of_int i) 10_000_000L); ignore (step t) done;
  ok (!collections = 4 + 100) "10 s below 12%, a packet every 10 ms: one collection per 100 ms, no more";
  at_s 12.0; free := 0.40;
  ok (step t = `Ok && !collections = 104) "memory back above 25% (dropping packets let it recover): ok at once, no collection";
  (* the hardware's crash: 25% -> 34% after a collection, then a burst used
     it all up within 4 s, while the next collection was 5 s away *)
  let t = Memory_policy.create () in
  collections := 0; at_s 0.; free := 0.25; after := 0.34;
  ok (step t = `Ok && !collections = 1) "the hardware's crash: at 25%, a collection, 34% after it";
  at_s 1.0; free := 0.20; ok (step t = `Ok && !collections = 1) "1 s later, 20%: ok, the next collection 5 s after the last";
  at_s 2.0; free := 0.11; after := 0.05;
  ok (step t = `Memory_critical && !collections = 2)
    "2 s later, 11%: critical at once (packets dropped), and a collection now, not 3 s later";
  at_s 2.05; free := 0.05; ok (step t = `Memory_critical && !collections = 2) "5%, 50 ms later: critical";
  at_s 2.1; after := 0.30; ok (step t = `Ok && !collections = 3) "100 ms after: another; 30% after it: ok again";
  at_s 2.15; free := 0.08;
  ok (step t = `Memory_critical && !collections = 3)
    "8% 50 ms after a collection that left 30%: critical at once, though the next collection is not due";
  Printf.printf "SUMMARY %d passed, %d failed\n" !passes !fails;
  exit (if !fails > 0 then 1 else 0)
