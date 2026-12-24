(* From qubes-mirage-firewall 0.9.5's dispatcher.ml (Copyright 2015-2024,
   the Qubes Mirage Firewall authors), modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   Forwarding between client links (Qubes vifs) and the physical uplink,
   with the firewall's NAT and per-client Qubes firewall rules. What
   changes from the firewall, which sits behind another netvm:

   - the uplink is a LAN: its own address (DHCP) differs from the address
     clients use as their gateway (/qubes-netvm-gateway), and packets go to
     a next hop chosen per destination (Uplink.send_ipv4), not always to
     one netvm;
   - there is no netvm below to translate the Qubes virtual resolvers
     (/qubes-netvm-primary-dns, -secondary-dns, normally 10.139.1.1/2), so
     DNS to them is redirected to the uplink's resolvers;
   - checksums are verified before NAT (Verify);
   - forwarding is locked to direction: a packet from a client goes only to
     the uplink, and only once NAT has given it our uplink address as its
     source; a packet from the uplink goes only to a client link. Neither a
     NAT entry (ICMP errors are matched by their inner header) nor a hostile
     DHCP lease (a gateway or resolver equal to a client's address) can
     turn a client's packet around towards another client, or send a LAN
     packet back out. *)

open Lwt.Infix
open Fw_utils

let src = Logs.Src.create "router" ~doc:"Packet forwarding"

module Log = (val Logs.src_log src : Logs.LOG)

(* One line per new translation, for the tests (--logs=nat-trace:debug). *)
let nat_trace = Logs.Src.create "nat-trace" ~doc:"New NAT translations"

module Nat_trace = (val Logs.src_log nat_trace : Logs.LOG)

let pp_endpoints ppf (`IPv4 (ip, transport) : Nat_packet.t) =
  let proto, sp, dp =
    match transport with
    | `UDP (u, _) -> ("udp", u.Udp_packet.src_port, u.Udp_packet.dst_port)
    | `TCP (t, _) -> ("tcp", t.Tcp.Tcp_packet.src_port, t.Tcp.Tcp_packet.dst_port)
    | `ICMP _ -> ("icmp", 0, 0)
  in
  Fmt.pf ppf "%s %a:%d > %a:%d" proto Ipaddr.V4.pp ip.Ipv4_packet.src sp Ipaddr.V4.pp ip.Ipv4_packet.dst dp

type config = {
  client_gw : Ipaddr.V4.t; (* our address on every client link *)
  virtual_dns : Ipaddr.V4.t list; (* resolver addresses clients were given *)
}

type counters = {
  mutable bad_checksum : int;
  mutable unparseable : int;
  mutable dns_redirected : int;
  mutable gso_frames : int;
      (* client GSO frames handed to the uplink whole (the NIC cuts those over
         one frame; what it refuses is the driver's tso_refused) *)
  mutable gso_refused : int; (* client GSO frames sent the plain way instead *)
  mutable gro_frames : int; (* coalesced packets sent to clients (Gro) *)
  mutable gro_segments : int; (* the uplink segments they held *)
  mutable client_oom_drops : int; (* client frames dropped for lack of memory, before they were copied *)
}

type t = {
  config : config;
  clients : Client_eth.t;
  nat : My_nat.t;
  uplink : Uplink.t;
  mutable uplink_frags : Fragment_cache.t;
  memory_ok : unit -> bool;
  mutable short : bool; (* its last answer was no *)
  mutable unasked : int; (* frames accepted since it was last asked *)
  dns_responses : (Udp_packet.t * string) Lwt_mvar.t;
  counters : counters;
  gro : Gro.t option; (* coalescing toward clients, EXPERIMENTAL *)
  mutable gro_sink : Gro.send option; (* what Gro sends with, made once *)
}

let counters t = t.counters
let add_client t = Client_eth.add_client t.clients

(* Its connections go with it: the next with its address would get their
   answers otherwise. Not if another link holds the address. *)
let remove_client t (link : client_link) =
  (match Client_eth.lookup t.clients link#other_ip with
   | Some current when current == link -> My_nat.remove_connections t.nat link#other_ip
   | _ -> ());
  Client_eth.remove_client t.clients link

let client_gw t = t.config.client_gw

let is_uplink_ip t ip =
  match Uplink.ip t.uplink with Some u -> Ipaddr.V4.compare u ip = 0 | None -> false

let is_gateway t ip =
  match Uplink.gateway t.uplink with Some g -> Ipaddr.V4.compare g ip = 0 | None -> false

(* Clients before the gateway: a lease cannot make a client's address
   "the gateway". *)
let classify t ip : Packet.host =
  match ip with
  | Ipaddr.V6 _ -> `External ip
  | Ipaddr.V4 ip4 -> (
      if Ipaddr.V4.compare ip4 t.config.client_gw = 0 || is_uplink_ip t ip4 then `Firewall
      else
        match Client_eth.classify t.clients ip with
        | `Client _ as c -> c
        | `Firewall -> `Firewall
        | `External _ when is_gateway t ip4 -> `NetVM
        | `External _ as e -> e)

let resolve t : Packet.host -> Ipaddr.t option = function
  | `Firewall -> Some (Ipaddr.V4 t.config.client_gw)
  | `NetVM -> Option.map (fun g -> Ipaddr.V4 g) (Uplink.gateway t.uplink)
  | #Client_eth.host as host -> Some (Client_eth.resolve t.clients host)

(* The uplink resolver that stands in for virtual resolver [vdns]: the first
   virtual address maps to the first DHCP resolver and so on, falling back to
   the first resolver, then to the gateway (home routers forward DNS). *)
let is_virtual_dns t ip = List.exists (fun x -> Ipaddr.V4.compare x ip = 0) t.config.virtual_dns

(* Our own addresses, the clients', and the virtual resolvers: never a
   destination on the uplink, whatever the DHCP server says. *)
let is_internal t ip =
  Ipaddr.V4.compare ip t.config.client_gw = 0
  || is_uplink_ip t ip || is_virtual_dns t ip
  || Option.is_some (Client_eth.lookup t.clients ip)

(* Memory for one more packet? If not, what waits for fragments goes too. *)
let memory_ok t =
  let ok = t.memory_ok () in
  t.short <- not ok;
  t.unasked <- 0;
  if not ok then Fragment_cache.clear_all ();
  ok

(* Asked before a frame is copied out of the card's ring or a client's: while
   memory is short a frame gets no buffer. One that is only dropped later has
   used up memory all the same, until the next collection, and the frames
   between two of them (100 ms) used up what was left. While the guard's last
   answer was yes, the packet asks it again itself; a frame that holds none
   does not, so it is asked here once 32 frames have come without that. *)
let accepts_frame t =
  if t.short || t.unasked >= 32 then memory_ok t
  else begin
    t.unasked <- t.unasked + 1;
    true
  end

let accepts_client_frame t =
  accepts_frame t
  || begin
       t.counters.client_oom_drops <- t.counters.client_oom_drops + 1;
       false
     end

(* The fragments of one neighbour. The router's checks of a packet's source
   and of the memory come before anything is kept, not once it is whole. *)
let fragments t ~from owns =
  Fragment_cache.create
    ~accept:(fun src -> owns src && memory_ok t)
    ~dropped:(fun why ->
      Log.msg (level_for "fragments") (fun f -> f "Dropping a fragmented packet from %s: %s" from why))

let client_fragments t (iface : client_link) =
  fragments t ~from:iface#log_header (fun src ->
      Ipaddr.V4.compare src iface#other_ip = 0
      || begin
           Log.msg (level_for "client spoofing") (fun f ->
               f "Incorrect source IP %a in a fragment from %a (dropping)" Ipaddr.V4.pp src Ipaddr.V4.pp iface#other_ip);
           false
         end)

let create ?(gro = false) ~config ~nat ~uplink ~memory_ok () =
  let t =
    {
      config;
      clients = Client_eth.create ~client_gw:config.client_gw;
      nat;
      uplink;
      uplink_frags = Fragment_cache.create ~accept:(fun _ -> false) ~dropped:ignore;
      memory_ok;
      short = false;
      unasked = 0;
      dns_responses = Lwt_mvar.create_empty ();
      counters =
        { bad_checksum = 0; unparseable = 0; dns_redirected = 0; gso_frames = 0; gso_refused = 0; gro_frames = 0;
          gro_segments = 0; client_oom_drops = 0 };
      gro = (if gro then Some (Gro.create ()) else None);
      gro_sink = None;
    }
  in
  t.uplink_frags <- fragments t ~from:"the LAN" (fun src -> not (is_internal t src));
  t

let real_dns t vdns =
  let rec index i = function
    | [] -> None
    | x :: r -> if Ipaddr.V4.compare x vdns = 0 then Some i else index (i + 1) r
  in
  match index 0 t.config.virtual_dns with
  | None -> None
  | Some i -> (
      let usable = List.filter (fun d -> not (is_internal t d)) (Uplink.dns t.uplink) in
      match usable with
      | [] -> Option.bind (Uplink.gateway t.uplink) (fun g -> if is_internal t g then None else Some g)
      | l -> Some (try List.nth l i with _ -> List.hd l))

(* Transmission *)

let fill_packet packet ~peer fragments b =
  match Nat_packet.into_cstruct packet b with
  | Error e ->
      Log.msg (level_for "marshal") (fun f -> f "Failed to write packet to %a: %a" Ipaddr.V4.pp peer Nat_packet.pp_error e);
      0
  | Ok (n, frags) ->
      fragments := frags;
      n

let transmit_ipv4 packet (iface : interface) =
  Lwt.catch
    (fun () ->
      let fragments = ref [] in
      iface#writev `IPv4 (fill_packet packet ~peer:iface#other_ip fragments)
      >>= fun () ->
      Lwt_list.iter_s
        (fun f ->
          let size = Cstruct.length f in
          iface#writev `IPv4 (fun b ->
              Cstruct.blit f 0 b 0 size;
              size))
        !fragments)
    (fun ex ->
      Log.msg (level_for "client write") (fun f ->
          f "Failed to write packet to %a: %s" Ipaddr.V4.pp iface#other_ip (Printexc.to_string ex));
      Lwt.return_unit)


(* The smallest segment size taken from a client's GSO frame: smaller, one
   frame from a client would become thousands of segments on the LAN. Such
   a frame (and a GSO frame that is not TCP) goes the plain way, as any
   packet too large for the uplink: IPv4 fragments, or, with DF (which
   Linux sets on TCP), dropped; counted in gso_refused. *)
let min_gso_mss = 256

(* [packet] whole, into [b], which holds any IPv4 packet *)
let fill_whole packet ~peer b =
  match Nat_packet.into_cstruct packet b with
  | Ok (n, []) -> n
  | Ok (_, _ :: _) -> 0 (* cannot happen: [b] holds 64 KB *)
  | Error e ->
      Log.msg (level_for "marshal") (fun f -> f "Failed to write packet to %a: %a" Ipaddr.V4.pp peer Nat_packet.pp_error e);
      0

(* [packet], TCP, whole into [b] for the NIC to cut (TSO): as fill_whole
   writes it but for the TCP checksum. The driver sets that field to the
   pseudo-header sum, which the NIC completes per segment, so a sum over
   the whole payload (up to 64 KB) would be thrown away. A packet with IP
   options, or not TCP, goes to fill_whole. *)
let fill_tso packet ~peer b =
  match packet with
  | `IPv4 (ip, `TCP (tcp, payload)) when Cstruct.length ip.Ipv4_packet.options = 0 && Cstruct.length b >= 20 -> (
      (* the header alone, summed over itself only *)
      match Tcp.Tcp_packet.Marshal.into_cstruct ~pseudoheader:Cstruct.empty ~payload:Cstruct.empty tcp (Cstruct.shift b 20) with
      | Error _ -> fill_whole packet ~peer b
      | Ok thl ->
          let len = Cstruct.length payload in
          if 20 + thl + len > Cstruct.length b then 0
          else begin
            Cstruct.blit payload 0 b (20 + thl) len;
            (* off 0, as Nat_packet.into_cstruct writes it unfragmented *)
            match Ipv4_packet.Marshal.into_cstruct ~payload_len:(thl + len) { ip with Ipv4_packet.off = 0 } b with
            | Ok () -> 20 + thl + len
            | Error _ -> fill_whole packet ~peer b
          end)
  | _ -> fill_whole packet ~peer b

let rec transmit_uplink ?gso t packet =
  let (`IPv4 (ip, transport)) = packet in
  let dst = ip.Ipv4_packet.dst in
  match (gso, transport) with
  | Some mss, `TCP (tcp, payload) when mss >= min_gso_mss ->
      (* a client's GSO frame (up to 64 KB of TCP): the NIC cuts it into
         segments of the client's own size. Only one whose payload is a
         single such segment, in one frame, goes the plain way, with its
         checksum; a short frame with more than one segment's payload goes
         to the NIC too (audit router-3: the choice was on the frame's size
         alone, and such a frame left as one segment over the size the
         client asked for, its peer's MSS or its path MTU). *)
      t.counters.gso_frames <- t.counters.gso_frames + 1;
      let whole = 14 + 20 + Gro.tcp_header_size tcp + Cstruct.length payload in
      if Cstruct.length payload <= mss && whole <= Igc.Nic.max_tx_frame then transmit_uplink t packet
      else
        Lwt.catch
          (fun () -> Uplink.send_ipv4 ~tso_mss:mss t.uplink ~dst ~size:0xffff (fill_tso packet ~peer:dst))
          (fun ex ->
            Log.msg (level_for "uplink send") (fun f ->
                f "Failed to send a GSO frame to %a on the uplink: %s" Ipaddr.V4.pp dst (Printexc.to_string ex));
            Lwt.return_unit)
  | Some _, _ ->
      t.counters.gso_refused <- t.counters.gso_refused + 1;
      transmit_uplink t packet
  | None, _ ->
  Lwt.catch
    (fun () ->
      let fragments = ref [] in
      Uplink.send_ipv4 t.uplink ~dst ~size:1500 (fill_packet packet ~peer:dst fragments)
      >>= fun () ->
      Lwt_list.iter_s
        (fun f ->
          let size = Cstruct.length f in
          Uplink.send_ipv4 t.uplink ~dst ~size (fun b ->
              Cstruct.blit f 0 b 0 size;
              size))
        !fragments)
    (fun ex ->
      Log.msg (level_for "uplink send") (fun f ->
          f "Failed to send to %a on the uplink: %s" Ipaddr.V4.pp dst (Printexc.to_string ex));
      Lwt.return_unit)

(* A packet from a client, after NAT: to the uplink only, from our uplink
   address only. *)
let send_from_client ?gso t packet =
  let (`IPv4 (ip, _)) = packet in
  let src = ip.Ipv4_packet.src and dst = ip.Ipv4_packet.dst in
  if not (is_uplink_ip t src) then begin
    Log.debug (fun f -> f "not forwarding from a client with source %a: %a" Ipaddr.V4.pp src Nat_packet.pp packet);
    Lwt.return_unit
  end
  else if is_internal t dst then begin
    Log.msg (level_for "client to internal") (fun f ->
        f "dropping a client's packet translated to internal destination %a: %a" Ipaddr.V4.pp dst Nat_packet.pp
          packet);
    Lwt.return_unit
  end
  else transmit_uplink ?gso t packet

(* A packet from the uplink, after NAT: to a client link only. Not awaited:
   a client that stops reading its ring holds up its own frames (a bounded
   number: the client link drops beyond it), not the uplink's receive
   slots, which every client shares. *)
(* What Gro sends: a packet it held alone, or one it built *)
let gro_send t =
  match t.gro_sink with
  | Some s -> s
  | None ->
  let s = {
    (* bound: as the plain path's writes, the client link's 256 pending *)
    Gro.one = (fun link packet -> Lwt.async (fun () -> transmit_ipv4 packet (link :> interface)));
    many =
      (fun (link : client_link) c ->
        t.counters.gro_frames <- t.counters.gro_frames + 1;
        t.counters.gro_segments <- t.counters.gro_segments + c.Gro.segments;
        let on_error e =
          Log.msg (level_for "marshal") (fun f ->
              f "Failed to write a coalesced packet to %a: %s" Ipaddr.V4.pp link#other_ip e)
        in
        (* bound: the client link's 256 pending, 4 of them large *)
        Lwt.async (fun () ->
            Lwt.catch
              (fun () -> Gro.write ~on_error link c)
              (fun ex ->
                Log.msg (level_for "client write") (fun f ->
                    f "Failed to write a coalesced packet to %a: %s" Ipaddr.V4.pp link#other_ip
                      (Printexc.to_string ex));
                Lwt.return_unit)));
  } in
  t.gro_sink <- Some s;
  s

(* [poll] hands the router one batch of uplink frames: with Gro, what it
   holds of them goes when the batch is done. *)
let uplink_batch t poll =
  match t.gro with None -> poll () | Some g -> Gro.batch g ~send:(gro_send t) poll

let send_from_uplink t packet =
  let (`IPv4 (ip, _)) = packet in
  match Client_eth.lookup t.clients ip.Ipv4_packet.dst with
  | Some client_link when Option.is_none (Client_eth.lookup t.clients ip.Ipv4_packet.src) ->
      (match t.gro with
       | Some g when Gro.offer g ~send:(gro_send t) client_link packet -> ()
       | _ -> Lwt.async (fun () -> transmit_ipv4 packet (client_link :> interface)));
      Lwt.return_unit
  | _ ->
      Log.debug (fun f -> f "uplink packet not for a client after NAT, dropped: %a" Nat_packet.pp packet);
      Lwt.return_unit

(* NAT *)

let add_nat_and_forward_ipv4 ?gso t packet =
  match Uplink.ip t.uplink with
  | None ->
      Log.debug (fun f -> f "no uplink address yet, dropping %a" Nat_packet.pp packet);
      Lwt.return_unit
  | Some xl_host -> (
      match My_nat.add_nat_rule_and_translate t.nat ~xl_host `NAT packet with
      | Ok packet' ->
          Nat_trace.debug (fun f -> f "NAT %a = %a" pp_endpoints packet pp_endpoints packet');
          send_from_client ?gso t packet'
      | Error e ->
          Log.msg (level_for "nat add") (fun f -> f "Failed to add NAT rewrite rule: %s (%a)" e Nat_packet.pp packet);
          Lwt.return_unit)

(* Redirect this conversation to [host:port], from our uplink address. *)
let nat_to ?gso t ~host ~port packet =
  match (resolve t host, Uplink.ip t.uplink) with
  | None, _ ->
      Log.debug (fun f -> f "NAT target %a unknown, dropping" Packet.pp_host host);
      Lwt.return_unit
  | _, None -> Lwt.return_unit
  | Some (Ipaddr.V6 _), _ ->
      Log.msg (level_for "IPv6 NAT") (fun f -> f "Cannot NAT with IPv6");
      Lwt.return_unit
  | Some (Ipaddr.V4 target), Some xl_host -> (
      match My_nat.add_nat_rule_and_translate t.nat ~xl_host (`Redirect (target, port)) packet with
      | Ok packet' ->
          Nat_trace.debug (fun f -> f "NAT %a = %a" pp_endpoints packet pp_endpoints packet');
          send_from_client ?gso t packet'
      | Error e ->
          Log.msg (level_for "nat add") (fun f -> f "Failed to add NAT redirect rule: %s (%a)" e Nat_packet.pp packet);
          Lwt.return_unit)

let apply_rules ?gso t ~from (rules : ('a, 'b) Packet.t -> Packet.action Lwt.t) ~dst
    (annotated_packet : ('a, 'b) Packet.t) : unit Lwt.t =
  let packet = Packet.to_mirage_nat_packet annotated_packet in
  rules annotated_packet >>= fun action ->
  match (action, dst, from) with
  | `Accept, `Client _, `Uplink -> send_from_uplink t packet
  | `Accept, (`External _ | `NetVM), `Client -> send_from_client ?gso t packet
  | `Accept, _, _ ->
      Log.msg (level_for "bad accept") (fun f -> f "Bad rule: cannot accept %a without NAT" Nat_packet.pp packet);
      Lwt.return_unit
  | `NAT, _, `Client ->
      Log.debug (fun f -> f "adding NAT rule for %a" Nat_packet.pp packet);
      add_nat_and_forward_ipv4 ?gso t packet
  | `NAT_to (host, port), _, `Client -> nat_to ?gso t packet ~host ~port
  | (`NAT | `NAT_to _), _, `Uplink ->
      Log.msg (level_for "bad nat") (fun f -> f "Bad rule: no NAT for packets from the uplink %a" Nat_packet.pp packet);
      Lwt.return_unit
  | `Drop reason, _, _ ->
      Log.debug (fun f -> f "Dropped packet (%s) %a" reason Nat_packet.pp packet);
      Lwt.return_unit

(* Clients reach the virtual resolvers on port 53 only; what the rules
   accept is redirected to the real resolver. *)
let client_rules t resolver (p : ([ `Client of client_link ], Packet.host) Packet.t) =
  let dst = p.ipv4_header.Ipv4_packet.dst in
  if (match p.dst with `Client _ -> true | _ -> false) then
    (* as Qubes' Linux netvms (FORWARD -i vif+ -o vif+ -j DROP) *)
    Lwt.return (`Drop "traffic between client qubes")
  else if not (is_virtual_dns t dst) then Rules.from_client resolver t.config.virtual_dns p
  else
    let port =
      match p.transport_header with
      | `UDP h -> Some h.Udp_packet.dst_port
      | `TCP h -> Some h.Tcp.Tcp_packet.dst_port
      | `ICMP _ -> None
    in
    match port with
    | Some 53 -> (
        Rules.from_client resolver t.config.virtual_dns p >|= function
        | `NAT | `Accept -> (
            match real_dns t dst with
            | Some r ->
                t.counters.dns_redirected <- t.counters.dns_redirected + 1;
                `NAT_to (`External (Ipaddr.V4 r), 53)
            | None -> `Drop "no resolver known on the uplink")
        | a -> a)
    | _ -> Lwt.return (`Drop "only port 53 on the virtual resolvers")

(* What the client's rules say about its packet. One with a dsthost= waits for
   the resolver, up to 5 s. If the client has other rules by then, or has left,
   its connections were removed while the packet waited, and one that it opened
   now would go on without the rules of now being asked. So the packet is
   dropped; the client's next one is judged afresh. *)
let verdict t resolver (p : ([ `Client of client_link ], Packet.host) Packet.t) =
  let (`Client link) = p.src in
  let rules = link#get_rules in
  let same now = now == rules || now = rules in
  client_rules t resolver p >|= fun action ->
  match Client_eth.lookup t.clients link#other_ip with
  | Some current when current == link && same link#get_rules -> action
  | _ -> `Drop "the client or its rules changed while the packet waited"

(* Packets from the LAN *)

let ipv4_from_uplink t packet =
  if not (memory_ok t) then Lwt.return_unit
  else
    let (`IPv4 (ip, transport)) = packet in
    let src = classify t (Ipaddr.V4 ip.Ipv4_packet.src) in
    let dst = classify t (Ipaddr.V4 ip.Ipv4_packet.dst) in
    match src with
    | `Client _ | `Firewall ->
        Log.debug (fun f -> f "Frame from the LAN has an internal source address! %a" Nat_packet.pp packet);
        Lwt.return_unit
    | (`External _ | `NetVM) as src -> (
        match My_nat.translate t.nat ~from:Uplink packet with
        | Ok frame -> send_from_uplink t frame
        | Error `TTL_exceeded -> Lwt.return_unit
        | Error `Untranslated -> (
            match (dst, transport) with
            | `Firewall, `ICMP (h, payload) when h.Icmpv4_packet.ty = Icmpv4_wire.Echo_request && is_uplink_ip t ip.dst ->
                (* ping of our LAN address: answered by the IP stack *)
                let b = Cstruct.create (Icmpv4_wire.sizeof_icmpv4 + Cstruct.length payload) in
                (match Icmpv4_packet.Marshal.into_cstruct h ~payload b with
                 | Ok () -> Cstruct.blit payload 0 b Icmpv4_wire.sizeof_icmpv4 (Cstruct.length payload)
                 | Error _ -> ());
                Uplink.icmp_input t.uplink ~src:ip.src ~dst:ip.dst b
            | _ -> (
                match Packet.of_mirage_nat_packet ~src ~dst packet with
                | None -> Lwt.return_unit
                | Some packet -> apply_rules t ~from:`Uplink Rules.from_netvm ~dst packet)))

(* Packets from clients *)

(* A client's ICMP error is translated by the packet it quotes, and passes
   without the rules being asked, as an answer does. The client writes that
   packet itself, so it is believed only about one that was sent to the
   client, and only to whom sent it: any other could name a connection of
   another client's. The error leaves with our uplink address, like all that
   is translated (mirage-nat leaves it the source it had, for a router's
   errors on their way to a client). *)
let icmp_error_from_client t (ip : Ipv4_packet.t) quoted packet =
  let was_sent_to_it =
    match Ipv4_packet.Unmarshal.header_of_cstruct quoted with
    | Ok (q, _) -> Ipaddr.V4.compare q.Ipv4_packet.dst ip.src = 0 && Ipaddr.V4.compare q.Ipv4_packet.src ip.dst = 0
    | Error _ -> false
  in
  let translated = if was_sent_to_it then My_nat.translate t.nat ~from:Client packet else Error `Untranslated in
  match (translated, Uplink.ip t.uplink) with
  | Ok (`IPv4 (ip, transport)), Some src -> send_from_client t (`IPv4 ({ ip with src }, transport))
  | _ ->
      Log.msg (level_for "client ICMP error") (fun f ->
          f "Dropping an ICMP error from %a, not about a connection of its own" Ipaddr.V4.pp ip.src);
      Lwt.return_unit

let ipv4_from_client ?gso resolver t ~src packet =
  if not (memory_ok t) then Lwt.return_unit
  else
    match packet with
    | `IPv4 (ip, `ICMP (icmp, quoted)) when Nat_packet.icmp_type icmp = `Error ->
        icmp_error_from_client t ip quoted packet
    | _ -> (
        match My_nat.translate t.nat ~from:Client packet with
        | Ok frame -> send_from_client ?gso t frame (* an existing connection or redirect *)
        | Error `TTL_exceeded -> Lwt.return_unit
        | Error `Untranslated -> (
            let (`IPv4 (ip, _transport)) = packet in
            match classify t (Ipaddr.V4 ip.Ipv4_packet.src) with
            | `Client _ | `Firewall -> (
                let dst = classify t (Ipaddr.V4 ip.Ipv4_packet.dst) in
                match Packet.of_mirage_nat_packet ~src:(`Client src) ~dst packet with
                | None -> Lwt.return_unit
                | Some firewall_packet -> apply_rules ?gso t ~from:`Client (verdict t resolver) ~dst firewall_packet)
            | `NetVM | `External _ ->
                Log.msg (level_for "client source") (fun f ->
                    f "Frame from a client has an external source address! %a" Nat_packet.pp packet);
                Lwt.return_unit))

let count_error t = function
  | `Bad_ip_checksum | `Bad_transport_checksum -> t.counters.bad_checksum <- t.counters.bad_checksum + 1
  | `Parse _ -> t.counters.unparseable <- t.counters.unparseable + 1

(** Handle an ARP message from a client. *)
let client_handle_arp ~fixed_arp ~(iface : client_link) request =
  match Arp_packet.decode request with
  | Error e ->
      Log.debug (fun f -> f "Ignored unknown ARP message: %a" Arp_packet.pp_error e);
      Lwt.return_unit
  | Ok arp -> (
      match Client_eth.ARP.input fixed_arp arp with
      | None -> Lwt.return_unit
      | Some response ->
          Lwt.catch
            (fun () ->
              iface#writev `ARP (fun b ->
                  Arp_packet.encode_into response b;
                  Arp_packet.size))
            (fun ex ->
              Log.msg (level_for "client ARP write") (fun f ->
                  f "Failed to write ARP to %a: %s" Ipaddr.V4.pp iface#other_ip (Printexc.to_string ex));
              Lwt.return_unit))

(* The checks on a packet from a client and on one from the uplink, named
   so the QEMU self-test (test-virtio's verify_unit) checks what the router
   uses: a client may leave its TCP and UDP checksums to us (it is the other
   end of shared memory); from the uplink only the NIC's own verdict
   ([l4_ok]) stands in for the software check. *)
let verify_from_client fragments ~now packet = Verify.of_ipv4_packet ~sender_offload:true fragments ~now packet
let verify_from_uplink ~l4_ok fragments ~now raw = Verify.of_ipv4_packet ~nic_l4_ok:l4_ok fragments ~now raw

(** Handle an IPv4 packet from a client ([fragments] is that client's
    [client_fragments]; [gso], the segment size of a GSO frame, which the
    netback reports). *)
let client_handle_ipv4 ?gso fragments ~(iface : client_link) ~router resolver packet =
  match verify_from_client fragments ~now:(Mirage_mtime.elapsed_ns ()) packet with
  | Error e ->
      count_error router e;
      Log.debug (fun f -> f "%s: dropped: %a" iface#log_header Verify.pp_error e);
      Lwt.return_unit
  | Ok None -> Lwt.return_unit
  | Ok (Some packet) ->
      let (`IPv4 (ip, _)) = packet in
      let src = ip.Ipv4_packet.src in
      if Ipaddr.V4.compare src iface#other_ip = 0 then ipv4_from_client ?gso resolver router ~src:iface packet
      else begin
        Log.msg (level_for "client spoofing") (fun f ->
            f "Incorrect source IP %a in IP packet from %a (dropping)" Ipaddr.V4.pp src Ipaddr.V4.pp
              iface#other_ip);
        Lwt.return_unit
      end

(* The resolver our own DNS client (dsthost rules) asks: the first one the
   lease names, else the gateway. *)
let own_resolver t =
  match Uplink.dns t.uplink with d :: _ -> Some d | [] -> Uplink.gateway t.uplink

(* One IPv4 packet from the uplink (raw, from the IP header on). Replies to
   our own DNS client go to [dns_responses]: from the resolver and port it
   asked, to the port it asked from. *)
let uplink_ipv4 t ~l4_ok raw =
  match verify_from_uplink ~l4_ok t.uplink_frags ~now:(Mirage_mtime.elapsed_ns ()) raw with
  | Error e ->
      count_error t e;
      Log.debug (fun f -> f "uplink: dropped: %a" Verify.pp_error e);
      Lwt.return_unit
  | Ok None -> Lwt.return_unit
  | Ok (Some (`IPv4 (header, `UDP (udp, payload))))
    when is_uplink_ip t header.Ipv4_packet.dst
         && My_nat.dns_answer t.nat ~src:header.Ipv4_packet.src
              ~src_port:udp.Udp_packet.src_port ~dst_port:udp.Udp_packet.dst_port ->
      Lwt_mvar.put t.dns_responses (udp, Cstruct.to_string payload)
  | Ok (Some packet) -> ipv4_from_uplink t packet

(* The DNS resolver used by firewall rules with host names. *)
module Dns_client = Dns_client.Make (My_dns)

let dns_resolver t =
  let stack =
    {
      My_dns.nat = t.nat;
      src_ip = (fun () -> Uplink.ip t.uplink);
      nameserver = (fun () -> own_resolver t);
      send = (fun ~src_port ~dst ~dst_port buf -> Uplink.udp_send t.uplink ~src_port ~dst ~dst_port buf);
      responses = t.dns_responses;
    }
  in
  let client = Dns_client.create stack in
  Dns_client.getaddrinfo client Dns.Rr_map.A

(* The uplink address changed: every translation is now wrong, and no more
   of a packet in part comes to the old address. *)
let uplink_changed t =
  My_nat.reset t.nat;
  Fragment_cache.clear t.uplink_frags;
  Log.info (fun f -> f "uplink re-addressed; NAT table cleared");
  Lwt.return_unit
