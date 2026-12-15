(* New for qubes-mirage-net: how a client's frames are handed to the router.

   A netback reads a client's frames one at a time and waits for each one's
   callback before it reads the next and answers the client's TX requests
   (netback 2.1.9; see unikernel/clients.ml). [dispatch] is that callback's
   work: it waits for room in the uplink's TX ring, if it is given a wait,
   then starts the frame's handler on its own and returns. So:

   - a client sending faster than the wire is held in its own TX ring
     while the NIC's ring is short of room (Nic.wait_room), and its
     netfront stops its queue, instead of having its frames dropped past
     the NIC's ring and waiters, which every client and the netvm itself
     share (review of the 2026-12-15 audit fixes, R1);
   - a handler that sleeps for another reason (ARP for a next hop that
     does not answer, a dsthost= lookup, room in the client's own ring for
     an ARP reply) holds nothing: the client's later frames go on, and can
     overtake it (audit clients-2). One that does not sleep finishes before
     [dispatch] returns, so those keep their order.

   Here, not in unikernel/, so that the QEMU tests (test-virtio's client
   link) run it too. *)

let src = Logs.Src.create "client-frames" ~doc:"Client frame dispatch"

module Log = (val Logs.src_log src : Logs.LOG)

(* Handlers of one client's frames that may sleep at once, and frames
   dropped because that many were sleeping (all clients). Above the
   uplink's 64 ARP waits and the driver's 64 TX-slot waits together, so that
   a client that reads its ring reaches it only through `dsthost=` lookups
   (one that stops reading it can also fill it with ARP replies waiting for
   its ring): at the cap every frame of the client is dropped, the
   gateway's too. *)
let max_sleeping = 256

let busy_drops = ref 0

type t = { log_header : string; mutable sleeping : int }

let create ~log_header = { log_header; sleeping = 0 }
let sleeping t = t.sleeping

(* [handle] on its own thread, its exceptions logged (rate-limited: a
   client chooses its frames); dropped and counted at the cap. *)
let detach t handle =
  if t.sleeping >= max_sleeping then incr busy_drops
  else begin
    let p =
      Lwt.catch handle (fun e ->
          Log.msg (Fw_utils.level_for "client handler") (fun f ->
              f "%s: frame handler failed: %s" t.log_header (Printexc.to_string e));
          Lwt.return_unit)
    in
    match Lwt.state p with
    | Lwt.Sleep ->
        t.sleeping <- t.sleeping + 1;
        Lwt.on_termination p (fun () -> t.sleeping <- t.sleeping - 1)
    | Lwt.Return () | Lwt.Fail _ -> ()
  end

(* The netback's callback for one frame: [room] (Uplink.wait_room, for
   frames that may be forwarded to the uplink) resolves at once while there
   is room, so then nothing yields between the check and the handler's
   write. A cancel while it waits ends this with Lwt.Canceled, the handler
   not started: the netback must pass that on, not swallow it
   (patches/mirage-net-xen-2.1.9-close.patch). *)
let dispatch ?room t handle =
  match room with
  | None ->
      detach t handle;
      Lwt.return_unit
  | Some room ->
      Lwt.bind (room ()) (fun () ->
          detach t handle;
          Lwt.return_unit)
