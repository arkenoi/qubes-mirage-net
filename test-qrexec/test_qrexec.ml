(* New for qubes-mirage-net: unikernel/qrexec_agent.ml built natively, with
   the vendored mirage-qubes and ocaml-vchan, over vchans in memory
   (vchan_xen.ml). The test is dom0: its qrexec-daemon at the other end of
   the agent's control vchan, and the other end of each call. *)
open Lwt.Infix
module Agent = Qrexec_agent
module V = Vchan_xen

let passed = ref 0
let failed = ref 0

let check name ok fmt =
  Printf.ksprintf
    (fun s ->
      Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") name s;
      incr (if ok then passed else failed))
    fmt

let settle () =
  let rec go n = if n = 0 then Lwt.return_unit else Lwt.pause () >>= fun () -> go (n - 1) in
  Lwt_main.run (go 200)

let seconds n =
  Mirage_sleep.pass (Int64.mul (Int64.of_int n) 1_000_000_000L);
  settle ()

(* what the agent logs as a warning or an error *)
let logged = ref []

let () =
  Logs.set_level (Some Logs.Warning);
  Logs.set_reporter
    { Logs.report =
        (fun _ _ ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf (fun s -> logged := s :: !logged; over (); k ()) fmt)) };
  Lwt.async_exception_hook :=
    fun e -> check "no detached thread ends with an exception" false "%s" (Printexc.to_string e)

let port n = match Vchan.Port.of_string (string_of_int n) with Ok p -> p | Error (`Msg m) -> failwith m

let le32 n =
  let b = Bytes.create 4 in
  Bytes.set_int32_le b 0 (Int32.of_int n);
  Bytes.to_string b

let get32 s i = Int32.to_int (String.get_int32_le s i)

(* messages: the type, the length, the body *)
let msg ty body = le32 ty ^ le32 (String.length body) ^ body
let stdin = 0x190 and stdout = 0x191 and exit_code = 0x193
let exec_cmdline = 0x200 and service_connect = 0x202 and service_refused = 0x203
let terminated = 0x211 and trigger_service3 = 0x212 and hello = 0x300
let version3 = msg hello (le32 3)

let send flow s =
  Lwt.async (fun () -> V.write flow (Cstruct.of_string s) >|= ignore);
  settle ()

(* all that comes out of a vchan, until it ends *)
type heard = { data : Buffer.t; mutable over : bool }

let hear flow =
  let h = { data = Buffer.create 100; over = false } in
  let rec go () =
    V.read flow >>= function
    | Ok (`Data d) -> Buffer.add_string h.data (Cstruct.to_string d); go ()
    | _ -> h.over <- true; Lwt.return_unit
  in
  Lwt.async go;
  h

let messages h =
  let s = Buffer.contents h.data in
  let rec go i =
    if i = String.length s then []
    else if i + 8 > String.length s || i + 8 + get32 s (i + 4) > String.length s then [ (-1, "cut off") ]
    else
      let n = get32 s (i + 4) in
      (get32 s i, String.sub s (i + 8) n) :: go (i + 8 + n)
  in
  go 0

let show l =
  String.concat ", "
    (List.map
       (fun (ty, body) ->
         if String.length body > 40 then Printf.sprintf "0x%x of %d bytes" ty (String.length body)
         else Printf.sprintf "0x%x %S" ty body)
       l)

(* what a service here had: its user, the length of its command and of its
   input. It answers with the last, and ends with 3. *)
let runs = ref []

let service ~user cmd flow =
  let rec go n =
    Agent.Flow.read flow >>= function
    | `Ok d -> go (n + String.length d)
    | `Eof ->
        runs := (user, String.length cmd, n) :: !runs;
        Agent.Flow.writef flow "read %d" n >|= fun () -> 3
  in
  go 0

(* An agent; the daemon's end of the control vchan, and what comes there *)
let agent () =
  let t = Agent.connect ~domid:0 () in
  settle ();
  let daemon = Lwt_main.run (V.client ~domid:1 ~port:(port 512) ()) in
  let told = hear daemon in
  send daemon version3;
  let t = match Lwt.state t with Lwt.Return t -> t | _ -> failwith "the agent does not connect" in
  if messages told <> [ (hello, le32 3) ] then failwith "the agent's hello";
  Buffer.clear told.data;
  let listening = Agent.listen t service in
  settle ();
  (t, daemon, told, listening)

let ports = ref 512

(* dom0 calls: it offers a vchan and tells the agent, with the name of the
   domain [from]. *)
let call ?(from = 0) ?(cmd = "user:service") daemon =
  incr ports;
  let server = V.server ~domid:1 ~port:(port !ports) ~read_size:65536 ~write_size:65536 () in
  settle ();
  let params = le32 from ^ le32 !ports in
  send daemon (msg exec_cmdline (params ^ cmd ^ "\000"));
  (match Lwt.state server with Lwt.Return flow -> Some (flow, hear flow) | _ -> None), params

let close flow = Lwt.async (fun () -> V.close flow); settle ()

(* the end of a call from dom0, as dom0 sees it *)
let answer n code = [ (hello, le32 3); (stdout, Printf.sprintf "read %d\n" n); (stdout, ""); (exit_code, le32 code) ]

(* one ordinary call, with [input]: is it served, and does dom0 hear of its
   end? *)
let served ?(input = [ "abc" ]) ?cmd daemon told =
  Buffer.clear told.data;
  runs := [];
  match call ?cmd daemon with
  | None, _ -> false
  | Some (flow, out), params ->
      send flow version3;
      List.iter (fun s -> send flow (msg stdin s)) input;
      send flow (msg stdin "");
      let n = List.fold_left (fun n s -> n + String.length s) 0 input in
      let length = match cmd with None -> 7 | Some c -> String.length c - 5 in
      let ok =
        messages out = answer n 3 && out.over
        && !runs = [ ("user", length, n) ]
        && messages told = [ (terminated, params) ]
      in
      close flow;
      ok

(* what is mapped and shared, and who waits for the clock *)
let held () = (!V.Memory.mapped, Hashtbl.length V.Memory.shared, List.length !Mirage_sleep.sleepers)
let show_held (m, s, w) = Printf.sprintf "%d mapped, %d shared, %d waiting for the clock" m s w

(* ocaml-vchan: who reads or writes at an end after closing it is told so. A
   client's pages are unmapped then, and to look at them ends the test. *)
let closed_end () =
  List.iter
    (fun size ->
      List.iter
        (fun role ->
          incr ports;
          let server = V.server ~domid:1 ~port:(port !ports) ~read_size:size ~write_size:size () in
          settle ();
          let client = Lwt_main.run (V.client ~domid:0 ~port:(port !ports) ()) in
          let server = Lwt_main.run server in
          let ours, theirs = if role = "client" then (client, server) else (server, client) in
          send theirs "not read";
          close ours;
          let read = V.read ours and written = V.write ours (Cstruct.of_string "x") in
          let written' = V.writev ours [ Cstruct.of_string "x"; Cstruct.of_string "y" ] in
          settle ();
          close ours;
          let ok =
            Lwt.state read = Lwt.Return (Ok `Eof)
            && Lwt.state written = Lwt.Return (Error `Closed)
            && Lwt.state written' = Lwt.Return (Error `Closed)
          in
          check "a vchan's end once closed" ok "the %s's, rings of %d bytes: read, written and closed again, it is told that the vchan is closed: %b"
            role size ok;
          close theirs)
        [ "client"; "server" ])
    [ 1024; 65536 ]

let from_dom0 () =
  let _, daemon, told, _ = agent () in
  let before = held () in
  logged := [];
  let ok = served daemon told in
  check "a call from dom0" ok "its input read, its output, the end of it, the exit code and the end of the connection told: %b" ok;
  let long = served ~input:[ String.make 65536 'x'; String.make 65536 'y' ] ~cmd:("user:" ^ String.make 65521 'c') daemon told in
  check "the longest messages" long "a command of 65535 bytes in all, 64 KiB twice as its input: %b" long;
  let refused, params = call ~from:7 daemon in
  let told' = messages told in
  check "a call from another qube"
    (refused = None && !V.Memory.mapped = (let m, _, _ = before in m) && List.mem (terminated, params) told' && List.length !logged = 1)
    "nothing of it is mapped, the daemon hears that it is over (%s), one line says so" (show told');
  Hashtbl.remove V.Config.offered (string_of_int !ports);
  let after = served daemon told in
  check "the call after it" after "served: %b" after

(* What dom0 must not send within a call ends that call, with the service's
   exit code, and nothing else. *)
let wrong_message () =
  let _, daemon, told, _ = agent () in
  List.iter
    (fun (what, wrong, n, warnings) ->
      Buffer.clear told.data;
      logged := [];
      let before = held () in
      match call daemon with
      | None, _ -> check "a message a call does not have" false "%s: not connected" what
      | Some (flow, out), params ->
          send flow version3;
          send flow (msg stdin "abc");
          send flow wrong;
          let heard = messages out and told' = messages told in
          let (m, _, w) = held () and (m', _, w') = before in
          close flow;
          let after = served daemon told in
          check "a message a call does not have"
            (heard = answer n 3 && out.over && told' = [ (terminated, params) ] && (m, w) = (m', w')
             && List.length !logged = warnings && after)
            "%s: dom0 hears %s; the daemon %s; the next call is served: %b" what (show heard) (show told') after)
    [ ("an unknown one", msg 0x777 "x", 3, 1);
      ("one of the control vchan", msg service_connect (String.make 40 'x'), 3, 1);
      ("65537 bytes long", le32 stdin ^ le32 65537, 3, 1);
      ("2147483647 bytes long", le32 stdin ^ le32 0x7fffffff, 3, 1);
      ("-1 byte long", le32 stdin ^ le32 (-1), 3, 1) ];
  List.iter
    (fun (what, first, answered) ->
      Buffer.clear told.data;
      logged := [];
      let before = held () in
      match call daemon with
      | None, _ -> check "a call that does not begin with a hello" false "%s: not connected" what
      | Some (flow, out), params ->
          send flow first;
          let heard = messages out and told' = messages told in
          let (m, _, w) = held () and (m', _, w') = before in
          close flow;
          let after = served daemon told in
          check "a call that does not begin with a hello"
            (heard = answered && out.over && told' = [ (terminated, params) ] && (m, w) = (m', w')
             && List.length !logged = 1 && after)
            "%s: dom0 hears %s and the end: %b; the daemon %s; the next call is served: %b" what
            (if heard = [] then "nothing" else show heard) out.over (show told') after)
    [ ("3 bytes of one", msg hello "abc", []); ("8 bytes", msg hello (le32 3 ^ le32 0), []);
      ("input", msg stdin "abc", []);
      (* the agent's own is out before it compares the versions *)
      ("version 1", msg hello (le32 1), [ (hello, le32 3) ]) ]

(* The agent's own calls: what the caller hears *)
let caller heard = function
  | `Ok flow ->
      let note s = heard := s :: !heard in
      let rec go () =
        Agent.Client_flow.read flow >>= function
        | `Stdout s -> note ("stdout " ^ s); go ()
        | `Stderr s -> note ("stderr " ^ s); go ()
        | `Exit_code c -> note (Printf.sprintf "exit code %ld" c); Lwt.return_unit
        | `Eof -> note "the end"; Lwt.return_unit
      in
      Agent.Client_flow.write flow "" >>= fun _ -> go () >>= fun () -> Agent.Client_flow.close flow
  | `Permission_denied -> heard := "denied" :: !heard; Lwt.return_unit
  | `Closed -> heard := "closed" :: !heard; Lwt.return_unit
  | `Error e -> heard := ("error: " ^ e) :: !heard; Lwt.return_unit

let timeout () = Mirage_sleep.ns 15_000_000_000L

(* A call to dom0, and the number the daemon hears it by *)
let ask ?(service = "liteqube.SignalWifi+x") t told =
  Buffer.clear told.data;
  let heard = ref [] in
  let sent = Agent.qrexec ~timeout:(timeout ()) t ~vm:"dom0" ~service (caller heard) in
  settle ();
  let id = match messages told with [ (_, body) ] when String.length body > 96 -> String.sub body 64 32 | _ -> "" in
  (heard, id, Lwt.state sent = Lwt.Return `Ok)

(* The daemon's answer: a vchan the agent offers and dom0 connects to *)
let connected daemon id =
  incr ports;
  let params = le32 0 ^ le32 !ports in
  send daemon (msg service_connect (params ^ id));
  let flow = Lwt_main.run (V.client ~domid:1 ~port:(port !ports) ()) in
  (params, flow, hear flow)

let to_dom0 () =
  let t, daemon, told, listening = agent () in
  let before = held () in
  logged := [];
  (* one from beginning to end *)
  let heard, id, sent = ask t told in
  let request = messages told in
  let pad s n = s ^ String.make (n - String.length s) '\000' in
  check "a call to dom0, its request"
    (sent && String.length id = 32 && id.[31] = '\000'
     && request = [ (trigger_service3, pad "dom0" 64 ^ id ^ "liteqube.SignalWifi+x\000") ])
    "%s, its number %S" (show request) id;
  Buffer.clear told.data;
  let params, flow, out = connected daemon id in
  send flow version3;
  let begun = messages out in
  List.iter (send flow) [ msg stdout "done"; msg stdout ""; msg exit_code (le32 0) ];
  let told' = messages told in
  close flow;
  seconds 15;
  check "a call to dom0"
    (begun = [ (hello, le32 3); (stdin, "") ] && !heard = [ "exit code 0"; "stdout done" ]
     && told' = [ (terminated, params) ] && held () = before && !logged = [])
    "dom0 hears %s; the caller %s; the daemon %s; %s" (show begun) (String.concat ", " (List.rev !heard)) (show told')
    (show_held (held ()));
  (* refused by dom0's policy *)
  let heard, id, _ = ask t told in
  send daemon (msg service_refused id);
  send daemon (msg service_refused id);
  seconds 15;
  check "a call dom0 refuses" (!heard = [ "denied" ] && held () = before && List.length !logged = 1)
    "the caller hears %s, once; a second refusal is logged (%d lines)" (String.concat ", " !heard) (List.length !logged);
  (* no answer *)
  let heard, id, _ = ask t told in
  seconds 14;
  let early = !heard in
  seconds 1;
  let late = !heard in
  Buffer.clear told.data;
  let params, flow, out = connected daemon id in
  send flow version3;
  let told' = messages told in
  close flow;
  check "a call dom0 does not answer"
    (early = [] && late = [ "error: no answer from dom0" ] && !heard = late && out.over && told' = [ (terminated, params) ]
     && held () = before)
    "the caller hears %s after 15 s; an answer that comes later is closed: %b, and the daemon hears %s" (String.concat ", " late)
    out.over (show told');
  (* an answer that does not go on, or goes on wrongly *)
  List.iter
    (fun (what, first) ->
      let heard, id, _ = ask t told in
      Buffer.clear told.data;
      logged := [];
      let params, flow, out = connected daemon id in
      if first = "" then seconds 15 else send flow first;
      let told' = messages told in
      close flow;
      seconds 15;
      check "a call to dom0 without a hello"
        (List.length !heard = 1 && String.starts_with ~prefix:"error: " (List.hd !heard) && out.over
         && told' = [ (terminated, params) ] && held () = before && List.length !logged = 1)
        "%s: the caller hears %s; its vchan is closed: %b; the daemon hears %s" what (String.concat ", " !heard) out.over (show told'))
    [ ("nothing for 15 s", ""); ("3 bytes of one", msg hello "abc"); ("output", msg stdout "abc") ];
  (* the names a service may have: the daemon ends itself at a longer one *)
  let heard, id, sent = ask ~service:(String.make 64999 's') t told in
  let request = messages told in
  send daemon (msg service_refused id);
  check "the longest name of a service"
    (sent && request = [ (trigger_service3, pad "dom0" 64 ^ id ^ String.make 64999 's' ^ "\000") ] && !heard = [ "denied" ])
    "64999 characters: one message, %s" (show request);
  List.iter
    (fun (what, service) ->
      Buffer.clear told.data;
      let refused =
        match Agent.qrexec t ~vm:"dom0" ~service (caller (ref [])) with
        | exception Invalid_argument m -> m
        | _ -> settle (); "nothing"
      in
      settle ();
      check "a name dom0 does not take" (refused <> "nothing" && messages told = [])
        "%s: refused with %S, %s to the daemon" what refused (match messages told with [] -> "nothing" | l -> show l))
    [ ("65000 characters", String.make 65000 's'); ("a NUL in it", "a\000b") ];
  seconds 15;
  (* many, one after another *)
  for _ = 1 to 100 do
    let _, id, _ = ask t told in
    let _, flow, _ = connected daemon id in
    send flow version3;
    send flow (msg exit_code (le32 0));
    close flow;
    seconds 15
  done;
  let many = held () in
  for _ = 1 to 100 do ignore (served daemon told) done;
  check "a hundred calls each way" (many = before && held () = before) "%s before, %s after them" (show_held before)
    (show_held (held ()));
  (* the end of the control vchan *)
  let going_on = Lwt.is_sleeping listening in
  let heard, _, _ = ask t told in
  close daemon;
  let ended = not (Lwt.is_sleeping listening) in
  let heard', _, _ = ask t told in
  settle ();
  check "the end of the control vchan" (going_on && ended && !heard' = [ "error: dom0 closed connection" ])
    "the agent's listener ends: %b; the next call's caller hears %s" ended (String.concat ", " !heard');
  ignore heard

let () =
  closed_end ();
  from_dom0 ();
  wrong_message ();
  to_dom0 ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  if !failed > 0 then exit 1
