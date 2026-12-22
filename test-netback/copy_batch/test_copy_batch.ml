(* New for qubes-mirage-net (scripts/test-copy-batch.sh): mirage-xen's
   mirage_xen_gnttab_copy_batch (patches/mirage-xen-9.0.1-copy-batch.patch),
   the C itself, built natively against a stand-in hypercall (harness.c)
   that records what it is given and copies against grants the test
   registers. *)
type page = (char, Bigarray.int8_unsigned_elt, Bigarray.c_layout) Bigarray.Array1.t

external copy_batch : page -> int -> int array -> int -> bool -> int array -> int
  = "mirage_xen_gnttab_copy_batch_bytecode" "mirage_xen_gnttab_copy_batch"

external aligned : int -> page = "test_aligned"
external grant : int -> page -> unit = "test_grant"
external set : int -> int -> unit = "test_set"
external calls : unit -> int = "test_calls"
external last_count : unit -> int = "test_last_count"

let failed = ref 0
let passed = ref 0

let check name ok detail =
  if ok then incr passed else incr failed;
  Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") name detail

let fill (p : page) seed = for i = 0 to Bigarray.Array1.dim p - 1 do p.{i} <- Char.chr ((i + seed) land 0xff) done
let sub (p : page) off len = String.init len (fun i -> p.{off + i})
let ints a = String.concat "," (Array.to_list (Array.map string_of_int a))
let bad = -10 (* GNTST_bad_copy_arg *)
let bad_gntref = -3 (* GNTST_bad_gntref *)

let () =
  let local = aligned 4 in
  fill local 1;
  let g = Array.init 8 (fun i -> let p = aligned 1 in grant (i + 1) p; p) in
  (* three pages out, one call *)
  let ops = [| 0; 1; 0; 4096; 4096; 2; 0; 4096; 8192; 3; 100; 1000 |] and status = Array.make 3 99 in
  let c0 = calls () in
  let rc = copy_batch local 7 ops 3 true status in
  check "three copies to the peer" (rc = 0 && status = [| 0; 0; 0 |] && calls () - c0 = 1 && last_count () = 3
    && sub g.(0) 0 4096 = sub local 0 4096 && sub g.(1) 0 4096 = sub local 4096 4096
    && sub g.(2) 100 1000 = sub local 8192 1000)
    (Printf.sprintf "rc %d, status %s, %d call(s) of %d" rc (ints status) (calls () - c0) (last_count ()));
  (* the rules, per operation: each broken one refused alone, the rest
     submitted, statuses where they belong *)
  let ops =
    [| 0; 4; 0; 100; (* good *)
       10; 5; 0; 4096; (* across a local page *)
       0; 5; 4000; 200; (* past the remote page *)
       0; 5; 0; 4097; (* over a page *)
       16380; 5; 0; 100; (* past the buffer *)
       -1; 5; 0; 10; (* negative *)
       4096; 6; 50; 60 (* good *) |]
  and status = Array.make 7 99 in
  let c0 = calls () in
  let rc = copy_batch local 7 ops 7 true status in
  check "the single copy's rules, one operation at a time" (rc = 0 && status = [| 0; bad; bad; bad; bad; bad; 0 |]
    && calls () - c0 = 1 && last_count () = 2 && sub g.(3) 0 100 = sub local 0 100 && sub g.(5) 50 60 = sub local 4096 60)
    (Printf.sprintf "rc %d, status %s, %d call(s) of %d" rc (ints status) (calls () - c0) (last_count ()));
  (* Xen's own status per operation *)
  let ops = [| 0; 1; 0; 10; 0; 40; 0; 10; 0; 2; 0; 10 |] and status = Array.make 3 99 in
  let rc = copy_batch local 7 ops 3 true status in
  check "a grant Xen refuses: its own status, the others done" (rc = 0 && status = [| 0; bad_gntref; 0 |])
    (Printf.sprintf "rc %d, status %s" rc (ints status));
  set 2 0;
  let ops = [| 0; 1; 0; 10; 0; 2; 0; 10 |] and status = Array.make 2 99 in
  let rc = copy_batch local 7 ops 2 true status in
  set (-1) 0;
  check "a copy failing in the middle of a batch" (rc = 0 && status = [| 0; bad_gntref |])
    (Printf.sprintf "rc %d, status %s" rc (ints status));
  (* from the peer *)
  fill g.(7) 9;
  let into = aligned 2 in
  let ops = [| 4096 + 300; 8; 300; 500; 0; 8; 0; 4096 |] and status = Array.make 2 99 in
  let rc = copy_batch into 7 ops 2 false status in
  check "two copies from the peer" (rc = 0 && status = [| 0; 0 |] && sub into (4096 + 300) 500 = sub g.(7) 300 500
    && sub into 0 4096 = sub g.(7) 0 4096) (Printf.sprintf "rc %d, status %s" rc (ints status));
  (* the hypercall failing: every submitted copy carries its error *)
  set (-1) (-14);
  let ops = [| 0; 1; 0; 10; 10; 1; 0; 4096; 0; 2; 0; 10 |] and status = Array.make 3 99 in
  let rc = copy_batch local 7 ops 3 true status in
  set (-1) 0;
  check "the hypercall failing" (rc = -14 && status = [| -14; bad; -14 |]) (Printf.sprintf "rc %d, status %s" rc (ints status));
  (* the batch's own bounds *)
  let c0 = calls () in
  let status = Array.make 33 99 in
  let rc33 = copy_batch local 7 (Array.make (4 * 33) 0) 33 true status in
  let rc_short = copy_batch local 7 (Array.make 7 0) 2 true (Array.make 2 0) in
  let rc_st = copy_batch local 7 (Array.make 8 0) 2 true (Array.make 1 0) in
  let rc_neg = copy_batch local 7 [||] (-1) true [||] in
  let rc0 = copy_batch local 7 [||] 0 true [||] in
  check "33 operations, arrays too short, a negative count: refused, nothing submitted; none: nothing to do"
    (rc33 = bad && rc_short = bad && rc_st = bad && rc_neg = bad && rc0 = 0 && calls () = c0 && status.(0) = 99)
    (Printf.sprintf "rc %d %d %d %d %d; %d call(s)" rc33 rc_short rc_st rc_neg rc0 (calls () - c0));
  (* 32, the most *)
  let ops = Array.concat (List.init 32 (fun i -> [| i * 100; 1; i * 100; 100 |])) and status = Array.make 32 99 in
  let rc = copy_batch local 7 ops 32 true status in
  check "32 operations in one call" (rc = 0 && Array.for_all (( = ) 0) status && last_count () = 32)
    (Printf.sprintf "rc %d, %d in the call" rc (last_count ()));
  Printf.printf "SUMMARY %d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
