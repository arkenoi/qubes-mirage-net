(* The router's own DNS queries, for the clients' rules with a dsthost=, among
   the clients' connections: which answer is taken, and for which query. *)
open World

let a_ip = ip4 "10.137.0.11"
let b_ip = ip4 "10.137.0.12"
let one = ip4 "198.51.100.1"
let two = ip4 "198.51.100.2"
let same a b = Ipaddr.V4.compare a b = 0

type query = { port : int; message : string }

(* what is on the wire: queries to the resolver, and addresses others go to *)
let on_the_wire w =
  List.partition_map
    (fun raw ->
      let p = Wire.parse_ip raw in
      if same p.Wire.dst resolver_ip && p.proto = 17 then
        Either.Left { port = Wire.be16 p.body 0; message = String.sub p.body 8 (String.length p.body - 8) }
      else Either.Right p.dst)
    (all w.wire)

let connect w c ~dst ~sport =
  send w c (Wire.ipv4 ~src:c.ip ~dst ~proto:6 (Wire.tcp ~src:c.ip ~dst ~sport ~dport:443 ""))

(* [f] sends a packet that a rule with a name is asked about: the query *)
let query w what f =
  f ();
  match on_the_wire w with
  | [ q ], [] -> q
  | queries, others ->
      bad "%s: %d queries and %d packets on the wire" what (List.length queries) (List.length others);
      { port = 0; message = String.make 40 '\000' }

let id q = Wire.be16 q.message 0

(* the name's only address is [address] *)
let reply ?(change = Fun.id) q address =
  let question = change (String.sub q.message 12 (String.length q.message - 12)) in
  String.sub q.message 0 2 ^ "\x81\x80\000\001\000\001\000\000\000\000" ^ question
  ^ "\xc0\x0c\000\001\000\001\000\000\001\x2c\000\004" ^ Ipaddr.V4.to_octets address

let datagram w ?(src = resolver_ip) ?(sport = 53) q message =
  from_lan w (Wire.ipv4 ~src ~dst:uplink_ip ~proto:17 (Wire.udp ~src ~dst:uplink_ip ~sport ~dport:q.port message))

let leaves w what dst =
  match on_the_wire w with
  | [], [ d ] when same d dst -> ()
  | queries, l ->
      bad "%s: %d queries and %d packets on the wire, not the packet that waited" what (List.length queries)
        (List.length l)

let nothing w what =
  match on_the_wire w with
  | [], [] -> ()
  | queries, l -> bad "%s: %d queries and %d packets on the wire" what (List.length queries) (List.length l)

let one_name name = [ "action=accept dsthost=" ^ name ^ " proto=tcp"; "action=accept proto=udp" ]

(* Two lookups are out with the same id: each gets its own answer *)
let same_id first () =
  let w = make () in
  let a = client ~rules:(one_name "one.example") w a_ip and b = client ~rules:(one_name "two.example") w b_ip in
  same_draws ();
  let q1 = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:40000) in
  same_draws ();
  let q2 = query w "B's packet" (fun () -> connect w b ~dst:two ~sport:40000) in
  if id q1 <> id q2 then bad "the ids are %d and %d" (id q1) (id q2);
  if q1.port = q2.port then bad "both leave from port %d" q1.port;
  let answers = [ (q1, one); (q2, two) ] in
  List.iter
    (fun (q, address) ->
      datagram w q (reply q address);
      leaves w "an answer" address)
    (if first then answers else List.rev answers);
  "both packets leave, each when its name is known"

(* What comes to the port of a query and is not its answer *)
let not_the_answer () =
  let w = make () in
  let a = client ~rules:(one_name "one.example") w a_ip in
  let q = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:40000) in
  let right = reply q one in
  let try_ what ?src ?sport message =
    datagram w ?src ?sport q message;
    nothing w what
  in
  try_ "from another server" ~src:server right;
  try_ "from the gateway" ~src:gateway right;
  try_ "from another port" ~sport:5353 right;
  try_ "with another id" (String.make 1 (Char.chr (Char.code right.[0] lxor 1)) ^ String.sub right 1 (String.length right - 1));
  try_ "about another name" (reply ~change:(fun s -> "\003two" ^ String.sub s 4 (String.length s - 4)) q one);
  try_ "about another type" (reply ~change:(fun s -> String.sub s 0 (String.length s - 3) ^ "\x1c\000\001") q one);
  try_ "cut in its question" (String.sub right 0 20);
  try_ "empty" "";
  datagram w q (reply ~change:String.uppercase_ascii q one);
  leaves w "the answer, with the name in capitals" one;
  datagram w q right;
  nothing w "the answer once more";
  connect w a ~dst:one ~sport:40001;
  leaves w "the next packet, whose name is known" one;
  "waits for the answer, which is taken once"

(* No answer: the packet is dropped, and the port is free again *)
let no_answer () =
  let w = make () in
  let a = client ~rules:(one_name "one.example") w a_ip in
  let is_ours q = My_nat.dns_answer w.router.Router.nat ~src:resolver_ip ~src_port:53 ~dst_port:q.port in
  let q = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:40000) in
  if not (is_ours q) then bad "the port of a query is not kept for it";
  wait w 6.;
  if is_ours q then bad "a query without an answer keeps its port";
  datagram w q (reply q one);
  nothing w "an answer after 6 s";
  let q = query w "A's next packet" (fun () -> connect w a ~dst:one ~sport:40000) in
  datagram w q (reply q one);
  leaves w "the answer to that" one;
  if is_ours q then bad "a query with its answer keeps its port";
  "the packet is dropped after 5 s, and the next asks again; the queries' ports are free after them"

(* What the rules said of a packet counts only if they are still the client's
   when the name is known, and the client is still there *)
let while_it_waits () =
  let table w = Fmt.str "%a" My_nat.pp_summary w.router.Router.nat in
  let changes what ?(leaves_then = false) change =
    let w = make () in
    let a = client ~rules:(one_name "one.example") w a_ip in
    let empty = table w in
    let q = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:40000) in
    let now = change w a in
    datagram w q (reply q one);
    if leaves_then then leaves w what one
    else begin
      nothing w what;
      if table w <> empty then bad "%s: a connection is opened, %s" what (table w);
      connect w now ~dst:one ~sport:40000;
      nothing w (what ^ ", the next packet")
    end;
    now
  in
  let set_rules w c rules =
    (* as unikernel/clients.ml *)
    c.rules := parse_rules rules;
    My_nat.remove_connections w.router.Router.nat c.ip
  in
  let other w = client ~rules:[ "action=drop" ] w a_ip in
  ignore (changes "nothing changes" ~leaves_then:true (fun _ a -> a));
  ignore (changes "another client changes" ~leaves_then:true (fun w a ->
      let b = client w b_ip in
      set_rules w b [ "action=drop" ];
      b.leave ();
      a));
  ignore (changes "its rules are written again as they were" ~leaves_then:true (fun _ a ->
      a.rules := parse_rules (one_name "one.example");
      a));
  ignore (changes "the client may do nothing any more" (fun w a -> set_rules w a [ "action=drop" ]; a));
  ignore (changes "the client has left" (fun w a -> a.leave (); a));
  let c = changes "another client has its address" (fun w a -> a.leave (); other w) in
  if not (Queue.is_empty c.got) then bad "it gets %d packets" (Queue.length c.got);
  ignore (changes "another one waits for the address and gets it" (fun w a -> let c = other w in a.leave (); c));
  "it is dropped, and opens no connection, if its client or the client's rules change"

let udp_from w c ~dst ~sport ~dport =
  send w c (Wire.ipv4 ~src:c.ip ~dst ~proto:17 (Wire.udp ~src:c.ip ~dst ~sport ~dport "question"));
  match all w.wire with
  | [ raw ] -> Wire.be16 (Wire.parse_ip raw).Wire.body 0
  | l -> bad "a client's UDP: %d packets on the wire" (List.length l); 0

let is_answered w c what ~src ~sport port =
  from_lan w (Wire.ipv4 ~src ~dst:uplink_ip ~proto:17 (Wire.udp ~src ~dst:uplink_ip ~sport ~dport:port "answer"));
  if List.length (all c.got) <> 1 then bad "%s does not get its answer" what

(* A client's UDP to another server, with the port of a query *)
let port_of_another () =
  let w = make () in
  let a = client ~rules:(one_name "one.example") w a_ip and b = client w b_ip in
  same_draws ();
  let port = udp_from w b ~dst:server ~sport:40000 ~dport:4500 in
  same_draws ();
  let drawn, give_back = My_nat.free_udp_port w.router.Router.nat ~src:uplink_ip ~dst:resolver_ip ~dst_port:53 in
  if drawn <> port then bad "the query's port is %d, not %d" drawn port;
  is_answered w b "B's UDP" ~src:server ~sport:4500 port;
  give_back ();
  let q = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:40000) in
  is_answered w b "B's UDP, once more," ~src:server ~sport:4500 port;
  datagram w q (reply q one);
  leaves w "the answer" one;
  "gets its answers"

(* Clients ask the same resolver: no port is theirs and ours *)
let port_at_the_resolver () =
  let w = make () in
  let a = client w a_ip and b = client w b_ip in
  let ask c = udp_from w c ~dst:(List.hd vdns) ~sport:40000 ~dport:53 in
  same_draws ();
  let of_a = ask a in
  same_draws ();
  let ours, give_back = My_nat.free_udp_port w.router.Router.nat ~src:uplink_ip ~dst:resolver_ip ~dst_port:53 in
  same_draws ();
  let of_b = ask b in
  if ours = of_a || of_b = of_a || of_b = ours then bad "the ports are %d, %d and ours %d" of_a of_b ours;
  is_answered w a "A's query" ~src:resolver_ip ~sport:53 of_a;
  is_answered w b "B's query" ~src:resolver_ip ~sport:53 of_b;
  give_back ();
  is_answered w a "A's query, once more," ~src:resolver_ip ~sport:53 of_a;
  "never have one port"

(* So many queries are out that no free port is found: those after them share
   one, which no connection ever has. Two with one id cannot be out there. *)
let last_resort () =
  same_draws ();
  let w = make () in
  let a = client ~rules:(one_name "one.example") w a_ip and b = client ~rules:(one_name "two.example") w b_ip in
  (* A connection's first draw is that port, before any query had it: TCP may
     have it, UDP takes another *)
  let c = client w (ip4 "10.137.0.13") in
  let draws_it () = same_draws (); ignore (Mirage_crypto_rng.generate 8) in
  draws_it ();
  connect w c ~dst:server ~sport:40000;
  let tcp = match all w.wire with [ raw ] -> Wire.be16 (Wire.parse_ip raw).Wire.body 0 | _ -> 0 in
  draws_it ();
  let udp = udp_from w c ~dst:server ~sport:40000 ~dport:4500 in
  let out = Hashtbl.create 50000 in
  let rec go k =
    let port, give_back = My_nat.free_udp_port w.router.Router.nat ~src:uplink_ip ~dst:resolver_ip ~dst_port:53 in
    let last = Hashtbl.mem out port in
    if not last then Hashtbl.add out port give_back;
    if last && k = 0 then port else go (if last then k - 1 else k)
  in
  let port = go 1000 in
  let n = Hashtbl.length out in
  if n < 10000 then bad "no free port after %d queries" n;
  (* A's packets, until one's query finds no free port *)
  let rec ask k =
    if k = 0 then failwith "no query on the last port";
    same_draws ~seed:(string_of_int k) ();
    let q = query w "A's packet" (fun () -> connect w a ~dst:one ~sport:(40000 + k)) in
    if q.port <> port then begin
      datagram w q (reply q two); (* the name is another's, for as long as it is known *)
      ignore (on_the_wire w);
      wait w 400.;
      ask (k - 1)
    end
    else (k, q)
  in
  let k, q = ask 1000 in
  same_draws ~seed:(string_of_int k) ();
  connect w b ~dst:two ~sport:40000;
  nothing w "a query with the same id and port";
  datagram w q (reply q one);
  leaves w "the answer" one;
  let next = query w "B's next packet" (fun () -> connect w b ~dst:two ~sport:40000) in
  datagram w next (reply next two);
  leaves w "the answer to that" two;
  Hashtbl.iter (fun p back -> if p <> port then back ()) out;
  if tcp <> port then bad "the port drawn before was %d, not %d" tcp port;
  if udp = port then bad "a client's UDP has left from the port";
  Printf.sprintf "with %d out, one still gets its answer" n

let () =
  case "two lookups with one id, the first's answer first" (same_id true);
  case "two lookups with one id, the second's answer first" (same_id false);
  case "what is not the answer" not_the_answer;
  case "no answer" no_answer;
  case "a packet that waits for a name" while_it_waits;
  case "a client's UDP with the port of a query" port_of_another;
  case "queries of the clients' and ours at one resolver" port_at_the_resolver;
  case "more queries than ports" last_resort;
  finish ()
