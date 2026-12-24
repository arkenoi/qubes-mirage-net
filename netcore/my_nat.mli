(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md. *)

(* Abstract over NAT interface (todo: remove this) *)

type t

type side = Nat_table.side = Client | Uplink
(** Which side a packet comes from. *)

type action = [ `NAT | `Redirect of Mirage_nat.endpoint ]

val free_udp_port :
  t ->
  src:Ipaddr.V4.t ->
  dst:Ipaddr.V4.t ->
  dst_port:int ->
  int * (unit -> unit)
(** [free_udp_port t ~src ~dst ~dst_port] is a port for a query of our own,
    from [src] to the server [dst], and what gives it back. No connection to
    that server has it, and no new one gets it until then. *)

val dns_answer : t -> src:Ipaddr.V4.t -> src_port:int -> dst_port:int -> bool
(** Whether a UDP packet from the uplink can be the answer to such a query: it
    comes from where the query with the port [dst_port] went. *)

val create : max_entries:int -> t
val remove_connections : t -> Ipaddr.V4.t -> unit
(** Those of the client with this address, both ways. *)

val reset : t -> unit
val pp_summary : t Fmt.t

val translate :
  t ->
  from:side ->
  Nat_packet.t ->
  (Nat_packet.t, [ `Untranslated | `TTL_exceeded ]) result
(** [translate t ~from packet] is [packet] as the table's entry for its flow
    says. A client's packet has to be one of a flow of its address, and one of
    the uplink's an answer to such a flow. An ICMP error is about the flow of
    the packet it quotes; its sender stays its source.
    [`Untranslated]: there is none, so the packet may be a new flow's first.
    [`TTL_exceeded]: there is one, but the packet has no hop left. It is to be
    dropped, and never to be taken for a new flow's. *)

val add_nat_rule_and_translate :
  t ->
  xl_host:Ipaddr.V4.t ->
  action ->
  Nat_packet.t ->
  (Nat_packet.t, string) result
(** [add_nat_rule_and_translate t ~xl_host action packet] is a client's [packet]
    translated by a new entry for its flow, or by the one that the flow has
    by now: another of its packets may have been here first, while the rules
    waited for the DNS to say if this one may pass. *)
