(* Packets as the tests write and read them: strings, and code of their own,
   so that the router's is not checked with itself. *)

let set16 b o v = Bytes.set_uint16_be b o (v land 0xffff)
let be16 s o = String.get_uint16_be s o
let ip4 = Ipaddr.V4.of_string_exn

(* ones' complement sum of [len] bytes at [o] *)
let sum16 ?(init = 0) s o len =
  let n = ref init in
  for i = 0 to (len / 2) - 1 do n := !n + be16 s (o + (2 * i)) done;
  if len land 1 = 1 then n := !n + (Char.code s.[o + len - 1] lsl 8);
  while !n > 0xffff do n := (!n land 0xffff) + (!n lsr 16) done;
  !n

let checksum ?init s = lnot (sum16 ?init s 0 (String.length s)) land 0xffff

let pseudo ~src ~dst ~proto len =
  let a = Ipaddr.V4.to_octets src ^ Ipaddr.V4.to_octets dst in
  sum16 ~init:(proto + len) a 0 8

(* An IPv4 packet, or a fragment, [at] bytes into the packet it is of *)
let ipv4 ?(id = 1) ?(ttl = 64) ?(df = false) ?(more = false) ?(at = 0) ?(options = "") ~src ~dst ~proto payload =
  let h = 20 + String.length options in
  let b = Bytes.make h '\000' in
  Bytes.set_uint8 b 0 (0x40 lor (h / 4));
  set16 b 2 (h + String.length payload);
  set16 b 4 id;
  set16 b 6 ((if df then 0x4000 else 0) lor (if more then 0x2000 else 0) lor (at / 8));
  Bytes.set_uint8 b 8 ttl;
  Bytes.set_uint8 b 9 proto;
  Bytes.blit_string (Ipaddr.V4.to_octets src) 0 b 12 4;
  Bytes.blit_string (Ipaddr.V4.to_octets dst) 0 b 16 4;
  Bytes.blit_string options 0 b 20 (h - 20);
  set16 b 10 (checksum (Bytes.to_string b));
  Bytes.to_string b ^ payload

(* a transport header [h] with the checksum at [o] *)
let summed ~src ~dst ~proto ~o h payload =
  let s = Bytes.unsafe_to_string h ^ payload in
  let b = Bytes.of_string s in
  let init = if proto = 1 then 0 else pseudo ~src ~dst ~proto (String.length s) in
  set16 b o (match checksum ~init s with 0 when proto = 17 -> 0xffff | c -> c);
  Bytes.to_string b

let udp ~src ~dst ~sport ~dport payload =
  let h = Bytes.make 8 '\000' in
  set16 h 0 sport; set16 h 2 dport; set16 h 4 (8 + String.length payload);
  summed ~src ~dst ~proto:17 ~o:6 h payload

let syn = 0x02 and ack = 0x10 and rst = 0x04 and fin = 0x01

let tcp ?(seq = 1) ?(ackno = 0) ?(flags = ack) ~src ~dst ~sport ~dport payload =
  let h = Bytes.make 20 '\000' in
  set16 h 0 sport; set16 h 2 dport;
  Bytes.set_int32_be h 4 (Int32.of_int seq); Bytes.set_int32_be h 8 (Int32.of_int ackno);
  Bytes.set_uint8 h 12 0x50; Bytes.set_uint8 h 13 flags; set16 h 14 0xffff;
  summed ~src ~dst ~proto:6 ~o:16 h payload

let icmp ~typ ?(code = 0) ?(word1 = 0) ?(word2 = 0) payload =
  let h = Bytes.make 8 '\000' in
  Bytes.set_uint8 h 0 typ; Bytes.set_uint8 h 1 code; set16 h 4 word1; set16 h 6 word2;
  summed ~src:Ipaddr.V4.any ~dst:Ipaddr.V4.any ~proto:1 ~o:2 h payload

let ethernet ~dst ~src typ payload =
  let t = Bytes.create 2 in
  set16 t 0 typ;
  Macaddr.to_octets dst ^ Macaddr.to_octets src ^ Bytes.to_string t ^ payload

(* op 1 asks who has [tpa], 2 answers *)
let arp ~op ~sha ~spa ~tha ~tpa =
  let b = Bytes.make 8 '\000' in
  set16 b 0 1; set16 b 2 0x0800; Bytes.set_uint8 b 4 6; Bytes.set_uint8 b 5 4; set16 b 6 op;
  Bytes.to_string b ^ Macaddr.to_octets sha ^ Ipaddr.V4.to_octets spa ^ Macaddr.to_octets tha ^ Ipaddr.V4.to_octets tpa

(* What a received packet says *)
type ip = { src : Ipaddr.V4.t; dst : Ipaddr.V4.t; proto : int; id : int; off : int; ttl : int; body : string }

let parse_ip s =
  let addr o = Ipaddr.V4.of_octets_exn (String.sub s o 4) in
  let h = (Char.code s.[0] land 15) * 4 and len = be16 s 2 in
  if sum16 s 0 h <> 0xffff then failwith "a packet with a wrong header checksum";
  { src = addr 12; dst = addr 16; proto = Char.code s.[9]; id = be16 s 4; off = be16 s 6; ttl = Char.code s.[8];
    body = String.sub s h (len - h) }

(* the checksum of a whole TCP, UDP or ICMP packet is right *)
let right p =
  let n = String.length p.body in
  sum16 ~init:(if p.proto = 1 then 0 else pseudo ~src:p.src ~dst:p.dst ~proto:p.proto n) p.body 0 n = 0xffff

(* The packet that these are, in the order they came: one, or its fragments *)
let reassembled l =
  match List.map parse_ip l with
  | [] -> None
  | p :: _ as l ->
      let at p = (p.off land 0x1fff) * 8 in
      let l' = List.sort (fun a b -> compare (at a) (at b)) l in
      let rec join n = function
        | [ q ] when at q = n && q.off land 0x2000 = 0 -> Some [ q.body ]
        | q :: r when at q = n && q.off land 0x2000 <> 0 && q.id = p.id ->
            Option.map (List.cons q.body) (join (n + String.length q.body) r)
        | _ -> None
      in
      Option.map (fun parts -> { p with off = 0; body = String.concat "" parts }) (join 0 l')
