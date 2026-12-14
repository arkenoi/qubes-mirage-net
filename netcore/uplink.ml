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
   dropped. Re-addressing empties the ARP cache (the LAN may have changed)
   and drops the packets still waiting. *)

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
}

let max_pending_arp = 64
let nic t = t.nic
let mac t = N.mac t.nic
let addr t = Option.map (fun s -> s.addr) t.stack
let ip t = Option.map (fun s -> Ipaddr.V4.Prefix.address s.addr.cidr) t.stack
let gateway t = Option.bind t.stack (fun s -> s.addr.gateway)
let dns t = match t.stack with Some s -> s.addr.dns | None -> []
let arp_drops t = t.arp_drops
let link_down_drops t = t.link_down_drops

let connect ?qemu_igb ?rx_test () =
  let* nic = N.connect ?qemu_igb ?rx_test () in
  let* eth = E.connect nic in
  let* arp = A.connect eth in
  let send fill =
    let* r = N.write nic ~size:N.max_tx_frame fill in
    (match r with Ok () -> () | Error e -> Log.warn (fun m -> m "DHCP send: %a" N.pp_error e));
    Lwt.return_unit
  in
  let dhcp = Igc.Dhcp.create ~mac:(N.mac nic) ~send in
  Lwt.return
    { nic; eth; arp; dhcp; stack = None; pending_arp = 0; arp_drops = 0; readdressed = Lwt_condition.create ();
      link_down_drops = 0; write_errors = 0 }

(* (Re-)address the stack. Old translations die with the old address; the
   caller resets NAT. *)
let set_addr t (a : addr) =
  let* () = match t.stack with Some s -> I.disconnect s.ip | None -> Lwt.return_unit in
  t.stack <- None;
  let ip = Ipaddr.V4.Prefix.address a.cidr in
  (* A.set_ips starts a fresh ARP state, forgetting pending queries without
     waking their waiters: wake ours first. *)
  Lwt_condition.broadcast t.readdressed ();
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

(* Send one IPv4 packet that [fill] writes (returning its length) towards
   [dst], which must not be one of our own addresses. *)
let send_ipv4 t ~dst ~size fill =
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
            let* r = E.write t.eth mac `IPv4 ~size fill in
            (match r with
             | Ok () -> ()
             | Error e ->
                 t.write_errors <- t.write_errors + 1;
                 if t.write_errors land 1023 = 1 then
                   Log.warn (fun m -> m "uplink write: %a (%d so far)" E.pp_error e t.write_errors));
            Lwt.return_unit
          in
          let q = A.query t.arp hop in
          match Lwt.state q with
          | Lwt.Return (Ok mac) -> write mac (* cached *)
          | Lwt.Return (Error _) | Lwt.Fail _ ->
              Log.debug (fun m -> m "ARP for %a failed" Ipaddr.V4.pp hop);
              Lwt.return_unit
          | Lwt.Sleep ->
              if t.pending_arp >= max_pending_arp then begin
                t.arp_drops <- t.arp_drops + 1;
                if t.arp_drops land 1023 = 1 then
                  Log.warn (fun m -> m "ARP queue full, dropping (%d so far)" t.arp_drops);
                Lwt.return_unit
              end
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
                | `Mac mac -> write mac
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

(* Answer an ICMP echo request addressed to our uplink address. *)
let icmp_input t ~src ~dst payload =
  match t.stack with
  | None -> Lwt.return_unit
  | Some s -> Icmp.input s.icmp ~src ~dst payload

(* The receive loop: DHCP replies to the DHCP client, ARP to ARP, IPv4 to
   [ipv4] (a raw packet, starting at the IP header). *)
let listen t ~ipv4 =
  N.listen t.nic ~header_size:Ethernet.Packet.sizeof_ethernet (fun frame ->
      if Igc.Dhcp.is_reply frame then Igc.Dhcp.input t.dhcp frame
      else E.input t.eth ~arpv4:(A.input t.arp) ~ipv4 ~ipv6:(fun _ -> Lwt.return_unit) frame)

(* Address from DHCP, kept up to date: [on_change] runs after every change
   of address, prefix, gateway or resolvers. *)
let dhcp t ~on_change =
  let* lease = Igc.Dhcp.acquire t.dhcp in
  let* () = set_addr t (addr_of_lease lease) in
  let* () = on_change () in
  let logged what f =
    Lwt.catch f (fun e ->
        Log.err (fun m -> m "%s stopped: %s" what (Printexc.to_string e));
        Lwt.return_unit)
  in
  Lwt.async (fun () ->
      logged "link watch" (fun () ->
          Igc.Dhcp.watch_link t.dhcp ~is_up:(fun () -> Option.is_some (N.link t.nic))));
  Lwt.async (fun () ->
      logged "DHCP lease maintenance" (fun () ->
          Igc.Dhcp.maintain t.dhcp ~on_change:(fun l ->
              let* () = set_addr t (addr_of_lease l) in
              on_change ())));
  Lwt.return_unit

let disconnect t = N.disconnect t.nic
