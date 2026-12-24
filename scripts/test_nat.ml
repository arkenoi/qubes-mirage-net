(* netcore/my_nat.ml with the vendored mirage-nat (scripts/test-nat.sh): what
   its answers say about a packet, and that a flow keeps its port whatever
   more of its packets come. mirage-nat's [add] does not look whether it knows
   the flow: asked for one it knows, it draws ports until one is in use for
   the same server, and gives this flow the answers to that one. *)
let fails = ref 0
let ok c name = if c then Printf.printf "PASS %s\n%!" name else (incr fails; Printf.printf "FAIL %s\n%!" name)

let ip = Ipaddr.V4.of_string_exn
let uplink = ip "192.168.1.20" and server = ip "185.220.101.1"

(* two clients, all flows to one server and port *)
let client k = ip (if k = 0 then "10.137.0.50" else "10.137.0.51")

let packet ?(ttl = 64) proto ~src ~dst ~sport ~dport : Nat_packet.t =
  let ip proto = { Ipv4_packet.src; dst; id = 0; off = 0; ttl; proto; options = Cstruct.empty } in
  match proto with
  | `Tcp ->
      let zero = Tcp.Sequence.of_int32 0l in
      `IPv4 (ip 6, `TCP ({ Tcp.Tcp_packet.urg = false; ack = true; psh = false; rst = false; syn = false;
                           fin = false; window = 1; options = []; sequence = zero; ack_number = zero;
                           src_port = sport; dst_port = dport }, Cstruct.empty))
  | `Udp -> `IPv4 (ip 17, `UDP ({ Udp_packet.src_port = sport; dst_port = dport }, Cstruct.empty))
  | `Icmp ->
      `IPv4 (ip 1, `ICMP ({ Icmpv4_packet.code = 0; ty = Icmpv4_wire.Echo_request;
                            subheader = Icmpv4_packet.Id_and_seq (sport, 1) }, Cstruct.empty))

(* source, destination and the ports; an echo's id stands for both *)
let ends = function
  | `IPv4 (h, `TCP (t, _)) -> (h.Ipv4_packet.src, h.Ipv4_packet.dst, t.Tcp.Tcp_packet.src_port, t.dst_port)
  | `IPv4 (h, `UDP (u, _)) -> (h.Ipv4_packet.src, h.Ipv4_packet.dst, u.Udp_packet.src_port, u.dst_port)
  | `IPv4 (h, `ICMP ({ Icmpv4_packet.subheader = Id_and_seq (id, _); _ }, _)) ->
      (h.Ipv4_packet.src, h.Ipv4_packet.dst, id, id)
  | `IPv4 (h, `ICMP _) -> (h.Ipv4_packet.src, h.Ipv4_packet.dst, 0, 0)

let test name proto ~flows =
  let ok c fmt = Printf.ksprintf (fun s -> ok c (name ^ ": " ^ s)) fmt in
  let nat = My_nat.create ~max_entries:5000 in
  let sport k = 10000 + k and dport = 443 in
  let sent ?ttl k = packet ?ttl proto ~src:(client k) ~dst:server ~sport:(sport k) ~dport in
  let answer ?ttl port = packet ?ttl proto ~src:server ~dst:uplink ~sport:(if proto = `Icmp then port else dport) ~dport:port in
  (* the [k]th flow's port on the uplink, 0 if the packet does not go out *)
  let port = function
    | Ok p -> (match ends p with src, dst, port, _ when src = uplink && dst = server -> port | _ -> 0)
    | Error _ -> 0 in
  let add ?ttl k = My_nat.add_nat_rule_and_translate nat ~xl_host:uplink `NAT (sent ?ttl k) in
  let answered port k =
    match My_nat.translate nat ~from:Uplink (answer port) with
    | Ok p -> (match ends p with src, dst, _, d -> src = server && dst = client k && d = sport k)
    | Error _ -> false in
  let is_new = My_nat.translate nat ~from:Client (sent 0) = Error `Untranslated in
  let first = port (add 0) in
  ok (is_new && first <> 0 && port (My_nat.translate nat ~from:Client (sent 0)) = first && answered first 0)
    "a flow's first packet is untranslated; added, it and the next go out from one port, whose answers come back";
  ok (My_nat.translate nat ~from:Client (sent ~ttl:0 0) = Error `TTL_exceeded
      && My_nat.translate nat ~from:Uplink (answer ~ttl:0 first) = Error `TTL_exceeded
      && My_nat.translate nat ~from:Client (sent ~ttl:0 1) = Error `Untranslated)
    "a packet with no hop left: TTL exceeded if its flow is known, both ways; untranslated if not";
  let ports = Array.init flows (fun k -> if k = 0 then first else port (add k)) in
  let others () =
    List.length (List.filter (fun k -> answered ports.(k) k) (List.init (flows - 1) succ)) in
  let kept what again =
    let left = others () in
    ok (List.for_all (( = ) first) again && answered first 0 && left = flows - 1)
      "%s: ports it has gone out from %d, other flows that still get their answers %d of %d" what
      (List.length (List.sort_uniq compare (first :: again))) left (flows - 1) in
  kept "a flow added again 500 times" (List.init 500 (fun _ -> port (add 0)));
  let refused = List.init 500 (fun _ -> Result.is_error (add ~ttl:0 0)) in
  ok (List.for_all Fun.id refused) "added again with no hop left: refused";
  kept "after that" [ port (My_nat.translate nat ~from:Client (sent 0)) ]

let () =
  Random.init 7;
  test "TCP" `Tcp ~flows:500;
  test "UDP" `Udp ~flows:500;
  test "ICMP echo" `Icmp ~flows:40;
  exit (if !fails = 0 then 0 else 1)
