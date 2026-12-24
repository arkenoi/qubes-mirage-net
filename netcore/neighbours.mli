(** The hosts on the uplink's LAN: ARP, within limits.

    [Arp] looks an address up when it is asked for it, and keeps what was
    answered for 20 minutes, or for as long as somebody goes on answering. It
    has no limit, and who makes it ask is not ours: a host on the LAN with a
    ping from an address it makes up, a client with a packet to one, as many
    as the LAN's prefix has. So here

    - 1024 hosts are known at most (as in Linux); for one more, the one that
      was not used for the longest time is forgotten, and is looked up again
      when it is wanted;
    - an address not known is looked up at most 50 times a second, 100 at
      once, for clients' packets, and as often for our own answers to pings,
      so that neither the LAN nor a client uses up what the other needs.

    Neither is for the addresses that are pinned, the gateway and the
    resolvers. What is learned comes from answers only, to what we asked or
    about a host we know, as [Arp] has it. *)

module Make (E : Ethernet.S) : sig
  include Arp.S
  (** For the IP stack, our own traffic: [query] fails at once for an address
      over the limits. [set_ips] forgets all hosts. *)

  val connect : E.t -> t Lwt.t

  val pin : t -> Ipaddr.V4.t list -> unit
  (** Instead of those pinned before: our own address, the gateway and the
      resolvers. *)

  val may_ask : t -> full:bool -> Ipaddr.V4.t -> bool
  (** For a client's packet: whether [ask] may be called for its next hop. If
      [full], no more packets can wait, then only for one that is known. *)

  type no_answer

  val ask : t -> Ipaddr.V4.t -> (Macaddr.t, no_answer) result Lwt.t
  (** At once if the answer is there, or else when it comes or, some 8
      seconds later, has not. *)
end

val max_hosts : int
val per_second : int
val at_once : int
