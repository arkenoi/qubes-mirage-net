(* New for qubes-mirage-net. The libraries on the packet path log some
   per-packet events at info or warning level: an ARP frame that does not
   parse, an ARP entry that moved, fragments dropped, an ICMP message
   ignored, a write that failed. A client or a LAN host could have them
   log once for every packet it sends. For their sources, info and warning
   messages are passed on the first time and then one in 1024 (per source).
   Netback 2.1.9 logs each malformed request a client puts on its rings at
   warning or error level: for its sources, warnings and errors are limited
   the same way. Its info messages, a few for each connection, pass: a
   client decides how many connections it makes, but client_vif.ml pauses
   between them. Debug messages, and every other source, pass as they are. *)

let packet_sources =
  [ "ARP"; "ethernet"; "ipv4"; "ipv4-fragments"; "icmpv4"; "udp"; "nat"; "nat-rewrite"; "dns_client" ]

let ring_sources = [ "net-xen channel"; "assemble" ]

let limited src level =
  let name = Logs.Src.name src in
  match level with
  | Logs.Info -> List.mem name packet_sources
  | Logs.Warning -> List.mem name packet_sources || List.mem name ring_sources
  | Logs.Error -> List.mem name ring_sources
  | Logs.App | Logs.Debug -> false

let counts : (string, int ref) Hashtbl.t = Hashtbl.create 16

(* Wrap the reporter in place now: call it after the runtime has set up
   logging (in [start]). *)
let install () =
  let inner = Logs.reporter () in
  let report src level ~over k msgf =
    match level with
    | _ when limited src level ->
        let n =
          match Hashtbl.find_opt counts (Logs.Src.name src) with
          | Some n -> n
          | None ->
              let n = ref 0 in
              Hashtbl.replace counts (Logs.Src.name src) n;
              n
        in
        incr n;
        if !n land 1023 = 1 then inner.Logs.report src level ~over k msgf
        else begin
          over ();
          k ()
        end
    | _ -> inner.Logs.report src level ~over k msgf
  in
  Logs.set_reporter { Logs.report }

(* Messages held back so far, all sources. *)
let held () = Hashtbl.fold (fun _ n acc -> acc + (!n - ((!n + 1023) / 1024))) counts 0
