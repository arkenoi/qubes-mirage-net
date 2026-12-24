(* New for qubes-mirage-net: what the unikernel does with XenStore, run
   natively against a xenstored in memory (xs_store.ml). *)
open Lwt.Infix
module Xs = Xs_client_lwt.Client (Xs_store.IO)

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
  Lwt_main.run (go 50)

let live_bytes () =
  Gc.full_major ();
  Gc.full_major ();
  (Gc.stat ()).Gc.live_words * (Sys.word_size / 8)

(* ---- The client: watch events ---- *)

(* Netback's wait for a client's frontend to close is on a key the client
   writes: each write is an event, and the wait goes on. *)
let watch_events () =
  let state = "/local/domain/7/device/vif/0/state" in
  Xs_store.write state "4";
  let c = Lwt_main.run (Xs.make ()) in
  let reads = ref 0 in
  let closed =
    Xs.wait c (fun h ->
        Xs.read h state >>= fun s ->
        incr reads;
        if s = "6" then Lwt.return_unit else Lwt.fail Xs_protocol.Eagain)
  in
  settle ();
  let n = 20_000 in
  let base = live_bytes () in
  let reads0 = !reads in
  for _ = 1 to n do
    Xs_store.write state "4";
    settle ()
  done;
  let kept = live_bytes () - base in
  check "watch events are forgotten" (kept < 65536) "%d events, %d bytes kept (%.1f per event)" n kept
    (float kept /. float n);
  check "each event is looked at" (!reads - reads0 = n) "%d reads of the state for %d events" (!reads - reads0) n;
  let base = live_bytes () in
  for _ = 1 to n do
    Xs_store.event state "999:xs_client.wait";
    settle ()
  done;
  let kept = live_bytes () - base in
  check "events of a watch that has ended are forgotten" (kept < 65536) "%d events, %d bytes kept" n kept;
  (* and the reader is still there *)
  let v = Lwt_main.run (Lwt.pick [ Xs.immediate c (fun h -> Xs.read h state); (Lwt_unix.sleep 2. >|= fun () -> "no answer") ]) in
  check "requests are answered after them" (v = "4") "read %S" v;
  Xs_store.write state "6";
  settle ();
  check "the wait still ends" (Lwt.state closed = Lwt.Return ()) "the state is Closed";
  check "and takes its watch back" (!Xs_store.watches = []) "%d watches" (List.length !Xs_store.watches)

(* ---- The client: transactions ---- *)

(* xenstored keeps a transaction open until it is told of its end, and refuses a
   domain that has ten of them the next: one whose body fails is ended. *)
let transactions () =
  let path = "/local/domain/7/data/note" in
  let c = Lwt_main.run (Xs.make ()) in
  let run ?(cancel = false) body =
    Xs_store.write path "0";
    let t = Lwt.catch (fun () -> Xs.transaction c (fun h -> Xs.write h path "1" >>= fun () -> body h)) Lwt.fail in
    settle ();
    if cancel then Lwt.cancel t;
    settle ();
    let left = List.length !Xs_store.open_transactions in
    Xs_store.open_transactions := [];
    let how = match Lwt.state t with Lwt.Return s -> s | Lwt.Fail ex -> Printexc.to_string ex | Lwt.Sleep -> "goes on" in
    (how, Option.get (Xs_store.read_opt path), left)
  in
  let is name (how, v, left) expected =
    check name ((how, v, left) = expected) "%s; the key is %s; %d transactions open" how v left in
  let exit = Printexc.to_string Exit in
  is "a transaction" (run (fun h -> Xs.read h path)) ("1", "1", 0);
  is "one whose body fails" (run (fun h -> Xs.read h path >>= fun _ -> Lwt.fail Exit)) (exit, "0", 0);
  is "one whose body raises" (run (fun _ -> raise Exit)) (exit, "0", 0);
  is "one that is given up" (run ~cancel:true (fun _ -> fst (Lwt.task ()))) (Printexc.to_string Lwt.Canceled, "0", 0);
  Xs_store.refuse := (function Xs_protocol.Request.Transaction_end _ -> Some "EIO" | _ -> None);
  let how, v, _ = run (fun _ -> Lwt.fail Exit) in
  Xs_store.refuse := (fun _ -> None);
  check "one whose body fails, and xenstored refuses its end" (how = exit && v = "0") "%s; the key is %s" how v

let () =
  watch_events ();
  transactions ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
