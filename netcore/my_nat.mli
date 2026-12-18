(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md. *)

(* Abstract over NAT interface (todo: remove this) *)

type t
type action = [ `NAT | `Redirect of Mirage_nat.endpoint ]

val free_udp_port :
  t ->
  src:Ipaddr.V4.t ->
  dst:Ipaddr.V4.t ->
  dst_port:int ->
  int * (unit -> unit)

val dns_port : t -> int -> bool
val create : max_entries:int -> t
val remove_connections : t -> Ipaddr.V4.t -> unit
val reset : t -> unit
val pp_summary : t Fmt.t
val translate : t -> Nat_packet.t -> Nat_packet.t option

val add_nat_rule_and_translate :
  t ->
  xl_host:Ipaddr.V4.t ->
  action ->
  Nat_packet.t ->
  (Nat_packet.t, string) result
