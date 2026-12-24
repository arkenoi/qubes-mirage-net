(* New for qubes-mirage-net: the client side's dealings with XenStore, run
   natively against a xenstored in memory (test-xenstore/xs_store.ml), with
   the test as dom0 and as the client qubes. *)
open Lwt.Infix
open Peer

(* ---- Which clients there are (Dao) ---- *)

(* What dom0 writes for a client's vif, in one transaction *)
let attach domid ip =
  Xs_store.atomically @@ fun () ->
  let dir = Printf.sprintf "backend/vif/%d" domid in
  Xs_store.write (dir ^ "/0/frontend") (Printf.sprintf "/local/domain/%d/device/vif/0" domid);
  Xs_store.write (dir ^ "/0/ip") ip

let detach domid = Xs_store.rm (Printf.sprintf "backend/vif/%d" domid)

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
  check "nor take a client away, nor keep the next one out" (!seen = [ 5; 7 ]) "%s" (clients_seen seen);
  check "it is logged" (List.length !errors = 1) "%d errors logged" (List.length !errors);
  let r = !refused in
  settle ();
  check "and not repeated without a pause" (!refused = r) "%d more" (!refused - r);
  let asked = ref 0 in
  (Xs_store.before := function PathOp ("backend/vif/5", Directory) -> incr asked | _ -> ());
  for _ = 1 to 10 do Mirage_sleep.pass second; settle () done;
  check "while it lasts, asked again each second, logged once" (!asked = 10 && List.length !errors = 1 && !seen = [ 5; 7 ])
    "asked %d times in 10 s, %d errors logged; %s" !asked (List.length !errors) (clients_seen seen);
  detach 7;
  Mirage_sleep.pass second;
  settle ();
  check "one that goes meanwhile is seen to go" (!seen = [ 5 ]) "%s" (clients_seen seen);
  attach 7 "10.137.0.7";
  (Xs_store.refuse := fun _ -> None);
  Mirage_sleep.pass second;
  settle ();
  asked := 0;
  Mirage_sleep.pass second;
  settle ();
  check "once it is over, they are looked at when something changes" (!seen = [ 5; 7 ] && !asked = 0) "%s; asked %d times"
    (clients_seen seen) !asked;

  (* the same for the address of a vif *)
  refused := 0;
  (Xs_store.refuse :=
     function Xs_protocol.Request.PathOp ("backend/vif/5/0/ip", Read) -> incr refused; Some "EIO" | _ -> None);
  attach 9 "10.137.0.9";
  settle ();
  check "an address that cannot be read takes no client away" (!refused > 0 && !seen = [ 5; 7; 9 ]) "%d refused; %s"
    !refused (clients_seen seen);
  (Xs_store.refuse := fun _ -> None);
  Mirage_sleep.pass second;
  settle ();
  check "a second later it is read" (!seen = [ 5; 7; 9 ] && !refused = 1 && List.length !errors = 2) "%s" (clients_seen seen);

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
  for _ = 1 to 10 do Mirage_sleep.pass second; settle () done;
  check "also logged once" (List.length !errors = 1) "%d errors logged in 10 s" (List.length !errors);
  (Xs_store.refuse := fun _ -> None);
  Mirage_sleep.pass second;
  settle ();
  check "is asked for again" (!seen = [ 5; 7; 9 ]) "%s" (clients_seen seen);
  Lwt.cancel watch;
  settle ();
  check "one watch each time" (!Xs_store.watches = []) "%d watches left" (List.length !Xs_store.watches)

(* ---- One vif, from connection to connection (Client_vif, the netback) ---- *)

(* One small frame from the client; whether it was read *)
let frames_read = ref 0

let send r =
  let before = !frames_read in
  let answered = send r (String.make 60 '\000') in
  !frames_read = before + 1 && answered

(* Every state the backend writes, in order *)
let states = ref []

let serve ?(refuse = fun _ -> None) domid =
  reset ();
  (* As xenstored does, which tells us nothing of what dom0 alone may read *)
  (Xs_store.refuse :=
     function
     | Xs_protocol.Request.PathOp (p, Read) when String.starts_with ~prefix:(front domid) p && Xs_store.children (front domid) = []
       -> Some "EACCES"
     | r -> refuse r);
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
  if back_state domid <> "6" then Xs_store.write (back domid ^ "/state") "5"

let destroy domid =
  Xs_store.atomically (fun () ->
      Xs_store.rm (front domid);
      if back_state domid <> "6" then detach_vif domid)

(* The vif goes: what dom0 waits for, and that nothing is left once it has
   (clients.ml sees that and says so). The log warned of the connections
   that [failed], and of nothing else *)
let removed ?(failed = 0) name domid (t, served) =
  check (name ^ ": Closed, for dom0 to see") (back_state domid = "6") "state %s" (back_state domid);
  Mirage_sleep.pass second;
  settle ();
  check (name ^ ": then the directory goes") (Xs_store.children (Printf.sprintf "backend/vif/%d" domid) = []) "state %s"
    (back_state domid);
  if back_state domid = "none" then Client_vif.stop t;
  settle ();
  check (name ^ ": nothing is left") (held () = nothing && not (Lwt.is_sleeping served)) "%s; the thread %s" (held ())
    (state served);
  check (name ^ ": the log") (!errors = [] && List.length !warnings = failed) "%d warnings%s" (List.length !warnings)
    (match !errors @ !warnings with [] -> "" | last :: _ -> ", the last: " ^ last)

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
  (* before it has connected; Windows' would take an InitWait that it finds
     at Closed for another connection to close *)
  let t, _, _ = serve 5 in
  List.iter (fun s -> front_state 5 s; settle ()) [ "5"; "6" ];
  let closed = written () in
  front_state 5 "1";
  settle ();
  check "one that closes first: InitWait once it has left Closed" (closed = "2,5,6" && written () = "2,5,6,2")
    "states written: %s; then %s" closed (written ());
  Client_vif.stop t;
  destroy 5;
  settle ();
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
  settle ();
  (* or closes, and never connects *)
  let t, _, _ = serve 5 in
  let pauses n = List.init n (fun _ -> close (); offered 5) in
  let first = pauses 20 in
  check "closes without a connection: a pause after every fifth"
    (first = [ 0; 0; 0; 0; 0; 1; 0; 0; 0; 0; 0; 2; 0; 0; 0; 0; 0; 4; 0; 0 ])
    "%s s" (show first);
  let r = connect 5 in
  settle ();
  check "and it can still connect" (send r) "state %s" (back_state 5);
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
  check "a vif detached: its client is not waited for" (read && written () = "2,4,6") "states written: %s" (written ());
  removed "a vif detached" 5 (t, served);
  let t, served, _ = serve 5 in
  ignore (connect 5);
  settle ();
  Xs_store.rm "backend/vif/5";
  Client_vif.stop t;
  settle ();
  Mirage_sleep.pass second;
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

(* A frontend that does not follow our end. Windows' stays Connected whatever
   our state is, and goes on with the rings it has; dom0 takes the vif away
   without asking it. And a driver may begin anew without having closed. *)
let stays () =
  let t, served, break = serve 5 in
  let r = connect 5 in
  settle ();
  let frames n = List.length (List.filter Fun.id (List.init n (fun _ -> send r))) in
  let first = frames 300 in
  Mirage_sleep.pass (Int64.mul 60L second);
  states := [];
  break ();
  settle ();
  check "a client that stays connected: our end closes" (first = 300 && written () = "5,6") "%d frames; states written: %s" first
    (written ());
  Mirage_sleep.pass second;
  settle ();
  let again = frames 300 in
  check "and serves it again, over the rings it has" (written () = "5,6,2,4" && again = 300) "states written: %s; %d frames of 300"
    (written ()) again;
  Mirage_sleep.pass (Int64.mul 60L second);
  front_state 5 "1";
  settle ();
  let offered_again = written () in
  let r = connect 5 in
  settle ();
  check "one that begins anew without a close" (offered_again = "5,6,2,4,2" && send r) "states written: %s" (written ());
  Xs_store.atomically (fun () -> detach_vif 5);
  settle ();
  removed ~failed:1 "a vif taken from a client that stays connected" 5 (t, served)

(* A client whose connections fail *)
let fails () =
  let close_and_return () = List.iter (fun s -> front_state 5 s; settle ()) [ "5"; "6"; "1" ] in
  let try_bad () = ignore (connect ~granted:false 5); settle () in
  let show l = String.concat "," (List.map string_of_int l) in
  (* a client that does nothing about it *)
  let t, served, _ = serve 5 in
  try_bad ();
  check "rings that cannot be mapped" (written () = "2,5,6" && !Xen_os.Eventchn.bound = 0) "states written: %s; %s" (written ())
    (held ());
  let tries =
    List.filter
      (fun _ ->
        states := [];
        Mirage_sleep.pass second;
        settle ();
        List.mem "2" !states)
      (List.init 200 succ)
  in
  check "are tried again while the client stays connected, less and less often"
    (tries = [ 1; 3; 7; 15; 31; 63; 123; 183 ] && back_state 5 = "6" && !Xen_os.Eventchn.bound = 0)
    "after %s s; state %s; %s" (show tries) (back_state 5) (held ());
  Xs_store.atomically (fun () -> detach_vif 5);
  settle ();
  removed ~failed:9 "and the vif goes in such a pause" 5 (t, served);
  (* one that closes, and comes back with others *)
  let t, served, break = serve 5 in
  try_bad ();
  let pauses = List.init 8 (fun _ -> close_and_return (); let n = offered 5 in try_bad (); n) in
  check "a pause that grows before each next one" (pauses = [ 1; 2; 4; 8; 16; 32; 60; 60 ]) "%s s" (show pauses);
  close_and_return ();
  ignore (offered 5);
  let r = connect 5 in
  settle ();
  let read = send r in
  Mirage_sleep.pass (Int64.mul 60L second);
  break ();
  settle ();
  check "a connection that breaks is given back" (read && back_state 5 = "6" && !Xen_os.Eventchn.bound = 0) "state %s; %s"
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
  (* A step of giving the connection back fails: the others are done *)
  let t, served, _ = serve 5 in
  ignore (connect 5);
  settle ();
  Xen_os.Eventchn.fail_unbind := true;
  destroy 5;
  settle ();
  Xen_os.Eventchn.fail_unbind := false;
  let logged = List.length !errors in
  Mirage_sleep.pass second;
  settle ();
  check "a step of the teardown that fails" (logged = 1 && held () = nothing && back_state 5 = "none" && not (Lwt.is_sleeping served))
    "%d errors logged; %s; the thread %s" logged (held ()) (state served);
  Client_vif.stop t;
  (* XenStore refuses a read *)
  let t, _, _ = serve 5 in
  let refused = ref 0 in
  (Xs_store.refuse :=
     function
     | Xs_protocol.Request.PathOp (p, Read) when p = front 5 ^ "/state" && !refused = 0 -> incr refused; Some "EIO"
     | _ -> None);
  ignore (connect 5);
  settle ();
  let failed = back_state 5 = "6" in
  close_and_return ();
  ignore (offered 5);
  let r = connect 5 in
  settle ();
  check "an error of XenStore's does not lose the vif" (!refused = 1 && failed && send r) "state %s; %s"
    (back_state 5) (held ());
  destroy 5;
  settle ();
  Client_vif.stop t;
  (* or the write that tells the client that it is connected *)
  let refused = ref 0 in
  let refuse = function
    | Xs_protocol.Request.PathOp (p, Write "4") when p = back 5 ^ "/state" && !refused = 0 -> incr refused; Some "EIO"
    | _ -> None
  in
  let t, served, _ = serve ~refuse 5 in
  let r = connect 5 in
  settle ();
  let failed = back_state 5 = "6" && !Xen_os.Eventchn.bound = 0 in
  Mirage_sleep.pass second;
  settle ();
  check "a connection that its client is not told of is made again" (!refused = 1 && failed && back_state 5 = "4" && send r)
    "states written: %s; %s" (written ()) (held ());
  destroy 5;
  settle ();
  removed ~failed:1 "and goes as any other" 5 (t, served);
  (* or a write, while the vif is offered *)
  let refused = ref 0 in
  let refuse = function
    | Xs_protocol.Request.PathOp (p, Write _) when String.starts_with ~prefix:(back 5 ^ "/feature-") p && !refused = 0 ->
        incr refused;
        Some "EIO"
    | _ -> None
  in
  let t, served, _ = serve ~refuse 5 in
  let after_it = held () in
  ignore (offered 5);
  let r = connect 5 in
  settle ();
  check "nor does it leave a transaction open" (!refused = 1 && !Xs_store.open_transactions = [] && send r) "%s; then %s" after_it
    (held ());
  destroy 5;
  settle ();
  removed ~failed:1 "a vif that was offered twice" 5 (t, served)

(* dom0 can take the vif away at any time: libxl fails the detach if the
   directory is not gone 10 s after its request, and does not remove it then *)
let detached () =
  let bad () = ignore (connect ~granted:false 5); settle () in
  let front_goes = List.iter (fun s -> front_state 5 s; settle ()) in
  let fail_and_return n =
    for i = 1 to n do bad (); front_goes [ "5"; "6"; "1" ]; if i < n then ignore (offered 5) done
  in
  let break_link = ref ignore in
  let serve domid = let t, served, break = serve domid in break_link := break; (t, served) in
  (* A client that begins anew just before we look at it, to close: we ask it
     for nothing, and leave our own state as it is *)
  let break_and_begin_anew () =
    ignore (connect 5);
    settle ();
    let before = !Xs_store.before in
    (Xs_store.before :=
       fun r ->
         (match r with
         | Xs_protocol.Request.PathOp (p, Read) when p = front 5 ^ "/state" ->
             Xs_store.before := before;
             front_state 5 "1"
         | _ -> ());
         before r);
    !break_link ();
    settle ();
    if back_state 5 <> "4" then failwith ("we are at " ^ back_state 5)
  in
  List.iter
    (fun (state, reach) ->
      let t, served = serve 5 in
      reach ();
      Xs_store.atomically (fun () -> detach_vif 5);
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
      ("in the pause while its client is at Initialising, we at Connected", break_and_begin_anew);
    ];
  (* What else can end the wait for that must not end the pause *)
  let t, _ = serve 5 in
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
  settle ();
  (* The client can remove its frontend's state itself, and write it back as
     soon as we have seen that: after which of our requests, it can try *)
  let early reach =
    List.filter
      (fun after ->
        let t, _ = serve 5 in
        reach ();
        let requests = ref 0 in
        (Xs_store.before :=
           fun _ ->
             incr requests;
             if !requests = after then front_state 5 "1");
        Xs_store.rm (front 5 ^ "/state");
        settle ();
        (Xs_store.before := fun _ -> ());
        let offered = offered 5 <= 2 in
        destroy 5;
        settle ();
        Client_vif.stop t;
        Mirage_sleep.pass (Int64.mul 2L second);
        settle ();
        offered)
      (List.init 20 succ)
  in
  let show = function [] -> "none" | l -> String.concat "," (List.map string_of_int l) in
  let after_failures = early (fun () -> fail_and_return 4)
  and at_connected = early (fun () -> fail_and_return 3; ignore (offered 5); break_and_begin_anew ()) in
  check "nor does its client" (after_failures = [] && at_connected = [])
    "offered within 2 s if its state is back after our request %s; if we were left at Connected, after our request %s"
    (show after_failures) (show at_connected);
  settle ()

(* dom0 removes the directory without asking, or asks for the end, just
   before one of our writes: that write must not make the directory again,
   which nobody would remove then *)
let taken_while_connecting () =
  let gone () = Xs_store.read_opt "backend/vif/5" = None in
  let at reached act =
    let acted = ref false in
    let t, served, _ =
      serve 5 ~refuse:(function
        | Xs_protocol.Request.PathOp (p, Write v) when (not !acted) && reached p v -> acted := true; act (); None
        | _ -> None)
    in
    ignore (connect 5);
    settle ();
    (!acted, t, served)
  in
  let offered p _ = String.starts_with ~prefix:(back 5 ^ "/feature-") p and connected p v = p = back 5 ^ "/state" && v = "4" in
  List.iter
    (fun (name, reached) ->
      let acted, t, served =
        at reached (fun () -> List.iter Xs_store.rm [ front 5; "backend/vif/5" ])
      in
      let at_once = gone () in
      Client_vif.stop t;
      settle ();
      Mirage_sleep.pass second;
      settle ();
      check ("removed while " ^ name) (acted && at_once && gone () && held () = nothing && not (Lwt.is_sleeping served))
        "the directory is %s; %s; the thread %s" (if gone () then "gone" else "there") (held ()) (state served);
      let acted, t, served = at reached (fun () -> Xs_store.atomically (fun () -> detach_vif 5)) in
      if not acted then failwith "dom0 has not acted";
      removed ("detached while " ^ name) 5 (t, served))
    [ ("it is offered", offered); ("its client connects", connected) ]

(* The connection breaks as soon as it is made, when our wait for its
   client's close has only begun: before any answer of XenStore's *)
let breaks_at_once () =
  let connection ~breaks_at =
    let requests = ref (-1) and broken = ref false and break = ref ignore in
    let t, _, b =
      serve 5 ~refuse:(fun r ->
          (match r with
          | Xs_protocol.Request.PathOp (p, Write "4") when p = back 5 ^ "/state" -> requests := 0
          | _ -> if !requests >= 0 then incr requests);
          if !requests = breaks_at && not !broken then begin
            broken := true;
            Xs_store.hold ();
            Lwt.async (fun () -> Lwt.pause () >>= fun () -> !break (); Lwt.pause () >|= Xs_store.release)
          end;
          None)
    in
    break := b;
    ignore (connect 5);
    settle ();
    Mirage_sleep.pass second;
    settle ();
    let holds = held () and states = written () in
    destroy 5;
    settle ();
    Mirage_sleep.pass second;
    Client_vif.stop t;
    settle ();
    (holds, states, held ())
  in
  let usual, _, _ = connection ~breaks_at:(-2) in
  let all = List.map (fun n -> (n, connection ~breaks_at:n)) (List.init 12 succ) in
  let broken = List.filter (fun (_, (_, states, _)) -> states <> "2,4") all in
  let wrong = List.filter (fun (_, (holds, states, left)) -> holds <> usual || states <> "2,4,5,6,2,4" || left <> nothing) broken in
  check "a connection that breaks as soon as it is made" (List.length broken >= 5 && wrong = [])
    "before the answers to %s; then %s; %s" (String.concat "," (List.map (fun (n, _) -> string_of_int n) broken)) usual
    (match wrong with
    | [] -> "never anything else"
    | (n, (holds, states, left)) :: _ -> Printf.sprintf "but with the %dth: states %s; %s; then %s" n states holds left)

(* ---- Two connections with one address (Address) ---- *)

let one_address () =
  let addresses = Address.create () in
  let ip = Ipaddr.V4.of_string_exn "10.137.0.5" and other = Ipaddr.V4.of_string_exn "10.137.0.6" in
  (* Netcore.Client_eth: one link for an address, and never one over another *)
  let receives : (Ipaddr.V4.t * string) list ref = ref [] and sends = ref [] and clashes = ref 0 in
  let connect ?(ip = ip) ?(place = Address.new_place ()) name =
    let gain () =
      if List.mem_assoc ip !receives then incr clashes;
      receives := (ip, name) :: !receives;
      sends := name :: !sends
    and lose () =
      if not (List.mem (ip, name) !receives) then incr clashes;
      receives := List.filter (( <> ) (ip, name)) !receives;
      sends := List.filter (( <> ) name) !sends
    in
    let h = Address.take addresses ip place ~name ~gain ~lose in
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
  (* a vif that has connected before keeps its place among them *)
  let place = Address.new_place () in
  let first_ends = connect ~place "first" in
  let second_ends = connect "second" in
  first_ends ();
  let first_ends = connect ~place "first" in
  check "one that comes back takes it from no newer one" (is [ "another"; "second" ]) "%s" (shown ());
  second_ends ();
  check "but has it after that one" (is [ "another"; "first" ]) "%s" (shown ());
  first_ends ();
  another_ends ();
  check "all gone" (is [] && Address.Map.is_empty addresses.holders) "%s" (shown ());
  check "never two at a time" (!clashes = 0) "%d times" !clashes

(* XenStore can refuse any request. Each one of a client's close, and each one
   of the vif's removal, is refused in turn, alone and with the next one: the
   client is served again, and the vif goes, within seconds. The client's
   driver takes each step when it sees ours, as Linux' and Windows' do. *)
let refused () =
  let doing : [ `Start | `Close | `Work ] ref = ref `Start and closes = ref 0 and rings = ref None in
  let driver () =
    let state s = if Xs_store.read_opt (front 5 ^ "/state") <> Some s then front_state 5 s in
    if Xs_store.read_opt (front 5 ^ "/state") <> None then
      match (!doing, back_state 5) with
      | `Start, "2" when !closes > 0 -> decr closes; doing := `Close
      | `Start, "2" -> rings := Some (connect 5); doing := `Work
      | (`Start | `Close), "4" | `Close, "2" -> state "5"
      | (`Start | `Close), "5" -> state "6"
      | `Start, "6" -> state "1"
      | `Close, "6" -> doing := `Start
      | _ -> ()
  in
  let works () = match (!doing, !rings) with `Work, Some r when back_state 5 = "4" -> send r | _ -> false in
  let until limit ok =
    let rec go n =
      for _ = 1 to 6 do settle (); driver () done;
      ok () || (n > 0 && begin Mirage_sleep.pass (Int64.div second 4L); go (n - 1) end)
    in
    go (4 * limit)
  in
  (* libxl waits 10 s for our Closed, then, by force, once more, and as long
     for the end of the directory *)
  let taken_away () =
    detach_vif 5;
    let closed () = back_state 5 = "6" || back_state 5 = "none" in
    (until 10 closed || begin Xs_store.rm (front 5); detach_vif 5; until 10 closed end)
    && until 10 (fun () -> back_state 5 = "none")
  in
  let left = ref 0 and row = ref 1 and armed = ref false in
  let refuse kind r =
    if !armed && kind r then begin
      decr left;
      if !left <= 0 && !left > - !row then Some "EIO" else None
    end
    else None
  in
  let each_in_turn ?(watches = true) name ~first then_ =
    List.iter
      (fun (what, kind, n) ->
        let bad = ref [] and left_over = ref [] and cases = ref 0 and longest = ref 0L in
        let rec case k =
          doing := `Start;
          rings := None;
          closes := if first then 0 else 1;
          left := k;
          row := n;
          armed := not first;
          let t, served, _ = serve ~refuse:(refuse kind) 5 in
          let connected = (not first) || until 20 works in
          if first then Mirage_sleep.pass second;
          let since = !Mirage_sleep.now in
          armed := true;
          let good = connected && then_ () in
          armed := false;
          longest := max !longest (Int64.sub !Mirage_sleep.now since);
          if not good then bad := Printf.sprintf "%d (we are at %s)" k (back_state 5) :: !bad;
          if back_state 5 <> "none" then destroy 5;
          let gone = until 20 (fun () -> back_state 5 = "none") in
          Client_vif.stop t;
          settle ();
          if (not gone) || held () <> nothing || Lwt.is_sleeping served then
            left_over := Printf.sprintf "%d (%s)" k (held ()) :: !left_over;
          if !left <= 0 then begin incr cases; if k < 200 then case (k + 1) end
        in
        case 1;
        let shown = function [] -> "" | l -> "; not with number " ^ String.concat ", " (List.rev l) in
        check (Printf.sprintf "%s, %s refused" name what) (!bad = [] && !cases > 0) "%d requests, at most %.2f s%s" !cases
          (Int64.to_float !longest /. 1e9) (shown !bad);
        check (Printf.sprintf "%s, %s refused: nothing is left" name what) (!left_over = []) "%d requests%s" !cases
          (shown !left_over))
      (let open Xs_protocol.Request in
       let read = function PathOp (_, (Read | Directory)) -> true | _ -> false
       and write = function PathOp (_, (Write _ | Rm)) -> true | _ -> false
       and commit = function Transaction_end true -> true | _ -> false
       and watch = function Watch _ -> true | _ -> false in
       [ ("a read", read, 1); ("two reads", read, 2); ("a write", write, 1); ("two writes", write, 2);
         ("a commit", commit, 1); ("two commits", commit, 2) ]
       @ if watches then [ ("a watch", watch, 1); ("two watches", watch, 2) ] else [])
  in
  each_in_turn "a client closes once before it connects" ~first:false (fun () -> until 20 works);
  each_in_turn "a client closes and comes back" ~first:true (fun () -> doing := `Close; until 20 works);
  each_in_turn "dom0 takes a vif away" ~watches:false ~first:true (fun () -> doing := `Close; taken_away ())

let () =
  one_address ();
  which_clients ();
  other_errors ();
  one_connection ();
  comes_back ();
  goes ();
  stays ();
  fails ();
  detached ();
  taken_while_connecting ();
  breaks_at_once ();
  refused ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
