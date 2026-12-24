(* New for qubes-mirage-net: the client side's dealings with XenStore, run
   natively against a xenstored in memory (test-xenstore/xs_store.ml), with
   the test as dom0 and as the client qubes. *)
open Lwt.Infix

let failed = ref 0
let passed = ref 0

let check name ok fmt =
  Printf.ksprintf
    (fun s ->
      incr (if ok then passed else failed);
      Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") name s)
    fmt

(* let everything run that can *)
let settle () =
  let rec go n = if n = 0 then Lwt.return_unit else Lwt.pause () >>= fun () -> go (n - 1) in
  Lwt_main.run (go 200)

(* What the unikernel logs at error level *)
let errors = ref []

let () =
  let report _src level ~over k msgf =
    msgf (fun ?header:_ ?tags:_ fmt ->
        Format.kasprintf
          (fun s ->
            if level = Logs.Error then errors := s :: !errors;
            over ();
            k ())
          fmt)
  in
  Logs.set_reporter { Logs.report };
  Logs.set_level (Some Logs.Info)

let second = 1_000_000_000L

(* ---- Which clients there are (Dao) ---- *)

(* What dom0 writes for a client's vif *)
let attach domid ip =
  let dir = Printf.sprintf "backend/vif/%d" domid in
  Xs_store.write (dir ^ "/0/frontend") (Printf.sprintf "/local/domain/%d/device/vif/0" domid);
  Xs_store.write (dir ^ "/0/ip") ip

let detach domid = Xs_store.rm (Printf.sprintf "backend/vif/%d" domid)

let reset () =
  Hashtbl.reset Xs_store.nodes;
  Xs_store.watches := [];
  (Xs_store.before := fun _ -> ());
  (Xs_store.refuse := fun _ -> None);
  errors := []

let state p =
  match Lwt.state p with Lwt.Sleep -> "goes on" | Lwt.Return _ -> "has ended" | Lwt.Fail e -> "has failed: " ^ Printexc.to_string e

let clients_seen seen = String.concat "," (List.map string_of_int !seen)

(* the domids of the clients, as watch_clients last told them *)
let start seen =
  Dao.watch_clients (fun m ->
      seen := List.map (fun ({ Dao.ClientVif.domid; _ }, _) -> domid) (Dao.VifMap.bindings m);
      Lwt.return_unit)

let which_clients () =
  reset ();
  attach 5 "10.137.0.5 fd09::5";
  attach 7 "10.137.0.7";
  let seen = ref [] in
  let watch = start seen in
  settle ();
  check "the clients are found" (!seen = [ 5; 7 ]) "%s" (clients_seen seen);

  (* A client is destroyed between two reads: its directory was listed and
     is gone when it is read *)
  let gone = ref false in
  (Xs_store.before :=
     function
     | Xs_protocol.Request.PathOp ("backend/vif/7", Directory) when not !gone -> gone := true; detach 7
     | _ -> ());
  attach 9 "10.137.0.9";
  settle ();
  check "one goes while it is looked at" (!gone && Lwt.is_sleeping watch) "the watch %s" (state watch);
  check "the others stay" (!seen = [ 5; 9 ]) "%s" (clients_seen seen);
  attach 11 "10.137.0.11";
  settle ();
  check "and the next one is found" (!seen = [ 5; 9; 11 ]) "%s" (clients_seen seen);

  (* The same one level down: the vif goes, not the client's directory *)
  let gone = ref false in
  (Xs_store.before :=
     function
     | Xs_protocol.Request.PathOp ("backend/vif/9/0/ip", Read) when not !gone -> gone := true; Xs_store.rm "backend/vif/9/0"
     | _ -> ());
  attach 13 "10.137.0.13";
  settle ();
  check "a vif goes while it is looked at" (!gone && !seen = [ 5; 11; 13 ] && Lwt.is_sleeping watch) "%s; the watch %s"
    (clients_seen seen) (state watch);
  check "none of this is an error" (!errors = []) "%d errors logged" (List.length !errors);
  Lwt.cancel watch;
  settle ()

(* An answer that says nothing about the clients: they stay as they are,
   it is logged, and they are looked at again *)
let other_errors () =
  reset ();
  attach 5 "10.137.0.5";
  let seen = ref [] in
  let watch = start seen in
  settle ();
  let refused = ref 0 in
  let refuse_directory_of path =
    Xs_store.refuse :=
      function
      | Xs_protocol.Request.PathOp (p, Directory) when p = path -> incr refused; Some "EIO"
      | _ -> None
  in
  refuse_directory_of "backend/vif/5";
  attach 7 "10.137.0.7";
  settle ();
  check "another error does not end the watch" (!refused > 0 && Lwt.is_sleeping watch) "%d refused; the watch %s" !refused
    (state watch);
  check "nor take a client away" (!seen = [ 5 ]) "%s" (clients_seen seen);
  check "it is logged" (!errors <> []) "%d errors logged" (List.length !errors);
  let r = !refused in
  settle ();
  check "and not repeated without a pause" (!refused = r) "%d more" (!refused - r);
  (Xs_store.refuse := fun _ -> None);
  Mirage_sleep.pass second;
  settle ();
  check "a second later they are looked at again" (!seen = [ 5; 7 ]) "%s" (clients_seen seen);

  (* the watch itself is refused: xenstored's limit of watches *)
  Lwt.cancel watch;
  settle ();
  errors := [];
  (Xs_store.refuse := function Xs_protocol.Request.Watch _ -> Some "E2BIG" | _ -> None);
  seen := [];
  let watch = start seen in
  settle ();
  check "a watch that is refused" (Lwt.is_sleeping watch && !errors <> []) "the watch %s; %d errors logged" (state watch)
    (List.length !errors);
  (Xs_store.refuse := fun _ -> None);
  Mirage_sleep.pass second;
  settle ();
  check "is asked for again" (!seen = [ 5; 7 ]) "%s" (clients_seen seen);
  Lwt.cancel watch;
  settle ();
  check "one watch each time" (!Xs_store.watches = []) "%d watches left" (List.length !Xs_store.watches)

let () =
  which_clients ();
  other_errors ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
