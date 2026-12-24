(* The hosts on the uplink's LAN (see the interface). [Arp] forgets an address
   when told to, so the limits are here and it is as it was. *)

let max_hosts = 1024
let per_second = 50
let at_once = 100

(* So many look-ups a second: [next] is when the next one were due if they
   were evenly spaced, and may be ahead of the clock by [at_once] of them *)
type allowance = { mutable next : int }

let interval = 1_000_000_000 / per_second

let take a =
  let now = Int64.to_int (Mirage_mtime.elapsed_ns ()) in
  let next = max a.next now in
  next - now <= (at_once - 1) * interval
  && begin
       a.next <- next + interval;
       true
     end

module Hosts = Hashtbl.Make (struct
  type t = Ipaddr.V4.t

  let equal a b = Ipaddr.V4.compare a b = 0
  let hash (a : t) = Hashtbl.hash a
end)

module Make (E : Ethernet.S) = struct
  module A = Arp.Make (E)

  type host = {
    mutable used : int; (* when, by [uses] *)
    mutable asked : bool; (* no answer yet: somebody waits for it *)
    mutable known : bool; (* has answered before *)
  }

  type t = {
    arp : A.t;
    hosts : host Hosts.t; (* those [arp] has, except the pinned *)
    mutable uses : int;
    mutable pinned : Ipaddr.V4.t list;
    clients : allowance;
    own : allowance;
  }

  type error = [ `Timeout ]
  type no_answer = A.error

  let pp_error ppf `Timeout = Fmt.string ppf "no answer to ARP, or too many addresses to look up"

  let connect eth =
    Lwt.map
      (fun arp ->
        { arp; hosts = Hosts.create 64; uses = 0; pinned = []; clients = { next = 0 }; own = { next = 0 } })
      (A.connect eth)

  let disconnect t = A.disconnect t.arp
  let pp ppf t = A.pp ppf t.arp
  let get_ips t = A.get_ips t.arp
  let add_ip t = A.add_ip t.arp
  let remove_ip t = A.remove_ip t.arp
  let input t = A.input t.arp
  let pin t l = t.pinned <- l

  let set_ips t ips =
    Hosts.reset t.hosts;
    A.set_ips t.arp ips

  (* Not one whose answer somebody waits for: [Arp] forgets who waits, too *)
  let room t =
    Hosts.length t.hosts < max_hosts
    ||
    let longer ip h = function
      | Some (_, h') as oldest when h.asked || h'.used <= h.used -> oldest
      | None when h.asked -> None
      | _ -> Some (ip, h)
    in
    match Hosts.fold longer t.hosts None with
    | None -> false
    | Some (ip, _) ->
        Hosts.remove t.hosts ip;
        Lwt.async (fun () -> A.remove_ip t.arp ip);
        true

  let use t h =
    t.uses <- t.uses + 1;
    h.used <- t.uses;
    true

  let rec pinned ip = function [] -> false | p :: l -> Ipaddr.V4.compare p ip = 0 || pinned ip l

  let allowed t allowance ~full ip =
    pinned ip t.pinned
    ||
    match Hosts.find t.hosts ip with
    | h -> use t h
    | exception Not_found ->
        (not full) && take allowance && room t
        && begin
             let h = { used = 0; asked = false; known = false } in
             Hosts.replace t.hosts ip h;
             use t h
           end

  let may_ask t ~full ip = allowed t t.clients ~full ip

  let answer t ip h known =
    h.asked <- false;
    if known then h.known <- true
    else if not h.known then
      match Hosts.find t.hosts ip with
      | h' when h' == h -> Hosts.remove t.hosts ip
      | _ | (exception Not_found) -> ()

  let ask t ip =
    let q = A.query t.arp ip in
    (match Lwt.state q with
     | Lwt.Return (Ok _) -> ()
     | _ -> (
         match Hosts.find t.hosts ip with
         | h when not h.asked ->
             h.asked <- true;
             Lwt.on_any q (fun r -> answer t ip h (Result.is_ok r)) (fun _ -> answer t ip h false)
         | _ | (exception Not_found) -> ()));
    q

  let query t ip =
    if allowed t t.own ~full:false ip then Lwt.map (Result.map_error (fun _ -> `Timeout)) (ask t ip)
    else Lwt.return (Error `Timeout)
end
