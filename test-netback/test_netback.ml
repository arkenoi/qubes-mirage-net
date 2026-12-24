(* New for qubes-mirage-net: the vendored netback (mirage-net-xen 2.1.9 as
   patched, lib/netif.ml and the rest of its library) run natively, with
   xen_os.ml standing in for mirage-xen and the test playing the client's
   netfront: it writes TX requests into the shared ring the way a frontend
   does, grants its data pages (a table the stand-in's grant copy reads), and
   reads the responses back. Checks:
   - honest traffic (one-slot, three-slot and GSO packets): delivered whole,
     every request answered once with its own id, a NULL for each extra
     slot and nothing else, the ring's slots all back;
   - what a malformed or failing request leaves (audit R4,
     patches/mirage-net-xen-2.1.9-unanswered.patch): every request taken is
     answered, so the ring keeps its 256 slots and goes on carrying traffic,
     and each case is counted (Netif.tx_faults);
   - a close, and a cancel of the listener, while a callback sleeps
     (audit clients-3, patches/mirage-net-xen-2.1.9-close.patch): nothing
     written to the rings after the close (also at the end of a batch, with
     a NULL owed), the cancel ends the listener after answering the rest of
     the batch, and a listen after it answers no honest request NULL;
   - what qubes-mirage-firewall's netfront writes for its netvm
     (data/fwnet-tx.cap), slot by slot as it stood in its ring: delivered
     whole, with the segment sizes of its descriptors, and answered.
   Run by scripts/test-netback.sh, with the capture's path. *)
open Lwt.Infix
module B = Netif.Make (Fake_conf)

let passed = ref 0
let failed = ref 0

(* log lines at info and above, see [main]'s reporter *)
let lines = ref 0

let check ok what detail =
  if ok then incr passed else incr failed;
  Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") what detail

let settle () = Lwt_unix.sleep 0.02

(* ---- the client's side ---- *)

let next_gref = ref 1

let fresh_gref () =
  incr next_gref;
  !next_gref

type peer = {
  tx : (TX.Response.t, int) Ring.Rpc.Front.t;
  tx_page : Io_page.t;
  rx_page : Io_page.t;
  mutable next_id : int;
}

let nr_ents p = Ring.Rpc.Front.nr_ents p.tx
let free_slots p = Ring.Rpc.Front.get_free_requests p.tx

let new_peer () =
  let tx_gref = fresh_gref () and rx_gref = fresh_gref () in
  let tx_page = Io_page.get 1 and rx_page = Io_page.get 1 in
  Hashtbl.replace Xen_os.Xen.peer_pages tx_gref tx_page;
  Hashtbl.replace Xen_os.Xen.peer_pages rx_gref rx_page;
  let tx_sring = Ring.Rpc.of_buf ~buf:(Io_page.to_cstruct tx_page) ~idx_size:TX.total_size ~name:"test.TX" in
  let _rx_sring = Ring.Rpc.of_buf ~buf:(Io_page.to_cstruct rx_page) ~idx_size:RX.total_size ~name:"test.RX" in
  Fake_conf.frontend :=
    Some
      { S.tx_ring_ref = Int32.of_int tx_gref; rx_ring_ref = Int32.of_int rx_gref; event_channel = "5";
        feature_requests = { Features.supported with gso_tcpv4 = true } };
  let closing, close = Lwt.wait () in
  Fake_conf.closing := closing;
  Fake_conf.close := close;
  { tx = Ring.Rpc.Front.init ~sring:tx_sring; tx_page; rx_page; next_id = 0 }

let new_id p =
  let id = p.next_id in
  p.next_id <- (p.next_id + 1) land 0xff;
  id

(* A page of the client's holding [data] at [offset], granted. *)
let grant_data ~offset data =
  let g = fresh_gref () in
  let page = Io_page.get 1 in
  Cstruct.blit_from_string data 0 (Io_page.to_cstruct page) offset (String.length data);
  Hashtbl.replace Xen_os.Xen.peer_pages g page;
  g

type slot =
  | Req of TX.Request.t
  | Extra of Extra.t
  | Raw of (Cstruct.t -> unit)

let post p slots =
  List.iter
    (fun s ->
      let slot = Ring.Rpc.Front.slot p.tx (Ring.Rpc.Front.next_req_id p.tx) in
      match s with Req r -> TX.Request.write r slot | Extra e -> Extra.write e slot | Raw f -> f slot)
    slots;
  ignore (Ring.Rpc.Front.push_requests_and_check_notify p.tx)

let push p slots =
  post p slots;
  Xen_os.Activations.kick ()

let payload n seed = String.init n (fun i -> Char.chr ((i * 7 + seed) land 0xff))

(* A packet of [data] in fragments of [sizes] (summing to its length), each
   at offset 64 of its own page, with an optional GSO descriptor. Returns
   the slots and the request ids, in ring order. *)
let packet ?gso ?(fail = []) ?(size_delta = 0) p data sizes =
  let n = List.length sizes in
  let off = ref 0 in
  let ids = ref [] in
  let slots =
    List.concat
      (List.mapi
         (fun i size ->
           let chunk = String.sub data !off size in
           off := !off + size;
           let gref = grant_data ~offset:64 chunk in
           if List.mem i fail then begin
             let f = !Xen_os.Xen.fail_copy in
             Xen_os.Xen.fail_copy := fun g -> g = gref || f g
           end;
           let id = new_id p in
           ids := id :: !ids;
           let flags =
             Flags.(
               (if i < n - 1 then more_data else empty)
               ++ if i = 0 && gso <> None then extra_info else empty)
           in
           let size = if i = 0 then String.length data + size_delta else size in
           let req = Req { TX.Request.gref = Int32.of_int gref; offset = 64; flags; id; size; extras = [] } in
           match (i, gso) with
           | 0, Some mss ->
               [ req;
                 Extra
                   { Extra.typ = Extra.type_gso; flags = 0; gso_size = mss; gso_type = Extra.gso_type_tcpv4;
                     gso_pad = 0 } ]
           | _ -> [ req ])
         sizes)
  in
  (slots, List.rev !ids)

let responses p =
  let acc = ref [] in
  Ring.Rpc.Front.ack_responses p.tx (fun slot -> acc := TX.Response.read slot :: !acc);
  List.rev !acc

let status_name = function
  | TX.Response.OKAY -> "OKAY"
  | ERROR -> "ERROR"
  | NULL -> "NULL"
  | DROPPED -> "DROPPED"

let summary rs =
  String.concat " " (List.map (fun r -> Printf.sprintf "%d:%s" r.TX.Response.id (status_name r.TX.Response.status)) rs)

(* The responses other than NULL, as (id, status), sorted; and the NULLs. *)
let split rs =
  let nulls = List.length (List.filter (fun r -> r.TX.Response.status = TX.Response.NULL) rs) in
  let others =
    List.sort compare
      (List.filter_map
         (fun r -> if r.TX.Response.status = TX.Response.NULL then None else Some (r.TX.Response.id, r.TX.Response.status))
         rs)
  in
  (others, nulls)

let faults () = Netif.tx_faults ()

(* In ring order, each NULL right after the response to the first request of
   a packet with an extra slot ([firsts]), as Linux's netback writes them
   and Windows' xenvif asserts (checked builds). *)
let nulls_follow firsts rs =
  let rec go prev = function
    | [] -> true
    | r :: rest ->
        (r.TX.Response.status <> TX.Response.NULL
         || match prev with Some p -> p.TX.Response.status <> TX.Response.NULL && List.mem p.TX.Response.id firsts | None -> false)
        && go (Some r) rest
  in
  go None rs

(* ---- a backend device and its listener ---- *)

type dev = {
  peer : peer;
  received : (string * int option) list ref;
  listener : (unit, B.error) result Lwt.t;
  backend : B.t;
}

let device ?(hold = fun _ -> Lwt.return_unit) ?accept ?(accept_gso = true) n =
  let peer = new_peer () in
  B.make_backend ~accept_gso ~domid:7 ~device_id:n () >>= fun backend ->
  let received = ref [] in
  let listener =
    B.listen_gso ?accept backend ~header_size:14 (fun data gso ->
        received := (Cstruct.to_string data, gso) :: !received;
        hold (List.length !received))
  in
  Lwt.return { peer; received; listener; backend }

let got d = List.rev !(d.received)

(* ---- cases ---- *)

let honest () =
  device 1 >>= fun d ->
  let p = d.peer in
  let f0 = faults () in
  let sent = ref [] and want = ref [] and extras = ref 0 and firsts = ref [] in
  for k = 0 to 29 do
    let kind = k mod 3 in
    let data, sizes, gso =
      match kind with
      | 0 -> (payload 100 k, [ 100 ], None)
      | 1 -> (payload 3000 k, [ 1000; 1500; 500 ], None)
      | _ -> (payload 2900 k, [ 1450; 1450 ], Some 1448)
    in
    let slots, ids = packet ?gso p data sizes in
    if gso <> None then begin incr extras; firsts := List.hd ids :: !firsts end;
    sent := (data, gso) :: !sent;
    want := List.map (fun id -> (id, TX.Response.OKAY)) ids @ !want;
    push p slots
  done;
  settle () >>= fun () ->
  let rs = responses p in
  let others, nulls = split rs in
  check (got d = List.rev !sent) "honest traffic delivered"
    (Printf.sprintf "%d of 30 packets, in order, payloads and GSO sizes as sent" (List.length (got d)));
  check
    (others = List.sort compare !want && nulls = !extras)
    "honest traffic: each request answered once, OKAY, with its own id; a NULL per extra slot and no other"
    (Printf.sprintf "%d answers, %d NULL (%d extra slots)" (List.length others) nulls !extras);
  check (nulls_follow !firsts rs) "honest traffic: each NULL right after its packet's first response"
    (summary (List.filteri (fun i _ -> i < 12) rs) ^ " ...");
  check (faults () = f0) "honest traffic counts no fault"
    (let a, b = faults () in Printf.sprintf "tx_faults=(%d,%d)" a b);
  check (free_slots p = nr_ents p) "honest traffic: every slot back" (Printf.sprintf "%d of %d free" (free_slots p) (nr_ents p));
  Lwt.return_unit

(* A request whose offset is past the page does not parse: before the
   patch nothing answered it. *)
let bad_offset () =
  device 2 >>= fun d ->
  let p = d.peer in
  let n0, u0 = faults () in
  let s1, ids1 = packet p (payload 200 1) [ 200 ] in
  let bad_id = new_id p in
  let bad =
    Req { TX.Request.gref = Int32.of_int (grant_data ~offset:0 "x"); offset = 5000; flags = Flags.empty; id = bad_id;
          size = 1; extras = [] }
  in
  let s2, ids2 = packet p (payload 300 2) [ 300 ] in
  push p (s1 @ [ bad ] @ s2);
  settle () >>= fun () ->
  let rs = responses p in
  let others, nulls = split rs in
  let n1, u1 = faults () in
  check
    (List.length (got d) = 2 && others = List.sort compare (List.map (fun id -> (id, TX.Response.OKAY)) (ids1 @ ids2))
     && nulls = 1 && n1 - n0 = 1 && u1 = u0)
    "a request that does not parse (offset past the page) is answered NULL and counted; the packets around it go through"
    (Printf.sprintf "delivered %d of 2; responses %s; tx_faults +%d,+%d" (List.length (got d)) (summary rs) (n1 - n0) (u1 - u0));
  check (free_slots p = nr_ents p) "after it, every slot back" (Printf.sprintf "%d of %d free" (free_slots p) (nr_ents p));
  Lwt.return_unit

(* A grant copy that fails in the middle of a three-fragment GSO packet:
   before the patch the third fragment and the extra slot went unanswered. *)
let failed_copy () =
  device 3 >>= fun d ->
  let p = d.peer in
  let n0, u0 = faults () in
  let slots, ids = packet ~gso:1448 ~fail:[ 1 ] p (payload 3000 3) [ 1000; 1000; 1000 ] in
  let s2, ids2 = packet p (payload 400 4) [ 400 ] in
  push p (slots @ s2);
  settle () >>= fun () ->
  Xen_os.Xen.fail_copy := (fun _ -> false);
  let rs = responses p in
  let others, nulls = split rs in
  let n1, u1 = faults () in
  let want =
    List.sort compare
      (List.mapi (fun i id -> (id, if i = 1 then TX.Response.ERROR else TX.Response.OKAY)) ids
       @ List.map (fun id -> (id, TX.Response.OKAY)) ids2)
  in
  check
    (others = want && nulls = 1 && nulls_follow [ List.hd ids ] rs && List.map fst (got d) = [ payload 400 4 ]
     && u1 - u0 = 1 && n1 = n0)
    "a fragment whose grant copy fails: every fragment of the packet answered with its own id (ERROR for that one), its extra slot NULL right after the first, the packet dropped and counted; the next one goes through"
    (Printf.sprintf "responses %s; delivered %d; tx_faults +%d,+%d" (summary rs) (List.length (got d)) (n1 - n0) (u1 - u0));
  check (free_slots p = nr_ents p) "after it, every slot back" (Printf.sprintf "%d of %d free" (free_slots p) (nr_ents p));
  Lwt.return_unit

(* The first fragment of a GSO packet whose grant copy fails: its extra
   slot's NULL must still come right after that fragment's (ERROR)
   response. *)
let first_fails () =
  device 9 >>= fun d ->
  let p = d.peer in
  let n0, u0 = faults () in
  let slots, ids = packet ~gso:1448 ~fail:[ 0 ] p (payload 3000 12) [ 1000; 1000; 1000 ] in
  let s2, ids2 = packet p (payload 400 13) [ 400 ] in
  push p (slots @ s2);
  settle () >>= fun () ->
  Xen_os.Xen.fail_copy := (fun _ -> false);
  let rs = responses p in
  let n1, u1 = faults () in
  let want =
    List.mapi (fun i id -> { TX.Response.id; status = (if i = 0 then TX.Response.ERROR else TX.Response.OKAY) }) ids
    @ List.map (fun id -> { TX.Response.id; status = TX.Response.OKAY }) ids2
  in
  let want = match want with first :: rest -> first :: { TX.Response.id = 0; status = TX.Response.NULL } :: rest | [] -> [] in
  check
    (rs = want && List.map fst (got d) = [ payload 400 13 ] && u1 - u0 = 1 && n1 = n0 && free_slots p = nr_ents p)
    "the first fragment's grant copy fails: its ERROR, then its extra slot's NULL, then the other fragments, in ring order; the packet dropped and counted"
    (Printf.sprintf "responses %s; delivered %d; tx_faults +%d,+%d; %d of %d free" (summary rs) (List.length (got d))
       (n1 - n0) (u1 - u0) (free_slots p) (nr_ents p));
  Lwt.return_unit

(* Frames for which there is no memory: nothing is copied for them, and
   their requests are answered as Linux's netback answers them then. *)
let not_accepted () =
  let accepts = ref false in
  device ~accept:(fun () -> !accepts) 10 >>= fun d ->
  let p = d.peer in
  let f0 = faults () and c0 = !Xen_os.Xen.copies in
  let error id = { TX.Response.id; status = TX.Response.ERROR } in
  let want = ref [] in
  for k = 1 to 50 do
    let s1, ids1 = packet p (payload 200 k) [ 200 ] in
    let s2, ids2 = packet ~gso:1448 p (payload 3000 k) [ 1000; 1000; 1000 ] in
    let null = { TX.Response.id = 0; status = TX.Response.NULL } in
    want := !want @ List.map error ids1 @ (error (List.hd ids2) :: null :: List.map error (List.tl ids2));
    push p (s1 @ s2)
  done;
  settle () >>= fun () ->
  let rs = responses p in
  check
    (rs = !want && got d = [] && !Xen_os.Xen.copies = c0 && faults () = f0 && free_slots p = nr_ents p)
    "100 frames there is no memory for: nothing copied, each request answered ERROR with its own id, an extra slot NULL right after the first"
    (Printf.sprintf "%d answers, %s ...; delivered %d, %d copies; %d of %d free" (List.length rs)
       (summary (List.filteri (fun i _ -> i < 5) rs)) (List.length (got d)) (!Xen_os.Xen.copies - c0) (free_slots p) (nr_ents p));
  accepts := true;
  let s, ids = packet ~gso:1448 p (payload 3000 7) [ 1500; 1500 ] in
  push p s;
  settle () >>= fun () ->
  let others, nulls = split (responses p) in
  check
    (got d = [ (payload 3000 7, Some 1448) ] && others = List.sort compare (List.map (fun id -> (id, TX.Response.OKAY)) ids) && nulls = 1)
    "and once there is memory again they are delivered" (Printf.sprintf "%d delivered" (List.length (got d)));
  Lwt.return_unit

(* A GSO packet whose sizes do not add up is dropped as malformed: ERROR for
   its requests, and before the patch nothing for its extra slot. *)
let bad_sizes () =
  device 4 >>= fun d ->
  let p = d.peer in
  let n0, u0 = faults () in
  let slots, ids = packet ~gso:1448 ~size_delta:(-1500) p (payload 2000 5) [ 1000; 1000 ] in
  push p slots;
  settle () >>= fun () ->
  let rs = responses p in
  let others, nulls = split rs in
  let n1, u1 = faults () in
  check
    (others = List.sort compare (List.map (fun id -> (id, TX.Response.ERROR)) ids) && nulls = 1 && n1 - n0 = 1
     && u1 = u0 && got d = [])
    "a GSO packet whose sizes do not add up: ERROR for its requests, its extra slot answered NULL and counted"
    (Printf.sprintf "responses %s; tx_faults +%d,+%d" (summary rs) (n1 - n0) (u1 - u0));
  check (free_slots p = nr_ents p) "after it, every slot back" (Printf.sprintf "%d of %d free" (free_slots p) (nr_ents p));
  Lwt.return_unit

(* 300 requests that do not parse, ten a batch, then a packet: before the
   patch the ring had lost all its slots after 256. *)
let many_bad () =
  device 5 >>= fun d ->
  let p = d.peer in
  let n0, _ = faults () in
  let rec batches k =
    if k = 30 then Lwt.return_unit
    else begin
      (* a frontend sends no more than it has slots for *)
      let n = min 10 (free_slots p) in
      if n > 0 then
        push p
          (List.init n (fun _ ->
               Req { TX.Request.gref = 0l; offset = 4097; flags = Flags.empty; id = new_id p; size = 1; extras = [] }));
      settle () >>= fun () ->
      ignore (responses p);
      batches (k + 1)
    end
  in
  batches 0 >>= fun () ->
  let slots, _ = packet p (payload 500 6) [ 500 ] in
  if free_slots p >= List.length slots then push p slots;
  settle () >>= fun () ->
  ignore (responses p);
  let n1, _ = faults () in
  check
    (got d = [ (payload 500 6, None) ] && free_slots p = nr_ents p && n1 - n0 = 300)
    "300 requests that do not parse, then a packet: the ring keeps its slots and the packet goes through"
    (Printf.sprintf "delivered %d; %d of %d free; answered NULL +%d" (List.length (got d)) (free_slots p) (nr_ents p) (n1 - n0));
  Lwt.return_unit

let page_bytes page = Cstruct.to_string (Io_page.to_cstruct page)

(* The client closes while the callback sleeps on the first of three
   packets: nothing may be written to its rings after the teardown. *)
let close_while_held () =
  let release, wake = Lwt.wait () in
  device ~hold:(fun n -> if n = 1 then release else Lwt.return_unit) 6 >>= fun d ->
  let p = d.peer in
  let unmapped0 = !Xen_os.Xen.unmapped in
  let s1, _ = packet p (payload 100 7) [ 100 ] in
  let s2, _ = packet p (payload 100 8) [ 100 ] in
  let s3, _ = packet p (payload 100 9) [ 100 ] in
  push p (s1 @ s2 @ s3);
  settle () >>= fun () ->
  Lwt.wakeup !Fake_conf.close ();
  settle () >>= fun () ->
  let tx0 = page_bytes p.tx_page and rx0 = page_bytes p.rx_page in
  Lwt.wakeup wake ();
  settle () >>= fun () ->
  let state = match Lwt.state d.listener with Lwt.Return (Ok ()) -> "returned Ok" | Lwt.Return (Error _) -> "returned an error" | Lwt.Fail e -> "failed: " ^ Printexc.to_string e | Lwt.Sleep -> "still running" in
  check
    (page_bytes p.tx_page = tx0 && page_bytes p.rx_page = rx0 && List.length (got d) = 1
     && !Xen_os.Xen.unmapped - unmapped0 = 2 && state = "returned Ok")
    "the client closes while a callback sleeps: nothing written to its rings after the teardown, the next frames not handled, the listener ends"
    (Printf.sprintf "TX ring %s, RX ring %s after the close; %d handled; %d rings unmapped; listener %s"
       (if page_bytes p.tx_page = tx0 then "unchanged" else "WRITTEN")
       (if page_bytes p.rx_page = rx0 then "unchanged" else "WRITTEN")
       (List.length (got d)) (!Xen_os.Xen.unmapped - unmapped0) state);
  Lwt.return_unit

(* The client closes while the callback sleeps on the LAST packet of a batch
   with a request that does not parse in it: nothing is left to handle, so
   only the check at the end of the batch stops the NULL owed for that
   request (and the push) from reaching the unmapped rings. *)
let close_at_batch_end () =
  let release, wake = Lwt.wait () in
  device ~hold:(fun n -> if n = 2 then release else Lwt.return_unit) 8 >>= fun d ->
  let p = d.peer in
  let s1, _ = packet p (payload 100 14) [ 100 ] in
  let bad =
    Req { TX.Request.gref = 0l; offset = 4097; flags = Flags.empty; id = new_id p; size = 1; extras = [] }
  in
  let s2, _ = packet p (payload 100 15) [ 100 ] in
  push p (s1 @ [ bad ] @ s2);
  settle () >>= fun () ->
  Lwt.wakeup !Fake_conf.close ();
  settle () >>= fun () ->
  let tx0 = page_bytes p.tx_page and rx0 = page_bytes p.rx_page in
  Lwt.wakeup wake ();
  settle () >>= fun () ->
  let state = match Lwt.state d.listener with Lwt.Return (Ok ()) -> "returned Ok" | Lwt.Return (Error _) -> "returned an error" | Lwt.Fail e -> "failed: " ^ Printexc.to_string e | Lwt.Sleep -> "still running" in
  check
    (page_bytes p.tx_page = tx0 && page_bytes p.rx_page = rx0 && List.length (got d) = 2 && state = "returned Ok")
    "the client closes while the callback sleeps on a batch's last packet: the NULL owed for a bad request in it is not written after the teardown, the listener ends"
    (Printf.sprintf "TX ring %s, RX ring %s after the close; %d handled; listener %s"
       (if page_bytes p.tx_page = tx0 then "unchanged" else "WRITTEN")
       (if page_bytes p.rx_page = rx0 then "unchanged" else "WRITTEN")
       (List.length (got d)) state);
  Lwt.return_unit

(* The listener is cancelled (as a caller's Lwt.pick does) while the
   callback sleeps: before the patch the netback swallowed the cancel and
   went on. *)
let cancel_while_held () =
  device ~hold:(fun n -> if n = 1 then fst (Lwt.task ()) else Lwt.return_unit) 7 >>= fun d ->
  let p = d.peer in
  let s1, ids1 = packet p (payload 100 10) [ 100 ] in
  let s2, ids2 = packet p (payload 100 11) [ 100 ] in
  push p (s1 @ s2);
  settle () >>= fun () ->
  Lwt.cancel d.listener;
  settle () >>= fun () ->
  let state = match Lwt.state d.listener with Lwt.Fail Lwt.Canceled -> "ended: Canceled" | Lwt.Fail e -> "failed: " ^ Printexc.to_string e | Lwt.Return _ -> "returned" | Lwt.Sleep -> "still running" in
  check
    (state = "ended: Canceled" && List.length (got d) = 1)
    "the listener cancelled while a callback sleeps: it ends with Canceled, the next frame not handled"
    (Printf.sprintf "listener %s; %d handled" state (List.length (got d)));
  (* The rest of the batch answered with its own ids and pushed: the client
     sees every answer and has every slot back. *)
  let rs = responses p in
  let others, nulls = split rs in
  check
    (others = List.sort compare [ (List.hd ids1, TX.Response.OKAY); (List.hd ids2, TX.Response.ERROR) ] && nulls = 0
     && free_slots p = nr_ents p)
    "after the cancel the client has an answer for each request, with its own id (ERROR for the frame not handled), pushed"
    (Printf.sprintf "responses %s; %d of %d free" (summary rs) (free_slots p) (nr_ents p));
  (* Listened to again: nothing is owed from the cancelled listen, so no
     honest request is answered NULL. *)
  let n0, u0 = faults () in
  let again = ref [] in
  let l2 =
    B.listen_gso d.backend ~header_size:14 (fun data _ ->
        again := Cstruct.to_string data :: !again;
        Lwt.return_unit)
  in
  let s3, ids3 = packet p (payload 100 16) [ 100 ] in
  push p s3;
  settle () >>= fun () ->
  let rs = responses p in
  let n1, u1 = faults () in
  check
    (List.map (fun r -> (r.TX.Response.id, r.TX.Response.status)) rs = [ (List.hd ids3, TX.Response.OKAY) ]
     && !again = [ payload 100 16 ] && n1 = n0 && u1 = u0)
    "listened to again after the cancel: the next frame delivered and answered OKAY, nothing answered NULL"
    (Printf.sprintf "responses %s; delivered %d; tx_faults +%d,+%d" (summary rs) (List.length !again) (n1 - n0) (u1 - u0));
  Lwt.cancel l2;
  Lwt.return_unit

(* ---- the receive side: frames the netback writes to the client ---- *)

let rx_peer d = Rx_peer.create ~page:d.peer.rx_page
let state_name w =
  match Lwt.state w with
  | Lwt.Sleep -> "still waiting"
  | Lwt.Return (Ok ()) -> "written"
  | Lwt.Return (Error e) -> Fmt.str "error %a" B.pp_error e
  | Lwt.Fail e -> "failed: " ^ Printexc.to_string e

(* A writer waits for the client's receive requests while the listen loop
   is busy; the client posts one, the listen loop banks it before the
   client looks at req_event, and the client then decides on its event by
   ring.h's rule. The interleaving a vCPU preemption between the client's
   store of req_prod and its load of req_event gives, made deterministic
   by a callback that sleeps. *)
let rx_refill_race () =
  let release, wake = Lwt.wait () in
  device ~hold:(fun _ -> release) 30 >>= fun d ->
  let p = d.peer in
  let rx = rx_peer d in
  let frame = payload 60 21 in
  let w = B.write d.backend ~size:60 (fun b -> Cstruct.blit_from_string frame 0 b 0 60; 60) in
  settle () >>= fun () ->
  let parked = Lwt.is_sleeping w in
  (* a frame from the client: the listen loop runs its callback, which
     sleeps; the event wakes the writer too, which finds nothing, arms
     req_event and waits again *)
  let s1, _ = packet p (payload 100 20) [ 100 ] in
  push p s1;
  settle () >>= fun () ->
  let held = List.length (got d) = 1 in
  Rx_peer.write_requests rx ~fresh_gref 1;
  let old = Rx_peer.store rx in
  (* the listen loop ends its batch and banks the request *)
  Lwt.wakeup wake ();
  settle () >>= fun () ->
  let woken_by_bank = not (Lwt.is_sleeping w) in
  let notify = Rx_peer.decide rx ~old in
  if notify then Xen_os.Activations.kick ();
  settle () >>= fun () ->
  check (parked && held && woken_by_bank) "a writer waiting for receive requests is woken when the listen loop banks them"
    (Printf.sprintf "writer parked first: %b; callback held: %b; writer after the bank, before any event: %s" parked held
       (if woken_by_bank then "woken" else "still waiting"));
  check notify "the request the listen loop banked leaves req_event where the writer armed it: the client's ring.h check notifies"
    (Printf.sprintf "req_prod %d (was %d), req_event %d: notify %b" (Rx_peer.req_prod rx) old (Rx_peer.req_event rx) notify);
  let fs = Rx_peer.frames rx in
  check
    (state_name w = "written" && List.map (fun f -> f.Rx_peer.data) fs = [ frame ])
    "the write completes, the frame reaches the client"
    (Printf.sprintf "write %s; %d frame(s) at the client" (state_name w) (List.length fs));
  Lwt.return_unit

(* A writer waits for receive requests from a client that then closes: it
   ends at once, with no event on the port. *)
let rx_close_wakes () =
  device 31 >>= fun d ->
  let w = B.write d.backend ~size:60 (fun b -> Cstruct.memset b 0x33; 60) in
  settle () >>= fun () ->
  let parked = Lwt.is_sleeping w in
  Lwt.wakeup !Fake_conf.close ();
  settle () >>= fun () ->
  check
    (parked && state_name w = "error network device is disconnected")
    "a writer waiting for a client's receive requests ends when the client closes, without an event"
    (Printf.sprintf "parked first: %b; after the close: %s" parked (state_name w));
  Lwt.return_unit

(* The grant copies of a frame go to Xen in one hypercall (patches
   mirage-xen-9.0.1-copy-batch and mirage-net-xen-2.1.9-copy-batch), each
   answered by its own status *)
let batched_copies () =
  device 32 >>= fun d ->
  let p = d.peer in
  let rx = rx_peer d in
  Rx_peer.post rx ~fresh_gref ~kick:Xen_os.Activations.kick 32;
  settle () >>= fun () ->
  let frame = payload 10000 30 in
  let c0 = !Xen_os.Xen.copies and h0 = !Xen_os.Xen.hypercalls in
  B.write d.backend ~size:10000 (fun b -> Cstruct.blit_from_string frame 0 b 0 10000; 10000) >>= fun r1 ->
  let c1 = !Xen_os.Xen.copies and h1 = !Xen_os.Xen.hypercalls in
  let fs = Rx_peer.frames rx in
  check
    (r1 = Ok () && c1 - c0 = 3 && h1 - h0 = 1
     && List.map (fun f -> (f.Rx_peer.data, f.Rx_peer.slots, f.Rx_peer.error)) fs = [ (frame, 3, false) ])
    "a frame of three pages to the client: three copies in one hypercall, the frame whole"
    (Printf.sprintf "%d copies, %d hypercalls; %d frame(s)" (c1 - c0) (h1 - h0) (List.length fs));
  (* the second page's copy fails: its slot answered ERROR, the others
     OKAY, in order; the next frame goes through *)
  let bad = Rx_peer.nth_gref rx 1 in
  Xen_os.Xen.fail_copy := (fun g -> g = bad);
  B.write d.backend ~size:10000 (fun b -> Cstruct.blit_from_string frame 0 b 0 10000; 10000) >>= fun _ ->
  Xen_os.Xen.fail_copy := (fun _ -> false);
  B.write d.backend ~size:200 (fun b -> Cstruct.blit_from_string frame 0 b 0 200; 200) >>= fun _ ->
  let fs = Rx_peer.frames rx in
  check
    (List.map (fun f -> (f.Rx_peer.slots, f.Rx_peer.error)) fs = [ (3, true); (1, false) ]
     && (List.nth fs 1).Rx_peer.data = String.sub frame 0 200 && rx.Rx_peer.id_mismatches = 0)
    "a failed copy in the middle of a frame: that slot answered with an error, the frame's other slots answered, the next frame whole"
    (String.concat "; " (List.map (fun f -> Printf.sprintf "%d slots, error %b" f.Rx_peer.slots f.Rx_peer.error) fs));
  (* from the client: a packet in two slots (a frame that crossed a page in
     its memory) is read in one hypercall *)
  let h0 = !Xen_os.Xen.hypercalls in
  let slots, ids = packet p (payload 1500 31) [ 1000; 500 ] in
  push p slots;
  settle () >>= fun () ->
  let h1 = !Xen_os.Xen.hypercalls in
  let rs = responses p in
  check
    (h1 - h0 = 1 && List.map (fun r -> (r.TX.Response.id, r.TX.Response.status)) rs = List.map (fun i -> (i, TX.Response.OKAY)) ids
     && List.mem (payload 1500 31, None) (got d))
    "a client's packet in two slots: read in one hypercall, both answered OKAY, delivered whole"
    (Printf.sprintf "%d hypercalls; responses %s" (h1 - h0) (summary rs));
  Lwt.return_unit

(* A frame to a client that has posted receive requests goes out at once,
   without Lwt (patches/mirage-net-xen-2.1.9-write-now.patch), as the
   slow path writes it; one that comes while another waits for requests
   goes after it *)
let write_now () =
  device 33 >>= fun d ->
  let rx = rx_peer d in
  Rx_peer.post rx ~fresh_gref ~kick:Xen_os.Activations.kick 4;
  settle () >>= fun () ->
  let frame = payload 1500 40 in
  let w = B.write d.backend ~size:1500 (fun b -> Cstruct.blit_from_string frame 0 b 0 1500; 1500) in
  let at_once = Lwt.state w = Lwt.Return (Ok ()) in
  let fs = Rx_peer.frames rx in
  check
    (at_once
     && List.map (fun f -> (f.Rx_peer.data, f.Rx_peer.slots, f.Rx_peer.flags, f.Rx_peer.error)) fs
        = [ (frame, 1, Flags.to_int Flags.rx_data_validated, false) ])
    "a frame for a client with a request posted: written before the write returns, data_validated, whole"
    (Printf.sprintf "write %s at once; %s" (if at_once then "done" else "NOT done")
       (String.concat "; " (List.map (fun f -> Printf.sprintf "%d bytes, flags %#x" (String.length f.Rx_peer.data) f.Rx_peer.flags) fs)));
  (* use up the rest; a writer then waits; a second frame must not
     overtake it *)
  ignore (Rx_peer.frames rx);
  let rest = Rx_peer.outstanding rx in
  let fill k b = Cstruct.blit_from_string (payload 100 k) 0 b 0 100; 100 in
  Lwt_list.iter_s (fun k -> B.write d.backend ~size:100 (fill k) >|= ignore) (List.init rest (fun k -> 50 + k)) >>= fun () ->
  ignore (Rx_peer.frames rx);
  let w1 = B.write d.backend ~size:100 (fill 60) in
  settle () >>= fun () ->
  let w2 = B.write d.backend ~size:100 (fill 61) in
  let parked = Lwt.is_sleeping w1 && Lwt.is_sleeping w2 in
  Rx_peer.post rx ~fresh_gref ~kick:Xen_os.Activations.kick 2;
  settle () >>= fun () ->
  let fs = List.map (fun f -> f.Rx_peer.data) (Rx_peer.frames rx) in
  check
    (parked && fs = [ payload 100 60; payload 100 61 ] && state_name w1 = "written" && state_name w2 = "written")
    "a frame that comes while another waits for receive requests goes after it"
    (Printf.sprintf "both waiting: %b; then %d frame(s), in order: %b" parked (List.length fs)
       (fs = [ payload 100 60; payload 100 61 ]));
  Lwt.return_unit

(* The client chooses its MTU (its own XenStore directory): outside
   576..65535 it is 1500 *)
let mtu_range () =
  let mtu_of m =
    Fake_conf.mtu := m;
    device (40 + (m mod 7)) >|= fun d -> B.mtu d.backend
  in
  mtu_of 48 >>= fun a ->
  mtu_of 575 >>= fun b ->
  mtu_of 576 >>= fun c ->
  mtu_of 9000 >>= fun e ->
  mtu_of 70000 >>= fun f ->
  Fake_conf.mtu := 1500;
  check
    ((a, b, c, e, f) = (1500, 1500, 576, 9000, 1500))
    "a client's MTU of 48, 575, 576, 9000, 70000: 1500, 1500, 576, 9000, 1500"
    (Printf.sprintf "%d, %d, %d, %d, %d" a b c e f);
  Lwt.return_unit

(* ---- what qubes-mirage-firewall's netfront writes ---- *)

(* data/fwnet-tx.cap: the transmit slots that the real netfront of
   qubes-mirage-firewall wrote with its --client-gso on, for what its client
   qubes uploaded: a Linux client, qubes-mirage-tor (the slots of its real
   netfront went in at the other end), any segment size and TCP options; and
   for a netvm that does not take GSO frames, cut. Written by its
   test/unit/upload_replay.exe -noblank -out FILE (a netvm that, like this
   one, does not take blank checksums in ordinary frames). Of each case: its
   frames, each of them its slots, 12 bytes as they stood in the ring, with
   the bytes the request named in its page ("" for a descriptor). *)
(* What a client can make happen with every frame is not printed for every
   frame: the console is slow, and dom0 keeps what comes out of it. *)
let few_lines () =
  let rounds = 200 in
  let soon () = Lwt_unix.sleep 0.001 in
  let one ?hold ?(least = 1) n what round =
    device ?hold n >>= fun d ->
    let rx = rx_peer d in
    let before = !lines in
    let rec go k =
      if k = rounds then Lwt.return_unit
      else
        round d rx >>= fun () ->
        ignore (responses d.peer);
        ignore (Rx_peer.frames rx);
        go (k + 1)
    in
    go 0 >>= fun () ->
    Xen_os.Xen.fail_copy := (fun _ -> false);
    let said = !lines - before in
    check (said >= least && said <= 3)
      (Printf.sprintf "%d times %s: a few log lines, not one each time" rounds what)
      (Printf.sprintf "%d lines" said);
    Lwt.return_unit
  in
  let sent slots d _ = push d.peer (slots d.peer); soon () in
  let written ~size n d rx =
    Rx_peer.post rx ~fresh_gref ~kick:Xen_os.Activations.kick n;
    soon () >>= fun () ->
    Xen_os.Xen.fail_copy := (fun _ -> true);
    B.write d.backend ~size (fun _ -> size) >|= fun _ -> Xen_os.Xen.fail_copy := (fun _ -> false)
  in
  one 50 "a request that does not parse"
    (sent (fun p -> [ Req { TX.Request.gref = 0l; offset = 4097; flags = Flags.empty; id = new_id p; size = 1; extras = [] } ]))
  >>= fun () ->
  one 51 "a packet whose sizes do not add up"
    (sent (fun p -> fst (packet ~gso:1448 ~size_delta:(-1500) p (payload 2000 5) [ 1000; 1000 ])))
  >>= fun () ->
  one 52 "a packet without its last slot"
    (sent (fun p -> [ List.hd (fst (packet p (payload 2000 5) [ 1000; 1000 ])) ]))
  >>= fun () ->
  (* that one is no fault: it goes through *)
  one ~least:0 53 "a descriptor announced and not sent"
    (sent (fun p -> [ List.hd (fst (packet ~gso:1448 p (payload 1000 5) [ 1000 ])) ]))
  >>= fun () ->
  one 54 "a packet from memory that cannot be read"
    (sent (fun p -> fst (packet ~fail:[ 0 ] p (payload 400 5) [ 400 ])))
  >>= fun () ->
  one 55 "a small frame into memory that cannot be written" (written ~size:100 1) >>= fun () ->
  one 56 "a frame of three pages into memory that cannot be written" (written ~size:10000 3) >>= fun () ->
  one 57 "a callback that fails" ~hold:(fun _ -> Lwt.fail (Failure "test"))
    (sent (fun p -> fst (packet p (payload 400 5) [ 400 ])))

(* The unikernel's own limit (Netcore.Log_limit) has one count for all: were
   the netback's lines under it, the faults of one client would hide those of
   the others. *)
let each_client_s_own () =
  Log_limit.install ();
  let bad p = [ Req { TX.Request.gref = 0l; offset = 4097; flags = Flags.empty; id = new_id p; size = 1; extras = [] } ] in
  let faults n rounds =
    device n >>= fun d ->
    let before = !lines in
    let rec go k =
      if k = 0 then Lwt.return (!lines - before)
      else begin
        push d.peer (bad d.peer);
        Lwt_unix.sleep 0.001 >>= fun () ->
        ignore (responses d.peer);
        go (k - 1)
      end
    in
    go rounds
  in
  faults 58 200 >>= fun many ->
  faults 59 1 >>= fun one ->
  check (many = 3 && one = 1) "a client's first fault is said, however many another had"
    (Printf.sprintf "%d lines for 200 faults, then %d for one of the next client" many one);
  Lwt.return_unit

(* The pages that a frame of several slots is copied into are asked for with
   the first such frame. Without memory for them it takes the way of a client
   without GSO; its first request must not stay without an answer. *)
let no_pages () =
  device 60 >>= fun d ->
  let p = d.peer in
  let frame seed = packet ~gso:1448 p (payload 9000 seed) [ 3000; 3000; 2000; 1000 ] in
  let answers = ref [] in
  let send ~memory seed =
    let slots, ids = frame seed in
    Io_page.refuse := not memory;
    push p slots;
    settle () >>= fun () ->
    Io_page.refuse := false;
    let rs = responses p in
    let others, nulls = split rs in
    answers := !answers @ [ summary rs ];
    Lwt.return
      (List.mem (payload 9000 seed, Some 1448) (got d)
       && others = List.sort compare (List.map (fun id -> (id, TX.Response.OKAY)) ids)
       && nulls = 1)
  in
  send ~memory:false 61 >>= fun without ->
  send ~memory:true 62 >>= fun after ->
  check (without && after && free_slots p = nr_ents p)
    "no memory for the pages of a frame of several slots: delivered whole, answered, every slot back"
    (Printf.sprintf "%b, answers %s; with memory again %b, %s; %d of %d slots free" without (List.nth !answers 0) after
       (List.nth !answers 1) (free_slots p) (nr_ents p));
  Lwt.return_unit

let read_capture path =
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let u16 o = String.get_uint16_le s o in
  let magic = "TXCAP1\n" in
  let start = String.length magic in
  if String.length s < start || String.sub s 0 start <> magic then failwith (path ^ ": not a capture");
  let rec slots o n acc =
    if n = 0 then (List.rev acc, o)
    else
      let len = u16 (o + 12) lor (u16 (o + 14) lsl 16) in
      slots (o + 16 + len) (n - 1) ((String.sub s o 12, String.sub s (o + 16) len) :: acc)
  in
  let rec cases o acc =
    if o = String.length s then List.rev_map (fun (name, frames) -> (name, List.rev frames)) acc
    else
      match (s.[o], acc) with
      | 'C', _ ->
          let n = Char.code s.[o + 1] in
          cases (o + 2 + n) ((String.sub s (o + 2) n, []) :: acc)
      | 'F', (name, frames) :: before ->
          let frame, o = slots (o + 3) (u16 (o + 1)) [] in
          cases o ((name, frame :: frames) :: before)
      | 'B', _ -> cases (o + 1) acc (* one frame a batch *)
      | _ -> failwith (Printf.sprintf "%s: bad record at %d" path o)
  in
  cases start []

(* A slot as it stood, but for the grant of a request: that of a page here
   with the same bytes at the same offset *)
let as_it_stood (raw, data) =
  let grant = if data = "" then None else Some (Int32.of_int (grant_data ~offset:(String.get_uint16_le raw 4) data)) in
  Raw
    (fun slot ->
      Cstruct.blit_from_string raw 0 slot 0 12;
      Option.iter (Cstruct.LE.set_uint32 slot 0) grant)

(* The segment size of a frame's descriptor: the slot after a first request
   with extra_info (8) *)
let segment_size = function
  | (first, _) :: (extra, "") :: _ when String.get_uint16_le first 6 land 8 <> 0 -> Some (String.get_uint16_le extra 2)
  | _ -> None

let bytes_of slots = String.concat "" (List.map snd slots)

let firewall frames () =
  Lwt_list.iteri_s
    (fun k (name, frames) ->
      let gso = List.exists (fun f -> segment_size f <> None) frames in
      device ~accept_gso:gso (50 + k) >>= fun d ->
      let p = d.peer in
      let f0 = faults () and c0 = !Xen_os.Xen.copies and h0 = !Xen_os.Xen.hypercalls in
      let answers = ref [] in
      let take_answers () = settle () >|= fun () -> answers := List.rev_append (responses p) !answers in
      Lwt_list.iter_s
        (fun slots ->
          (if free_slots p < List.length slots then take_answers () else Lwt.return_unit) >|= fun () ->
          push p (List.map as_it_stood slots))
        frames
      >>= take_answers
      >|= fun () ->
      let all = List.concat frames in
      let requests = List.length (List.filter (fun (_, data) -> data <> "") all) in
      let owed =
        List.map
          (fun (raw, data) ->
            if data = "" then { TX.Response.id = 0; status = TX.Response.NULL }
            else { TX.Response.id = String.get_uint16_le raw 8; status = TX.Response.OKAY })
          all
      in
      let whole = got d = List.map (fun f -> (bytes_of f, segment_size f)) frames and answered = List.rev !answers = owed in
      let copies = !Xen_os.Xen.copies - c0 and hypercalls = !Xen_os.Xen.hypercalls - h0 in
      check
        (whole && answered && faults () = f0 && free_slots p = nr_ents p && copies = requests && hypercalls = List.length frames)
        (Printf.sprintf "qubes-mirage-firewall's slots, %s: %s, each slot answered in its place" name
           (if gso then "frames and segment sizes as sent" else "frames as sent, without GSO"))
        (Printf.sprintf "%d frames (%d GSO) in %d slots, %d bytes, delivered %s, answered %s; %d copies, %d hypercalls; %d of %d slots free"
           (List.length frames)
           (List.length (List.filter (fun f -> segment_size f <> None) frames))
           (List.length all)
           (List.fold_left (fun n f -> n + String.length (bytes_of f)) 0 frames)
           (if whole then "as sent" else "OTHERWISE")
           (if answered then "right" else "WRONG")
           copies hypercalls (free_slots p) (nr_ents p)))
    frames

(* With NETBACK_COST set: the cost of the client's packets as the listen
   loop reads them, per packet: bytes allocated, grant copy operations and
   hypercalls, for packets in one slot and in two; and per MB of upload, in
   the frame of 45 segments of 1448 bytes that qubes-mirage-firewall sent and
   in its frame of one. Before the checks, and each device closed: a kick
   wakes the listener of every device there is. *)
let cost captured () =
  if Sys.getenv_opt "NETBACK_COST" = None then Lwt.return_unit
  else
    device 40 >>= fun d ->
    let p = d.peer in
    let one sizes =
      let rounds = 100 and per = 50 in
      let total = List.fold_left ( + ) 0 sizes in
      let batch = List.concat (List.init per (fun k -> fst (packet p (payload total k) sizes))) in
      ignore batch;
      let built = List.init rounds (fun _ -> List.concat (List.init per (fun k -> fst (packet p (payload total k) sizes)))) in
      let rec pause n = if n = 0 then Lwt.return_unit else Lwt.pause () >>= fun () -> pause (n - 1) in
      let a = ref 0. and c0 = !Xen_os.Xen.copies and h0 = !Xen_os.Xen.hypercalls in
      Lwt_list.iter_s
        (fun slots ->
          let a0 = Gc.allocated_bytes () in
          push p slots;
          pause 3 >|= fun () ->
          a := !a +. (Gc.allocated_bytes () -. a0);
          ignore (responses p))
        built
      >|= fun () ->
      let n = float (rounds * per) in
      Printf.printf "COST %s: %.0f bytes allocated, %.2f copy ops, %.2f hypercalls a packet (%d delivered)\n"
        (String.concat "+" (List.map string_of_int sizes)) (!a /. n)
        (float (!Xen_os.Xen.copies - c0) /. n)
        (float (!Xen_os.Xen.hypercalls - h0) /. n) (List.length (got d))
    in
    let close () = Lwt.wakeup !Fake_conf.close (); settle () in
    let per_mb slots ~push:n =
      let peer = new_peer () in
      B.make_backend ~accept_gso:true ~domid:7 ~device_id:41 () >>= fun backend ->
      let delivered = ref 0 in
      let _ = B.listen_gso backend ~header_size:14 (fun _ _ -> incr delivered; Lwt.return_unit) in
      let payload = String.length (bytes_of slots) - 66 in
      let batch = List.concat (List.init n (fun _ -> List.map as_it_stood slots)) in
      let rounds = 128 * 1048576 / (n * payload) in
      let bytes = ref 0. and seconds = ref 0. in
      let c0 = !Xen_os.Xen.copies and h0 = !Xen_os.Xen.hypercalls and n0 = !Xen_os.Eventchn.notifications in
      let rec go k =
        if k = 0 then Lwt.return_unit
        else begin
          post peer batch;
          let a0 = Gc.allocated_bytes () and t0 = Unix.gettimeofday () in
          Xen_os.Activations.kick ();
          Lwt.pause () >>= Lwt.pause >>= fun () ->
          seconds := !seconds +. (Unix.gettimeofday () -. t0);
          bytes := !bytes +. (Gc.allocated_bytes () -. a0);
          ignore (responses peer);
          go (k - 1)
        end
      in
      go rounds >>= fun () ->
      if !delivered <> rounds * n then failwith "cost: frames lost";
      let mb = float (rounds * n * payload) /. 1048576. in
      let per x = float x /. mb in
      Printf.printf
        "COST per MB of upload, %d-byte payloads (%d slots), %d a push: %.1f frames, %.0f copy ops, %.1f copy hypercalls, %.1f wakes, %.1f notifies, %.0f words, %.0f ns (noisy)\n%!"
        payload (List.length slots) n (per !delivered)
        (per (!Xen_os.Xen.copies - c0))
        (per (!Xen_os.Xen.hypercalls - h0))
        (per rounds)
        (per (!Xen_os.Eventchn.notifications - n0))
        (!bytes /. 8. /. mb) (!seconds *. 1e9 /. mb);
      close ()
    in
    let frame n = List.find (fun f -> String.length (bytes_of f) = 66 + n) (snd (List.hd captured)) in
    one [ 1500 ] >>= fun () ->
    one [ 1000; 500 ] >>= close >>= fun () ->
    per_mb (frame 65160) ~push:1 >>= fun () ->
    per_mb (frame 1448) ~push:45 >>= fun () -> per_mb (frame 1448) ~push:8

let () =
  let captured = read_capture Sys.argv.(1) in
  let quiet = Sys.getenv_opt "NETBACK_LOG" = None in
  Logs.set_level (Some Logs.Info);
  Logs.set_reporter
    { Logs.report =
        (fun src level ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun s ->
                  incr lines;
                  if not quiet then Printf.eprintf "[%s] %s: %s\n%!" (Logs.level_to_string (Some level)) (Logs.Src.name src) s;
                  over ();
                  k ())
                fmt)) };
  Lwt_main.run
    (cost captured () >>= honest >>= bad_offset >>= failed_copy >>= first_fails >>= bad_sizes >>= many_bad >>= close_while_held
     >>= close_at_batch_end >>= cancel_while_held >>= rx_refill_race >>= rx_close_wakes >>= batched_copies >>= write_now >>= mtu_range
     >>= not_accepted >>= few_lines >>= each_client_s_own >>= no_pages >>= firewall captured);
  Printf.printf "SUMMARY %d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
