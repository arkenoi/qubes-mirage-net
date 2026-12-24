(* Two clients and their connections through the NAT table: what one of them
   sends does nothing to the other's, and a connection keeps its port, both
   ways, until it is gone. Each case has a world of its own. *)

open World

let a_ip = ip4 "10.137.0.11"
let b_ip = ip4 "10.137.0.12"

(* messages that a user would see *)
let logged = ref 0

let () =
  Logs.set_reporter
    { Logs.report = (fun _ level ~over k msgf ->
          (match level with Logs.Error | Logs.Warning -> incr logged | _ -> ());
          msgf (fun ?header:_ ?tags:_ fmt -> Format.ikfprintf (fun _ -> over (); k ()) Format.str_formatter fmt)) }

(* the ports drawn from now on are those drawn after the last call *)
let same_draws () = Mirage_crypto_rng.(set_default_generator (create ~seed:"the same again" (module Fortuna)))

let same a b = Ipaddr.V4.compare a b = 0
let show p = Printf.sprintf "%s to %s, protocol %d" (Ipaddr.V4.to_string p.Wire.src) (Ipaddr.V4.to_string p.dst) p.proto
let world () = let w = make () in (w, client w a_ip, client w b_ip)

(* nobody got anything *)
let nothing w clients fmt =
  Printf.ksprintf (fun what ->
      let got who q = List.iter (fun d -> bad "%s: %s gets %s" what who (show (Wire.parse_ip d))) (all q) in
      got "the LAN" w.wire;
      List.iter (fun c -> got (Ipaddr.V4.to_string c.ip) c.got) clients) fmt

(* the one packet in [q], and none for others *)
let one w clients q fmt =
  Printf.ksprintf (fun what ->
      let l = all q in
      if List.length l <> 1 then bad "%s: %d packets arrive" what (List.length l);
      nothing w clients "%s, others" what;
      match l with d :: _ -> d | [] -> Wire.ipv4 ~src:client_gw ~dst:client_gw ~proto:1 (String.make 64 '\000')) fmt

let from_client w c ~dst ~proto payload = send w c (Wire.ipv4 ~src:c.ip ~dst ~proto payload)
let from_uplink w ?(src = server) ?(dst = uplink_ip) ~proto payload = from_lan w (Wire.ipv4 ~src ~dst ~proto payload)

(* ---- flows ---- *)

(* a client's packet to the server, and the server's to it, on one flow: the
   transport's part, from [src]'s port or the ping's id on; and where the
   client's port or that id is in it *)
type protocol = { name : string; proto : int; out : src:Ipaddr.V4.t -> dst:Ipaddr.V4.t -> int -> string;
                  back : src:Ipaddr.V4.t -> dst:Ipaddr.V4.t -> int -> string; port_out : int; port_back : int }

let udp = { name = "UDP"; proto = 17; port_out = 0; port_back = 2;
            out = (fun ~src ~dst p -> Wire.udp ~src ~dst ~sport:p ~dport:4500 "question");
            back = (fun ~src ~dst p -> Wire.udp ~src ~dst ~sport:4500 ~dport:p "answer") }

let protocols =
  [ udp;
    { name = "TCP"; proto = 6; port_out = 0; port_back = 2;
      out = (fun ~src ~dst p -> Wire.tcp ~src ~dst ~sport:p ~dport:443 "data");
      back = (fun ~src ~dst p -> Wire.tcp ~src ~dst ~sport:443 ~dport:p "data") };
    { name = "ping"; proto = 1; port_out = 4; port_back = 4;
      out = (fun ~src:_ ~dst:_ p -> Wire.icmp ~typ:8 ~word1:p ~word2:1 "question");
      back = (fun ~src:_ ~dst:_ p -> Wire.icmp ~typ:0 ~word1:p ~word2:1 "answer") } ]

let name c p = Printf.sprintf "%s's %s" (Ipaddr.V4.to_string c.ip) p.name

(* the client's flow to the server from its port: its port on the uplink *)
let opens w cs c ?(to_ = server) p port =
  from_client w c ~dst:to_ ~proto:p.proto (p.out ~src:c.ip ~dst:to_ port);
  let d = Wire.parse_ip (one w cs w.wire "%s" (name c p)) in
  if not (same d.src uplink_ip) then bad "%s leaves as %s" (name c p) (show d);
  Wire.be16 d.body p.port_out

(* the packet at a client to which the server's on that flow becomes *)
let answered w cs c p port nat =
  from_uplink w ~proto:p.proto (p.back ~src:server ~dst:uplink_ip nat);
  let raw = one w cs c.got "the answer to %s" (name c p) in
  let d = Wire.parse_ip raw in
  if not (same d.dst c.ip) || Wire.be16 d.body p.port_back <> port then
    bad "the answer to %s is %s, port %d" (name c p) (show d) (Wire.be16 d.body p.port_back);
  raw

(* The client's next packet on its flow leaves from port [nat], and what is
   sent there comes to it *)
let still_has w cs c p port nat =
  let now = opens w cs c p port in
  if now <> nat then bad "%s leaves from port %d, before from %d" (name c p) now nat;
  ignore (answered w cs c p port nat)

(* ---- ICMP errors ---- *)

(* type, code and the message's second word: all that quote a packet *)
let errors = [ ("port unreachable", 3, 3, 0); ("fragmentation needed", 3, 4, 1280); ("source quench", 4, 0, 0);
               ("redirect", 5, 1, 0x0a01); ("time exceeded", 11, 0, 0); ("parameter problem", 12, 0, 0) ]

(* the message about [quoted], an IP packet: its header and up to 64 bytes *)
let error (_, typ, code, word2) quoted = Wire.icmp ~typ ~code ~word1:0 ~word2 (String.sub quoted 0 (min 84 (String.length quoted)))

(* [d] is the error it was, about a packet from [src] to [dst] with the port,
   or the ping's id, [port] at [at] *)
let is_error (name, typ, code, word) raw ~from ~to_ ~src ~dst ~at port =
  let d = Wire.parse_ip raw in
  if d.proto <> 1 || not (same d.src from && same d.dst to_) then bad "%s arrives as %s" name (show d)
  else if Char.code d.body.[0] <> typ || Char.code d.body.[1] <> code || Wire.be16 d.body 6 <> word then
    bad "%s arrives as type %d, code %d, %d" name (Char.code d.body.[0]) (Char.code d.body.[1]) (Wire.be16 d.body 6)
  else begin
    let quoted = String.sub d.body 8 (String.length d.body - 8) in
    let q = Wire.parse_ip quoted in
    if not (same q.src src && same q.dst dst) || Wire.be16 q.body at <> port then
      bad "%s is about %s, port %d" name (show q) (Wire.be16 q.body at)
  end;
  if not (Wire.right d) then bad "%s: a checksum is wrong" name

(* An error is translated by the packet it quotes, whose addresses its sender
   writes: B's is to be about a packet to B, or it goes nowhere. *)
let about_others p () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  let nat = opens w cs a p 40000 in
  let at_a = answered w cs a p 40000 nat in
  let left = Wire.ipv4 ~src:uplink_ip ~dst:server ~proto:p.proto (p.out ~src:uplink_ip ~dst:server nat) in
  logged := 0;
  let n = ref 0 in
  List.iter (fun rules ->
      b.rules := parse_rules [ rules ];
      List.iter (fun ((name, _, _, _) as e) ->
          let goes_nowhere c what quoted dst =
            incr n;
            from_client w c ~dst ~proto:1 (error e quoted);
            nothing w cs "%s's %s to %s about %s" (Ipaddr.V4.to_string c.ip) name (Ipaddr.V4.to_string dst) what in
          List.iter (fun (what, quoted) ->
              List.iter (goes_nowhere b what quoted) [ server; a.ip; uplink_ip; client_gw; gateway ])
            [ ("A's packet as it left", left); ("the answer A got", at_a);
              ("the answer as it came", Wire.ipv4 ~src:server ~dst:uplink_ip ~proto:p.proto (p.back ~src:server ~dst:uplink_ip nat)) ];
          (* nor A's about a packet that did not come to it, or came from elsewhere *)
          goes_nowhere a "its own packet" left server;
          goes_nowhere a "the server's packet" at_a gateway;
          goes_nowhere a "a packet cut short" (String.sub at_a 0 24) server) errors) [ "action=drop"; "action=accept" ];
  if !logged > 2 then bad "%d messages in the log" !logged;
  ignore (answered w cs a p 40000 nat);
  Printf.sprintf "%d of them go nowhere (warnings: %d)" !n !logged

(* The errors that belong to a client's own flow, both ways *)
let about_own p () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  let nat = opens w cs b p 40000 in
  let got = answered w cs b p 40000 nat in
  List.iter (fun ((name, _, _, _) as e) ->
      from_client w b ~dst:server ~proto:1 (error e got);
      is_error e (one w cs w.wire "the client's %s" name) ~from:uplink_ip ~to_:server ~src:server ~dst:uplink_ip ~at:p.port_back nat;
      List.iter (fun from ->
          from_uplink w ~src:from ~proto:1
            (error e (Wire.ipv4 ~src:uplink_ip ~dst:server ~proto:p.proto (p.out ~src:uplink_ip ~dst:server nat)));
          is_error e (one w cs b.got "a router's %s" name) ~from ~to_:b.ip ~src:b.ip ~dst:server ~at:p.port_out 40000)
        [ gateway; ip4 "203.0.113.7"; server ]) errors;
  Printf.sprintf "%d kinds, from the client and from the uplink" (List.length errors)

(* A client's query to a resolver of Qubes' goes to the LAN's. Its error
   about the answer goes there as well. *)
let about_dns () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  let v = List.hd vdns and e = List.hd errors in
  from_client w b ~dst:v ~proto:17 (Wire.udp ~src:b.ip ~dst:v ~sport:40000 ~dport:53 "query");
  let q = Wire.parse_ip (one w cs w.wire "a query") in
  let nat = Wire.be16 q.body 0 in
  if not (same q.dst resolver_ip) then bad "the query is %s" (show q);
  from_uplink w ~src:resolver_ip ~proto:17 (Wire.udp ~src:resolver_ip ~dst:uplink_ip ~sport:53 ~dport:nat "answer");
  let got = one w cs b.got "the answer" in
  if not (same (Wire.parse_ip got).src v) then bad "the answer is %s" (show (Wire.parse_ip got));
  from_client w b ~dst:v ~proto:1 (error e got);
  is_error e (one w cs w.wire "port unreachable") ~from:uplink_ip ~to_:resolver_ip ~src:resolver_ip ~dst:uplink_ip ~at:2 nat;
  (* the resolver's about the query; the client never heard of its address *)
  from_uplink w ~src:resolver_ip ~proto:1
    (error e (Wire.ipv4 ~src:uplink_ip ~dst:resolver_ip ~proto:17 (Wire.udp ~src:uplink_ip ~dst:resolver_ip ~sport:nat ~dport:53 "query")));
  is_error e (one w cs b.got "the resolver's port unreachable") ~from:resolver_ip ~to_:b.ip ~src:b.ip ~dst:v ~at:0 40000;
  "from the client and from the resolver"

(* The uplink's are about what we sent there *)
let from_the_uplink p () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  let nat = opens w cs a p 40000 in
  let at_a = answered w cs a p 40000 nat in
  let n = ref 0 in
  List.iter (fun ((name, _, _, _) as e) ->
      let about what ?dst quoted =
        incr n;
        from_uplink w ?dst ~proto:1 (error e quoted);
        nothing w cs "%s about %s" name what in
      let out ~src nat = Wire.ipv4 ~src ~dst:server ~proto:p.proto (p.out ~src ~dst:server nat) in
      about "the answer A got" at_a;
      about "the answer A got, to A" ~dst:a.ip at_a;
      about "A's packet before it was translated" (out ~src:a.ip 40000);
      about "a packet of someone else's" (out ~src:(ip4 "192.168.1.77") nat);
      about "a flow we do not have" (out ~src:uplink_ip (nat lxor 1));
      about "a packet cut short" (String.sub (out ~src:uplink_ip nat) 0 24)) errors;
  ignore (answered w cs a p 40000 nat);
  Printf.sprintf "%d of them go nowhere" !n

(* ---- a connection's life in the table ---- *)

(* A's flow to an address where a client comes up later: that client's
   packets to the flow's port on the uplink are from the server's address,
   but they do not come from the uplink. *)
let later_a_client p () =
  let w = make () in
  let a = client w a_ip in
  let nat = opens w [ a ] a ~to_:b_ip p 40000 in
  let b = client ~rules:[ "action=drop" ] w b_ip in
  from_client w b ~dst:uplink_ip ~proto:p.proto (p.back ~src:b_ip ~dst:uplink_ip nat);
  nothing w [ a; b ] "its packet to that port";
  "its packets are no answers"

let summary w = Fmt.str "%a" My_nat.pp_summary w.router.Router.nat

(* The table is full of B's connections, many times over. A's do not pay for
   them, idle ones neither, and B still gets its newest. *)
let many_connections () =
  let w = make ~max_entries:1000 () in
  let a = client w a_ip in let b = client w b_ip in
  let cs = [ a; b ] in
  let a's = List.map (fun p -> (p, opens w cs a p 40000)) protocols in
  let n = 3000 in
  let newest =
    List.map (fun p ->
        let nat = ref 0 in
        for k = 1 to n do nat := opens w cs b p (1024 + k) done;
        (p, !nat)) protocols in
  List.iter (fun (p, nat) -> ignore (answered w cs a p 40000 nat); still_has w cs a p 40000 nat) a's;
  List.iter (fun (p, nat) -> still_has w cs b p (1024 + n) nat) newest;
  if summary w <> "NAT{tcp:750/750 udp:250/250 icmp:100/100}" then bad "the table: %s" (summary w);
  Printf.sprintf "%d of each protocol, and the other client still has its own" n

(* A client sends and gets no answer for long, and others open connections
   to the same server meanwhile. Its port is still its own. *)
let one_port_each p () =
  let w = make ~max_entries:1000 () in
  let a = client w a_ip in let b = client w b_ip in
  let cs = [ a; b ] in
  same_draws ();
  let nat = opens w cs a p 40000 in
  for k = 1 to 600 do
    ignore (opens w cs b p (1024 + k));
    if k mod 25 = 0 then ignore (opens w cs a p 40000)
  done;
  same_draws () (* the port that is drawn next is A's *);
  let port = opens w cs b p 50000 in
  if port = nat then bad "B's flow leaves from the port of A's";
  still_has w cs a p 40000 nat;
  still_has w cs b p 50000 port;
  "after 600 connections of the other's in a table with room for fewer"

(* New rules cut the client's connections, both ways, and no one else's *)
let new_rules () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  (* as unikernel/clients.ml *)
  let set_rules c rules = c.rules := parse_rules rules; My_nat.remove_connections w.router.nat c.ip in
  let flows c = List.map (fun p -> (p, opens w cs c p 40000)) protocols in
  let a's = flows a in let b's = flows b in
  List.iter (fun (p, nat) -> ignore (answered w cs a p 40000 nat)) a's;
  set_rules a [ "action=drop" ];
  List.iter (fun (p, nat) ->
      from_uplink w ~proto:p.proto (p.back ~src:server ~dst:uplink_ip nat);
      nothing w cs "the answer to A's %s, when A may do nothing any more" p.name;
      from_client w a ~dst:server ~proto:p.proto (p.out ~src:a.ip ~dst:server 40000);
      nothing w cs "A's %s, when A may do nothing any more" p.name) a's;
  List.iter (fun (p, nat) -> still_has w cs b p 40000 nat) b's;
  set_rules a accept_all;
  List.iter (fun (p, nat) -> still_has w cs a p 40000 nat) (flows a);
  "both ways, and no one else's"

(* A client's connections go with its vif, but not if another vif has its
   address. *)
let gone () =
  let w = make () in
  let a = client w a_ip in
  let flows cs c = List.map (fun p -> (p, opens w cs c p 40000)) protocols in
  let a's = flows [ a ] a in
  let before = summary w in
  let c = client w b_ip in
  let c's = flows [ a; c ] c in
  List.iter (fun (p, nat) -> ignore (answered w [ a; c ] c p 40000 nat)) c's;
  c.leave ();
  if summary w <> before then bad "its connections are still there: %s" (summary w);
  let d = client w b_ip in
  List.iter (fun (p, nat) ->
      from_uplink w ~proto:p.proto (p.back ~src:server ~dst:uplink_ip nat);
      nothing w [ a; c; d ] "the answer to the %s of the client that had its address" p.name) c's;
  let d's = flows [ a; d ] d in
  let late = client w b_ip in (* waits for the address *)
  late.leave ();
  List.iter (fun (p, nat) -> still_has w [ a; d ] d p 40000 nat) d's;
  d.leave ();
  if summary w <> before then bad "the last one's connections are still there: %s" (summary w);
  List.iter (fun (p, nat) -> still_has w [ a; d ] a p 40000 nat) a's;
  "they go with it, and a link that never had the address takes none"

(* A new uplink address: no connection is left, and new ones work *)
let new_address () =
  let w, a, b = world () in
  let cs = [ a; b ] in
  let flows () = List.map (fun p -> (p, opens w cs a p 40000)) protocols in
  let before = flows () in
  run (fun () -> Router.uplink_changed w.router);
  turn w;
  List.iter (fun (p, nat) ->
      from_uplink w ~proto:p.proto (p.back ~src:server ~dst:uplink_ip nat);
      nothing w cs "the answer to a %s of before" p.name) before;
  List.iter (fun (p, nat) -> still_has w cs a p 40000 nat) (flows ());
  "nothing of before, and new connections work"

let () =
  let each what f = List.iter (fun p -> case (Printf.sprintf what p.name) (f p)) protocols in
  each "a client's ICMP errors about another's %s" about_others;
  each "ICMP errors about a client's own %s" about_own;
  case "ICMP errors about redirected DNS" about_dns;
  each "the uplink's ICMP errors that are not about a %s packet of ours" from_the_uplink;
  each "a client with the address of the server of another's %s" later_a_client;
  case "a client's many connections" many_connections;
  each "two clients' %s to one server never have one port" one_port_each;
  case "new rules cut a client's connections" new_rules;
  case "the connections of a client that leaves" gone;
  case "a new uplink address" new_address;
  finish ()
