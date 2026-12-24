(* The NAT table: the storage for mirage-nat's Nat_rewrite, in place of its
   Mirage_nat_lru. That one keeps the two directions of a connection as two
   entries, each with an age of its own, in one queue for all clients: the
   way back could be evicted while the way out lived on, and its port be
   given to another connection to the same server, whose client then got the
   answers; a client's new connections pushed out everybody else's; and
   removing a client left the way back of its connections.

   Here a connection is one record, found by either of its two keys, and
   made young, evicted and removed as one. It belongs to a client, the one
   that opened it. A full table loses the oldest connection of the client
   that has the most, so a client that opens many loses its own. A lookup
   costs the same whatever the table holds, and allocates nothing. *)

type 'a channel = Ipaddr.V4.t * Ipaddr.V4.t * 'a

(* Which side a packet comes from. Of the two keys of a connection, a
   client's packets match only the one for the way out, whose source is the
   client's own address, and the uplink's only the one for the way back. A
   client with the address of another's server would answer that one
   otherwise, and no rule be asked. *)
type side = Client | Uplink

(* One end of a channel, an address and a port, as an int, and what it is
   made of. A ping's id is the port of both its ends. *)
let end_of ip port = ((Int32.to_int (Ipaddr.V4.to_int32 ip) land 0xffff_ffff) lsl 16) lor port
let address e = e lsr 16
let port e = e land 0xffff

(* The keys' hash. Hashtbl picks a bucket from the hash's low bits, so
   every field has to reach them, and no field may cancel another out:
   each field is hashed in turn, with the hash so far as the seed, and the
   first with a secret drawn at boot. Hashtbl.hash of one int holding two
   fields is no such mix: on 64-bit, caml_hash folds the int's high half
   into its low half with xor before mixing, so a key's hash depended only
   on (address xor port) for each end, and a client connecting from one
   source port to 203.0.x.y, port x*256+y, put all its flows into one
   bucket. The secret keeps a client from predicting which keys share a
   bucket under this hash (a fixed seed would not); it does nothing about
   folding, which hashing each field apart does. *)
let seed = ref 0
let seeded = ref false

let seed_hash s =
  if not !seeded then begin
    seed := s;
    seeded := true
  end

let hash3 a b c = Hashtbl.seeded_hash (Hashtbl.seeded_hash (Hashtbl.seeded_hash !seed a) b) c

(* The hash of the channel from [src] to [dst]: both ports, 16 bits each, in
   one 32-bit int, nothing to fold *)
let hash src dst = hash3 (address src) (address dst) ((port src lsl 16) lor port dst)

(* One protocol's connections. The table's two arrays hold the buckets of
   the two keys; each client has a list of its own connections by age. [nil]
   ends all of them. *)
type 'a connection = {
  out_src : int; out_dst : int; (* the key for the way out, *)
  back_src : int; back_dst : int; (* and that for the way back *)
  out : 'a channel option; (* what a packet that has it becomes, always Some *)
  back : 'a channel option;
  client : 'a client;
  mutable next_out : 'a connection; (* in the buckets *)
  mutable next_back : 'a connection;
  mutable older : 'a connection; (* among the client's *)
  mutable younger : 'a connection;
}

and 'a client = {
  ip : int;
  mutable count : int; (* at least 1: without connections it is not in the table *)
  mutable oldest : 'a connection;
  mutable youngest : 'a connection;
}

type 'a table = {
  limit : int;
  nil : 'a connection;
  outs : 'a connection array;
  backs : 'a connection array;
  mutable total : int;
  mutable clients : 'a client list;
}

(* A table of [entries] entries, two for each connection. *)
let create entries =
  let limit = max 1 (entries / 2) in
  let rec nil =
    { out_src = -1; out_dst = -1; back_src = -1; back_dst = -1; out = None; back = None; client = nobody;
      next_out = nil; next_back = nil; older = nil; younger = nil }
  and nobody = { ip = -1; count = 0; oldest = nil; youngest = nil } in
  let rec above n = if n >= limit then n else above (2 * n) in
  let buckets () = Array.make (above 16) nil in
  { limit; nil; outs = buckets (); backs = buckets (); total = 0; clients = [] }

let bucket buckets src dst = hash src dst land (Array.length buckets - 1)

let rec find_out nil src dst c =
  if c == nil || (c.out_src = src && c.out_dst = dst) then c else find_out nil src dst c.next_out

let rec find_back nil src dst c =
  if c == nil || (c.back_src = src && c.back_dst = dst) then c else find_back nil src dst c.next_back

let find t side src dst =
  match side with
  | Client -> find_out t.nil src dst t.outs.(bucket t.outs src dst)
  | Uplink -> find_back t.nil src dst t.backs.(bucket t.backs src dst)

let push_youngest t c =
  let o = c.client in
  c.older <- o.youngest;
  c.younger <- t.nil;
  if o.youngest == t.nil then o.oldest <- c else o.youngest.younger <- c;
  o.youngest <- c

let take_out t c =
  let o = c.client in
  if c.older == t.nil then o.oldest <- c.younger else c.older.younger <- c.younger;
  if c.younger == t.nil then o.youngest <- c.older else c.younger.older <- c.older

let lookup t side src dst =
  let c = find t side src dst in
  if c != t.nil && c.client.youngest != c then begin take_out t c; push_youngest t c end;
  match side with Client -> c.out | Uplink -> c.back

let remove t c =
  let rec cut_out p = if p.next_out == c then p.next_out <- c.next_out else cut_out p.next_out in
  let rec cut_back p = if p.next_back == c then p.next_back <- c.next_back else cut_back p.next_back in
  let i = bucket t.outs c.out_src c.out_dst and j = bucket t.backs c.back_src c.back_dst in
  if t.outs.(i) == c then t.outs.(i) <- c.next_out else cut_out t.outs.(i);
  if t.backs.(j) == c then t.backs.(j) <- c.next_back else cut_back t.backs.(j);
  take_out t c;
  t.total <- t.total - 1;
  let o = c.client in
  o.count <- o.count - 1;
  if o.count = 0 then t.clients <- List.filter (fun o' -> o' != o) t.clients

(* Room for a connection of the client [ip]: of those that have equally many
   it is the first to lose one. There are as many clients to look through as
   there are qubes with a connection. *)
let make_room t ip =
  let most = List.fold_left (fun m o -> if o.count > m.count || (o.count = m.count && o.ip = ip) then o else m)
      t.nil.client t.clients in
  remove t most.oldest

let insert t ~out_src ~out_dst ~out ~back_src ~back_dst ~back =
  if find t Client out_src out_dst != t.nil || find t Uplink back_src back_dst != t.nil then Error `Overlap
  else begin
    let ip = address out_src in
    if t.total >= t.limit then make_room t ip;
    let client =
      match List.find_opt (fun o -> o.ip = ip) t.clients with
      | Some o -> o
      | None ->
        let o = { ip; count = 0; oldest = t.nil; youngest = t.nil } in
        t.clients <- o :: t.clients;
        o in
    let i = bucket t.outs out_src out_dst and j = bucket t.backs back_src back_dst in
    let c = { out_src; out_dst; out; back_src; back_dst; back; client; next_out = t.outs.(i); next_back = t.backs.(j);
              older = t.nil; younger = t.nil } in
    t.outs.(i) <- c;
    t.backs.(j) <- c;
    push_youngest t c;
    client.count <- client.count + 1;
    t.total <- t.total + 1;
    Ok ()
  end

(* All of the client's; the ports they had at the firewall *)
let remove_client t ip =
  match List.find_opt (fun o -> o.ip = ip) t.clients with
  | None -> []
  | Some o ->
    let rec go ports = if o.count = 0 then ports else let c = o.oldest in remove t c; go (port c.back_dst :: ports) in
    go []

let clear t =
  Array.fill t.outs 0 (Array.length t.outs) t.nil;
  Array.fill t.backs 0 (Array.length t.backs) t.nil;
  t.total <- 0;
  t.clients <- []

let entries t = 2 * t.total

module Storage = struct
  type tables = { tcp : (Mirage_nat.port * Mirage_nat.port) table; udp : (Mirage_nat.port * Mirage_nat.port) table;
                  icmp : Cstruct.uint16 table }

  (* as the packets of one side see them *)
  type t = { tables : tables; side : side }

  module Subtable (P : sig
      type transport_channel
      val source : transport_channel -> int
      val destination : transport_channel -> int
      val table : tables -> transport_channel table
    end) = struct
    type transport_channel = P.transport_channel
    type nonrec channel = transport_channel channel
    let lookup t (src, dst, ch) = lookup (P.table t.tables) t.side (end_of src (P.source ch)) (end_of dst (P.destination ch))
    (* Nat_rewrite's: the way out, then the way back *)
    let insert t = function
      | [ ((s, d, ch), out); ((s', d', ch'), back) ] ->
        insert (P.table t.tables)
          ~out_src:(end_of s (P.source ch)) ~out_dst:(end_of d (P.destination ch)) ~out:(Some out)
          ~back_src:(end_of s' (P.source ch')) ~back_dst:(end_of d' (P.destination ch')) ~back:(Some back)
      | _ -> invalid_arg "Nat_table.insert: not a connection"
    let delete t channels =
      let table = P.table t.tables in
      List.iter (fun (src, dst, ch) ->
          let c = find table t.side (end_of src (P.source ch)) (end_of dst (P.destination ch)) in
          if c != table.nil then remove table c) channels
  end

  module TCP = Subtable (struct type transport_channel = Mirage_nat.port * Mirage_nat.port
      let source = fst let destination = snd let table t = t.tcp end)
  module UDP = Subtable (struct type transport_channel = Mirage_nat.port * Mirage_nat.port
      let source = fst let destination = snd let table t = t.udp end)
  module ICMP = Subtable (struct type transport_channel = Cstruct.uint16
      let source id = id let destination id = id let table t = t.icmp end)

  let reset { tables = t; _ } = clear t.tcp; clear t.udp; clear t.icmp

  let remove_connections { tables = t; _ } ip =
    let ip = address (end_of ip 0) in
    let tcp = remove_client t.tcp ip in
    let udp = remove_client t.udp ip in
    let icmp = remove_client t.icmp ip in
    Mirage_nat.{ tcp; udp; icmp }

  (* no connection's answers come this way *)
  let is_port_free { tables = t; _ } protocol ~src ~dst ~src_port ~dst_port =
    let free t src_port dst_port = find t Uplink (end_of src src_port) (end_of dst dst_port) == t.nil in
    match protocol with
    | `Tcp -> free t.tcp src_port dst_port
    | `Udp -> free t.udp src_port dst_port
    | `Icmp -> free t.icmp src_port src_port
end

include Nat_rewrite.Make (Storage)

let empty ~tcp_size ~udp_size ~icmp_size =
  if not !seeded then invalid_arg "Nat_table.empty: no seed_hash yet";
  { Storage.tables = { tcp = create tcp_size; udp = create udp_size; icmp = create icmp_size }; side = Client }

let of_side side t = { t with Storage.side }

let pp_summary f { Storage.tables = t; _ } =
  let pp f t = Fmt.pf f "%d/%d" (entries t) (2 * t.limit) in
  Fmt.pf f "NAT{tcp:%a udp:%a icmp:%a}" pp t.Storage.tcp pp t.udp pp t.icmp

(* entries, for the tests *)
let sizes { Storage.tables = t; _ } = (entries t.tcp, entries t.udp, entries t.icmp)

(* the keys' hashes, for the tests *)
let hash_ports (a, b, (c, d)) = hash (end_of a c) (end_of b d)
let hash_id (a, b, id) = hash (end_of a id) (end_of b id)

(* What holds between any two operations, for the tests *)
let check { Storage.tables = t; _ } =
  let table t =
    let chained next buckets = (* how many the buckets hold *)
      let rec go n c = if c == t.nil then n else go (n + 1) (next c) in
      Array.fold_left go 0 buckets in
    let client o =
      let rec go n older c =
        if c == t.nil then n = o.count && o.youngest == older
        else c.client == o && c.older == older && address c.out_src = o.ip
             && find t Client c.out_src c.out_dst == c && find t Uplink c.back_src c.back_dst == c && go (n + 1) c c.younger in
      o.count > 0 && go 0 t.nil o.oldest in
    t.total <= t.limit
    && chained (fun c -> c.next_out) t.outs = t.total && chained (fun c -> c.next_back) t.backs = t.total
    && List.fold_left (fun n o -> n + o.count) 0 t.clients = t.total
    && List.length (List.sort_uniq (fun a b -> Int.compare a.ip b.ip) t.clients) = List.length t.clients
    && List.for_all client t.clients in
  table t.tcp && table t.udp && table t.icmp
