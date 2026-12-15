(* Receive coalescing toward client qubes (a software GRO), EXPERIMENTAL.

   Consecutive TCP segments of one connection, met in one batch of uplink
   frames, go to their client as one packet of up to 64 KB, when the
   client's netfront agreed to take such packets (feature-gso-tcpv4, which
   mirage-net-xen's backend answers with the GSO descriptor since 2.1.8):
   one netback write, one set of ring slots and one notification where
   there were dozens. A Linux client takes them as it takes what its own
   GRO builds.

   Only plain data segments merge: no IP options, not a fragment, ACK set
   and no SYN, FIN, RST or URG, a payload. Each one has to continue the
   last (its sequence number), with the same acknowledgement, window, TTL
   and TCP options, byte for byte (timestamps included), and be no longer
   than the first. A shorter one, or one with PSH, ends the packet (PSH
   carried over). Anything else of the connection first sends what is held
   of it, so the connection's order holds.

   Nothing is held past a batch. The driver hands each batch of received
   frames (at most 64) to the router before it polls again; the router
   reaches the client link without yielding; [batch] sends what is held as
   soon as the batch is done. A packet met outside a batch goes at once. *)

type send = Fw_utils.client_link -> Nat_packet.t -> segments:int -> unit

type flow = {
  link : Fw_utils.client_link;
  ip : Ipv4_packet.t; (* the first segment's, as translated *)
  tcp : Tcp.Tcp_packet.t; (* the first segment's *)
  mss : int; (* the first segment's payload size *)
  mutable room : int; (* payload bytes the packet can still take *)
  mutable payloads : Cstruct.t list; (* newest first *)
  mutable segments : int;
  mutable next_seq : Tcp.Sequence.t;
  mutable psh : bool;
  mutable closed : bool; (* a short or PSH segment ended it *)
}

type t = {
  mutable in_batch : bool;
  mutable flows : flow list; (* newest first, at most [max_flows] *)
}

let max_flows = 8
let max_ipv4 = 0xffff
let create () = { in_batch = false; flows = [] }
let tcp_header_size (tcp : Tcp.Tcp_packet.t) = 20 + ((Tcp.Options.lenv tcp.options + 3) land lnot 3)

let mergeable (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) payload =
  Cstruct.length ip.options = 0
  && ip.off land 0x3fff = 0 (* MF, fragment offset *)
  && tcp.ack
  && not (tcp.syn || tcp.fin || tcp.rst || tcp.urg)
  && Cstruct.length payload > 0

let same_connection f (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) =
  tcp.src_port = f.tcp.src_port
  && tcp.dst_port = f.tcp.dst_port
  && Ipaddr.V4.compare ip.src f.ip.src = 0
  && Ipaddr.V4.compare ip.dst f.ip.dst = 0

let continues f (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) len =
  (not f.closed)
  && Tcp.Sequence.compare tcp.sequence f.next_seq = 0
  && Tcp.Sequence.compare tcp.ack_number f.tcp.ack_number = 0
  && tcp.window = f.tcp.window
  && ip.ttl = f.ip.ttl
  && tcp.options = f.tcp.options
  && len <= f.mss
  && len <= f.room

let send_flow ~(send : send) f =
  let payload = match f.payloads with [ p ] -> p | l -> Cstruct.concat (List.rev l) in
  send f.link (`IPv4 (f.ip, `TCP ({ f.tcp with psh = f.psh }, payload))) ~segments:f.segments

let drop t f = t.flows <- List.filter (fun g -> g != f) t.flows

(* [true]: [packet] is held (or merged into what is held), to be sent by
   [batch]; [false]: the caller sends it, now (after anything [offer] sent
   of its connection: such a packet must not overtake it). *)
let offer t ~send (link : Fw_utils.client_link) packet =
  if (not t.in_batch) || link#max_ipv4 < max_ipv4 then false
  else
    match packet with
    | `IPv4 (ip, `TCP (tcp, payload)) -> (
        let len = Cstruct.length payload in
        let ok = mergeable ip tcp payload in
        match List.find_opt (fun f -> same_connection f ip tcp) t.flows with
        | Some f when ok && continues f ip tcp len ->
            f.payloads <- payload :: f.payloads;
            f.segments <- f.segments + 1;
            f.next_seq <- Tcp.Sequence.add f.next_seq (Tcp.Sequence.of_int len);
            f.room <- f.room - len;
            f.psh <- tcp.psh;
            if tcp.psh || len < f.mss then f.closed <- true;
            true
        | held ->
            Option.iter
              (fun f ->
                drop t f;
                send_flow ~send f)
              held;
            if ok && not tcp.psh then begin
              (if List.length t.flows >= max_flows then
                 match List.rev t.flows with
                 | oldest :: _ ->
                     drop t oldest;
                     send_flow ~send oldest
                 | [] -> ());
              let room = min link#max_ipv4 max_ipv4 - 20 - tcp_header_size tcp - len in
              t.flows <-
                {
                  link;
                  ip;
                  tcp;
                  mss = len;
                  room;
                  payloads = [ payload ];
                  segments = 1;
                  next_seq = Tcp.Sequence.add tcp.sequence (Tcp.Sequence.of_int len);
                  psh = false;
                  closed = false;
                }
                :: t.flows;
              true
            end
            else false)
    | _ -> false

let flush ~send t =
  let flows = List.rev t.flows in
  t.flows <- [];
  List.iter (send_flow ~send) flows

(* Run [poll], which hands the router a batch of uplink frames; then send
   what it left held. *)
let batch t ~send poll =
  t.in_batch <- true;
  Fun.protect poll ~finally:(fun () ->
      t.in_batch <- false;
      flush ~send t)
