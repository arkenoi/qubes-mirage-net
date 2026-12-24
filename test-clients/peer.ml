(* New for qubes-mirage-net's native test of the client side: what its two
   programs share, the checks and dom0 and a client qube, played on the
   xenstored in memory. *)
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

(* What the unikernel logs at error level, and what as a warning *)
let errors = ref []
let warnings = ref []

let () =
  let report _src level ~over k msgf =
    msgf (fun ?header:_ ?tags:_ fmt ->
        Format.kasprintf
          (fun s ->
            (match level with
            | Logs.Error -> errors := s :: !errors
            | Logs.Warning -> warnings := s :: !warnings
            | _ -> ());
            over ();
            k ())
          fmt)
  in
  Logs.set_reporter { Logs.report };
  Logs.set_level (Some Logs.Info)

let second = 1_000_000_000L

let state p =
  match Lwt.state p with Lwt.Sleep -> "goes on" | Lwt.Return _ -> "has ended" | Lwt.Fail e -> "has failed: " ^ Printexc.to_string e

let reset () =
  Hashtbl.reset Xs_store.nodes;
  Xs_store.watches := [];
  Xs_store.open_transactions := [];
  Hashtbl.reset Xs_store.transaction;
  (Xs_store.before := fun _ -> ());
  (Xs_store.refuse := fun _ -> None);
  errors := [];
  warnings := []

(* The client's netfront, played by the test: what it writes to XenStore,
   and its transmit ring, enough of it to see whether anyone reads it. *)
let front domid = Printf.sprintf "/local/domain/%d/device/vif/0" domid
let back domid = Printf.sprintf "backend/vif/%d/0" domid
let back_state domid = Option.value ~default:"none" (Xs_store.read_opt (back domid ^ "/state"))

(* What dom0 writes, in one transaction: both directories, each end's state
   Initialising *)
let plug ?ip domid =
  let ip = Option.value ~default:(Printf.sprintf "10.137.0.%d" domid) ip in
  let b = back domid and f = front domid in
  Xs_store.atomically @@ fun () ->
  List.iter
    (fun (k, v) -> Xs_store.write k v)
    [ (b ^ "/frontend", f); (b ^ "/frontend-id", string_of_int domid); (b ^ "/online", "1"); (b ^ "/state", "1");
      (b ^ "/ip", ip); (f ^ "/backend", Xs_store.home ^ b); (f ^ "/backend-id", "3");
      (f ^ "/state", "1"); (f ^ "/mac", Printf.sprintf "00:16:3e:5e:6c:%02x" domid) ]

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

(* One frame from the client; whether its request was answered *)
let send r frame =
  let page = Io_page.get 1 in
  Cstruct.blit_from_string frame 0 (Io_page.to_cstruct page) 0 (String.length frame);
  Hashtbl.replace Xen_os.Xen.peer_pages (r.gref + 2) page;
  let slot = Ring.Rpc.Front.slot r.tx (Ring.Rpc.Front.next_req_id r.tx) in
  TX.Request.write
    { TX.Request.gref = Int32.of_int (r.gref + 2); offset = 0; flags = Flags.empty; id = 1; size = String.length frame; extras = [] }
    slot;
  ignore (Ring.Rpc.Front.push_requests_and_check_notify r.tx);
  Xen_os.Activations.kick ();
  settle ();
  (* the page's req_prod and rsp_prod: one that went back is not for us to follow *)
  let index at = Cstruct.LE.get_uint32 (Io_page.to_cstruct r.tx_page) at in
  let answered = ref 0 in
  if index 8 = index 0 then Ring.Rpc.Front.ack_responses r.tx (fun _ -> incr answered);
  !answered = 1

(* What the unikernel holds for its connections *)
let held () =
  let open Xen_os in
  Printf.sprintf "%d rings, %d event channels, %d watches, %d sleeps, %d transactions"
    (!Xen.mapped - !Xen.unmapped) !Eventchn.bound (List.length !Xs_store.watches) (List.length !Mirage_sleep.sleepers)
    (List.length !Xs_store.open_transactions)

let nothing = "0 rings, 0 event channels, 0 watches, 0 sleeps, 0 transactions"
