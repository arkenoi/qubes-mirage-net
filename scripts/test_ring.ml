(* New for qubes-mirage-net (run by scripts/test-ring.sh). A native check
   of the vendored shared-memory-ring's back end, as patched
   (patches/shared-memory-ring-3.2.1-indices.patch): Ring.Rpc.Back's request
   loop against the req_prod a client writes: honest use, hostile values,
   the room bound and the 32-bit wrap. Unpatched, every case from the first
   hostile one fails. *)
let failed = ref false
let set32 buf off v = Cstruct.LE.set_uint32 buf off (Int32.of_int (v land 0xffff_ffff))
let mk () =
  let buf = Cstruct.create 4096 in
  let sring = Ring.Rpc.of_buf ~buf ~idx_size:64 ~name:"t" in
  (buf, Ring.Rpc.Back.init ~sring)
let consumed t =
  let n = ref 0 in
  Ring.Rpc.Back.ack_requests t (fun _ -> incr n; if !n > 100_000 then failwith "runaway");
  !n
let check name b =
  if not b then failed := true;
  Printf.printf "%s %s\n%!" (if b then "PASS" else "FAIL") name
let taken name t expect =
  match consumed t with
  | n -> check (Printf.sprintf "%s: %d taken (want %d)" name n expect) (n = expect)
  | exception Failure _ -> check (name ^ ": over 100000 taken in one call") false
let () =
  let buf, t = mk () in
  let n = Ring.Rpc.Back.nr_ents t in
  Printf.printf "nr_ents=%d\n%!" n;
  set32 buf 0 5;
  taken "honest, 5 queued" t 5;
  taken "nothing new" t 0;
  for _ = 1 to 5 do ignore (Ring.Rpc.Back.next_res_id t) done;
  Ring.Rpc.Back.push_responses t;
  set32 buf 0 (5 + n + 1);
  taken "req_prod a ring and one ahead" t 0;
  set32 buf 0 (5 - 1);
  taken "req_prod one behind (2^32 - 1 ahead)" t 0;
  set32 buf 0 (5 + n);
  taken "a full ring queued" t n;
  set32 buf 0 (5 + n + 3);
  taken "3 more claimed with none answered (no room)" t 0;
  let buf, t = mk () in
  let near = (1 lsl 32) - 3 in
  Obj.set_field (Obj.repr t) 0 (Obj.repr near);
  Obj.set_field (Obj.repr t) 1 (Obj.repr near);
  set32 buf 8 near;
  set32 buf 0 (near + 5);
  taken "5 queued across the 32-bit wrap" t 5;
  set32 buf 0 (near + 7);
  taken "2 more after the wrap" t 2;
  if !failed then exit 1
