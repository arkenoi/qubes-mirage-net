(* New for qubes-mirage-net: the client side as a whole (unikernel/clients.ml
   with all it uses: the netback, the router, NAT), run natively against the
   xenstored in memory. The test plays dom0, the clients' netfronts and the
   LAN's gateway. *)
open Lwt.Syntax
open Peer
module Ip = Ipaddr.V4

let ip = Ip.of_string_exn
let client_gw = ip "10.137.0.5"
let us = ip "192.168.1.50" and lan_gateway = ip "192.168.1.1"
let lan_mac = Macaddr.of_string_exn "02:00:00:00:00:aa"
let server = ip "198.51.100.7"
let address = "10.137.0.77"
let db = ref Qubes.DB.KeyMap.empty
let memory = ref true (* what the guard says *)
let rule n v = Lwt.async (fun () -> Qubes.DB.write db (Printf.sprintf "/qubes-firewall/%s/%04d" address n) v); settle ()

let nic, router =
  Mirage_crypto_rng.(set_default_generator (create ~seed:"the same each time" (module Fortuna)));
  (Lwt.async_exception_hook := fun e -> check "no exception ends the unikernel" false "%s" (Printexc.to_string e));
  Xs_store.write "backend/vif" "";
  Lwt_main.run
    (let* uplink = Uplink.connect () in
     let router =
       Router.create ~config:{ Router.client_gw; virtual_dns = [] } ~nat:(My_nat.create ~max_entries:1000) ~uplink
         ~memory_ok:(fun () -> !memory) ()
     in
     let* () =
       Uplink.set_addr uplink { Uplink.cidr = Ip.Prefix.make 24 us; gateway = Some lan_gateway; dns = [] }
     in
     Lwt.async (fun () -> Uplink.listen uplink ~ipv4:(Router.uplink_ipv4 router));
     Lwt.async (fun () -> Clients.wait_clients ~router ~resolver:(Router.dns_resolver router) db);
     Lwt.return (Uplink.nic uplink, router))

let ethernet ~source ~destination ethertype payload =
  Cstruct.append (Ethernet.Packet.make_cstruct { Ethernet.Packet.source; destination; ethertype }) payload

(* What the card has sent: the UDP source ports, ARP for the gateway answered *)
let rec on_the_wire () =
  settle ();
  match Queue.take_opt nic.Igc.Nic.sent with
  | None -> []
  | Some f -> (
      let f = Cstruct.of_string f in
      match Ethernet.Packet.of_cstruct f with
      | Ok ({ ethertype = `ARP; _ }, payload) -> (
          match Arp_packet.decode payload with
          | Ok ({ operation = Request; target_ip; _ } as q) when Ip.compare target_ip lan_gateway = 0 ->
              let answer =
                Arp_packet.encode
                  { Arp_packet.operation = Reply; source_mac = lan_mac; source_ip = lan_gateway; target_mac = q.source_mac;
                    target_ip = q.source_ip }
              in
              Lwt.async (fun () ->
                  nic.receive (ethernet ~source:lan_mac ~destination:q.source_mac `ARP answer) false);
              on_the_wire ()
          | _ -> on_the_wire ())
      | Ok ({ ethertype = `IPv4; _ }, p) -> let port = Cstruct.BE.get_uint16 p 20 in port :: on_the_wire ()
      | _ -> on_the_wire ())

(* A datagram of the client's one flow, and the port it has on the LAN *)
let port_on_the_lan domid r =
  let src = ip address in
  let payload = Cstruct.of_string "hello" in
  let pseudoheader = Ipv4_packet.Marshal.pseudoheader ~src ~dst:server ~proto:`UDP (8 + 5) in
  let udp = Udp_packet.Marshal.make_cstruct ~pseudoheader ~payload { Udp_packet.src_port = 4000; dst_port = 53000 } in
  let body = Cstruct.append udp payload in
  let ip4 =
    Ipv4_packet.Marshal.make_cstruct ~payload_len:(Cstruct.length body)
      { Ipv4_packet.src; dst = server; id = 1; off = 0; ttl = 64; proto = Ipv4_packet.Marshal.protocol_to_int `UDP;
        options = Cstruct.empty }
  in
  let frame =
    ethernet ~source:(Macaddr.of_string_exn (Printf.sprintf "00:16:3e:5e:6c:%02x" domid)) ~destination:Macaddr.broadcast
      `IPv4 (Cstruct.append ip4 body)
  in
  let answered = send r (Cstruct.to_string frame) in
  match on_the_wire () with [ p ] when answered -> Some p | _ -> None

let shown = function None -> "not sent on" | Some p -> Printf.sprintf "sent on from port %d" p

(* The domid of the client that the address' packets go to *)
let receiver () =
  match Client_eth.lookup router.Router.clients (ip address) with
  | None -> 0
  | Some link -> Char.code (Macaddr.to_octets link#other_mac).[5]

let connect domid = let r = connect domid in settle (); r
let close domid = List.iter (fun s -> front_state domid s; settle ()) [ "5"; "6"; "1" ]

(* What a connection leaves behind when its client closes *)
let one_client () =
  rule 0 "action=accept";
  plug ~ip:address 5;
  settle ();
  let r = connect 5 in
  let p = port_on_the_lan 5 r in
  check "a client's packet goes to the LAN" (p <> None && receiver () = 5) "%s; its answers to dom%d" (shown p) (receiver ());
  close 5;
  check "it closes: nothing of it is left in the router" (receiver () = 0) "its answers to dom%d" (receiver ());
  let r = connect 5 in
  let p = port_on_the_lan 5 r in
  check "it comes back" (p <> None && receiver () = 5) "%s; its answers to dom%d" (shown p) (receiver ());
  (* its flow is one that new rules have to allow anew *)
  let as_before = port_on_the_lan 5 r in
  rule 0 "action=accept proto=udp";
  let other = port_on_the_lan 5 r in
  check "its rules change: its flows go" (as_before = p && other <> None && other <> p) "%s, %s, then %s" (shown p) (shown as_before)
    (shown other);
  close 5;
  rule 0 "action=accept";
  let r = connect 5 in
  let last = port_on_the_lan 5 r in
  check "or while it is closed" (last <> None && last <> other) "%s, then %s" (shown other) (shown last);
  r

(* The first packet finds out that memory is short, the next is not copied *)
let no_memory r =
  let drops () = router.Router.counters.Router.client_oom_drops in
  memory := false;
  let first = port_on_the_lan 5 r in
  let copied = drops () = 0 in
  let second = port_on_the_lan 5 r in
  let refused = drops () = 1 in
  memory := true;
  let third = port_on_the_lan 5 r in
  check "while memory is short its packets are refused before they are copied"
    (first = None && copied && second = None && refused && third <> None && drops () = 1)
    "the first %s, the second %s; %d refused; with memory again %s" (shown first) (shown second) (drops ()) (shown third)

(* An HVM's stub domain (5) and the HVM itself (6) *)
let two_vifs r5 =
  plug ~ip:address 6;
  settle ();
  let r6 = connect 6 in
  let p6 = port_on_the_lan 6 r6 in
  let p5 = port_on_the_lan 5 r5 in
  check "a second vif with its address has it, both ways" (p6 <> None && p5 = None && receiver () = 6)
    "the new one %s, the old one %s; the answers to dom%d" (shown p6) (shown p5) (receiver ());
  close 5;
  let r5 = connect 5 in
  let before = p6 in
  let p5 = port_on_the_lan 5 r5 and p6 = port_on_the_lan 6 r6 in
  check "the first closes and comes back: that takes nothing from the second" (p6 <> None && p5 = None && receiver () = 6)
    "the new one %s, the old one %s; the answers to dom%d" (shown p6) (shown p5) (receiver ());
  check "nor its flows" (p6 = before) "%s, then %s" (shown before) (shown p6);
  rule 0 "action=accept proto=udp";
  let after = port_on_the_lan 6 r6 in
  check "new rules end the second's flows, with the first there too" (after <> None && after <> p6) "%s, then %s" (shown p6)
    (shown after);
  close 6;
  let p5 = port_on_the_lan 5 r5 in
  check "it closes: the first has it again" (p5 <> None && receiver () = 5) "%s; the answers to dom%d" (shown p5) (receiver ())

(* dom0 takes a vif away, and has another in its place before the directory of
   the first is due to go *)
let made_again () =
  let taken_away () =
    Xs_store.atomically (fun () ->
        Xs_store.write (back 7 ^ "/online") "0";
        Xs_store.write (back 7 ^ "/state") "5");
    settle ();
    front_state 7 "6";
    settle ()
  in
  plug ~ip:"10.137.0.78" 7;
  settle ();
  ignore (connect 7);
  taken_away ();
  let closed = back_state 7 in
  (* too fast for us to see that it was gone *)
  Xs_store.atomically (fun () -> Xs_store.rm (back 7); plug ~ip:address 7);
  settle ();
  Mirage_sleep.pass second;
  settle ();
  let state = back_state 7 in
  let r = connect 7 in
  let p = port_on_the_lan 7 r in
  check "a vif made again within the second is served" (closed = "6" && state = "2" && p <> None && receiver () = 7)
    "the first at state %s, the new one at %s; %s; the answers to dom%d" closed state (shown p) (receiver ());
  taken_away ();
  Mirage_sleep.pass second;
  settle ();
  check "and goes as any other" (back_state 7 = "none" && receiver () = 5 && !errors = []) "state %s; the answers to dom%d"
    (back_state 7) (receiver ())

let () =
  let r = one_client () in
  no_memory r;
  two_vifs r;
  made_again ();
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
