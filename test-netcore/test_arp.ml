(* The hosts on the LAN: what the router remembers of them, and how often it
   looks for one, when a host there or a client has it do so for as many
   addresses as there are. *)

open World

let a_ip = ip4 "10.137.0.11"
let host n = Ipaddr.V4.of_int32 (Int32.of_int (0x0a090000 + n)) (* 10.9.x.y *)
let us = ip4 "10.9.0.15"
let gw = ip4 "10.9.0.2" and dns = ip4 "10.9.0.3"

(* a LAN of 2^24 addresses, as a DHCP answer may have it *)
let wide () =
  let w = make ~cidr:"10.9.0.15/8" ~gateway:(Some gw) ~dns:[ dns ] () in
  Hashtbl.replace w.hosts gw gateway_mac;
  Hashtbl.replace w.hosts dns resolver_mac;
  w

let to_ w c dst = send w c (Wire.ipv4 ~src:c.ip ~dst ~proto:17 (Wire.udp ~src:c.ip ~dst ~sport:5000 ~dport:9999 "hello"))
let ping w src = from_lan w (Wire.ipv4 ~src ~dst:us ~proto:1 (Wire.icmp ~typ:8 ~word1:1 ~word2:1 "a ping"))

(* how many IPv4 packets [f] had us send, to those of [ips], if given *)
let sent ?ip w f =
  Queue.clear w.wire;
  f ();
  List.length (List.filter (fun p -> match ip with None -> true | Some ip -> Ipaddr.V4.compare p.Wire.dst ip = 0) (List.map Wire.parse_ip (all w.wire)))

let asks ?ip w f =
  w.asked <- [];
  f ();
  match ip with None -> List.length w.asked | Some ip -> List.length (List.filter (fun x -> Ipaddr.V4.compare x ip = 0) w.asked)

let reached what w c dst = if sent ~ip:dst w (fun () -> to_ w c dst) <> 1 then bad "%s: a packet to %s is not sent" what (Ipaddr.V4.to_string dst)

(* the answer that nobody asked for, or a new address for a host *)
let tells w ?(op = 2) mac ip =
  receive w (Wire.ethernet ~dst:(Igc.Nic.mac w.nic) ~src:mac 0x0806 (Wire.arp ~op ~sha:mac ~spa:ip ~tha:(Igc.Nic.mac w.nic) ~tpa:us));
  turn w

let ordinary () =
  let w = wide () in
  let a = client w a_ip in
  let h = host 100 and mac = mac_n 100 in
  Hashtbl.replace w.hosts h mac;
  let n = asks w (fun () -> reached "a new host" w a h; reached "a host" w a h) in
  if n <> 1 then bad "%d questions for a host" n;
  (* it answers later *)
  let late = host 101 in
  if sent w (fun () -> to_ w a late; wait w 0.5) <> 0 then bad "sent to a host whose address nobody has told";
  Hashtbl.replace w.hosts late (mac_n 101);
  if sent ~ip:late w (fun () -> wait w 1.6) <> 1 then bad "the packet that waited for a late answer is lost";
  (* a client with a few dozen of them at once *)
  let many = List.init 60 (fun i -> host (200 + i)) in
  List.iter (fun h -> Hashtbl.replace w.hosts h (mac_of h)) many;
  if sent w (fun () -> List.iter (fun dst -> a.input (Cstruct.of_string (Wire.ipv4 ~src:a.ip ~dst ~proto:17 (Wire.udp ~src:a.ip ~dst ~sport:5000 ~dport:9999 "hello")))) many; turn w) <> 60
  then bad "of 60 new hosts at once not all are reached";
  (* what nobody asked is not learned; what we know changes *)
  tells w (mac_n 666) (host 102);
  tells w ~op:1 (mac_n 666) (host 102);
  if asks ~ip:(host 102) w (fun () -> to_ w a (host 102)) <> 1 then bad "an answer that nobody asked for is believed";
  tells w (mac_n 555) h;
  reached "a host with another card" w a h;
  if fst (List.hd w.frames) <> mac_n 555 then bad "a host's new MAC address is not used";
  (* and we answer for our own *)
  let answers tpa =
    receive w (Wire.ethernet ~dst:Macaddr.broadcast ~src:mac 0x0806 (Wire.arp ~op:1 ~sha:mac ~spa:h ~tha:Macaddr.broadcast ~tpa));
    settle ();
    let n = Queue.length w.nic.sent in
    turn w; n in
  if answers us <> 1 then bad "a question for our address is not answered";
  if answers a_ip + answers (host 9) <> 0 then bad "a question for another address is answered";
  "a new host is asked for once, and gets the packet that waited; 60 at once do; only what we asked is learned"

(* A host on the LAN that sends pings from every address and answers for all *)
let flood () =
  let w = wide () in
  let a = client w a_ip in
  let friend = host 100 in
  let asks_resolver what =
    let q () = run (fun () -> Lwt.map ignore (w.resolver Domain_name.(host_exn (of_string_exn "example.org")))); turn w in
    if sent ~ip:dns w q <> 1 then bad "%s: no question to the resolver" what in
  Hashtbl.replace w.hosts friend (mac_of friend);
  reached "before" w a friend;
  reached "before" w a gw;
  asks_resolver "before";
  if asks w (fun () -> to_ w a server) <> 0 then bad "the gateway is asked for again";
  w.everyone <- true;
  let before = live () in
  let peak = ref 0 in
  w.asked <- [];
  let n = 65000 in
  for i = 1 to n do
    ping w (Ipaddr.V4.of_int32 (Int32.of_int (0x0a100000 + i)));
    wait w 0.001;
    Queue.clear w.wire;
    if i mod 1000 = 0 then to_ w a friend;
    if i mod 5000 = 0 then peak := max !peak (live () - before)
  done;
  let asked = w.asked in
  w.asked <- [];
  if !peak > 400 * 1024 then bad "%d KB are in use for them" (kb !peak);
  if List.length asked > 100 + (50 * 66) then bad "%d questions in %d seconds" (List.length asked) (n / 1000);
  let again ip = if List.exists (fun x -> Ipaddr.V4.compare x ip = 0) asked then bad "%s was forgotten" (Ipaddr.V4.to_string ip) in
  again friend; again gw; again dns;
  let n' = asks w (fun () ->
      reached "after" w a friend; to_ w a server; asks_resolver "after") in
  if n' <> 0 then bad "%d questions for those we know" n';
  Printf.sprintf "%d pings from as many addresses take %d KB; the gateway, the resolver and a host in use stay known" n (kb !peak)

let distinct w = List.length (List.sort_uniq Ipaddr.V4.compare w.asked)

(* A client that sends to every address *)
let scan () =
  let w = wide () in
  let a = client w a_ip and b = client w (ip4 "10.137.0.12") in
  let friend = host 100 in
  Hashtbl.replace w.hosts friend (mac_of friend);
  reached "before" w b friend;
  let go ~seconds =
    let drops = Uplink.arp_drops w.uplink in
    w.asked <- [];
    for i = 1 to 1000 * seconds do
      to_ w a (Ipaddr.V4.of_int32 (Int32.of_int (0x0a100000 + Random.int 0x100000)));
      wait w 0.001;
      if i mod 100 = 0 then reached "meanwhile" w b friend
    done;
    (distinct w, Uplink.arp_drops w.uplink - drops)
  in
  (* nobody is there: as many are looked for as packets may wait *)
  let n, drops = go ~seconds:4 in
  if n > 64 then bad "%d addresses are looked for at a time" n;
  if drops <> 4000 - n then bad "%d packets counted as dropped, %d looked for" drops n;
  wait w 10.;
  (* somebody answers for all of them *)
  w.everyone <- true;
  let before = live () in
  let n, _ = go ~seconds:30 in
  if n > 100 + (50 * 31) then bad "%d addresses looked for in 30 seconds" n;
  let used = live () - before in
  if used > 400 * 1024 then bad "%d KB are in use for them" (kb used);
  wait w 0.1;
  w.everyone <- false;
  Hashtbl.replace w.hosts (host 300) (mac_n 300);
  reached "after" w b (host 300);
  "one that sends to every address has 50 looked for in a second, and others reach the hosts they know"

(* A client that sends to addresses where nobody is, for longer than it takes
   to look for as many as are remembered *)
let dead () =
  let w = wide () in
  let a = client w a_ip and b = client w (ip4 "10.137.0.12") in
  let friends = List.init 40 (fun i -> host (100 + i)) in
  List.iter (fun h -> Hashtbl.replace w.hosts h (mac_of h); reached "before" w b h) friends;
  w.asked <- [];
  for i = 1 to 1600 do
    for j = 1 to 20 do to_ w a (host (10_000 + (20 * i) + j)) done;
    wait w 0.25
  done;
  let n = distinct w in
  if n < 1100 then bad "only %d addresses are looked for" n;
  if asks w (fun () -> List.iter (reached "after" w b) friends) <> 0 then bad "hosts that were found are asked for again";
  Printf.sprintf "%d addresses where nobody is do not take the place of a host that is there" n

(* The LAN's pings and the clients' packets do not use up each other's *)
let each () =
  let w = wide () in
  let a = client w a_ip in
  w.everyone <- true;
  let pings from = sent w (fun () -> for i = 1 to 500 do ping w (host (from + i)) done) in
  let n = pings 1000 in
  if n < 90 || n > 110 then bad "%d of 500 pings at once are answered" n;
  reached "after 500 pings" w a (host 2000);
  let w = wide () in
  let a = client w a_ip in
  w.everyone <- true;
  for i = 1 to 500 do to_ w a (host (1000 + i)) done;
  if sent w (fun () -> ping w (host 2000)) <> 1 then bad "a ping is not answered after a client's scan";
  if sent w (fun () -> for _ = 1 to 500 do ping w (host 2000) done) <> 500 then bad "pings from one host are not all answered";
  "hosts that ping us and clients that send to new ones have 50 a second each"

(* Which one is forgotten *)
let forgotten () =
  let w = wide () in
  let a = client w a_ip in
  w.everyone <- true;
  let first = 1000 in
  let all = List.init 1024 (fun i -> host (first + i)) in
  let use l = List.iter (fun h -> to_ w a h) l in
  List.iter (fun h -> reached "one by one" w a h; wait w 0.02) all;
  if asks w (fun () -> use all) <> 0 then bad "of 1024 hosts not all are known";
  use [ host first ]; (* the oldest is the second now *)
  reached "one more" w a (host 5000);
  if asks w (fun () -> use (host 5000 :: List.filteri (fun i _ -> i <> 1) all)) <> 0 then bad "one is forgotten that was used after another";
  if asks w (fun () -> reached "the one forgotten" w a (host (first + 1))) <> 1 then bad "the one used first is still known";
  (* somebody waits for the answer of the one that would go next *)
  let w = wide () in
  let a = client w a_ip in
  w.everyone <- true;
  let all = List.tl all in
  let use l = List.iter (fun h -> to_ w a h) l in
  List.iter (fun h -> to_ w a h; wait w 0.02) all;
  w.everyone <- false;
  let slow = host 6000 in
  to_ w a slow;
  if asks w (fun () -> use all) <> 0 then bad "of 1023 hosts and one that does not answer not all are known";
  w.everyone <- true;
  reached "one more" w a (host 5001);
  if asks w (fun () -> use all) = 0 then bad "none is forgotten for one more";
  if sent ~ip:slow w (fun () -> wait w 1.6) <> 1 then bad "a packet that waits is lost when room is needed";
  "of 1024 the one not used for longest goes, not one that a packet waits for; it is found again"

(* without the link nothing is known, and all is found again *)
let link () =
  let w = wide () in
  let a = client w a_ip in
  let h = host 100 in
  Hashtbl.replace w.hosts h (mac_n 100);
  reached "before" w a h;
  reached "before" w a gw;
  run (fun () -> Igc.Nic.set_link w.nic None; Lwt.return_unit);
  run (fun () -> Igc.Nic.set_link w.nic (Some "up"); Lwt.return_unit);
  turn w;
  Hashtbl.replace w.hosts h (mac_n 200);
  if asks w (fun () -> reached "after" w a h; to_ w a server) <> 2 then bad "after a link loss the host and the gateway are not asked for";
  if fst (List.nth w.frames 1) <> mac_n 200 then bad "the host's old MAC address is used";
  "after a link loss every host is asked for again"

let () =
  List.iter (fun (name, f) -> case ("arp " ^ name) f)
    [ ("ordinary", ordinary); ("flood", flood); ("scan", scan); ("dead", dead); ("each", each); ("forgotten", forgotten); ("link", link) ];
  finish ()
