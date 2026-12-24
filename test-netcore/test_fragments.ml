(* IPv4 fragments through the router: packets that come in fragments, in any
   order, arrive; and what waits for fragments that never come takes no more
   memory than fragment_cache.mli says, whatever a neighbour sends, and costs
   nobody but the sender. *)

open World

let a_ip = ip4 "10.137.0.11" and b_ip = ip4 "10.137.0.12"

(* [payload] in fragments of [size] bytes *)
let cut ~size ~src ~dst ~id ?(proto = 17) payload =
  let n = String.length payload in
  List.init ((n + size - 1) / size) (fun i ->
      let at = i * size in
      Wire.ipv4 ~src ~dst ~proto ~id ~at ~more:(at + size < n) (String.sub payload at (min size (n - at))))

let shuffle l = List.map snd (List.sort compare (List.map (fun x -> (Random.int 1_000_000, x)) l))
let some n = String.init n (fun _ -> Char.chr (Random.int 256))
let after n s = String.sub s n (String.length s - n)

(* the payload of the one packet that is in [q], None if it is not one *)
let one q = Option.map (fun (p : Wire.ip) -> if not (Wire.right p) then bad "a wrong checksum"; p.body) (Wire.reassembled (all q))

let gets_out w c packets data =
  Queue.clear w.wire;
  List.iter (send w c) packets;
  match one w.wire with Some p -> after 8 p = data | None -> false

let comes_in w c packets data =
  Queue.clear c.got;
  List.iter (from_lan w) packets;
  match one c.got with Some p -> after 8 p = data | None -> false

(* [c] asks the server's UDP port 9999; the port the router gave it *)
let talk w c ~sport =
  Queue.clear w.wire;
  send w c (Wire.ipv4 ~src:c.ip ~dst:server ~proto:17 (Wire.udp ~src:c.ip ~dst:server ~sport ~dport:9999 "hello"));
  match one w.wire with Some p -> Wire.be16 p 0 | None -> bad "nothing of a conversation gets out"; 0

let whole () =
  let w = make () in
  let a = client w a_ip in
  let n = ref 0 in
  let pass what ok = if ok then incr n else bad "%s does not arrive" what in
  List.iteri
    (fun k (len, size) ->
      List.iteri
        (fun j order ->
          let id = (100 * k) + j + 1 in
          let data = some (len - 8) in
          let what dir = Printf.sprintf "a packet of %d bytes in fragments of %d, order %d, %s" len size j dir in
          let sport = 5000 + id in
          let udp = Wire.udp ~src:a_ip ~dst:server ~sport ~dport:9999 data in
          pass (what "from a client") (gets_out w a (order (cut ~size ~src:a_ip ~dst:server ~id udp)) data);
          let echo = Wire.icmp ~typ:8 ~word1:id ~word2:1 data in
          pass (what "a client's ping") (gets_out w a (order (cut ~size ~src:a_ip ~dst:server ~id ~proto:1 echo)) data);
          let dport = talk w a ~sport in
          let udp = Wire.udp ~src:server ~dst:uplink_ip ~sport:9999 ~dport data in
          pass (what "from the LAN") (comes_in w a (order (cut ~size ~src:server ~dst:uplink_ip ~id udp)) data))
        [ Fun.id; List.rev; shuffle; shuffle ])
    [ (4000, 1480); (4001, 1480); (23000, 1480); (121, 8); (1481, 1480); (700, 48) ];
  if Fragment_cache.total () <> 0 then bad "%d bytes still wait" (Fragment_cache.total ());
  Printf.sprintf "%d packets in fragments, UDP and ping, of 8 to 1480 bytes, up to 16 of them, in any order, arrive" !n

(* ---- what never becomes a packet ---- *)

let k60 = String.make 60000 'x' and k1 = String.make 1480 'x' and eight = String.make 8 'x'

(* in a frame of [n] bytes, as the netback and the driver hand it on *)
let in_frame n packet =
  let b = Cstruct.create (max n (String.length packet)) in
  Cstruct.blit_from_string packet 0 b 0 (String.length packet);
  Cstruct.sub b 0 (String.length packet)

(* The [n]th fragment of somebody who wants the router to keep as much as can
   be: 200 first fragments, 200 tiny ones in frames of 1514 bytes and 200 in
   very long ones, these with options, large ones, ones that overlap; then
   some of each *)
let worst ~src n =
  let dst = Ipaddr.V4.of_int32 (Int32.of_int (0x0b000000 + (n lsr 4))) in
  let f ?(dst = dst) ?(id = n) ?options ~at ?(more = true) payload =
    Wire.ipv4 ~src ~dst ~proto:17 ~id ~at ~more ?options payload in
  match if n < 1000 then n / 200 else n mod 5 with
  | 0 -> in_frame 0 (f ~at:0 k1)
  | 1 -> in_frame 1500 (f ~at:0 eight)
  | 2 -> in_frame 60000 (f ~options:(String.make 40 '\001') ~at:8 eight)
  | 3 -> in_frame 0 (f ~at:0 k60)
  | _ when n mod 7 = 0 -> in_frame 0 (f ~dst:server ~id:(n / 200) ~at:0 k1)
  | _ -> in_frame 1500 (f ~dst:server ~id:(n / 200) ~at:(8 * (n / 8 mod 25)) ~more:(n mod 16 = 7) eight)

(* the most in use after each hundred of them, over what was before *)
let flood senders ~n fragment =
  let before = live () in
  let peak = ref 0 in
  for g = 0 to (n / 100) - 1 do
    List.iter (fun (input, src) -> for i = 0 to 99 do input (fragment ~src ((g * 100) + i)) done) senders;
    peak := max !peak (live () - before)
  done;
  !peak

let clients w n = List.init n (fun i -> client w (Ipaddr.V4.of_int32 (Int32.add 0x0a890020l (Int32.of_int i))))
let sender c = (c.input, c.ip)

(* the LAN: any host there, with any source address *)
let lan w =
  ( (fun packet ->
      let f = Cstruct.create (14 + Cstruct.length packet) in
      Cstruct.blit_from_string (Wire.ethernet ~dst:(Igc.Nic.mac w.nic) ~src:gateway_mac 0x0800 "") 0 f 0 14;
      Cstruct.blit packet 0 f 14 (Cstruct.length packet);
      run (fun () -> w.nic.receive f false)),
    server )

let peaks () =
  let w = make () in
  let more = clients w 8 in
  let text =
    List.map
      (fun (what, senders, limit) ->
        let before = live () in
        let peak = flood senders ~n:1600 worst in
        if peak > limit then bad "%d KB are in use of fragments from %s" (kb peak) what;
        wait w 11.;
        let left = live () - before in
        if left > 65536 then bad "%d KB of them are still in use 10 seconds later" (kb left);
        Printf.sprintf "%s %d KB" what (kb peak))
      (let first n = List.map sender (List.filteri (fun i _ -> i < n) more) in
       [ ("the LAN", [ lan w ], 384 * 1024); ("1 client", first 1, 384 * 1024); ("3 clients", first 3, 1024 * 1024);
         ("8 clients and the LAN", lan w :: first 8, 1536 * 1024) ])
  in
  "1600 fragments from each, and never the rest, take at most: " ^ String.concat ", " text

(* Fragments that can never help to complete a packet the sender may send *)
let refused () =
  let w = make () in
  let a = client w a_ip and _ = client w b_ip in
  let f ~src ~at ?(more = true) n payload = in_frame 0 (Wire.ipv4 ~src ~dst:server ~proto:17 ~id:n ~at ~more payload) in
  let odd =
    [ ("without payload", fun ~src n -> f ~src ~at:(8 * (n mod 9)) ~more:(n mod 2 = 0) n "");
      ("from another client's address", fun ~src:_ n -> f ~src:b_ip ~at:0 n k1);
      ("from the gateway's address", fun ~src:_ n -> f ~src:gateway ~at:0 n k1);
      ("from any address", fun ~src:_ n -> f ~src:(Ipaddr.V4.of_int32 (Int32.of_int (n * 77777))) ~at:0 n k1);
      ("beyond the longest packet", fun ~src n -> f ~src ~at:65528 n eight) ]
  in
  let from_the_lan = List.map (fun ip -> ("from the LAN with an address of ours", fun ~src:_ n -> f ~src:ip ~at:0 n k1)) [ a_ip; uplink_ip; client_gw ] in
  let try_ sender (what, fragment) =
    let used = flood [ sender ] ~n:3000 fragment in
    if used > 32768 then bad "%s: %d KB in use" what (kb used);
    if Fragment_cache.total () > 0 then bad "%s: %d bytes kept" what (Fragment_cache.total ())
  in
  List.iter (try_ (sender a)) odd;
  List.iter (try_ (lan w)) (List.hd odd :: from_the_lan);
  "nothing is kept of fragments without payload, beyond the longest packet or from an address that is not the sender's"

(* B's packets and the server's have come in part when the others send all
   they can: the rest completes them *)
let others () =
  let w = make () in
  let more = clients w 8 and b = client w b_ip in
  let data = some 4000 in
  let dport = talk w b ~sport:700 in
  let mine =
    List.init 8 (fun i ->
        cut ~size:1480 ~src:b_ip ~dst:server ~id:(i + 1) (Wire.udp ~src:b_ip ~dst:server ~sport:(700 + i) ~dport:9999 data)) in
  let servers = cut ~size:1480 ~src:server ~dst:uplink_ip ~id:9 (Wire.udp ~src:server ~dst:uplink_ip ~sport:9999 ~dport data) in
  List.iter (fun l -> send w b (List.hd l)) mine;
  from_lan w (List.hd servers);
  ignore (flood (List.map sender more) ~n:1600 worst);
  List.iteri (fun i l -> if not (gets_out w b (List.tl l) data) then bad "client B's packet %d is lost" (i + 1)) mine;
  if not (comes_in w b (List.tl servers) data) then bad "the server's packet is lost";
  (* and the clients that sent them can go on *)
  let c = List.hd more in
  if not (gets_out w c (cut ~size:1480 ~src:c.ip ~dst:server ~id:60000 (Wire.udp ~src:c.ip ~dst:server ~sport:900 ~dport:9999 data)) data)
  then bad "a client that sent them gets nothing out any more";
  "while eight clients fill their caches, another one's packets and the server's get through"

let overlap () =
  let w = make () in
  let a = client w a_ip in
  let data = some 3000 in
  let p = Wire.udp ~src:a_ip ~dst:server ~sport:901 ~dport:9999 data in
  let f ~at ~more n = Wire.ipv4 ~src:a_ip ~dst:server ~proto:17 ~id:3 ~at ~more (String.sub p at n) in
  if gets_out w a [ f ~at:0 ~more:true 1480; f ~at:1472 ~more:true 1480; f ~at:2952 ~more:false 56 ] data then
    bad "a packet of fragments that overlap arrives";
  if Fragment_cache.total () <> 0 then bad "%d bytes of it are kept" (Fragment_cache.total ());
  "a packet with fragments that overlap is dropped at once"

(* nothing comes any more: the router's own timer *)
let time () =
  let w = make () in
  let a = client w a_ip in
  let first ~id = Wire.ipv4 ~src:a_ip ~dst:server ~proto:17 ~id ~at:0 ~more:true k1 in
  let timers () = List.length !Clock.sleepers in
  wait w 1.1; (* the one of the case before has ended *)
  let start = timers () in
  send w a (first ~id:1);
  let one = Fragment_cache.total () in
  if one = 0 then bad "the fragment is not kept";
  if timers () <> start + 1 then bad "%d timers for it" (timers () - start);
  wait w 5.;
  send w a (first ~id:2);
  from_lan w (Wire.ipv4 ~src:server ~dst:uplink_ip ~proto:17 ~id:1 ~at:0 ~more:true k1);
  if timers () <> start + 1 then bad "%d timers for three" (timers () - start);
  wait w 4.5;
  if Fragment_cache.total () <> 3 * one then bad "not all is there after 9.5 seconds";
  wait w 1.6;
  if Fragment_cache.total () <> 2 * one then bad "the first is there after 11 seconds, or the others are not";
  wait w 5.;
  if Fragment_cache.total () <> 0 then bad "something is there after 11 seconds";
  wait w 1.1;
  if timers () <> start then bad "the timer goes on with nothing to wait for";
  "what waits is dropped after 10 seconds though nothing more comes, by a timer that runs only then"

(* Memory is short: nothing that waits may keep it so *)
let short () =
  let w = make () in
  let a = client w a_ip in
  let first ~id = Wire.ipv4 ~src:a_ip ~dst:server ~proto:17 ~id ~at:0 ~more:true k1 in
  let fill () =
    ignore (flood [ sender a ] ~n:600 worst);
    if Fragment_cache.total () = 0 then bad "nothing is kept"
  in
  let gone when_ = if Fragment_cache.total () > 0 then bad "%d bytes wait on after %s" (Fragment_cache.total ()) when_ in
  List.iter
    (fun (what, something) ->
      fill ();
      w.memory := false;
      something ();
      gone what;
      w.memory := true)
    [ ("a ping", fun () -> send w a (Wire.ipv4 ~src:a_ip ~dst:server ~proto:1 (Wire.icmp ~typ:8 "x")));
      ("a fragment", fun () -> send w a (first ~id:1));
      ("a fragment from the LAN", fun () -> from_lan w (Wire.ipv4 ~src:server ~dst:uplink_ip ~proto:17 ~id:1 ~at:0 ~more:true k1)) ];
  let data = some 4000 in
  if not (gets_out w a (cut ~size:1480 ~src:a_ip ~dst:server ~id:2 (Wire.udp ~src:a_ip ~dst:server ~sport:902 ~dport:9999 data)) data)
  then bad "a packet in fragments does not arrive once there is memory again";
  "when memory is short nothing waits for fragments, and once it is there they are taken again"

(* Memory is short: a frame that would only be dropped after it has been
   copied takes memory all the same, until the next collection. So the card's
   driver and each client's netback ask before they copy one: nothing is
   asked of the guard for it as long as packets get through. *)
let no_copies () =
  let w = make () in
  let a = client w a_ip in
  let ping () = send w a (Wire.ipv4 ~src:a_ip ~dst:server ~proto:1 (Wire.icmp ~typ:8 "x")) in
  let sent f = let n = Queue.length w.wire in f (); Queue.length w.wire - n in
  let asked f = let n = !(w.looks) in let r = f () in (r, !(w.looks) - n) in
  let from_card () = w.nic.accept () and from_client () = Router.accepts_client_frame w.router in
  let is what want got =
    if got <> want then bad "%s: %b, the guard asked %d times" what (fst got) (snd got) in
  let dropped () = (Router.counters w.router).client_oom_drops in
  is "a frame while there is memory" (true, 0) (asked from_card);
  is "a client's while there is memory" (true, 0) (asked from_client);
  if sent ping <> 1 then bad "a ping does not go out";
  w.memory := false;
  is "a frame before the guard has said no" (true, 0) (asked from_card);
  if sent ping <> 0 then bad "a ping goes out though memory is short";
  is "a frame after that" (false, 1) (asked from_card);
  is "a client's after that" (false, 1) (asked from_client);
  if dropped () <> 1 then bad "%d frames of clients counted, not 1" (dropped ());
  w.memory := true;
  is "the next frame once there is memory" (true, 1) (asked from_client);
  is "and the one after it" (true, 0) (asked from_card);
  if sent ping <> 1 then bad "a ping does not go out once there is memory again";
  if dropped () <> 1 then bad "%d frames of clients counted at the end, not 1" (dropped ());
  "when memory is short no frame is copied from the card's ring or a client's, and the first after it is"

(* No packet asks the guard for a frame that holds none (ARP, or a protocol
   that we do not know), so it is asked now and then for the frame itself. *)
let no_packets () =
  let w = make () in
  let accepted n = List.length (List.filter Fun.id (List.init n (fun _ -> Router.accepts_client_frame w.router))) in
  let before = !(w.looks) in
  if accepted 1_000 <> 1_000 then bad "a frame is refused though there is memory";
  let asked = !(w.looks) - before in
  if asked < 25 || asked > 40 then bad "1,000 frames without a packet: the guard is asked %d times" asked;
  w.memory := false;
  let more = accepted 1_000 in
  if more > 32 then bad "%d frames without a packet are accepted once memory is short" more;
  "frames that hold no packet: the guard is asked for one in 33, and none is copied once memory is short"

(* who is gone does not hold on to anything *)
let gone () =
  let w = make () in
  let b = client w b_ip in
  send w b (Wire.ipv4 ~src:b_ip ~dst:server ~proto:17 ~at:0 ~more:true k1);
  let one = Fragment_cache.total () in
  from_lan w (Wire.ipv4 ~src:server ~dst:uplink_ip ~proto:17 ~at:0 ~more:true k1);
  if one = 0 || Fragment_cache.total () <> 2 * one then bad "%d and then %d bytes kept" one (Fragment_cache.total ());
  b.leave ();
  if Fragment_cache.total () <> one then bad "a client that has left still has fragments here";
  run (fun () -> Router.uplink_changed w.router);
  if Fragment_cache.total () <> 0 then bad "fragments for our old address are still here";
  "a client's fragments go with it, the LAN's with our address there"

(* The limits themselves *)
let limits () =
  let drops = ref 0 in
  let make () = Fragment_cache.create ~accept:(fun _ -> true) ~dropped:(fun _ -> incr drops) in
  let ms n = Int64.of_int (n * 1_000_000) in
  let put cache ~now ?(more = true) ~id ~at n =
    match Ipv4_packet.Unmarshal.of_cstruct (Cstruct.of_string (Wire.ipv4 ~src:server ~dst:uplink_ip ~proto:17 ~id ~at ~more (String.make n 'x'))) with
    | Ok (ip, payload) -> Option.is_some (Fragment_cache.add cache ~now:(ms now) ip payload)
    | Error e -> failwith e
  in
  let completes cache ~id = put cache ~now:200 ~more:false ~id ~at:8 8 in
  let a = make () in
  (* 65 packets, the first of them with one more fragment at the end: it is
     the oldest all the same *)
  for id = 1 to 64 do ignore (put a ~now:id ~id ~at:0 8) done;
  ignore (put a ~now:100 ~id:1 ~at:16 8);
  if Fragment_cache.packets a <> 64 || !drops <> 0 then bad "%d packets wait, %d dropped" (Fragment_cache.packets a) !drops;
  ignore (put a ~now:101 ~id:65 ~at:0 8);
  if Fragment_cache.packets a <> 64 || !drops <> 1 then bad "of 65 packets %d wait, %d dropped" (Fragment_cache.packets a) !drops;
  if not (completes a ~id:2) then bad "the second oldest is gone";
  if completes a ~id:1 then bad "the oldest is still there";
  Fragment_cache.clear a;
  (* bytes, of large fragments and of tiny ones *)
  List.iter
    (fun n ->
      for id = 1 to 2000 do ignore (put a ~now:(200 + (id / 100)) ~id:(id / 10) ~at:(id mod 10 * n) n) done;
      if Fragment_cache.held a > Fragment_cache.max_held then bad "%d bytes kept in fragments of %d" (Fragment_cache.held a) n;
      Fragment_cache.clear a)
    [ 8; 1480; 5000 ];
  if Fragment_cache.total () <> 0 then bad "%d bytes after all" (Fragment_cache.total ());
  (* what a fragment is counted for is about what it takes *)
  let ratio =
    List.map
      (fun (per, n) ->
        let before = live () in
        for id = 1 to 60 do for i = 0 to per - 1 do ignore (put a ~now:300 ~id ~at:(i * n) n) done done;
        let used = live () - before and counted = Fragment_cache.held a in
        if used > counted * 11 / 10 || used < counted / 2 then
          bad "%d fragments of %d bytes to a packet take %d bytes, counted as %d" per n used counted;
        Fragment_cache.clear a;
        Printf.sprintf "%d of %d: %d%%" per n (used * 100 / counted))
      [ (1, 8); (1, 1480); (15, 8); (15, 64) ]
  in
  if Sys.getenv_opt "RATIO" <> None then print_endline (String.concat ", " ratio);
  (* all together: who has the most loses *)
  let l = List.init 9 (fun _ -> make ()) in
  let small = List.hd l in
  for id = 1 to 10 do ignore (put small ~now:1 ~id ~at:0 1480) done;
  let had = Fragment_cache.held small in
  List.iter (fun c -> for id = 1 to 500 do ignore (put c ~now:2 ~id ~at:0 1480) done) (List.tl l);
  let sum = List.fold_left (fun n c -> n + Fragment_cache.held c) 0 l in
  if sum <> Fragment_cache.total () then bad "%d bytes in all, not %d" sum (Fragment_cache.total ());
  if sum > Fragment_cache.max_total then bad "%d bytes kept in 9 caches" sum;
  if Fragment_cache.held small <> had then bad "the one with little has lost some of it";
  (* also when it is the one that comes with more *)
  for id = 11 to 20 do ignore (put small ~now:1 ~id ~at:0 1480) done;
  if Fragment_cache.held small <> 2 * had then bad "the one with little loses some of it for its next";
  if Fragment_cache.total () > Fragment_cache.max_total then bad "%d bytes kept after that" (Fragment_cache.total ());
  Fragment_cache.expire ~now:(ms 10_001);
  if Fragment_cache.held small <> 0 || Fragment_cache.total () = 0 then bad "the wrong ones go after 10 seconds";
  Fragment_cache.expire ~now:(ms 10_002);
  if Fragment_cache.total () <> 0 then bad "%d bytes after 10 seconds" (Fragment_cache.total ());
  "at most 64 packets and 256 KB wait in a cache and 1 MB in all; the oldest goes, of the cache that has the most"

let () =
  List.iter
    (fun (name, f) ->
      case ("fragments " ^ name) f;
      Fragment_cache.clear_all ())
    [ ("whole", whole); ("peaks", peaks); ("refused", refused); ("others", others); ("overlap", overlap);
      ("time", time); ("short", short); ("no copies", no_copies); ("no packets", no_packets); ("gone", gone); ("limits", limits) ];
  finish ()
