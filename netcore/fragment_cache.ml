(* IPv4 fragments that wait for the rest of their packet (see the interface).

   [Fragments] of mirage-tcpip puts them together. Its cache limits only the
   bytes of payload: a million fragments without any would fit, each with its
   header and its place in the cache. It keeps a view of the frame a fragment
   came in, which may be 64 KB for 8 bytes of payload. And it looks at the age
   of a packet only when one more fragment of it comes. So everything is
   counted, copied and timed here, and the cache's own limit is never reached. *)

open Lwt.Infix
module Cache = Fragments.Cache

let max_packets = 64
let max_held = 256 * 1024
let max_total = 1024 * 1024

(* What it takes to keep a fragment besides its payload, and the same for a
   packet, measured: a buffer's allocation and its description, the entries
   in the lists, the header's fields. *)
let overhead = 256

type t = {
  mutable cache : Cache.t;
  mutable held : int;
  accept : Ipaddr.V4.t -> bool;
  dropped : string -> unit;
}

(* the caches with something in them *)
let holding : t list ref = ref []
let sum = ref 0
let total () = !sum
let held t = t.held
let packets t = Cache.size t.cache

let create ~accept ~dropped = { cache = Cache.empty max_int; held = 0; accept; dropped }

let weight = function
  | None -> 0
  | Some ((_, _, _, _, fragments) as v : Fragments.V.t) ->
      Fragments.V.weight v + (overhead * (1 + List.length fragments))

(* [t.cache] is about to be [cache], which differs in what it has for [key] *)
let set t key cache =
  let more = weight (Cache.find key cache) - weight (Cache.find key t.cache) in
  let was_empty = t.held = 0 in
  t.cache <- cache;
  t.held <- t.held + more;
  sum := !sum + more;
  if t.held = 0 then holding := List.filter (fun c -> c != t) !holding
  else if was_empty then holding := t :: !holding

let drop t key why =
  set t key (Cache.remove key t.cache);
  t.dropped why

let clear t =
  sum := !sum - t.held;
  t.held <- 0;
  t.cache <- Cache.empty max_int;
  holding := List.filter (fun c -> c != t) !holding

let clear_all () = List.iter clear !holding

let drop_oldest t why =
  let older key ((first, _, _, _, _) : Fragments.V.t) = function
    | Some (_, first') as oldest when Int64.compare first' first <= 0 -> oldest
    | _ -> Some (key, first)
  in
  Option.iter (fun (key, _) -> drop t key why) (Cache.fold older None t.cache)

(* The cache just added to may be over its limits, and all of them together *)
let rec keep_limits t =
  if Cache.size t.cache > max_packets || t.held > max_held then begin
    drop_oldest t "too many of them wait for the rest of their packets";
    keep_limits t
  end
  else if !sum > max_total then begin
    let most = List.fold_left (fun a b -> if b.held > a.held then b else a) t !holding in
    drop_oldest most "too many of them wait, from all neighbours together";
    keep_limits t
  end

let too_old ~now first = Int64.compare (Int64.sub now first) Fragments.max_duration >= 0
let late = "the rest of the packet has not come within 10 seconds"

let expire ~now =
  List.iter
    (fun t ->
      let old key ((first, _, _, _, _) : Fragments.V.t) l = if too_old ~now first then key :: l else l in
      List.iter (fun key -> drop t key late) (Cache.fold old [] t.cache))
    !holding

(* one timer for all, while anything waits *)
let watching = ref false

let rec watch () =
  Mirage_sleep.ns 1_000_000_000L >>= fun () ->
  expire ~now:(Mirage_mtime.elapsed_ns ());
  if !holding = [] then begin
    watching := false;
    Lwt.return_unit
  end
  else watch ()

(* bound: a frame's length, and [keep_limits] for all of them *)
let copy buf =
  let n = Cstruct.length buf in
  if n = 0 then Cstruct.empty
  else begin
    let c = Cstruct.create_unsafe n in
    Cstruct.blit buf 0 c 0 n;
    c
  end

let add t ~now (ip : Ipv4_packet.t) payload =
  let length = Cstruct.length payload in
  if length = 0 then begin
    (* Nothing is missing from a packet that it adds nothing to *)
    t.dropped "it has no payload";
    None
  end
  else if ((ip.off land 0x1fff) * 8) + Ipv4_wire.sizeof_ipv4 + Cstruct.length ip.options + length > 0xffff then begin
    t.dropped "its packet would be longer than 65535 bytes";
    None
  end
  else if not (t.accept ip.src) then None
  else begin
    let key = (ip.src, ip.dst, ip.proto, ip.id) in
    (match Cache.find key t.cache with
     | Some (first, _, _, _, _) when too_old ~now first -> drop t key late
     | _ -> ());
    let waited = Cache.mem key t.cache in
    let cache, whole = Fragments.process t.cache now { ip with options = copy ip.options } (copy payload) in
    set t key cache;
    if Option.is_none whole && waited && not (Cache.mem key cache) then
      t.dropped "its packet has more than 16, or some that overlap";
    if t.held > 0 then begin
      keep_limits t;
      if not !watching then begin
        watching := true;
        Lwt.async watch
      end
    end;
    whole
  end
