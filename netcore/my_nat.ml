(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md. *)

let src = Logs.Src.create "my-nat" ~doc:"NAT shim"

module Log = (val Logs.src_log src : Logs.LOG)

type action = [ `NAT | `Redirect of Mirage_nat.endpoint ]

module Nat = Mirage_nat_lru

module S = Set.Make (struct
  type t = int

  let compare (a : int) (b : int) = compare a b
end)

type t = {
  mutable table : Nat.t;
  mutable udp_dns : S.t;
  last_resort_port : int;
  sizes : int * int * int;
}

(* Ports from the crypto RNG, which the unikernel seeds before it starts, so
   that neither clients nor the LAN can predict NAT or DNS source ports.
   The QEMU test build has no RNG: stdlib Random there. *)
let pick_port () =
  let n =
    match Mirage_crypto_rng.generate 2 with
    | s -> String.get_uint16_be s 0
    | exception (Mirage_crypto_rng.Unseeded_generator | Mirage_crypto_rng.No_default_generator) ->
        Random.int 0x10000
  in
  1024 + (n mod (0xffff - 1024))

(* One connection takes two entries (request and response keys). This is
   the whole system's table: every client qube sits behind one firewall
   qube, so one address. *)
let create ~max_entries =
  let tcp_size = 3 * max_entries / 4 in
  let udp_size = max_entries - tcp_size in
  let icmp_size = max 100 (max_entries / 64) in
  let table = Nat.empty ~tcp_size ~udp_size ~icmp_size in
  let last_resort_port = pick_port () in
  { table; udp_dns = S.empty; last_resort_port; sizes = (tcp_size, udp_size, icmp_size) }

(* Forget every translation, e.g. after the uplink address changed. *)
let reset t =
  let tcp_size, udp_size, icmp_size = t.sizes in
  t.table <- Nat.empty ~tcp_size ~udp_size ~icmp_size

let pick_free_port t proto =
  let rec go retries =
    if retries = 0 then None
    else
      let p = pick_port () in
      match proto with
      | `Udp when S.mem p t.udp_dns || p = t.last_resort_port -> go (retries - 1)
      | _ -> Some p
  in
  go 10

let free_udp_port t ~src ~dst ~dst_port =
  let rec go retries =
    if retries = 0 then (t.last_resort_port, Fun.id)
    else
      let src_port =
        Option.value ~default:t.last_resort_port (pick_free_port t `Udp)
      in
      (* the key a reply would match: resolver:53 -> us:src_port *)
      if Nat.is_port_free t.table `Udp ~src:dst ~dst:src ~src_port:dst_port ~dst_port:src_port then
        let remove =
          if src_port <> t.last_resort_port then (
            t.udp_dns <- S.add src_port t.udp_dns;
            fun () -> t.udp_dns <- S.remove src_port t.udp_dns)
          else Fun.id
        in
        (src_port, remove)
      else go (retries - 1)
  in
  go 10

let dns_port t port = S.mem port t.udp_dns || port = t.last_resort_port

let translate t packet =
  match Nat.translate t.table packet with
  | Error ((`Untranslated | `TTL_exceeded) as e) ->
      Log.debug (fun f ->
          f "Failed to NAT %a: %a" Nat_packet.pp packet Mirage_nat.pp_error e);
      Error e
  | Ok _ as translated -> translated

(* entries in use and the limits, for NetStatus: NAT{tcp:N/MAX udp:... icmp:...} *)
let pp_summary ppf t = Nat.pp_summary ppf t.table

let remove_connections t ip = ignore (Nat.remove_connections t.table ip)

let add_new_flow t ~xl_host action packet =
  let proto =
    match packet with
    | `IPv4 (_, `TCP _) -> `Tcp
    | `IPv4 (_, `UDP _) -> `Udp
    | `IPv4 (_, `ICMP _) -> `Icmp
  in
  match
    Nat.add t.table packet xl_host (fun () -> pick_free_port t proto) action
  with
  | Error `Overlap -> Error "Too many retries"
  | Error `Cannot_NAT -> Error "Cannot NAT this packet"
  | Ok () ->
      Log.debug (fun f -> f "Updated NAT table: %a" Nat.pp_summary t.table);
      Result.map_error
        (fun _ -> "No NAT entry, even after adding one!")
        (translate t packet)

(* [Nat.add] is only for a flow the table does not know. One it knows
   already has its port; [Nat.add] would draw others for it, refuse each
   that is free, and take the first that another flow to the same server
   has, whose answers would then come here. *)
let add_nat_rule_and_translate t ~xl_host action packet =
  match Nat.translate t.table packet with
  | Ok packet -> Ok packet
  | Error `TTL_exceeded -> Error "TTL exceeded"
  | Error `Untranslated -> add_new_flow t ~xl_host action packet
