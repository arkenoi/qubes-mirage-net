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

let () =
  watch_events ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
