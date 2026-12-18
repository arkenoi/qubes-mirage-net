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
  ok (!collections = 2) "5 s after it: the next one";
  for i = 1 to 3600 do at_s (5.0 +. float i *. 0.1); ignore (step t) done;
  ok (!collections = 2 + 72) "6 min of packets every 0.1 s, stuck at 25%: one per 5 s";
  (* critical *)
  let t = Memory_policy.create () in
  collections := 0; at_s 0.; free := 0.10; after := 0.10;
  let s = step t in
  ok (s = `Memory_critical && !collections = 1) "below 12% after a collection: critical";
  at_s 0.5; ok (step t = `Memory_critical && !collections = 1) "critical, 0.5 s later: still critical, no collection";
  at_s 1.0; after := 0.20;
  ok (step t = `Ok && !collections = 2) "critical, 1 s later: collects again; 20% after it: ok again";
  at_s 1.5; free := 0.10; after := 0.10;
  ok (step t = `Ok && !collections = 2) "ok, then below 12% within 5 s of the last collection: ok until the next one";
  at_s 6.0;
  ok (step t = `Memory_critical && !collections = 3) "... which comes 5 s after the last: critical";
  at_s 6.1; free := 0.40;
  ok (step t = `Ok && !collections = 3) "memory back above 25% (dropping packets let it recover): ok at once, no collection";
  Printf.printf "SUMMARY %d passed, %d failed\n" !passes !fails;
  exit (if !fails > 0 then 1 else 0)
