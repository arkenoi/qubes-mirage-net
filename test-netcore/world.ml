(* All of netcore/ with what is around it played by the test: client qubes on
   their links, the LAN with its hosts on the network card's wire (igc.ml),
   and the clock (clock.ml). Nothing runs by itself: [turn] until
   nothing more happens, [wait] for time to pass. *)

let () = Mirage_crypto_rng.(set_default_generator (create ~seed:"always the same" (module Fortuna)))

(* the ports and ids drawn from now on are those drawn after the last call
   with this seed *)
let same_draws ?(seed = "the same again") () =
  Mirage_crypto_rng.(set_default_generator (create ~seed (module Fortuna)))

let failures = ref 0
let bad fmt = Printf.ksprintf (fun s -> incr failures; Printf.printf "FAIL %s\n%!" s) fmt

let () = Lwt.async_exception_hook := fun e -> bad "an exception that nobody handles: %s" (Printexc.to_string e)

(* One line for each case: its name, and what [f] says, if it said nothing bad *)
let case name f =
  let before = !failures in
  match f () with
  | s -> if !failures = before then Printf.printf "PASS %s: %s\n%!" name s
  | exception e -> bad "%s: %s" name (Printexc.to_string e)

let finish () = if !failures > 0 then exit 1

external malloc_live : unit -> int = "malloc_live"

(* the bytes in use: malloc's, where the buffers of packets are, and OCaml's *)
let live () =
  Gc.full_major ();
  malloc_live () + ((Gc.stat ()).Gc.live_words * 8)

let kb n = (n + 512) / 1024
let ip4 = Wire.ip4
let uplink_ip = ip4 "192.168.1.50"
let gateway = ip4 "192.168.1.1"
let resolver_ip = ip4 "192.168.1.2"
let server = ip4 "198.51.100.7"
let client_gw = ip4 "10.137.0.5"
let vdns = [ ip4 "10.139.1.1"; ip4 "10.139.1.2" ]
let mac_n n = Macaddr.of_octets_exn (Printf.sprintf "\x02\x00\x5e%c%c%c" (Char.chr (n lsr 16 land 255)) (Char.chr (n lsr 8 land 255)) (Char.chr (n land 255)))
let mac_of ip = mac_n (Int32.to_int (Ipaddr.V4.to_int32 ip) land 0xffffff)
let gateway_mac = mac_n 0x10101
let resolver_mac = mac_n 0x10102

(* Everything that can happen without time passing *)
let rec settle () =
  if Lwt.paused_count () > 0 then begin
    Lwt.wakeup_paused ();
    settle ()
  end

type client = {
  ip : Ipaddr.V4.t;
  got : string Queue.t; (* IPv4 packets that came to it *)
  rules : Pf_qubes.Parse_qubes.rule list ref;
  link : Fw_utils.client_link;
  input : Cstruct.t -> unit; (* an IPv4 packet from it, in the frame it came in *)
  leave : unit -> unit;
}

type t = {
  nic : Igc.Nic.t;
  uplink : Uplink.t;
  router : Router.t;
  resolver : [ `host ] Domain_name.t -> (int32 * Ipaddr.V4.Set.t, [ `Msg of string ]) result Lwt.t;
  hosts : (Ipaddr.V4.t, Macaddr.t) Hashtbl.t; (* on the LAN: they answer ARP *)
  mutable everyone : bool; (* every address is a host's: somebody there answers for all of them *)
  wire : string Queue.t; (* the IPv4 packets the LAN got *)
  mutable asked : Ipaddr.V4.t list; (* by our ARP requests, last first *)
  mutable frames : (Macaddr.t * string) list; (* the last few whole frames: to whom *)
  memory : bool ref; (* what the guard says *)
  looks : int ref; (* how often it was asked *)
}

(* What [f] does, a frame that comes in say, takes a microsecond *)
let run f =
  Clock.now := Int64.add !Clock.now 1_000L;
  Lwt.async f;
  settle ()

(* a frame from the LAN *)
let receive ?(l4_ok = false) w frame = run (fun () -> w.nic.receive (Cstruct.of_string frame) l4_ok)

(* What the card has sent gets to the LAN, and hosts there answer who they are *)
let rec turn w =
  settle ();
  match Queue.take_opt w.nic.sent with
  | None -> ()
  | Some f ->
      let mac o = Macaddr.of_octets_exn (String.sub f o 6) in
      let ip o = Ipaddr.V4.of_octets_exn (String.sub f o 4) in
      (match Wire.be16 f 12 with
       | 0x0800 ->
           Queue.add (String.sub f 14 (Wire.be16 f 16)) w.wire;
           w.frames <- (mac 0, f) :: List.filteri (fun i _ -> i < 20) w.frames
       | 0x0806 when Wire.be16 f 20 = 1 && ip 28 <> ip 38 ->
           w.asked <- ip 38 :: w.asked;
           Option.iter
             (fun sha ->
               receive w (Wire.ethernet ~dst:(mac 6) ~src:sha 0x0806 (Wire.arp ~op:2 ~sha ~spa:(ip 38) ~tha:(mac 6) ~tpa:(ip 28))))
             (match Hashtbl.find_opt w.hosts (ip 38) with
              | None when w.everyone -> Some (mac_of (ip 38))
              | mac -> mac)
       | _ -> ());
      turn w

let wait w seconds =
  Clock.advance (Int64.of_float (seconds *. 1e9)) ~settle:(fun () -> turn w);
  turn w

let accept_all = [ "action=accept" ]

let parse_rules l =
  List.mapi
    (fun number s ->
      match Pf_qubes.Parse_qubes.parse_qubes ~number s with Ok r -> r | Error e -> failwith (Fmt.str "rule %S: %s" s e))
    l

let make ?(max_entries = 1000) ?(cidr = "192.168.1.50/24") ?(gateway = Some gateway) ?(dns = [ resolver_ip ]) () =
  let result = ref None in
  run (fun () ->
     let open Lwt.Syntax in
     let* uplink = Uplink.connect () in
     let nat = My_nat.create ~max_entries in
     let memory = ref true and looks = ref 0 in
     let router =
       Router.create ~config:{ Router.client_gw; virtual_dns = vdns } ~nat ~uplink ~memory_ok:(fun () -> incr looks; !memory) () in
     let* () = Uplink.set_addr uplink { Uplink.cidr = Ipaddr.V4.Prefix.of_string_exn cidr; gateway; dns } in
     Lwt.async (fun () ->
         Uplink.listen uplink ~accept:(fun () -> Router.accepts_frame router) ~ipv4:(Router.uplink_ipv4 router));
     let hosts = Hashtbl.create 16 in
     Hashtbl.replace hosts (ip4 "192.168.1.1") gateway_mac;
     Hashtbl.replace hosts resolver_ip resolver_mac;
     result :=
       Some
         { nic = Uplink.nic uplink; uplink; router; resolver = Router.dns_resolver router; hosts; everyone = false;
           wire = Queue.create (); asked = []; frames = []; memory; looks };
     Lwt.return_unit);
  let w = Option.get !result in
  turn w;
  w

let client ?(rules = accept_all) w ip =
  let got = Queue.create () in
  let rules = ref (parse_rules rules) in
  let link =
    object
      method my_mac = mac_n 0xffff
      method other_mac = mac_of ip
      method my_ip = client_gw
      method other_ip = ip
      method log_header = "client " ^ Ipaddr.V4.to_string ip
      method get_rules = !rules
      method mtu = 1500
      method max_ipv4 = 1500

      method writev proto fill =
        let b = Cstruct.create 1500 in
        let s = Cstruct.to_string ~len:(fill b) b in
        if proto = `IPv4 then Queue.add s got;
        Lwt.return_unit

      method write_ipv4 ~gso_size:_ _ _ = failwith "no large packets here"
    end
  in
  run (fun () -> Router.add_client w.router link);
  let fragments = Router.client_fragments w.router link in
  { ip; got; rules; link;
    input = (fun packet -> run (fun () -> Router.client_handle_ipv4 fragments ~iface:link ~router:w.router w.resolver packet));
    (* as unikernel/clients.ml's cleanup tasks *)
    leave = (fun () -> Fragment_cache.clear fragments; Router.remove_client w.router link; settle ()) }

let send w c packet = c.input (Cstruct.of_string packet); turn w

let from_lan w packet =
  receive w (Wire.ethernet ~dst:(Igc.Nic.mac w.nic) ~src:gateway_mac 0x0800 packet);
  turn w

let all q = let l = List.of_seq (Queue.to_seq q) in Queue.clear q; l
