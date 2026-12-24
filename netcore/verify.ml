(* Checksum-verifying replacement for mirage-nat's Nat_packet.of_ipv4_packet.

   mirage-nat parses headers without checking any checksum and re-serialises
   forwarded packets with freshly computed ones, so a packet corrupted on the
   way (or forged with a broken checksum) would leave this netvm "repaired":
   valid checksums over damaged data, which the endpoint can no longer
   detect. A router that rewrites headers must verify before it rewrites. So
   every IPv4 header checksum is checked on arrival, and the TCP, UDP and
   ICMP checksums over the reassembled datagram, before NAT.

   [of_ipv4_packet] is adapted from mirage-nat 3.0.2's
   Nat_packet.of_ipv4_packet (Copyright (c) 2015, Mindy Preston
   <meetup@yomimono.org>; ISC licence, see LICENSE.mirage-nat.md). The
   checks, and the rest of this file, are new. *)

let src = Logs.Src.create "verify" ~doc:"Packet checksum verification"

module Log = (val Logs.src_log src : Logs.LOG)

let fold s =
  let s = ref s in
  while !s > 0xffff do
    s := (!s land 0xffff) + (!s lsr 16)
  done;
  !s

(* RFC 1071 one's-complement sum of [buf], folded to 16 bits. *)
let sum ?(init = 0) buf =
  let len = Cstruct.length buf in
  let acc = ref init in
  let i = ref 0 in
  while !i + 1 < len do
    acc := !acc + Cstruct.BE.get_uint16 buf !i;
    i := !i + 2
  done;
  if len land 1 = 1 then acc := !acc + (Cstruct.get_uint8 buf (len - 1) lsl 8);
  fold !acc

let ipv4_header_ok packet =
  Cstruct.length packet >= 20
  &&
  let ihl = (Cstruct.get_uint8 packet 0 land 0x0f) * 4 in
  ihl >= 20 && ihl <= Cstruct.length packet && sum (Cstruct.sub packet 0 ihl) = 0xffff

let pseudo_header (ip : Ipv4_packet.t) ~proto ~len =
  let a = Ipaddr.V4.to_int32 ip.src and b = Ipaddr.V4.to_int32 ip.dst in
  let hi x = Int32.(to_int (shift_right_logical x 16)) land 0xffff in
  let lo x = Int32.to_int x land 0xffff in
  hi a + lo a + hi b + lo b + proto + len

(* Offloaded checksums. A sender that leaves its TCP and UDP checksums to
   the NIC (Linux with TX checksum offload, which a Qubes client's netfront
   has by default) puts only the folded pseudo-header sum in the field and
   flags the frame for the netback to finish (NETTXF_csum_blank). The
   vendored backend drops that flag, so with [sender_offload] (packets from
   clients: the other end of shared memory, not of a wire) that exact value
   is taken as a checksum left to us; mirage-nat writes a full one into the
   forwarded copy. Never for the uplink, where it is just a wrong checksum. *)
let offloaded = ref 0

(* [transport] is the whole (reassembled) transport segment. *)
let transport_ok ~sender_offload (ip : Ipv4_packet.t) transport =
  let len = Cstruct.length transport in
  (* With [sender_offload], the one-word test first: a client's offloaded
     segment fails the full sum, so summing it first cost a pass over the
     whole payload for nothing (2026-12-15 audit, router-8). Either order
     accepts the same packets. *)
  let ok ~proto ~field =
    let init = pseudo_header ip ~proto ~len in
    (sender_offload
     && Cstruct.BE.get_uint16 transport field = fold init
     && (incr offloaded; true))
    || sum ~init transport = 0xffff
  in
  match ip.proto with
  | 6 -> len >= 20 && ok ~proto:6 ~field:16
  | 17 ->
      len >= 8
      && (Cstruct.BE.get_uint16 transport 6 = 0 (* sender did not checksum *) || ok ~proto:17 ~field:6)
  | 1 -> len >= 8 && sum transport = 0xffff
  | _ -> true

type error = [ `Bad_ip_checksum | `Bad_transport_checksum | `Parse of string ]

let pp_error ppf = function
  | `Bad_ip_checksum -> Fmt.string ppf "bad IPv4 header checksum"
  | `Bad_transport_checksum -> Fmt.string ppf "bad TCP/UDP/ICMP checksum"
  | `Parse s -> Fmt.pf ppf "unparseable: %s" s

(* Packets from the uplink whose TCP or UDP checksum the NIC checked and
   found right ([nic_l4_ok]), not reassembled: the software check is
   skipped, the one that reads the whole payload. The IPv4 header is still
   checked here; a NIC error or no verdict leaves it all to the software. *)
let nic_checked = ref 0

(* [transport] is all that [ip] carries *)
let of_transport ~sender_offload ~nic_l4_ok (ip : Ipv4_packet.t) transport : (Nat_packet.t option, error) result =
  if
    not
      ((nic_l4_ok && (ip.proto = 6 || ip.proto = 17) && (incr nic_checked; true))
      || transport_ok ~sender_offload ip transport)
  then Error `Bad_transport_checksum
  else
    match Ipv4_packet.Unmarshal.int_to_protocol ip.proto with
    | Some `TCP -> (
        match Tcp.Tcp_packet.Unmarshal.of_cstruct transport with
        | Error e -> Error (`Parse ("TCP: " ^ e))
        | Ok (tcp, payload) -> Ok (Some (`IPv4 (ip, `TCP (tcp, payload)))))
    | Some `UDP -> (
        match Udp_packet.Unmarshal.of_cstruct transport with
        | Error e -> Error (`Parse ("UDP: " ^ e))
        | Ok (udp, payload) -> Ok (Some (`IPv4 (ip, `UDP (udp, payload)))))
    | Some `ICMP -> (
        match Icmpv4_packet.Unmarshal.of_cstruct transport with
        | Error e -> Error (`Parse ("ICMP: " ^ e))
        | Ok (header, payload) -> Ok (Some (`IPv4 (ip, `ICMP (header, payload)))))
    | None -> Error (`Parse (Fmt.str "IP protocol %d not forwarded" ip.proto))

(* As Nat_packet.of_ipv4_packet, plus the checks. Fragments are reassembled
   first (their individual checksums cover nothing at layer 4), in
   [fragments], the sender's Fragment_cache: Ok None is a fragment that
   completes nothing. A packet that is whole does not go there. *)
let of_ipv4_packet ?(sender_offload = false) ?(nic_l4_ok = false) fragments ~now packet :
    (Nat_packet.t option, error) result =
  if not (ipv4_header_ok packet) then Error `Bad_ip_checksum
  else
    match Ipv4_packet.Unmarshal.of_cstruct packet with
    | Error e -> Error (`Parse e)
    | Ok (ip, payload) when ip.off land 0x3fff = 0 -> of_transport ~sender_offload ~nic_l4_ok ip payload
    | Ok (ip, payload) -> (
        match Fragment_cache.add fragments ~now ip payload with
        | None -> Ok None
        | Some (ip, transport) ->
            (* the first fragment may have had more IP options than the last *)
            if Ipv4_wire.sizeof_ipv4 + Cstruct.length ip.options + Cstruct.length transport > 0xffff then
              Error (`Parse "reassembled datagram longer than 65535 bytes")
            else of_transport ~sender_offload ~nic_l4_ok:false ip transport)
