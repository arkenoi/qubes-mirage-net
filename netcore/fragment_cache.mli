(** IPv4 fragments that wait for the rest of their packet.

    One cache for each neighbour: a client's link, the uplink. What waits
    here was sent by somebody who may never send the rest, so it is bounded,
    in each cache and in all of them together, and only the cache that is over
    a limit loses something:

    - 64 packets and 256 KB in a cache: its own oldest packet goes;
    - 1 MB in all caches: the oldest packet of the one that holds the most;
    - 10 seconds: then a packet goes, whether another fragment comes or not.

    A fragment counts with its payload and with what it takes to keep it, so
    that the limits hold for tiny ones too. The library that puts the packets
    together ([Fragments] of mirage-tcpip) has limits of its own: 16 fragments
    to a packet, and none that overlap. *)

type t

val create : accept:(Ipaddr.V4.t -> bool) -> dropped:(string -> unit) -> t
(** Before anything of a fragment is kept, [accept] is asked with its source
    address. It has to refuse an address the sender does not own, and
    everything while memory is short.

    [dropped] is called, with the reason, for each packet of which fragments
    came and which will never be complete. That can be for every frame. *)

val add : t -> now:int64 -> Ipv4_packet.t -> Cstruct.t -> (Ipv4_packet.t * Cstruct.t) option
(** [add t ~now ip payload] takes a fragment, [ip.off land 0x3fff <> 0], and
    is the packet it is the last missing one of, if it is. What is kept is a
    copy: the frame, which may be much larger, is the caller's again. [now] is
    [Mirage_mtime.elapsed_ns]. *)

val clear : t -> unit
(** Forgets everything: the neighbour is gone. *)

val clear_all : unit -> unit
(** Forgets everything in every cache: memory is short. *)

(** For tests. *)

val expire : now:int64 -> unit
(** What a timer does once a second while anything waits. *)

val packets : t -> int

val held : t -> int
(** Bytes, as the limits count them. *)

val total : unit -> int
(** The same of all caches. *)

val max_packets : int
val max_held : int
val max_total : int
