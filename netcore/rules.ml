(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md. *)

(** This module applies firewall rules from QubesDB. *)

open Packet
open Lwt.Infix
module Q = Pf_qubes.Parse_qubes

let src = Logs.Src.create "rules" ~doc:"Firewall rules"

module Log = (val Logs.src_log src : Logs.LOG)

let dns_port = 53

(* What a qube's rules are if they cannot be understood *)
let deny_all =
  [
    {
      Q.action = Q.Drop;
      proto = None;
      specialtarget = None;
      dst = `any;
      dstports = None;
      icmp_type = None;
      number = 0;
    };
  ]

(* The rules of a qube, from its keys in QubesDB below [root], in the order of
   the keys. dom0 numbers the rules and leaves out what does not count here: a
   rule for an IPv6 address, one that has expired. So the numbers have gaps, and
   all that are there are read. What cannot be understood ends in deny-all. The
   same as Qubes' own agent does (qubesagent/firewall.py). *)
let of_qubesdb ~root (keys : (string * string) Seq.t) =
  let root = root ^ "/" in
  let is_digit c = c >= '0' && c <= '9' in
  let parse number rule =
    let n = int_of_string number in
    Log.debug (fun f -> f "rule %d: %s" n rule);
    match Q.parse_qubes ~number:n rule with
    | Error e -> Error (Fmt.str "rule %d: %s" n e)
    | Ok { proto = Some `icmp; specialtarget = Some `dns; _ } ->
        (* dom0 lets it be written, nftables would refuse it *)
        Error (Fmt.str "rule %d: no DNS server is asked by ICMP" n)
    | Ok { dst = `hosts (Ipaddr.V6 _); _ } ->
        Error (Fmt.str "rule %d: an IPv6 address for a qube's IPv4 packets" n)
    | Ok rule -> Ok rule
  in
  let read l (key, value) =
    match l with
    | Error _ -> l
    | Ok _ when not (String.starts_with ~prefix:root key) -> l
    | Ok rules -> (
        let n = String.length root in
        match String.sub key n (String.length key - n) with
        | "policy" -> l (* what no rule matches: dom0 knows no other than drop *)
        | number when String.length number = 4 && String.for_all is_digit number
          ->
            Result.map (fun rule -> rule :: rules) (parse number value)
        | other -> Error (Fmt.str "%S is not the number of a rule" other))
  in
  match Seq.fold_left read (Ok []) keys with
  | Ok rules -> List.rev rules
  | Error e ->
      Log.warn (fun f ->
          f "%s: defaulting to deny-all because of a rule that is not understood (%s)"
            root e);
      deny_all

module Classifier = struct
  let matches_port dstports (port : int) =
    match dstports with
    | None -> true
    | Some (Q.Range_inclusive (min, max)) -> min <= port && port <= max

  (* specialtarget=dns: the DNS servers the qubes are given, at port 53. With any
     other dstports= there is nothing it could match (Qubes' own agent makes no
     nftables rule of it). *)
  let matches_target rule dns_servers packet =
    match (rule.Q.specialtarget, rule.Q.dstports) with
    | None, _ -> true
    | Some `dns, (None | Some (Q.Range_inclusive (53, 53))) -> (
        List.mem packet.ipv4_header.Ipv4_packet.dst dns_servers
        &&
        match packet.transport_header with
        | `TCP header -> header.Tcp.Tcp_packet.dst_port = dns_port
        | `UDP header -> header.Udp_packet.dst_port = dns_port
        | `ICMP _ -> false)
    | Some `dns, Some _ -> false

  let matches_proto rule packet =
    match rule.Q.proto with
    | None -> true
    | Some rule_proto -> (
        match (rule_proto, packet.transport_header) with
        | `tcp, `TCP header ->
            matches_port rule.Q.dstports header.Tcp.Tcp_packet.dst_port
        | `udp, `UDP header ->
            matches_port rule.Q.dstports header.Udp_packet.dst_port
        | `icmp, `ICMP header -> (
            match rule.Q.icmp_type with
            | None -> true
            | Some rule_icmp_type ->
                0
                = compare rule_icmp_type
                  @@ Icmpv4_wire.ty_to_int header.Icmpv4_packet.ty)
        | _, _ -> false)

  let unresolved = ref 0

  let matches_dest dns_client rule packet =
    let ip = packet.ipv4_header.Ipv4_packet.dst in
    match rule.Q.dst with
    | `any -> Lwt.return @@ `Match rule
    | `hosts subnet ->
        Lwt.return
        @@
        if Ipaddr.Prefix.mem Ipaddr.(V4 ip) subnet then `Match rule
        else `No_match
    | `dnsname name -> (
        Log.debug (fun f -> f "Resolving %a" Domain_name.pp name);
        dns_client name >|= function
        | Ok (_ttl, found_ips) ->
            if Ipaddr.V4.Set.mem ip found_ips then `Match rule else `No_match
        | Error (`Msg m) ->
            (* Nobody knows whether this packet is one the rule is about. What
               it was to stop must not get out by a later rule, so a rule that
               drops matches then, and one that accepts does not. *)
            let result, so =
              match rule.Q.action with
              | Q.Drop -> (`Match rule, "dropping what it may be about")
              | Q.Accept -> (`No_match, "ignoring the rule")
            in
            unresolved := !unresolved + 1;
            if !unresolved land 1023 = 1 then
              Log.warn (fun f ->
                  f "Could not resolve the name in rule %a: %s (%S) (%d so far)" Q.pp_rule rule so m !unresolved);
            result)
end

let find_first_match dns_client dns_servers packet acc rule =
  match acc with
  | `No_match ->
      if
        Classifier.matches_target rule dns_servers packet
        && Classifier.matches_proto rule packet
      then
        Classifier.matches_dest dns_client rule packet
      else Lwt.return `No_match
  | q -> Lwt.return q

(* Does the packet match our rules? *)
let classify_client_packet dns_client dns_servers
    (packet : ([ `Client of Fw_utils.client_link ], _) Packet.t) =
  let (`Client client_link) = packet.src in
  let rules = client_link#get_rules in
  Lwt_list.fold_left_s
    (find_first_match dns_client dns_servers packet)
    `No_match rules
  >|= function
  | `No_match -> `Drop "No matching rule; assuming default drop"
  | `Match { Q.action = Q.Accept; _ } -> `Accept
  | `Match ({ Q.action = Q.Drop; _ } as rule) ->
      `Drop
        (Format.asprintf "rule number %a explicitly drops this packet" Q.pp_rule
           rule)

let translate_accepted_packets dns_client dns_servers packet =
  classify_client_packet dns_client dns_servers packet >|= function
  | `Accept -> `NAT
  | `Drop s -> `Drop s

(** Packets from the private interface that don't match any NAT table entry are
    being checked against the fw rules here *)
let from_client dns_client dns_servers
    (packet : ([ `Client of Fw_utils.client_link ], _) Packet.t) :
    Packet.action Lwt.t =
  match packet with
  | { dst = `External _; _ } | { dst = `NetVM; _ } ->
      translate_accepted_packets dns_client dns_servers packet
  | { dst = `Firewall; _ } ->
      Lwt.return @@ `Drop "packet addressed to firewall itself"
  | { dst = `Client _; _ } ->
      classify_client_packet dns_client dns_servers packet
  | _ -> Lwt.return @@ `Drop "could not classify packet"

(** Packets from the outside world that don't match any NAT table entry are
    being dropped by default *)
let from_netvm (_packet : ([ `NetVM | `External of _ ], _) Packet.t) :
    Packet.action Lwt.t =
  Lwt.return @@ `Drop "drop by default"
