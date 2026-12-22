(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md. *)

(** General utility functions. *)

(** An Ethernet interface. *)
class type interface = object
  method my_mac : Macaddr.t
  method writev : Ethernet.Packet.proto -> (Cstruct.t -> int) -> unit Lwt.t
  method my_ip : Ipaddr.V4.t
  method other_ip : Ipaddr.V4.t
end

(** An Ethernet interface connected to a clientVM. *)
class type client_link = object
  inherit interface
  method other_mac : Macaddr.t
  method log_header : string (* For log messages *)
  method get_rules : Pf_qubes.Parse_qubes.rule list

  method mtu : int
  (** The largest IPv4 packet the link carries as one frame. *)

  method max_ipv4 : int
  (** The largest IPv4 packet [write_ipv4] takes: the MTU, or 65535 for a
      client that agreed to take large TCP packets (feature-gso-tcpv4). *)

  method write_ipv4 : gso_size:int -> int -> (Cstruct.t -> int) -> unit Lwt.t
  (** [write_ipv4 ~gso_size size fill]: one IPv4 packet of at most [size]
      bytes (at most [max_ipv4]), which [fill] writes and measures: TCP
      coalesced from segments of [gso_size] payload bytes (the last may be
      shorter), which a client taking large packets is told, so that it
      cuts the packet where its sender did. *)
end

(** An Ethernet header from [src]'s MAC address to [dst]'s with an IPv4 payload.
*)
let eth_header ethertype ~src ~dst =
  Ethernet.Packet.make_cstruct
    { Ethernet.Packet.source = src; destination = dst; ethertype }

let error fmt =
  let err s = Failure s in
  Printf.ksprintf err fmt

let or_raise msg pp = function
  | Ok x -> x
  | Error e -> failwith (Fmt.str "%s: %a" msg pp e)

(* The level for a warning a peer can trigger at will, per packet: Warning
   the first time and every 1024th, Debug otherwise. solo5-xen's console
   writes wait for xenconsoled to drain the ring, so a client must not be
   able to make us log at line rate. *)
let noisy : (string, int) Hashtbl.t = Hashtbl.create 8

let level_for key =
  let n = 1 + Option.value ~default:0 (Hashtbl.find_opt noisy key) in
  Hashtbl.replace noisy key n;
  if n = 1 || n land 1023 = 0 then Logs.Warning else Logs.Debug
