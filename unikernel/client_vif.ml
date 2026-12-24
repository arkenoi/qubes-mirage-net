(* New for qubes-mirage-net: serves one client's vif, from when it appears in
   XenStore until it goes.

   A vif outlives a connection over it: the client's frontend closes and
   comes back when its driver is loaded again (Windows' does so at every
   start, Linux' after a kexec), dom0 changing nothing. So the connections are
   made one after another, each with new rings, once all of the last one has
   been given back. *)

open Lwt.Infix
module Store = Xenstore.Make (Xen_os.Xs)
module Netback = Netif.Make (Store)

let src = Logs.Src.create "client-vif" ~doc:"Client vifs"

module Log = (val Logs.src_log src : Logs.LOG)

(* Before the next connection after one that failed: a client can have each
   of them fail, and each costs us memory, hypercalls and XenStore requests.
   Doubled every time, up to a minute; as at first after a connection that
   lasted a minute. One that its frontend closed is followed at once, as a
   guest that starts closes once or twice; but one that does nothing else
   costs as much as one that fails, and more than [closes_at_once] closes
   without a connection that lasted are followed by the same pauses. *)
let first_pause = Duration.of_sec 1
let longest_pause = Duration.of_sec 60
let lasted = Duration.of_sec 60
let closes_at_once = 5

type t = {
  vif : Dao.ClientVif.t;
  gone : unit Lwt.t * unit Lwt.u; (* Lwt.wait, not Lwt.task: Lwt.pick must not cancel it *)
}

let is_gone t = not (Lwt.is_sleeping (fst t.gone))

(* One connection, from waiting for the frontend to having given it back:
   what ended it, and whether it lasted. *)
let connection t ~accept_gso run =
  let { Dao.ClientVif.domid; device_id } = t.vif in
  Lwt.try_bind
    (fun () -> Netback.make_backend ~accept_gso ~domid ~device_id ())
    (fun backend ->
      let since = Mirage_mtime.elapsed_ns () in
      let cleanup_tasks = Cleanup.create () in
      Lwt.catch
        (fun () ->
          (if is_gone t then Lwt.return_unit
           else Lwt.choose [ run backend ~cleanup_tasks; Netback.closed backend; fst t.gone ])
          >|= fun () -> `Closed)
        (fun ex -> Lwt.return (`Failed ex))
      >>= fun ended ->
      let lasted = Int64.sub (Mirage_mtime.elapsed_ns ()) since >= lasted in
      Cleanup.cleanup cleanup_tasks;
      Netback.disconnect backend >>= fun () ->
      Netback.closed backend >|= fun () -> (ended, lasted))
    (function
      | Netif.Vif_removed -> Lwt.return (`Removed, false)
      | ex -> Lwt.return (`Failed ex, false))

(* A pause also ends when dom0 takes the vif away: libxl gives us 10 s to be
   done with it. That is then the end of the vif, not of the pause alone: one
   sign of it is that the frontend's state is gone, and a client can remove
   that itself and write it back. An error of the wait for that ends
   nothing: the pause would be none. *)
let wait_pause t pause =
  let { Dao.ClientVif.domid; device_id } = t.vif in
  let removed =
    Lwt.catch
      (fun () -> Store.wait_removed (`Server (domid, device_id)) >|= fun () -> `Removed)
      (function Lwt.Canceled -> Lwt.fail Lwt.Canceled | _ -> fst (Lwt.task ()))
  in
  let over = Lwt.pick [ Mirage_sleep.ns pause; fst t.gone ] >|= fun () -> `Over in
  Lwt.pick [ over; removed ]

let rec connections t ~accept_gso run ~closes pause =
  connection t ~accept_gso run >>= fun (ended, lasted) ->
  let closes, pause = if lasted then (0, first_pause) else (closes, pause) in
  let removed () =
    Log.info (fun f -> f "client vif %a: removed" Dao.ClientVif.pp t.vif);
    Dao.finish_removal ~gone:(fun () -> is_gone t) t.vif
  in
  let after_pause ~closes =
    wait_pause t pause >>= fun why ->
    if is_gone t then Lwt.return_false
    else
      match why with
      | `Removed -> removed ()
      | `Over -> connections t ~accept_gso run ~closes (min longest_pause (Int64.mul 2L pause))
  in
  if is_gone t then Lwt.return_false
  else
    match ended with
    | `Removed -> removed ()
    | `Closed when closes < closes_at_once ->
        Log.info (fun f -> f "client vif %a: closed" Dao.ClientVif.pp t.vif);
        connections t ~accept_gso run ~closes:(closes + 1) pause
    | `Closed ->
        Log.info (fun f ->
            f "client vif %a: closed again soon: to be served again in %a" Dao.ClientVif.pp t.vif Duration.pp pause);
        after_pause ~closes
    | `Failed ex ->
        Log.warn (fun f ->
            f "client vif %a: failed (%s): disconnected, to be served again in %a" Dao.ClientVif.pp t.vif
              (Printexc.to_string ex) Duration.pp pause);
        after_pause ~closes

(* [run backend ~cleanup_tasks] is what is done with a connection: it ends
   with it, or fails if it cannot go on. [cleanup_tasks] are performed then,
   or when the vif goes. The thread ends once the vif has gone, with true if
   dom0 has made another in its place by then, and does not fail. *)
let serve vif ~accept_gso run =
  let t = { vif; gone = Lwt.wait () } in
  let served =
    Lwt.catch
      (fun () -> connections t ~accept_gso run ~closes:0 first_pause)
      (fun ex ->
        Log.err (fun f -> f "client vif %a: %s: no longer served" Dao.ClientVif.pp vif (Printexc.to_string ex));
        Lwt.return_false)
  in
  (t, served)

(* dom0 has removed the vif *)
let stop t = if not (is_gone t) then Lwt.wakeup_later (snd t.gone) ()
