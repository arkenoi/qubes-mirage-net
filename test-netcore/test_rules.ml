(* What the rules of a qube decide, from the keys dom0 writes in QubesDB to the
   verdict on a packet. The answers are those of Qubes' own agent
   (prepare_rules in qubesagent/firewall.py), except where a table says so. *)
open World

let client_ip = ip4 "10.137.0.20"
let root = "/qubes-firewall/10.137.0.20"

(* the names there are; the others do not resolve *)
let dns_client name =
  Lwt.return
    (match Domain_name.to_string name with
     | "www.example" -> Ok (300l, Ipaddr.V4.Set.of_list [ ip4 "192.0.2.1"; ip4 "192.0.2.2" ])
     | _ -> Error (`Msg "no such name"))

let rules_of keys =
  let module DB = Map.Make (String) in
  Rules.of_qubesdb ~root (DB.to_seq (DB.of_seq (List.to_seq keys)))

let accept = true
let drop = false

let decide rules (dst, transport_header) =
  let link =
    object
      method my_mac = mac_n 0xffff
      method other_mac = mac_n 1
      method my_ip = client_gw
      method other_ip = client_ip
      method log_header = "test"
      method get_rules = rules
      method mtu = 1500
      method max_ipv4 = 1500
      method writev _ _ = Lwt.return_unit
      method write_ipv4 ~gso_size:_ _ _ = Lwt.return_unit
    end
  in
  let dst = ip4 dst in
  let proto = match transport_header with `TCP _ -> 6 | `UDP _ -> 17 | `ICMP _ -> 1 in
  let packet =
    { Packet.ipv4_header =
        { Ipv4_packet.src = client_ip; dst; id = 0; off = 0; ttl = 64; proto; options = Cstruct.empty };
      transport_header; transport_payload = Cstruct.empty;
      src = `Client (link : Fw_utils.client_link); dst = `External (Ipaddr.V4 dst) }
  in
  match Lwt.poll (Rules.from_client dns_client vdns packet) with
  | Some (`Drop _) -> drop
  | Some (`NAT | `Accept | `NAT_to _) -> accept
  | None -> failwith "the rules wait"

let tcp dst dst_port =
  dst, `TCP { Tcp.Tcp_packet.urg = false; ack = false; psh = false; rst = false; syn = true;
              fin = false; window = 1; options = []; sequence = Tcp.Sequence.of_int32 0l;
              ack_number = Tcp.Sequence.of_int32 0l; src_port = 40000; dst_port }
let udp dst dst_port = dst, `UDP { Udp_packet.src_port = 40000; dst_port }
let icmp dst ty = dst, `ICMP { Icmpv4_packet.code = 0; ty; subheader = Icmpv4_packet.Id_and_seq (1, 1) }

(* [keys]: below the qube's directory; [cases]: what the packet is, itself, the answer *)
let table name keys cases =
  case name (fun () ->
      let rules = rules_of (List.map (fun (k, v) -> (root ^ k, v)) keys) in
      List.iter
        (fun (what, packet, expected) ->
          if decide rules packet <> expected then
            bad "%s: %s is %s" name what (if expected then "dropped" else "accepted"))
        cases;
      String.concat ", "
        (List.map (fun (what, _, expected) -> what ^ if expected then " accepted" else " dropped") cases))

(* rules with the numbers 0000, 0001, ... *)
let numbered texts = List.mapi (fun n text -> (Printf.sprintf "/%04d" n, text)) texts
let policy = ("/policy", "drop")

let web = tcp "203.0.113.7" 443
let ping = icmp "203.0.113.7" Icmpv4_wire.Echo_request

let () =
  let none = [ "TCP", web, drop; "a ping", ping, drop ] in
  let any = [ "TCP", web, accept; "a ping", ping, accept ] in

  table "no rules" [] none;
  table "only the policy" [ policy ] none;
  table "accept" (policy :: numbered [ "action=accept" ]) any;
  table "the first that matches decides"
    (policy :: numbered [ "action=drop proto=icmp"; "action=accept"; "action=drop" ])
    [ "TCP", web, accept; "a ping", ping, drop ];

  (* specialtarget=dns *)
  let first, second, other = "10.139.1.1", "10.139.1.2", "203.0.113.53" in
  table "specialtarget=dns" (numbered [ "action=accept specialtarget=dns" ])
    [ "UDP to the first server", udp first 53, accept;
      "TCP to the first server", tcp first 53, accept;
      "UDP to the second server", udp second 53, accept;
      "another port of a server", udp first 5353, drop;
      "a ping to a server", icmp first Icmpv4_wire.Echo_request, drop;
      "UDP to another server", udp other 53, drop;
      "TCP to another server", tcp other 53, drop ];
  let udp_dns =
    [ "UDP to a server", udp first 53, accept;
      "TCP to a server", tcp first 53, drop;
      "another port of a server", udp first 4500, drop;
      "UDP to another server", udp other 53, drop;
      "UDP to anywhere", udp other 4500, drop ] in
  table "specialtarget=dns, UDP" (numbered [ "action=accept proto=udp specialtarget=dns" ]) udp_dns;
  table "specialtarget=dns, UDP, port 53"
    (numbered [ "action=accept proto=udp specialtarget=dns dstports=53-53" ]) udp_dns;
  table "specialtarget=dns, TCP" (numbered [ "action=accept proto=tcp specialtarget=dns" ])
    [ "TCP to a server", tcp second 53, accept;
      "UDP to a server", udp second 53, drop;
      "another port of a server", tcp second 443, drop;
      "TCP to anywhere", web, drop ];
  table "specialtarget=dns, other ports"
    (numbered [ "action=accept proto=udp specialtarget=dns dstports=1-1000" ])
    [ "UDP to a server", udp first 53, drop; "UDP to another server", udp other 53, drop ];
  table "drop specialtarget=dns"
    (numbered [ "action=drop proto=udp specialtarget=dns"; "action=accept" ])
    [ "UDP to a server", udp first 53, drop;
      "TCP to a server", tcp first 53, accept;
      "UDP to another server", udp other 53, accept;
      "UDP to anywhere", udp other 4500, accept ];
  table "specialtarget=dns, ICMP: the rules are refused"
    (numbered [ "action=accept"; "action=accept proto=icmp specialtarget=dns" ]) none;

  (* addresses *)
  table "dst4" (numbered [ "action=accept dst4=198.51.100.0/25" ])
    [ "the first address", tcp "198.51.100.0" 80, accept;
      "the last address", udp "198.51.100.127" 80, accept;
      "a ping to one", icmp "198.51.100.5" Icmpv4_wire.Echo_request, accept;
      "the next address", tcp "198.51.100.128" 80, drop ];
  table "dst4, one address" (numbered [ "action=accept dst4=198.51.100.9/32 proto=tcp" ])
    [ "TCP to it", tcp "198.51.100.9" 80, accept;
      "UDP to it", udp "198.51.100.9" 80, drop;
      "its neighbour", tcp "198.51.100.8" 80, drop ];
  table "dst4, everything" (numbered [ "action=accept dst4=0.0.0.0/0" ]) any;
  (* dom0 leaves these out of the rules for an IPv4 address *)
  table "dst6: the rules are refused" (numbered [ "action=accept"; "action=accept dst6=2001:db8::/32" ]) none;
  table "dst6, all of them" (numbered [ "action=accept dst6=::/0" ]) none;

  (* ports *)
  table "dstports" (numbered [ "action=accept proto=tcp dstports=1000-2000" ])
    [ "the port before", tcp "203.0.113.7" 999, drop;
      "the first port", tcp "203.0.113.7" 1000, accept;
      "the last port", tcp "203.0.113.7" 2000, accept;
      "the port after", tcp "203.0.113.7" 2001, drop;
      "UDP", udp "203.0.113.7" 1500, drop ];
  table "dstports, one port" (numbered [ "action=accept proto=udp dstports=123-123" ])
    [ "it", udp "203.0.113.7" 123, accept;
      "the port before", udp "203.0.113.7" 122, drop;
      "TCP", tcp "203.0.113.7" 123, drop ];
  table "dstports, the last" (numbered [ "action=accept proto=tcp dstports=65535-65535" ])
    [ "it", tcp "203.0.113.7" 65535, accept; "another", web, drop ];
  table "dstports, the wrong way round: the rules are refused"
    (numbered [ "action=accept"; "action=drop proto=tcp dstports=2000-1000" ]) none;
  (* dom0 writes these only with proto=; the agent would take TCP and UDP *)
  table "dstports without a protocol: the rules are refused"
    (numbered [ "action=accept"; "action=drop dstports=80-80" ]) none;

  (* ICMP *)
  table "proto=icmp" (numbered [ "action=accept proto=icmp" ])
    [ "a ping", ping, accept;
      "an answer", icmp "203.0.113.7" Icmpv4_wire.Echo_reply, accept;
      "TCP", web, drop ];
  table "icmptype=8" (numbered [ "action=accept proto=icmp icmptype=8" ])
    [ "a ping", ping, accept;
      "an answer", icmp "203.0.113.7" Icmpv4_wire.Echo_reply, drop;
      "TCP", web, drop ];
  table "icmptype=0" (numbered [ "action=accept proto=icmp icmptype=0" ])
    [ "a ping", ping, drop; "an answer", icmp "203.0.113.7" Icmpv4_wire.Echo_reply, accept ];

  (* names *)
  table "dsthost" (numbered [ "action=accept dsthost=www.example proto=tcp dstports=443-443" ])
    [ "its first address", tcp "192.0.2.1" 443, accept;
      "its second address", tcp "192.0.2.2" 443, accept;
      "another port", tcp "192.0.2.1" 80, drop;
      "another address", tcp "192.0.2.3" 443, drop ];
  table "drop dsthost" (numbered [ "action=drop dsthost=www.example"; "action=accept" ])
    [ "its first address", tcp "192.0.2.1" 443, drop;
      "its second address", tcp "192.0.2.2" 443, drop;
      "another address", tcp "192.0.2.3" 443, accept ];
  (* the agent refuses all rules then; here it is only what the rule is about *)
  table "accept a name that does not resolve"
    (numbered [ "action=accept dsthost=gone.example"; "action=accept proto=icmp" ])
    [ "TCP", web, drop; "a ping, which the next rule accepts,", ping, accept ];
  table "drop a name that does not resolve"
    (numbered [ "action=accept dst4=198.51.100.0/24"; "action=drop dsthost=gone.example proto=tcp"; "action=accept" ])
    [ "TCP", web, drop;
      "TCP that an earlier rule accepts", tcp "198.51.100.7" 443, accept;
      "a ping, which the rule is not about,", ping, accept ];
  (* dom0 writes an address as dst4= or dst6= *)
  table "dsthost, an address: the rules are refused"
    (numbered [ "action=accept"; "action=drop dsthost=203.0.113.7" ]) none;

  (* which keys are read *)
  table "a gap in the numbers"
    [ policy; "/0000", "action=accept proto=icmp"; "/0002", "action=drop proto=tcp dstports=25-25";
      "/0010", "action=accept proto=tcp" ]
    [ "what the rule before it accepts", ping, accept;
      "what the last rule accepts", web, accept;
      "what the rule between drops", tcp "203.0.113.7" 25, drop;
      "what none accepts", udp "203.0.113.7" 25, drop ];
  table "the first number is missing"
    [ policy; "/0001", "action=drop proto=icmp"; "/0002", "action=accept" ]
    [ "TCP", web, accept; "a ping", ping, drop ];
  table "a rule nobody understands: the rules are refused"
    (numbered [ "action=accept"; "action=accept colour=blue" ]) none;
  table "one after a gap" [ "/0000", "action=accept"; "/0005", "action=reject" ] none;
  table "an unknown key: the rules are refused"
    [ policy; "/0000", "action=accept"; "/00001", "action=accept" ] none;
  table "the rules of another qube"
    [ policy; "0/0000", "action=accept"; "/0001", "action=accept proto=icmp"; "", "" ]
    [ "TCP", web, drop; "a ping", ping, accept ];
  finish ()
