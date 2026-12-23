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

val translate :
  t ->
  Nat_packet.t ->
  (Nat_packet.t, [ `Untranslated | `TTL_exceeded ]) result
(** [translate t packet] is [packet] as the table's entry for its flow says.
    [`Untranslated]: there is none, so the packet may be a new flow's first.
    [`TTL_exceeded]: there is one, but the packet has no hop left. It is to be
    dropped, and never to be taken for a new flow's. *)

val add_nat_rule_and_translate :
  t ->
  xl_host:Ipaddr.V4.t ->
  action ->
  Nat_packet.t ->
  (Nat_packet.t, string) result
(** [add_nat_rule_and_translate t ~xl_host action packet] is [packet]
    translated by a new entry for its flow, or by the one that the flow has
    by now: another of its packets may have been here first, while the rules
    waited for the DNS to say if this one may pass. *)
