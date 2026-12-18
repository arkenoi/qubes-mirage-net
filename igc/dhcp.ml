(* DHCP client for an uplink whose frames we dispatch ourselves: charrua's
   pure Dhcp_client state machine, fed by [input] with every UDP/68 frame
   the caller sees, plus retransmission and RFC 2131 renewal timing (T1 at
   half the lease, retries until expiry, then a fresh DISCOVER). Unlike
   charrua's Lwt client it does not take over Mirage_net.listen, so the IP
   stack and DHCP share one receive loop. *)

open Lwt.Syntax

let src = Logs.Src.create "dhcp" ~doc:"Uplink DHCP client"

module Log = (val Logs.src_log src : Logs.LOG)

type lease = {
  cidr : Ipaddr.V4.Prefix.t;
  gateway : Ipaddr.V4.t option;
  dns : Ipaddr.V4.t list;
  seconds : int;
  t1 : int option; (* server-supplied renewal time, option 58 *)
}

let pp_lease ppf l =
  Fmt.pf ppf "%a gateway %a dns [%a] for %ds" Ipaddr.V4.Prefix.pp l.cidr
    Fmt.(option ~none:(any "none") Ipaddr.V4.pp)
    l.gateway
    Fmt.(list ~sep:(any ", ") Ipaddr.V4.pp)
    l.dns l.seconds

let lease_of_pkt (p : Dhcp_wire.pkt) =
  match Dhcp_wire.find_subnet_mask p.options with
  | None -> None
  | Some netmask -> (
      match Ipaddr.V4.Prefix.of_netmask ~netmask ~address:p.yiaddr with
      | Error _ -> None
      | Ok cidr ->
          let gateway = match Dhcp_wire.collect_routers p.options with r :: _ -> Some r | [] -> None in
          let seconds =
            match Dhcp_wire.find_ip_lease_time p.options with
            | Some s -> Int32.to_int s land 0xffff_ffff
            | None -> 86400
          in
          let t1 =
            match Dhcp_wire.find_renewal_t1 p.options with
            | Some s -> Some (Int32.to_int s land 0xffff_ffff)
            | None -> None
          in
          Some { cidr; gateway; dns = Dhcp_wire.collect_dns_servers p.options; seconds; t1 })

type t = {
  mac : Macaddr.t;
  send : (Cstruct.t -> int) -> unit Lwt.t;
  mutable client : Dhcp_client.t;
  mutable current : lease option;
  mutable acks : int;
  changed : unit Lwt_condition.t;
  relinked : unit Lwt_condition.t;
  mutable relinks : int;  (* link-ups so far: [relinked] wakes only those waiting *)
  mutable sent_xid : int32;  (* of the last message sent: a reply with it is ours *)
  mutable logged : int;  (* messages logged by [log_pkt] *)
}

let requests = Dhcp_wire.[ SUBNET_MASK; ROUTERS; DNS_SERVERS; IP_LEASE_TIME; RENEWAL_T1; REBINDING_T2 ]

let fresh_xid mac =
  Int32.of_int (Hashtbl.hash (Macaddr.to_octets mac, Mirage_mtime.elapsed_ns ()))

let create ~mac ~send =
  let client, _ = Dhcp_client.create ~requests (fresh_xid mac) mac in
  { mac; send; client; current = None; acks = 0; changed = Lwt_condition.create ();
    relinked = Lwt_condition.create (); relinks = 0; sent_xid = 0l; logged = 0 }

(* The link came back up (cable replugged, maybe into another network):
   [maintain] confirms the lease at once instead of at T1. *)
let relink t =
  t.relinks <- t.relinks + 1;
  Lwt_condition.broadcast t.relinked ()

(* For the driver's link hook (it samples the link once a second and
   reports a shorter flap as down, then up): [relink] on every up after a
   down. [up]: whether the link is up now. *)
let link_hook t ~up =
  let was_up = ref up in
  fun l ->
    let up = Option.is_some l in
    if up && not !was_up then begin
      Log.info (fun m -> m "link up");
      relink t
    end;
    was_up := up

(* Ethernet II / IPv4 / UDP with destination port 68, first fragment. *)
let is_reply frame =
  Cstruct.length frame >= 14 + 20 + 8
  && Cstruct.BE.get_uint16 frame 12 = 0x0800
  && Cstruct.get_uint8 frame 23 = 17
  && Cstruct.BE.get_uint16 frame 20 land 0x1fff = 0
  &&
  let ihl = (Cstruct.get_uint8 frame 14 land 0x0f) * 4 in
  ihl >= 20 && Cstruct.length frame >= 14 + ihl + 8 && Cstruct.BE.get_uint16 frame (14 + ihl + 2) = 68

(* Each DHCP message sent and received, and what became of a received one,
   at info: the first 64, then one in 64 (every client's replies on the
   LAN may come to port 68 as broadcasts). What a lease that never comes
   needs: whether the server answered, and what the client sent back. *)
let log_line t f =
  t.logged <- t.logged + 1;
  if t.logged <= 64 || t.logged mod 64 = 0 then Log.info f

let pp_opt_ip = Fmt.(option ~none:(any "none") Ipaddr.V4.pp)

let pp_pkt ppf (p : Dhcp_wire.pkt) =
  let o = p.options in
  Fmt.pf ppf "%s xid %08lx yiaddr %a siaddr %a server-id %a requested %a client-id %s"
    (match Dhcp_wire.find_message_type o with Some x -> Dhcp_wire.msgtype_to_string x | None -> "(no type)")
    p.xid Ipaddr.V4.pp p.yiaddr Ipaddr.V4.pp p.siaddr pp_opt_ip
    (Dhcp_wire.find_server_identifier o) pp_opt_ip (Dhcp_wire.find_request_ip o)
    (match Dhcp_wire.find_client_id o with Some c -> Dhcp_wire.client_id_to_string c | None -> "none")

let send_pkt t (pkt : Dhcp_wire.pkt) =
  t.sent_xid <- pkt.xid;
  log_line t (fun m -> m "sent %a" pp_pkt pkt);
  t.send (Dhcp_wire.pkt_into_buf pkt)

let input t frame =
  (* The frame comes from anyone on the LAN; never let a parser exception
     out of the receive path. *)
  let seen =
    match (try Dhcp_wire.pkt_of_buf frame (Cstruct.length frame) with e -> Error (Printexc.to_string e)) with
    | Error e -> Fmt.str "a frame to port 68 not taken for DHCP: %s" e
    | Ok p ->
        Fmt.str "%s from %a (%a)" (if p.xid = t.sent_xid then "got" else "got (another client's)")
          Ipaddr.V4.pp p.srcip Macaddr.pp p.srcmac
        ^ Fmt.str ": %a" pp_pkt p
  in
  let r =
    try Dhcp_client.input t.client frame with e ->
      Log.debug (fun m -> m "malformed DHCP packet: %s" (Printexc.to_string e));
      `Noop
  in
  log_line t (fun m ->
      m "%s -> %s" seen
        (match r with `Noop -> "ignored" | `Response _ -> "answered" | `New_lease _ -> "lease"));
  match r with
  | `Noop -> Lwt.return_unit
  | `Response (c, pkt) ->
      t.client <- c;
      send_pkt t pkt
  | `New_lease (c, pkt) ->
      t.client <- c;
      (match lease_of_pkt pkt with
       | Some l ->
           t.current <- Some l;
           t.acks <- t.acks + 1;
           Lwt_condition.broadcast t.changed ()
       | None -> Log.warn (fun m -> m "ignoring a lease without a usable subnet mask: %a" Dhcp_wire.pp_pkt pkt));
      Lwt.return_unit

let wait_ack t ~seconds ~since =
  let rec loop () =
    if t.acks > since then Lwt.return true
    else
      let* r =
        Lwt.pick
          [ Lwt.map (fun () -> `Changed) (Lwt_condition.wait t.changed);
            Lwt.map (fun () -> `Timeout) (Mirage_sleep.ns (Int64.mul 1_000_000_000L (Int64.of_int seconds))) ]
      in
      match r with `Changed -> loop () | `Timeout -> Lwt.return (t.acks > since)
  in
  loop ()

(* DISCOVER until a lease arrives (4 s apart, as charrua's own client);
   logged the first time, then once a minute. Each try puts charrua back in
   its selecting state but keeps the first try's transaction id (RFC 2131
   4.1 leaves that to the client), so the OFFER of a server slower than 4 s
   still matches. *)
let rec acquire ?(tries = 0) ?xid t =
  let xid = match xid with Some x -> x | None -> fresh_xid t.mac in
  let client, discover = Dhcp_client.create ~requests xid t.mac in
  t.client <- client;
  let since = t.acks in
  if tries mod 15 = 0 then
    Log.info (fun m ->
        m "DHCPDISCOVER from %a%s" Macaddr.pp t.mac (if tries = 0 then "" else Fmt.str " (%d unanswered)" tries));
  let* () = send_pkt t discover in
  let* got = wait_ack t ~seconds:4 ~since in
  match (got, t.current) with
  | true, Some l ->
      Log.info (fun m -> m "lease %a" pp_lease l);
      Lwt.return l
  | _ -> acquire ~tries:(tries + 1) ~xid t

(* One renewal attempt (DHCPREQUEST for the current address). [`Unbound]:
   charrua has left the bound state (a NAK sent it back to DISCOVER, before
   this attempt or during its wait, and that exchange was lost), so only
   [acquire] can get a lease now. [`Relinked]: the link came back up since
   [since] (a [t.relinks] count taken before) while it waited for the
   answer, so the caller confirms the lease anew ([since] defaults to the
   count now). Only the wait is raced, never the send (a cancel would reach
   the driver's TX path). *)
let renew_once ?since t =
  let since = Option.value since ~default:t.relinks in
  match Dhcp_client.renew t.client with
  | `Noop -> Lwt.return `Unbound
  | `Response (c, req) ->
      t.client <- c;
      let acks = t.acks in
      let* () = send_pkt t req in
      if t.relinks <> since then Lwt.return `Relinked
      else
        let* r =
          Lwt.pick
            [
              Lwt.map (fun ok -> `Answered ok) (wait_ack t ~seconds:10 ~since:acks);
              Lwt.map (fun () -> `Relinked) (Lwt_condition.wait t.relinked);
            ]
        in
        match r with
        | `Relinked -> Lwt.return `Relinked
        | `Answered ok ->
            Lwt.return (if ok then `Acked else if Dhcp_client.lease t.client = None then `Unbound else `No_answer)

(* Sleep [seconds], or less if the link comes back up meanwhile; at once if
   it already came back since [since] (a [t.relinks] count taken before a
   renewal attempt). *)
let sleep_or_relink t ~since seconds =
  if t.relinks <> since then Lwt.return `Relinked
  else
    Lwt.pick
      [ Lwt.map (fun () -> `Timeout) (Mirage_sleep.ns (Int64.mul 1_000_000_000L (Int64.of_int seconds)));
        Lwt.map (fun () -> `Relinked) (Lwt_condition.wait t.relinked) ]

(* RFC 2131 4.4.5: T1 defaults to half the lease. A server-supplied T1 is
   used when it is shorter than the lease. Never below 5 s, so a broken
   server cannot make us spin. *)
let renewal_time (l : lease) =
  let t1 = match l.t1 with Some t1 when t1 > 0 && t1 < l.seconds -> t1 | _ -> l.seconds / 2 in
  max 5 t1

let same_config (a : lease) (b : lease) =
  Ipaddr.V4.Prefix.compare a.cidr b.cidr = 0
  && Option.equal (fun x y -> Ipaddr.V4.compare x y = 0) a.gateway b.gateway
  && List.equal (fun x y -> Ipaddr.V4.compare x y = 0) a.dns b.dns

let seconds_since t0 = Int64.to_int (Int64.div (Int64.sub (Mirage_mtime.elapsed_ns ()) t0) 1_000_000_000L)

(* Keep the lease alive forever; [on_change] runs when address, prefix,
   gateway or resolvers differ from the previous lease. After [relink], the
   lease is confirmed with a REQUEST (RFC 2131 3.2, INIT-REBOOT in spirit;
   a server on another network NAKs and charrua starts over with DISCOVER);
   with no answer at all, DISCOVER. [on_bound true] runs whenever a lease is
   held or confirmed (renewals included), [on_bound false] when it is in
   doubt: while being confirmed after the link came back, and from the
   moment it is given up until a new one is held. *)
let maintain ?(on_bound = fun _ -> ()) t ~on_change =
  let rec bound (l : lease) =
    let t0 = Mirage_mtime.elapsed_ns () in
    let* why = sleep_or_relink t ~since:t.relinks (renewal_time l) in
    match why with
    | `Timeout -> renewing l (l.seconds - seconds_since t0)
    | `Relinked -> relinked l
  and relinked l =
    Log.info (fun m -> m "link up again: confirming the lease");
    on_bound false;
    let* r = renew_once t in
    match (r, t.current) with
    | `Acked, Some l' -> check l l'
    | `Relinked, _ -> relinked l
    | _ ->
        Log.warn (fun m -> m "no answer for the lease after the link came back: starting over");
        restart l
  and restart l =
    on_bound false;
    let* l' = acquire t in
    check l l'
  and renewing l remaining =
    if remaining <= 0 then begin
      Log.warn (fun m -> m "lease expired without renewal, starting over");
      restart l
    end
    else
      let since = t.relinks in
      let* r = renew_once t ~since in
      match (r, t.current) with
      | `Acked, Some l' ->
          Log.info (fun m -> m "renewed %a" pp_lease l');
          check l l'
      | `Relinked, _ -> relinked l
      | `Unbound, _ ->
          Log.warn (fun m -> m "lease refused or lost: starting over");
          restart l
      | _ -> (
          let wait = max 10 (remaining / 2) in
          Log.warn (fun m -> m "renewal unanswered, retrying in %ds" wait);
          let* why = sleep_or_relink t ~since wait in
          match why with
          | `Timeout -> renewing l (remaining - wait - 10)
          | `Relinked -> relinked l)
  and check old (l : lease) =
    let* () =
      if same_config old l then Lwt.return_unit
      else begin
        Log.warn (fun m -> m "lease changed: %a -> %a" pp_lease old pp_lease l);
        on_change l
      end
    in
    on_bound true;
    bound l
  in
  match t.current with
  | Some l ->
      on_bound true;
      bound l
  | None -> Lwt.fail_with "Dhcp.maintain before a lease"
