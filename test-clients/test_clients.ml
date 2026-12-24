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

(* ---- One vif, from connection to connection (Client_vif, the netback) ---- *)

(* The client's netfront, played by the test: what it writes to XenStore,
   and its transmit ring, enough of it to see whether anyone reads it. *)
let front domid = Printf.sprintf "/local/domain/%d/device/vif/0" domid
let back domid = Printf.sprintf "backend/vif/%d/0" domid
let back_state domid = Option.value ~default:"none" (Xs_store.read_opt (back domid ^ "/state"))

(* What dom0 writes: both directories, each end's state Initialising *)
let plug domid =
  let b = back domid and f = front domid in
  List.iter
    (fun (k, v) -> Xs_store.write k v)
    [ (b ^ "/frontend", f); (b ^ "/frontend-id", string_of_int domid); (b ^ "/online", "1"); (b ^ "/state", "1");
      (b ^ "/ip", Printf.sprintf "10.137.0.%d" domid); (f ^ "/backend", Xs_store.home ^ b); (f ^ "/backend-id", "3");
      (f ^ "/state", "1"); (f ^ "/mac", "00:16:3e:5e:6c:00") ]

let front_state domid s = Xs_store.write (front domid ^ "/state") s

type rings = { tx : (TX.Response.t, int) Ring.Rpc.Front.t; tx_page : Io_page.t; gref : int }

let grefs = ref 0

(* New rings for the next connection; granted, or not *)
let connect ?(granted = true) domid =
  grefs := !grefs + 3;
  let gref = !grefs in
  let tx_page = Io_page.get 1 and rx_page = Io_page.get 1 in
  if granted then
    List.iter (fun (g, p) -> Hashtbl.replace Xen_os.Xen.peer_pages g p) [ (gref, tx_page); (gref + 1, rx_page) ];
  let ring page size name = Ring.Rpc.of_buf ~buf:(Io_page.to_cstruct page) ~idx_size:size ~name in
  let tx = Ring.Rpc.Front.init ~sring:(ring tx_page TX.total_size "test.TX") in
  ignore (ring rx_page RX.total_size "test.RX");
  List.iter
    (fun (k, v) -> Xs_store.write (front domid ^ k) v)
    [ ("/tx-ring-ref", string_of_int gref); ("/rx-ring-ref", string_of_int (gref + 1)); ("/event-channel", "5");
      ("/request-rx-copy", "1"); ("/state", "4") ];
  { tx; tx_page; gref }

(* One small frame from the client; whether it was read *)
let frames_read = ref 0

let send r =
  let page = Io_page.get 1 in
  Hashtbl.replace Xen_os.Xen.peer_pages (r.gref + 2) page;
  let slot = Ring.Rpc.Front.slot r.tx (Ring.Rpc.Front.next_req_id r.tx) in
  TX.Request.write
    { TX.Request.gref = Int32.of_int (r.gref + 2); offset = 0; flags = Flags.empty; id = 1; size = 60; extras = [] }
    slot;
  ignore (Ring.Rpc.Front.push_requests_and_check_notify r.tx);
  let before = !frames_read in
  Xen_os.Activations.kick ();
  settle ();
  let answered = ref 0 in
  Ring.Rpc.Front.ack_responses r.tx (fun _ -> incr answered);
  !frames_read = before + 1 && !answered = 1

(* What the unikernel holds for its connections *)
let held () =
  let open Xen_os in
  Printf.sprintf "%d rings, %d event channels, %d watches, %d sleeps"
    (!Xen.mapped - !Xen.unmapped) !Eventchn.bound (List.length !Xs_store.watches) (List.length !Mirage_sleep.sleepers)

let nothing = "0 rings, 0 event channels, 0 watches, 0 sleeps"

(* Every state the backend writes, in order *)
let states = ref []

let serve domid =
  reset ();
  (* As xenstored does, which tells us nothing of what dom0 alone may read *)
  (Xs_store.refuse :=
     function
     | Xs_protocol.Request.PathOp (p, Read) when String.starts_with ~prefix:(front domid) p && Xs_store.children (front domid) = []
       -> Some "EACCES"
     | _ -> None);
  plug domid;
  states := [];
  (Xs_store.before :=
     function
     | Xs_protocol.Request.PathOp (p, Write v) when p = back domid ^ "/state" -> states := v :: !states
     | _ -> ());
  let link = ref (Lwt.wait ()) in
  let run backend ~cleanup_tasks =
    link := Lwt.wait ();
    let listener =
      Client_vif.Netback.listen backend ~header_size:14 (fun _ -> incr frames_read; Lwt.return_unit) >|= ignore
    in
    Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel listener);
    Lwt.pick [ listener; fst !link ]
  in
  let t, served = Client_vif.serve { Dao.ClientVif.domid; device_id = 0 } ~accept_gso:false run in
  settle ();
  (t, served, fun () -> if Lwt.is_sleeping (fst !link) then Lwt.wakeup_exn (snd !link) (Failure "the link broke"))

let written () = String.concat "," (List.rev !states)

(* dom0 asks for the end of the vif; when it destroys the client's domain,
   it has taken the frontend's directory away, and asks for nothing if we are
   Closed already. (libxl's libxl__initiate_device_generic_remove) *)
let detach_vif domid =
  Xs_store.write (back domid ^ "/online") "0";
  Xs_store.write (back domid ^ "/state") "5"

let destroy domid =
  Xs_store.atomically (fun () ->
      Xs_store.rm (front domid);
      if back_state domid <> "6" then detach_vif domid)

(* The vif goes: what dom0 waits for, and that nothing is left once it has
   (clients.ml sees that and says so) *)
let removed name domid (t, served) =
  check (name ^ ": Closed, for dom0 to see") (back_state domid = "6") "state %s" (back_state domid);
  Mirage_sleep.pass second;
  settle ();
  check (name ^ ": then the directory goes") (Xs_store.children (Printf.sprintf "backend/vif/%d" domid) = []) "state %s"
    (back_state domid);
  if back_state domid = "none" then Client_vif.stop t;
  settle ();
  check (name ^ ": nothing is left") (held () = nothing && not (Lwt.is_sleeping served)) "%s; the thread %s" (held ())
    (state served)

(* A client that connects, stays and is destroyed *)
let one_connection () =
  let t, served, _ = serve 5 in
  check "a new vif is told that it can connect" (written () = "2") "states written: %s" (written ());
  let r = connect 5 in
  settle ();
  check "its client connects" (written () = "2,4" && send r) "states written: %s; %s" (written ()) (held ());
  destroy 5;
  settle ();
  check "its client is destroyed" (written () = "2,4,6") "states written: %s; %s" (written ()) (held ());
  removed "a client destroyed" 5 (t, served)

(* Seconds until the vif is offered again (InitWait), up to 100 *)
let offered domid =
  let rec go n =
    settle ();
    if back_state domid = "2" || n = 100 then n else begin Mirage_sleep.pass second; go (n + 1) end
  in
  go 0

(* The frontend's driver is loaded again: it closes, waiting for our end at
   each step as Linux' and Windows' do, and comes back. Each connection
   lasts a minute here. *)
let comes_back () =
  let t, served, _ = serve 5 in
  let r = ref (connect 5) in
  settle ();
  let first = held () in
  let ok = ref (send !r) and cycles = ref 0 and at = ref "" in
  let expect s = if !ok && back_state 5 <> s then begin ok := false; at := Printf.sprintf "state %s, not %s" (back_state 5) s end in
  while !ok && !cycles < 20 do
    Mirage_sleep.pass (Int64.mul 60L second);
    List.iter (fun (theirs, ours) -> front_state 5 theirs; settle (); expect ours) [ ("5", "5"); ("6", "6"); ("1", "2") ];
    r := connect 5;
    settle ();
    expect "4";
    if !ok && not (send !r) then begin ok := false; at := "its frame is not read" end;
    if !ok then incr cycles
  done;
  check "a client closes and comes back" (!cycles = 20) "%d times of 20 %s" !cycles !at;
  check "each connection gives back what it held" (held () = first) "%s; at first %s" (held ()) first;
  (* it closes for good, as at a shutdown, and then its domain goes *)
  front_state 5 "5"; settle ();
  front_state 5 "6"; settle ();
  destroy 5;
  settle ();
  removed "a client destroyed once it has closed" 5 (t, served);
  (* one that does nothing else *)
  let t, _, _ = serve 5 in
  let close () = List.iter (fun s -> front_state 5 s; settle ()) [ "5"; "6"; "1" ] in
  let pauses n = List.init n (fun _ -> ignore (connect 5); settle (); close (); offered 5) in
  let show l = String.concat "," (List.map string_of_int l) in
  let first = pauses 13 in
  check "closes that follow each other: a pause after the fifth" (first = [ 0; 0; 0; 0; 0; 1; 2; 4; 8; 16; 32; 60; 60 ]) "%s s"
    (show first);
  let r = connect 5 in
  settle ();
  let read = send r in
  Mirage_sleep.pass (Int64.mul 60L second);
  close ();
  let n = offered 5 in
  let next = pauses 6 in
  check "after a connection of a minute, at once again" (read && n = 0 && next = [ 0; 0; 0; 0; 1; 2 ]) "%d, then %s s" n (show next);
  destroy 5;
  settle ();
  Mirage_sleep.pass second;
  Client_vif.stop t;
  settle ()

(* Before it ever connected, or while it was closed; dom0 taking the vif
   away from a client that goes on; and dom0 not waiting for us *)
let goes () =
  let t, served, _ = serve 5 in
  destroy 5;
  settle ();
  removed "a client destroyed before it connects" 5 (t, served);
  let t, served, _ = serve 5 in
  let r = connect 5 in
  settle ();
  let read = send r in
  Xs_store.atomically (fun () -> detach_vif 5);
  settle ();
  check "a vif detached: its client is waited for" (read && back_state 5 = "5") "state %s" (back_state 5);
  front_state 5 "5";
  settle ();
  removed "a vif detached" 5 (t, served);
  let t, served, _ = serve 5 in
  ignore (connect 5);
  settle ();
  Xs_store.rm "backend/vif/5";
  Client_vif.stop t;
  settle ();
  check "a directory that dom0 removed" (held () = nothing && not (Lwt.is_sleeping served) && back_state 5 = "none")
    "%s; the thread %s" (held ()) (state served);
  (* the next vif of the same number is there within the second *)
  let _, _, _ = serve 5 in
  destroy 5;
  settle ();
  Xs_store.rm "backend/vif/5";
  plug 5;
  Mirage_sleep.pass second;
  settle ();
  check "a vif that dom0 made again meanwhile stays" (back_state 5 = "1") "state %s" (back_state 5)

(* A client whose connections fail *)
let fails () =
  let t, served, break = serve 5 in
  let maps = ref 0 in
  let close_and_return () = List.iter (fun s -> front_state 5 s; settle ()) [ "5"; "6"; "1" ] in
  let try_bad () = ignore (connect ~granted:false 5); settle (); incr maps in
  try_bad ();
  check "rings that cannot be mapped" (back_state 5 = "5") "state %s; %s" (back_state 5) (held ());
  for _ = 1 to 100 do Mirage_sleep.pass second; settle () done;
  check "not tried again while the client stays connected" (back_state 5 = "5" && !Xen_os.Eventchn.bound = 0) "state %s; %s"
    (back_state 5) (held ());
  let pauses = List.init 8 (fun _ -> close_and_return (); let n = offered 5 in try_bad (); n) in
  let show l = String.concat "," (List.map string_of_int l) in
  check "a pause that grows before each next one" (pauses = [ 1; 2; 4; 8; 16; 32; 60; 60 ]) "%s s" (show pauses);
  close_and_return ();
  ignore (offered 5);
  let r = connect 5 in
  settle ();
  let read = send r in
  Mirage_sleep.pass (Int64.mul 60L second);
  break ();
  settle ();
  check "a connection that breaks is given back" (read && back_state 5 = "5" && !Xen_os.Eventchn.bound = 0) "state %s; %s"
    (back_state 5) (held ());
  close_and_return ();
  let n = offered 5 in
  check "after a minute that it worked, a second again" (n = 1) "%d s" n;
  let r = connect 5 in
  settle ();
  check "and the client is served" (send r) "%s" (held ());
  break ();
  settle ();
  close_and_return ();
  Xs_store.rm (front 5);
  Xs_store.rm "backend/vif/5";
  Client_vif.stop t;
  settle ();
  Mirage_sleep.pass second;
  settle ();
  check "a vif that goes during a pause" (held () = nothing && not (Lwt.is_sleeping served)) "%s; the thread %s" (held ())
    (state served);
  (* XenStore refuses a read *)
  let _, _, _ = serve 5 in
  let refused = ref 0 in
  (Xs_store.refuse :=
     function
     | Xs_protocol.Request.PathOp (p, Read) when p = front 5 ^ "/state" && !refused = 0 -> incr refused; Some "EIO"
     | _ -> None);
  ignore (connect 5);
  settle ();
  let failed = back_state 5 = "5" in
  close_and_return ();
  ignore (offered 5);
  let r = connect 5 in
  settle ();
  check "an error of XenStore's does not lose the vif" (!refused = 1 && failed && send r) "state %s; %s"
    (back_state 5) (held ());
  destroy 5;
  settle ()

(* dom0 can take the vif away at any time: libxl fails the detach if the
   directory is not gone 10 s after its request, and does not remove it then *)
let detached () =
  let bad () = ignore (connect ~granted:false 5); settle () in
  let front_goes = List.iter (fun s -> front_state 5 s; settle ()) in
  let fail_and_return n =
    for i = 1 to n do bad (); front_goes [ "5"; "6"; "1" ]; if i < n then ignore (offered 5) done
  in
  List.iter
    (fun (state, reach) ->
      let t, served, _ = serve 5 in
      reach ();
      Xs_store.atomically (fun () ->
          Xs_store.write (back 5 ^ "/online") "0";
          if back_state 5 <> "6" then Xs_store.write (back 5 ^ "/state") "5");
      let rec wait n =
        settle ();
        if back_state 5 = "none" || n = 100 then n else begin Mirage_sleep.pass second; wait (n + 1) end
      in
      let n = wait 0 in
      Client_vif.stop t;
      settle ();
      check ("detached " ^ state) (n <= 2 && held () = nothing && not (Lwt.is_sleeping served))
        "the directory is gone after %d s; %s; the thread %s" n (held ())
        (if Lwt.is_sleeping served then "goes on" else "has ended"))
    [
      ("while its client has not connected", ignore);
      ("after its client has closed", fun () -> ignore (connect 5); settle (); front_goes [ "5"; "6" ]);
      ("while its client stays on rings that failed", bad);
      ("in the pause after connections that failed", fun () -> fail_and_return 7);
    ];
  (* What else can end the wait for that must not end the pause *)
  let t, _, _ = serve 5 in
  fail_and_return 4;
  let refused = ref 0 in
  let refuse = !Xs_store.refuse in
  (Xs_store.refuse :=
     function
     | Xs_protocol.Request.PathOp (p, Read) when p = back 5 ^ "/online" -> incr refused; Some "EIO"
     | r -> refuse r);
  Xs_store.write (back 5 ^ "/online") "1";
  settle ();
  Xs_store.refuse := refuse;
  let n = offered 5 in
  check "an error of XenStore's does not shorten the pause" (!refused = 1 && n = 8) "%d refused; offered after %d s" !refused n;
  destroy 5;
  settle ();
  Client_vif.stop t;
  Mirage_sleep.pass second;
  settle ()

(* ---- Two connections with one address (Address) ---- *)

let one_address () =
  let addresses = Address.create () in
  let ip = Ipaddr.V4.of_string_exn "10.137.0.5" and other = Ipaddr.V4.of_string_exn "10.137.0.6" in
  (* Netcore.Client_eth: one link for an address, and never one over another *)
  let receives : (Ipaddr.V4.t * string) list ref = ref [] and sends = ref [] and clashes = ref 0 in
  let connect ?(ip = ip) name =
    let gain () =
      if List.mem_assoc ip !receives then incr clashes;
      receives := (ip, name) :: !receives;
      sends := name :: !sends
    and lose () =
      if not (List.mem (ip, name) !receives) then incr clashes;
      receives := List.filter (( <> ) (ip, name)) !receives;
      sends := List.filter (( <> ) name) !sends
    in
    let h = Address.take addresses ip ~name ~gain ~lose in
    fun () -> Address.release addresses ip h
  in
  let shown () =
    Printf.sprintf "%s receives, %s sends" (String.concat "," (List.sort compare (List.map snd !receives)))
      (String.concat "," (List.sort compare !sends))
  in
  let is who = List.sort compare !sends = who && List.sort compare (List.map snd !receives) = who in
  let old_ends = connect "old" in
  check "a client's address" (is [ "old" ]) "%s" (shown ());
  let new_ends = connect "new" in
  check "a newer vif with it has it, both ways" (is [ "new" ]) "%s" (shown ());
  let another_ends = connect ~ip:other "another" in
  check "another address is another matter" (is [ "another"; "new" ]) "%s" (shown ());
  new_ends ();
  check "the newer goes: the older has it again" (is [ "another"; "old" ]) "%s" (shown ());
  let new_ends = connect "new" in
  old_ends ();
  old_ends ();
  check "the older goes: nothing changes" (is [ "another"; "new" ]) "%s" (shown ());
  let newest_ends = connect "newest" in
  let last_ends = connect "last" in
  newest_ends ();
  last_ends ();
  check "of three, the newest left" (is [ "another"; "new" ]) "%s" (shown ());
  new_ends ();
  another_ends ();
  check "all gone" (is [] && !addresses = Address.Map.empty) "%s" (shown ());
  check "never two at a time" (!clashes = 0) "%d times" !clashes

let () =
  one_address ();
  which_clients ();
  other_errors ();
  one_connection ();
  comes_back ();
  goes ();
  fails ();
  detached ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
