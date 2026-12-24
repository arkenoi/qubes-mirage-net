(* netcore/nat_table.ml against a plain model of it, a list of connections by
   age: the same random operations on both, small tables so that they are
   full most of the time; every answer must agree and the table be sound
   after each. And its hash: keys that a client chooses spread over it. *)

module T = Nat_table

let failures = ref 0
let check name ok =
  Printf.printf "%s %s\n%!" (if ok then "PASS" else "FAIL") name;
  if not ok then incr failures

let ip = Ipaddr.V4.of_string_exn
let fw = ip "10.137.0.5"
let clients = Array.init 4 (fun i -> Ipaddr.V4.of_int32 (Int32.add (Ipaddr.V4.to_int32 (ip "10.137.0.20")) (Int32.of_int i)))
let servers = Array.init 16 (fun i -> Ipaddr.V4.of_int32 (Int32.add (Ipaddr.V4.to_int32 (ip "185.220.101.1")) (Int32.of_int i)))

let packet ~proto ~src ~dst ~sport ~dport =
  let ipv4 = { Ipv4_packet.src; dst; id = 0; off = 0; ttl = 64; proto = 6; options = Cstruct.empty } in
  match proto with
  | `Tcp ->
    `IPv4 (ipv4, `TCP ({ Tcp.Tcp_packet.urg = false; ack = true; psh = false; rst = false; syn = false;
                         fin = false; window = 1; options = []; sequence = Tcp.Sequence.of_int32 0l;
                         ack_number = Tcp.Sequence.of_int32 0l; src_port = sport; dst_port = dport },
                       Cstruct.empty))
  | `Udp -> `IPv4 ({ ipv4 with proto = 17 }, `UDP ({ Udp_packet.src_port = sport; dst_port = dport }, Cstruct.empty))
  | `Icmp ->
    `IPv4 ({ ipv4 with proto = 1 }, `ICMP ({ Icmpv4_packet.code = 0; ty = Icmpv4_wire.Echo_request;
                                             subheader = Icmpv4_packet.Id_and_seq (sport, 1) }, Cstruct.empty))

(* A connection as the model has it: [c]'s from port [sport] to [dst], where
   it goes to [to_] and [dport'] instead, from the firewall's port [port]. A
   ping's ports are its id. *)
type flow = { proto : [ `Tcp | `Udp | `Icmp ]; c : Ipaddr.V4.t; dst : Ipaddr.V4.t; sport : int; dport : int;
              to_ : Ipaddr.V4.t; dport' : int; port : int }

let same a b = Ipaddr.V4.compare a b = 0

(* the four packets of a flow: the client's, that one translated, the answer
   to it, that one translated *)
let out f = packet ~proto:f.proto ~src:f.c ~dst:f.dst ~sport:f.sport ~dport:f.dport
let out' f = packet ~proto:f.proto ~src:fw ~dst:f.to_ ~sport:f.port ~dport:f.dport'
let back f = packet ~proto:f.proto ~src:f.to_ ~dst:fw ~sport:(if f.proto = `Icmp then f.port else f.dport') ~dport:f.port
let back' f = packet ~proto:f.proto ~src:f.dst ~dst:f.c ~sport:(if f.proto = `Icmp then f.sport else f.dport) ~dport:f.sport

(* [a] and a hop less *)
let translated a = function
  | Ok (`IPv4 (h, t)) -> Nat_packet.equal a (`IPv4 ({ h with Ipv4_packet.ttl = h.Ipv4_packet.ttl + 1 }, t))
  | Error _ -> false

let same_out f g =
  f.proto = g.proto && same f.c g.c && same f.dst g.dst && f.sport = g.sport && (f.proto = `Icmp || f.dport = g.dport)
let same_back f g =
  f.proto = g.proto && same f.to_ g.to_ && f.port = g.port && (f.proto = `Icmp || f.dport' = g.dport')

let against_a_model ~tcp ~udp ~icmp steps =
  let t = T.empty ~tcp_size:tcp ~udp_size:udp ~icmp_size:icmp in
  let uplink = T.of_side Uplink t in
  let limit = function `Tcp -> max 1 (tcp / 2) | `Udp -> max 1 (udp / 2) | `Icmp -> max 1 (icmp / 2) in
  let flows = ref [] (* the oldest first *) in
  let wrong = ref 0 and first = ref "" in
  let step = ref 0 in
  let check what ok =
    if not ok then begin
      if !wrong = 0 then first := Printf.sprintf ", first in step %d: %s" !step what;
      incr wrong
    end in
  let hits = ref 0 and evicted = ref 0 and others = ref 0 and removed = ref 0 and refused = ref 0 in
  let of_ proto = List.filter (fun f -> f.proto = proto) !flows in
  let young f = flows := List.filter (fun g -> g != f) !flows @ [ f ] in
  let has f = not (T.is_port_free t f.proto ~src:f.to_ ~dst:fw ~src_port:(if f.proto = `Icmp then f.port else f.dport') ~dst_port:f.port) in
  let translate ?(known = true) side p p' f =
    match T.translate side p with
    | Error `Untranslated -> check "a flow it has is unknown" (not known)
    | r -> check "translation" (known && translated p' r); incr hits; young f in
  while !step < steps && !wrong < 100 do
    incr step;
    let proto = match Random.int 10 with 0 | 1 -> `Icmp | 2 | 3 | 4 -> `Udp | _ -> `Tcp in
    (* now this client opens most, now that one *)
    let c = if Random.int 3 = 0 then clients.(Random.int 4) else clients.(!step / 500 mod 4) in
    (match Random.int 200 with
     | n when n < 80 ->
       let f = { proto; c; dst = servers.(Random.int 3); sport = 1024 + Random.int 8; dport = 443 + Random.int 2;
                 to_ = fw; dport' = 0; port = 0 } in
       let f = if proto <> `Icmp && Random.int 4 = 0 then { f with to_ = servers.(3); dport' = 53 }
         else { f with to_ = f.dst; dport' = f.dport } in
       let draws = Array.init (1 + Random.int 3) (fun _ -> 5000 + Random.int 6) in
       let k = ref 0 in
       let gen () = incr k; if !k > Array.length draws then None else Some draws.(!k - 1) in
       let before = of_ proto in
       let mode = if f.proto <> `Icmp && f.dport' = 53 then `Redirect (f.to_, 53) else `NAT in
       let free port = not (List.exists (fun g -> same_out f g || same_back { f with port } g) before) in
       (match T.add t (out f) fw gen mode, List.find_opt free (Array.to_list draws) with
        | Error `Overlap, None -> incr refused
        | Ok (), Some port ->
          if List.length before >= limit proto then begin
            let count c = List.length (List.filter (fun g -> same g.c c) before) in
            let most = List.fold_left (fun m g -> max m (count g.c)) 0 before in
            (* the oldest of a client that has the most: of this one if it is one of them *)
            let oldest = List.filter (fun g -> count g.c = most && g == List.find (fun g' -> same g'.c g.c) before) before in
            let oldest = match List.filter (fun g -> same g.c c) oldest with [] -> oldest | own -> own in
            match List.filter (fun g -> not (has g)) before with
            | [ g ] ->
              check "another is evicted" (List.memq g oldest);
              incr evicted; if not (same g.c c) then incr others;
              flows := List.filter (fun g' -> g' != g) !flows
            | l -> check (Printf.sprintf "%d are evicted" (List.length l)) false
          end;
          flows := !flows @ [ { f with port } ]
        | Ok (), None -> check "a flow is added twice, or a port given to two" false
        | Error _, _ -> check "a flow is not added" false)
     | n when n < 195 && !flows <> [] ->
       let f = List.nth !flows (Random.int (List.length !flows)) in
       (match Random.int 8 with
        | 0 | 1 | 2 -> translate t (out f) (out' f) f
        | 3 | 4 | 5 -> translate uplink (back f) (back' f) f
        | 6 -> translate ~known:false uplink (out f) (out' f) f
        | _ -> translate ~known:false t (back f) (back' f) f)
     | n when n < 199 ->
       let ports = T.remove_connections t c in
       let own, rest = List.partition (fun f -> same f.c c) !flows in
       let of_ proto = List.sort compare (List.filter_map (fun f -> if f.proto = proto then Some f.port else None) own) in
       let sorted = List.sort compare in
       check "ports of a client's connections"
         (sorted ports.Mirage_nat.tcp = of_ `Tcp && sorted ports.udp = of_ `Udp && sorted ports.icmp = of_ `Icmp);
       removed := !removed + List.length own;
       flows := rest
     | _ when Random.int 10 = 0 -> T.reset t; flows := []
     | _ -> ());
    check "the table is unsound" (T.check t);
    let n proto = 2 * List.length (of_ proto) in
    check "sizes" (T.sizes t = (n `Tcp, n `Udp, n `Icmp));
    check "a connection is lost" (List.for_all has !flows)
  done;
  check "too little happened" (!hits > steps / 10 && !evicted > steps / 20 && !others > steps / 1000 && !removed > steps / 200 && !refused > steps / 100);
  Printf.printf "  %d hits, %d evicted, %d of them another client's, %d removed, %d refused\n" !hits !evicted !others !removed !refused;
  if !wrong > 0 then Printf.printf "  %d wrong%s\n" !wrong !first;
  !wrong = 0

let () =
  Random.init 7;
  T.seed_hash 0x2545f491;
  check "nat table: 200000 random operations agree with a model of it" (against_a_model ~tcp:24 ~udp:9 ~icmp:6 200_000);
  check "nat table: so they do with room for few" (against_a_model ~tcp:4 ~udp:3 ~icmp:1 20_000);
  (* buckets: Hashtbl takes the hash's low bits; keys a client controls -
     its source ports to one server, or one server's ports - must spread *)
  let spread keys =
    let seen = Hashtbl.create 4096 in
    List.iter (fun k -> Hashtbl.replace seen (T.hash_ports k land 4095) ()) keys;
    Hashtbl.length seen in
  let by_sport = List.init 2000 (fun i -> (clients.(0), servers.(0), (1024 + i, 443))) in
  let by_dport = List.init 2000 (fun i -> (servers.(0), fw, (443, 1024 + i))) in
  let by_client = List.init 2000 (fun i -> (Ipaddr.V4.of_int32 (Int32.of_int (0x0a890000 + i)), servers.(0), (40000, 443))) in
  check (Printf.sprintf "nat table: keys differing in one field spread over buckets (%d, %d, %d of 2000 in 4096)"
           (spread by_sport) (spread by_dport) (spread by_client))
    (spread by_sport > 1200 && spread by_dport > 1200 && spread by_client > 1200);
  (* Keys whose fields cancel each other out: a client can connect from one
     source port to 203.0.x.y port x*256+y with ordinary sockets. Folding a
     field into another with xor, as Hashtbl.hash does with the two halves
     of a 64-bit int, gives all of them one hash. 65536 keys over 8192
     buckets: 8 on average, and with a good hash the fullest bucket holds
     about 20. *)
  let fullest hash keys =
    let counts = Array.make 8192 0 in
    List.iter (fun k -> let b = hash k land 8191 in counts.(b) <- counts.(b) + 1) keys;
    Array.fold_left max 0 counts in
  let base = Ipaddr.V4.to_int32 (ip "203.0.0.0") in
  let x k = Ipaddr.V4.of_int32 (Int32.logxor base (Int32.of_int k)) in
  let ports = List.init 65536 (fun k -> (clients.(0), x k, (40000, k))) in
  let ids = List.init 65536 (fun k -> (x k, fw, k)) in
  let fp = fullest T.hash_ports ports and fi = fullest T.hash_id ids in
  check (Printf.sprintf "nat table: keys whose fields cancel out spread over buckets (fullest of 8192: %d ports, %d ids)" fp fi)
    (fp <= 40 && fi <= 40);
  exit (if !failures = 0 then 0 else 1)
