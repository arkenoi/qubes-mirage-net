(* The physical side: the igc NIC, Ethernet, ARP, and an IPv4/UDP/ICMP stack
   used for this VM's own traffic (DNS lookups for firewall rules, ping
   replies). The address comes from DHCP (renewed in the background) or
   from the command line.

   Forwarded traffic does not go through the IPv4 stack: [send_ipv4] picks
   the next hop (the destination itself when it is on the LAN prefix, else
   the gateway) and resolves its MAC with ARP, so clients can reach LAN
   hosts directly. A next hop already in the ARP cache costs nothing; a
   client cannot pile up memory behind unanswered ARP requests: at most
   [max_pending_arp] packets wait for a resolution at a time, the rest are
   dropped. While they all wait, only a hop that has answered before, the
   gateway or a resolver is looked up (and the packet still dropped), so a
   client probing dead addresses cannot have the router broadcast for every
   address of the LAN prefix either. Re-addressing empties the ARP cache (the LAN may have changed)
   and drops the packets still waiting; so does a link going down (the
   cable may come back on another network with the same addresses). *)

open Lwt.Syntax
module N = Igc.Nic
module E = Ethernet.Make (N)
module A = Arp.Make (E)
module I = Static_ipv4.Make (E) (A)
module U = Udp.Make (I)
module Icmp = Icmpv4.Make (I)

let src = Logs.Src.create "uplink" ~doc:"Physical uplink"

module Log = (val Logs.src_log src : Logs.LOG)

type addr = {
  cidr : Ipaddr.V4.Prefix.t; (* our address and the LAN prefix *)
  gateway : Ipaddr.V4.t option;
  dns : Ipaddr.V4.t list;
}

let pp_addr ppf a =
  Fmt.pf ppf "%a gateway %a dns [%a]" Ipaddr.V4.Prefix.pp a.cidr
    Fmt.(option ~none:(any "none") Ipaddr.V4.pp)
    a.gateway
    Fmt.(list ~sep:(any ", ") Ipaddr.V4.pp)
    a.dns

let addr_of_lease (l : Igc.Dhcp.lease) = { cidr = l.cidr; gateway = l.gateway; dns = l.dns }

type stack = { addr : addr; ip : I.t; udp : U.t; icmp : Icmp.t }

type t = {
  nic : N.t;
  eth : E.t;
  arp : A.t;
  dhcp : Igc.Dhcp.t;
  mutable stack : stack option;
  mutable pending_arp : int; (* packets waiting for an ARP resolution *)
  mutable arp_drops : int;
  readdressed : unit Lwt_condition.t;
  mutable link_down_drops : int;
  mutable write_errors : int;
  mutable icmp_inflight : int; (* echo replies being sent *)
  known_hops : (Ipaddr.V4.t, unit) Hashtbl.t; (* hops that answered ARP since the last re-addressing *)
}

let max_pending_arp = 64
let max_known_hops = 1024
let max_icmp_inflight = 16
let nic t = t.nic
let mac t = N.mac t.nic
let addr t = Option.map (fun s -> s.addr) t.stack
let ip t = Option.map (fun s -> Ipaddr.V4.Prefix.address s.addr.cidr) t.stack
let gateway t = Option.bind t.stack (fun s -> s.addr.gateway)
let dns t = match t.stack with Some s -> s.addr.dns | None -> []
let arp_drops t = t.arp_drops
let link_down_drops t = t.link_down_drops
let write_errors t = t.write_errors

(* Before a client's frame is forwarded: wait for room in the NIC's TX ring
   (Nic.wait_room); at once while the uplink has no address, when nothing
   is forwarded. *)
let wait_room t = match t.stack with None -> Lwt.return_unit | Some _ -> N.wait_room t.nic

let connect ?qemu_igb ?rx_test ?idle_poll_ms () =
  let* nic = N.connect ?qemu_igb ?rx_test ?idle_poll_ms () in
  let* eth = E.connect nic in
  let* arp = A.connect eth in
  let send_errors = ref 0 in
  let send fill =
    let* r = N.write nic ~size:N.max_tx_frame fill in
    (match r with
     | Ok () -> ()
     | Error e ->
         (* every 4 s while the link is down: the first, then one in 15 *)
         incr send_errors;
         if !send_errors mod 15 = 1 then
           Log.warn (fun m -> m "DHCP send: %a (%d so far)" N.pp_error e !send_errors));
    Lwt.return_unit
  in
  let dhcp = Igc.Dhcp.create ~mac:(N.mac nic) ~send in
  let t =
    { nic; eth; arp; dhcp; stack = None; pending_arp = 0; arp_drops = 0; readdressed = Lwt_condition.create ();
      link_down_drops = 0; write_errors = 0; icmp_inflight = 0; known_hops = Hashtbl.create 64 }
  in
  N.on_link_change nic (function
    | None ->
        (* What ARP learned may not hold on the network the link comes
           back to. Emptied now, while nothing can be sent: the gratuitous
           ARP set_ips sends goes nowhere. Waiters first, as in set_addr. *)
        Option.iter
          (fun s ->
            Lwt_condition.broadcast t.readdressed ();
            Hashtbl.reset t.known_hops;
            Lwt.async (fun () ->
                Lwt.catch
                  (fun () -> A.set_ips t.arp [ Ipaddr.V4.Prefix.address s.addr.cidr ])
                  (fun e ->
                    Log.warn (fun m -> m "emptying the ARP cache: %s" (Printexc.to_string e));
                    Lwt.return_unit)))
          t.stack
    | Some _ -> ());
  Lwt.return t

(* (Re-)address the stack. Old translations die with the old address; the
   caller resets NAT. *)
let set_addr t (a : addr) =
  let* () = match t.stack with Some s -> I.disconnect s.ip | None -> Lwt.return_unit in
  t.stack <- None;
  let ip = Ipaddr.V4.Prefix.address a.cidr in
  (* A.set_ips starts a fresh ARP state, forgetting pending queries without
     waking their waiters: wake ours first. *)
  Lwt_condition.broadcast t.readdressed ();
  Hashtbl.reset t.known_hops;
  let* () = A.set_ips t.arp [ ip ] in
  let* i = I.connect ~cidr:a.cidr ?gateway:a.gateway t.eth t.arp in
  let* udp = U.connect i in
  let* icmp = Icmp.connect i in
  t.stack <- Some { addr = a; ip = i; udp; icmp };
  Log.info (fun m -> m "uplink address %a" pp_addr a);
  Lwt.return_unit

let is_broadcast_or_multicast t dst =
  Ipaddr.V4.compare dst Ipaddr.V4.broadcast = 0
  || Ipaddr.V4.Prefix.mem dst Ipaddr.V4.Prefix.multicast
  ||
  match t.stack with
  | Some s -> Ipaddr.V4.compare dst (Ipaddr.V4.Prefix.broadcast s.addr.cidr) = 0
  | None -> false

(* One Ethernet frame to [mac] around the IPv4 packet [fill] writes (up to
   [size] bytes), a TCP frame the NIC segments at [mss] (Nic.write_tso),
   even one that fits a frame: [fill] (Router.fill_tso) leaves the TCP
   checksum for the NIC to complete, so it cannot go as it is (the router
   sends a packet of one segment the plain way). A [fill] that wrote
   nothing is an error, counted by the caller (audit router-4). *)
let write_tso_frame t mac ~mss ~size fill =
  let frame = Cstruct.create (14 + size) in
  Cstruct.blit_from_string (Macaddr.to_octets mac) 0 frame 0 6;
  Cstruct.blit_from_string (Macaddr.to_octets (N.mac t.nic)) 0 frame 6 6;
  Cstruct.BE.set_uint16 frame 12 0x0800;
  let n = fill (Cstruct.shift frame 14) in
  if n <= 0 then Lwt.return (Error `Invalid_length)
  else N.write_tso t.nic ~mss (Cstruct.sub frame 0 (14 + n))

(* Send one IPv4 packet that [fill] writes (returning its length) towards
   [dst], which must not be one of our own addresses; with [tso_mss], a TCP
   packet of up to 64 KB, for the NIC to segment. *)
let send_ipv4 ?tso_mss t ~dst ~size fill =
  match t.stack with
  | None -> Lwt.return_unit
  | Some _ when Option.is_none (N.link t.nic) ->
      t.link_down_drops <- t.link_down_drops + 1;
      Lwt.return_unit
  | Some s when is_broadcast_or_multicast t dst ->
      ignore s;
      Log.debug (fun m -> m "not forwarding to broadcast/multicast %a" Ipaddr.V4.pp dst);
      Lwt.return_unit
  | Some s -> (
      let hop =
        if Ipaddr.V4.Prefix.mem dst s.addr.cidr then Some dst else s.addr.gateway
      in
      match hop with
      | None ->
          Log.debug (fun m -> m "no route to %a (no gateway)" Ipaddr.V4.pp dst);
          Lwt.return_unit
      | Some hop -> (
          let write mac =
            let* r =
              match tso_mss with
              | None -> Lwt.map (Result.map_error (Fmt.to_to_string E.pp_error)) (E.write t.eth mac `IPv4 ~size fill)
              | Some mss ->
                  Lwt.map (Result.map_error (Fmt.to_to_string N.pp_error)) (write_tso_frame t mac ~mss ~size fill)
            in
            (match r with
             | Ok () -> ()
             | Error e ->
                 t.write_errors <- t.write_errors + 1;
                 if t.write_errors land 1023 = 1 then
                   Log.warn (fun m -> m "uplink write: %s (%d so far)" e t.write_errors));
            Lwt.return_unit
          in
          let resolved mac =
            if Hashtbl.length t.known_hops < max_known_hops then Hashtbl.replace t.known_hops hop ();
            write mac
          in
          let drop_full () =
            t.arp_drops <- t.arp_drops + 1;
            if t.arp_drops land 1023 = 1 then
              Log.warn (fun m -> m "ARP queue full, dropping (%d so far)" t.arp_drops);
            Lwt.return_unit
          in
          let full = t.pending_arp >= max_pending_arp in
          let same a b = Ipaddr.V4.compare a b = 0 in
          let known () =
            Option.fold ~none:false ~some:(same hop) s.addr.gateway
            || List.exists (same hop) s.addr.dns
            || Hashtbl.mem t.known_hops hop
          in
          (* A.query on an address it does not know adds a cache entry and
             broadcasts for it (six times over about 8 s), even if the packet
             is then dropped: with every slot taken, only known hops are
             asked for. *)
          if full && not (known ()) then drop_full ()
          else
          let q = A.query t.arp hop in
          match Lwt.state q with
          | Lwt.Return (Ok mac) -> resolved mac (* cached *)
          | Lwt.Return (Error _) | Lwt.Fail _ ->
              Log.debug (fun m -> m "ARP for %a failed" Ipaddr.V4.pp hop);
              Lwt.return_unit
          | Lwt.Sleep ->
              if full then drop_full () (* asked for; nothing waits *)
              else begin
                t.pending_arp <- t.pending_arp + 1;
                let* r =
                  Lwt.finalize
                    (fun () ->
                      Lwt.pick
                        [ Lwt.map (function Ok mac -> `Mac mac | Error _ -> `Unresolved) (Lwt.no_cancel q);
                          Lwt.map (fun () -> `Readdressed) (Lwt_condition.wait t.readdressed) ])
                    (fun () ->
                      t.pending_arp <- t.pending_arp - 1;
                      Lwt.return_unit)
                in
                match r with
                | `Mac mac -> resolved mac
                | `Unresolved ->
                    Log.debug (fun m -> m "ARP for %a: no answer" Ipaddr.V4.pp hop);
                    Lwt.return_unit
                | `Readdressed -> Lwt.return_unit
              end))

let udp_send t ~src_port ~dst ~dst_port payload =
  match t.stack with
  | None -> Lwt.return (Error (`Msg "uplink has no address"))
  | Some s -> (
      let* r = U.write ~src_port ~dst ~dst_port s.udp (Cstruct.of_string payload) in
      match r with
      | Ok () -> Lwt.return (Ok ())
      | Error e -> Lwt.return (Error (`Msg (Fmt.str "%a" U.pp_error e))))

(* Answer an ICMP echo request addressed to our uplink address. Not
   awaited, as the reply may wait for ARP (up to its timeout, or until the
   uplink is re-addressed): at most [max_icmp_inflight] at a time, the rest
   are not answered. A re-addressing frees the slot without cancelling the
   reply (no_cancel, as in [send_ipv4]): a cancel would reach the driver's
   TX wait; a reply whose ARP query set_ips forgot is never woken, and goes
   with the old ARP state. *)
let icmp_input t ~src ~dst payload =
  match t.stack with
  | Some s when t.icmp_inflight < max_icmp_inflight ->
      t.icmp_inflight <- t.icmp_inflight + 1;
      Lwt.async (fun () ->
          Lwt.finalize
            (fun () ->
              Lwt.catch
                (fun () ->
                  Lwt.pick [ Lwt.no_cancel (Icmp.input s.icmp ~src ~dst payload); Lwt_condition.wait t.readdressed ])
                (fun _ -> Lwt.return_unit))
            (fun () ->
              t.icmp_inflight <- t.icmp_inflight - 1;
              Lwt.return_unit));
      Lwt.return_unit
  | _ -> Lwt.return_unit

(* The receive loop: DHCP replies to the DHCP client, ARP to ARP, IPv4 to
   [ipv4] (a raw packet, starting at the IP header). *)
let listen ?rx_batch t ~ipv4 =
  N.listen_csum ?rx_batch t.nic (fun frame l4_ok ->
      if Igc.Dhcp.is_reply frame then Igc.Dhcp.input t.dhcp frame
      else E.input t.eth ~arpv4:(A.input t.arp) ~ipv4:(ipv4 ~l4_ok) ~ipv6:(fun _ -> Lwt.return_unit) frame)

(* Address from DHCP, kept up to date: [on_change] runs after every change
   of address, prefix, gateway or resolvers. *)
let dhcp ?on_bound t ~on_change =
  let* lease = Igc.Dhcp.acquire t.dhcp in
  let* () = set_addr t (addr_of_lease lease) in
  let* () = on_change () in
  let logged what f =
    Lwt.catch f (fun e ->
        Log.err (fun m -> m "%s stopped: %s" what (Printexc.to_string e));
        Lwt.return_unit)
  in
  N.on_link_change t.nic (Igc.Dhcp.link_hook t.dhcp ~up:(Option.is_some (N.link t.nic)));
  Lwt.async (fun () ->
      logged "DHCP lease maintenance" (fun () ->
          Igc.Dhcp.maintain ?on_bound t.dhcp ~on_change:(fun l ->
              let* () = set_addr t (addr_of_lease l) in
              on_change ())));
  Lwt.return_unit

let disconnect t = N.disconnect t.nic
