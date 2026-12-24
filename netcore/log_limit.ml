(* New for qubes-mirage-net. The libraries on the packet path log some
   per-packet events at info or warning level: an ARP frame that does not
   parse, an ARP entry that moved, fragments dropped, an ICMP message
   ignored, a write that failed. A client or a LAN host could have them
   log once for every packet it sends. For their sources, info and warning
   messages are passed on the first time and then one in 1024 (per source).
   Debug messages, and every other source, pass as they are.

   The netback is not among them. It counts each client's faults apart and
   says the first, the tenth, the hundredth and so on
   (patches/mirage-net-xen-2.1.9-log-limit.patch); a count here is one for all
   clients, and the faults of one would hide the first of the next. *)

let packet_sources =
  [ "ARP"; "ethernet"; "ipv4"; "ipv4-fragments"; "icmpv4"; "udp"; "nat"; "nat-rewrite"; "dns_client" ]

let limited src level =
  match level with
  | Logs.Info | Logs.Warning -> List.mem (Logs.Src.name src) packet_sources
  | Logs.App | Logs.Error | Logs.Debug -> false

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
