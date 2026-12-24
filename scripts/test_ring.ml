(* New for qubes-mirage-net (run by scripts/test-ring.sh). A native check
   of the vendored shared-memory-ring's back end, as patched
   (patches/shared-memory-ring-3.2.1-indices.patch, -take-requests.patch,
   -attach.patch), on a ring of the netback's size (256): Ring.Rpc.Back's
   request loop against the req_prod a client writes (honest use, hostile
   values, the room bound, the 32-bit wrap), a ring that another back end has
   served before, and its notification check against Xen's
   RING_PUSH_RESPONSES_AND_CHECK_NOTIFY. Every case starts from a fresh
   ring. *)
let failed = ref false
let mask = 0xffff_ffff
let set32 buf off v = Cstruct.LE.set_uint32 buf off (Int32.of_int (v land mask))
let fresh () =
  let buf = Cstruct.create 4096 in
  (* 12 bytes, a netif TX request: 256 entries, as the netback's rings *)
  let sring = Ring.Rpc.of_buf ~buf ~idx_size:12 ~name:"t" in
  (buf, Ring.Rpc.Back.init ~sring)
(* the back end's private counters, set directly to test the wrap *)
let set_private t ~rsp_prod_pvt ~req_cons =
  Obj.set_field (Obj.repr t) 0 (Obj.repr rsp_prod_pvt);
  Obj.set_field (Obj.repr t) 1 (Obj.repr req_cons)
let check name b =
  if not b then failed := true;
  Printf.printf "%s %s\n%!" (if b then "PASS" else "FAIL") name
let taken t =
  let n = ref 0 in
  match Ring.Rpc.Back.ack_requests t (fun _ -> incr n; if !n > 100_000 then raise Exit) with
  | () -> Some !n
  | exception Exit -> None
let expect name t want =
  match taken t with
  | Some n -> check (Printf.sprintf "%s: %d taken (want %d)" name n want) (n = want)
  | None -> check (name ^ ": over 100000 taken in one call") false
let answer t k =
  for _ = 1 to k do ignore (Ring.Rpc.Back.next_res_id t) done;
  Ring.Rpc.Back.push_responses t
(* Xen's macro: notify when rsp_event is in (old, new], modulo 2^32 *)
let xen_notify ~old_idx ~new_idx ~rsp_event = (new_idx - rsp_event) land mask < (new_idx - old_idx) land mask
let notify name ~old_idx ~new_idx ~rsp_event =
  let buf, t = fresh () in
  set32 buf 8 old_idx;
  set32 buf 12 rsp_event;
  set_private t ~rsp_prod_pvt:new_idx ~req_cons:new_idx;
  let got = Ring.Rpc.Back.push_responses_and_check_notify t in
  let want = xen_notify ~old_idx ~new_idx ~rsp_event in
  check (Printf.sprintf "%s: notify %b (Xen's macro: %b)" name got want) (got = want)
let () =
  (let buf, t = fresh () in
   Printf.printf "nr_ents=%d\n%!" (Ring.Rpc.Back.nr_ents t);
   set32 buf 0 5;
   expect "honest, 5 queued" t 5;
   expect "nothing new" t 0);
  (let buf, t = fresh () in
   set32 buf 0 257;
   expect "req_prod a ring and one ahead" t 0);
  (let buf, t = fresh () in
   set32 buf 0 (-1);
   expect "req_prod one behind (2^32 - 1 ahead)" t 0);
  (let buf, t = fresh () in
   set32 buf 0 256;
   expect "a full ring queued" t 256;
   set32 buf 0 259;
   expect "3 more claimed with none answered (no room)" t 0;
   answer t 3;
   expect "the 3 taken once 3 are answered" t 3);
  (let buf, t = fresh () in
   let near = (1 lsl 32) - 3 in
   set_private t ~rsp_prod_pvt:near ~req_cons:near;
   set32 buf 8 near;
   set32 buf 0 (near + 5);
   expect "5 queued across the 32-bit wrap" t 5;
   set32 buf 0 (near + 7);
   expect "2 more after the wrap" t 2);
  (* take_requests (patches/shared-memory-ring-3.2.1-take-requests.patch):
     the same requests and bounds as ack_requests, req_event untouched *)
  (let buf, t = fresh () in
   let req_event () = Int32.to_int (Cstruct.LE.get_uint32 buf 4) land mask in
   set32 buf 4 1;
   set32 buf 0 5;
   let n = ref 0 in
   Ring.Rpc.Back.take_requests t (fun _ -> incr n);
   check (Printf.sprintf "take_requests: 5 queued, %d taken, req_event %d (left at 1)" !n (req_event ())) (!n = 5 && req_event () = 1);
   set32 buf 0 (5 + 257);
   n := 0;
   Ring.Rpc.Back.take_requests t (fun _ -> incr n);
   check (Printf.sprintf "take_requests: req_prod a ring and one ahead, %d taken" !n) (!n = 0);
   set32 buf 0 7;
   expect "ack_requests after take_requests: the 2 new ones" t 2;
   check (Printf.sprintf "ack_requests arms req_event at req_cons + 1 (%d)" (req_event ())) (req_event () = 8));
  (* init (patches/shared-memory-ring-3.2.1-attach.patch): 10 requests, 6 of
     them answered by the back end before *)
  List.iter
    (fun start ->
      let at n = (start + n) land mask in
      let name = Printf.sprintf "a ring served before, from %d" start in
      let buf, _ = fresh () in
      set32 buf 0 (at 10);
      set32 buf 8 (at 6);
      let t = Ring.Rpc.Back.init ~sring:(Ring.Rpc.of_buf_no_init ~buf ~idx_size:12 ~name:"t") in
      expect (name ^ ", what was not answered") t 4;
      let slot = Ring.Rpc.Back.next_res_id t in
      Ring.Rpc.Back.push_responses t;
      let rsp_prod = Int32.to_int (Cstruct.LE.get_uint32 buf 8) land mask in
      check (Printf.sprintf "%s: the next answer is in slot %d, rsp_prod %d" name (slot land 255) rsp_prod)
        (slot land 255 = at 6 land 255 && rsp_prod = at 7);
      set32 buf 0 (at 13);
      expect (name ^ ", 3 more") t 3)
    [ 0; 1000; mask - 7 ];
  (let buf, _ = fresh () in
   set32 buf 0 5;
   set32 buf 8 0x7fff_0000;
   let t = Ring.Rpc.Back.init ~sring:(Ring.Rpc.of_buf_no_init ~buf ~idx_size:12 ~name:"t") in
   expect "a rsp_prod that its client made up" t 0);
  notify "rsp_event inside (old, new]" ~old_idx:0 ~new_idx:5 ~rsp_event:3;
  notify "rsp_event ahead of new" ~old_idx:0 ~new_idx:1 ~rsp_event:10;
  notify "rsp_event just past the wrap" ~old_idx:((1 lsl 32) - 2) ~new_idx:((1 lsl 32) + 1) ~rsp_event:1;
  if !failed then exit 1
