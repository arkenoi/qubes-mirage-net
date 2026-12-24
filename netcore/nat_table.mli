(** The NAT table (see nat_table.ml). *)

include Mirage_nat.S

val seed_hash : int -> unit
(** [seed_hash s] seeds the keys' hash with [s], which must be secret and
    random (Mirage_crypto_rng's, at boot). Only the first call counts: the
    tables made since would no longer find their entries otherwise. *)

val empty : tcp_size:int -> udp_size:int -> icmp_size:int -> t
(** [empty ~tcp_size ~udp_size ~icmp_size] is a fresh, empty table with the
    given limits on the number of entries, two for each connection. A full one
    makes room for a new connection by evicting the least recently used of the
    client that has the most. Raises [Invalid_argument] before [seed_hash]. *)

type side = Client | Uplink

val of_side : side -> t -> t
(** [of_side side t] is [t] for the packets that come from [side]: a client's
    match only the entries for the way out, the uplink's only those for the way
    back. [empty]'s is the clients'. [is_port_free] is the same for both: whether
    no connection's answers come on that channel. *)

val pp_summary : t Fmt.t

val sizes : t -> int * int * int
(** Entries in the TCP, UDP and ICMP tables. *)

val hash_ports : Ipaddr.V4.t * Ipaddr.V4.t * (int * int) -> int
(** The TCP and UDP tables' hash, for the tests. *)

val hash_id : Ipaddr.V4.t * Ipaddr.V4.t * int -> int
(** The ICMP table's hash, for the tests. *)

val check : t -> bool
(** Whether the tables are what they should be, for the tests: no more
    connections than the limits, and each found by both its keys and among its
    client's, by age. *)
