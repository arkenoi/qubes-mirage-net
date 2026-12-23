(* Receive coalescing toward client qubes (a software GRO), EXPERIMENTAL.

   Consecutive TCP segments of one connection, met in one batch of uplink
   frames, go to their client as one packet of up to 64 KB, when the
   client's netfront agreed to take such packets (feature-gso-tcpv4, which
   mirage-net-xen's backend answers with the GSO descriptor since 2.1.8):
   one netback write, one set of ring slots and one notification where
   there were dozens. The descriptor carries the segments' own size
   ([write_ipv4 ~gso_size]), so a client that forwards the packet, or cuts
   it again in its stack, gets the segments its sender sent. A Linux
   client takes them as it takes what its own GRO builds.

   The rules are Linux's tcp_gro_receive and inet_gro_receive, as far as
   the parsed packet shows them:
   - only plain data segments merge: no IP options, not a fragment, DF
     set, ACK set and no SYN, FIN, RST or URG, a payload;
   - each one continues the last (its sequence number), with the same
     acknowledgement, window, TTL and TCP options, byte for byte
     (timestamps included), and is no longer than the first; its IP id is
     the first's plus the segments before it, or the first's own, all of
     them (an atomic flow, RFC 6864);
   - a shorter one, or one with PSH, ends the packet (PSH carried over);
   - the first segment, headers included, must fit the client's MTU, the
     size it would have got without coalescing, and carry [min_mss] bytes
     or more (Linux has no such floor; see there);
   - anything else of the connection first sends what is held of it, so
     the connection's order holds.
   DF is required, and the packet sent keeps it: a hop that cannot carry
   the packet whole must cut it into segments (a mirage firewall does so
   for a client that takes no GSO frames, at its link's size), not
   fragment it, which it does to a packet without DF. Linux's GRO merges
   segments without DF too (their ids counting up); nearly every TCP
   sender sets DF, and here the cost of one would be a client getting
   its stream in IP fragments. What the parsed packet cannot show, it
   cannot compare: the IP TOS/ECN
   byte and TCP's ECE and CWR flags are not in mirage-tcpip's records, so
   the router's plain path writes them as zero already, coalesced or not.
   Checksums are checked before NAT (Verify), so only good segments get
   here; the packet sent gets a fresh one over the whole payload.

   Nothing is held past a batch. The driver hands each batch of received
   frames (at most 64) to the router before it polls again; the router
   reaches the client link without yielding; [batch] sends what is held as
   soon as the batch is done. A packet met outside a batch goes at once. *)

(* A packet built of [segments] segments: [ip] and [tcp] the first's (PSH
   the last's), [payloads] in order, [len] their total, [mss] the first's
   payload size *)
type coalesced = {
  ip : Ipv4_packet.t;
  tcp : Tcp.Tcp_packet.t;
  payloads : Cstruct.t list;
  len : int;
  mss : int;
  segments : int;
}

type send = {
  one : Fw_utils.client_link -> Nat_packet.t -> unit; (* as it came *)
  many : Fw_utils.client_link -> coalesced -> unit;
}

type flow = {
  link : Fw_utils.client_link;
  ip : Ipv4_packet.t; (* the first segment's, as translated *)
  tcp : Tcp.Tcp_packet.t; (* the first segment's *)
  mss : int; (* the first segment's payload size *)
  mutable room : int; (* payload bytes the packet can still take *)
  mutable packets : Nat_packet.t list; (* as offered, newest first *)
  mutable segments : int;
  mutable len : int;
  mutable next_seq : Tcp.Sequence.t;
  mutable psh : bool;
  mutable closed : bool; (* a short or PSH segment ended it *)
  mutable fixed_id : bool option; (* the second segment decides, with DF *)
}

type t = {
  mutable in_batch : bool;
  mutable flows : flow list; (* newest first *)
}

(* bound: at most [max_flows] flows, and in all of them no more segments
   than one batch of uplink frames (at most 64, the driver's batch), each
   one a frame the driver already holds; all sent when the batch ends *)
let max_flows = 8
let max_ipv4 = 0xffff

(* The smallest segments coalesced. A mirage firewall takes no smaller size
   from a descriptor (a peer could have its client cut a packet into
   thousands of segments) and tells its own client its link's size instead,
   1448 for segments of 200: a client that forwards the packet into a
   narrower link then finds its segments too large, drops it and asks the
   sender for smaller ones, which it was sending already. Smaller segments
   go as they came, as without Gro; a bulk sender's are rare, TCP's default
   being 536. *)
let min_mss = 536
let create () = { in_batch = false; flows = [] }
let tcp_header_size (tcp : Tcp.Tcp_packet.t) = 20 + ((Tcp.Options.lenv tcp.options + 3) land lnot 3)
let df (ip : Ipv4_packet.t) = ip.off land 0x4000 <> 0

let mergeable (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) payload =
  Cstruct.length ip.options = 0
  && ip.off land 0x3fff = 0 (* MF, fragment offset *)
  && df ip
  && tcp.ack
  && not (tcp.syn || tcp.fin || tcp.rst || tcp.urg)
  && Cstruct.length payload > 0

let same_connection f (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) =
  tcp.src_port = f.tcp.src_port
  && tcp.dst_port = f.tcp.dst_port
  && Ipaddr.V4.compare ip.src f.ip.src = 0
  && Ipaddr.V4.compare ip.dst f.ip.dst = 0

(* inet_gro_receive's flush_id: the id goes up by one a segment, or (DF
   being set) stays the first's, for the whole flow *)
let id_follows f (ip : Ipv4_packet.t) =
  let incrementing = ip.id = (f.ip.id + f.segments) land 0xffff in
  let fixed = ip.id = f.ip.id in
  match f.fixed_id with
  | None -> incrementing || fixed
  | Some true -> fixed
  | Some false -> incrementing

let continues f (ip : Ipv4_packet.t) (tcp : Tcp.Tcp_packet.t) len =
  (not f.closed)
  && Tcp.Sequence.compare tcp.sequence f.next_seq = 0
  && Tcp.Sequence.compare tcp.ack_number f.tcp.ack_number = 0
  && tcp.window = f.tcp.window
  && ip.ttl = f.ip.ttl
  && id_follows f ip
  && tcp.options = f.tcp.options
  && len <= f.mss
  && len <= f.room

(* Whether [link] takes a large packet now: a client link says no while
   large packets wait for its ring (which bounds what a client that stops
   reading can hold) *)
let takes_large (link : Fw_utils.client_link) = link#max_ipv4 >= max_ipv4

(* One packet, or, for a link that takes none now, the segments as they
   came *)
let send_flow ~(send : send) f =
  if f.segments = 1 || not (takes_large f.link) then List.iter (send.one f.link) (List.rev f.packets)
  else
    let payloads = List.rev_map (function `IPv4 (_, `TCP (_, p)) -> p | `IPv4 _ -> Cstruct.empty) f.packets in
    send.many f.link
      { ip = f.ip; tcp = { f.tcp with psh = f.psh }; payloads; len = f.len; mss = f.mss; segments = f.segments }

let drop t f = t.flows <- List.filter (fun g -> g != f) t.flows

(* [true]: [packet] is held (or merged into what is held), to be sent by
   [batch]; [false]: the caller sends it, now (after anything [offer] sent
   of its connection: such a packet must not overtake it). *)
let offer t ~send (link : Fw_utils.client_link) packet =
  if not t.in_batch then false
  else
    match packet with
    | `IPv4 (ip, `TCP (tcp, payload)) -> (
        let len = Cstruct.length payload in
        (* the link checked first, the connection's held segments next: a
           link that stops taking large packets mid-batch still gets them
           before this one *)
        let ok = mergeable ip tcp payload && takes_large link in
        match List.find_opt (fun f -> same_connection f ip tcp) t.flows with
        | Some f when ok && continues f ip tcp len ->
            if f.segments = 1 then f.fixed_id <- Some (ip.id = f.ip.id);
            (* bound: one batch's frames at most (see max_flows) *)
            f.packets <- packet :: f.packets;
            f.segments <- f.segments + 1;
            f.len <- f.len + len;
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
            (* the first segment as the client would get it alone: within
               its MTU *)
            if ok && (not tcp.psh) && len >= min_mss && 20 + tcp_header_size tcp + len <= link#mtu then begin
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
                  packets = [ packet ];
                  segments = 1;
                  len;
                  next_seq = Tcp.Sequence.add tcp.sequence (Tcp.Sequence.of_int len);
                  psh = false;
                  closed = false;
                  fixed_id = None;
                }
                :: t.flows;
              true
            end
            else false)
    | _ -> false

(* [c] into [b] (which holds at least the packet): the payloads copied
   once, straight from the frames they came in, and the TCP checksum
   computed over them there. As Nat_packet.into_cstruct writes a packet it
   does not fragment, but for the copy of the payloads into one buffer
   first, and DF, which it clears and which is kept here (see above). *)
let fill (c : coalesced) b =
  let thl = tcp_header_size c.tcp in
  if 20 + thl + c.len > Cstruct.length b then Error "buffer too small"
  else begin
    ignore
      (List.fold_left
         (fun off p ->
           Cstruct.blit p 0 b off (Cstruct.length p);
           off + Cstruct.length p)
         (20 + thl) c.payloads);
    let pseudoheader =
      Ipv4_packet.Marshal.pseudoheader ~src:c.ip.Ipv4_packet.src ~dst:c.ip.Ipv4_packet.dst ~proto:`TCP (thl + c.len)
    in
    match
      Tcp.Tcp_packet.Marshal.into_cstruct ~pseudoheader ~payload:(Cstruct.sub b (20 + thl) c.len) c.tcp
        (Cstruct.shift b 20)
    with
    | Error e -> Error e
    | Ok _ -> (
        match Ipv4_packet.Marshal.into_cstruct ~payload_len:(thl + c.len) { c.ip with Ipv4_packet.off = 0x4000 } b with
        | Ok () -> Ok (20 + thl + c.len)
        | Error e -> Error e)
  end

(* What a [send]'s [many] does with [c]: one write of the whole packet to
   [link], the segments' size in its descriptor. A packet [fill] refuses
   ([on_error] is told why) is written empty, as the plain path writes
   one it cannot marshal. The router's [many] and the native GRO test
   both send with this. *)
let write ~on_error (link : Fw_utils.client_link) (c : coalesced) =
  let size = 20 + tcp_header_size c.tcp + c.len in
  link#write_ipv4 ~gso_size:c.mss size (fun b ->
      match fill c b with
      | Ok n -> n
      | Error e ->
          on_error e;
          0)

let src = Logs.Src.create "gro" ~doc:"Coalescing towards client qubes"

module Log = (val Logs.src_log src : Logs.LOG)

(* Runs in the poll loop's [finally]: anything escaping from here would
   stop the uplink's receive loop, for every client *)
let flush ~send t =
  let flows = List.rev t.flows in
  t.flows <- [];
  List.iter
    (fun f ->
      try send_flow ~send f
      with e ->
        Log.msg (Fw_utils.level_for "gro flush") (fun m ->
            m "sending held segments failed: %s" (Printexc.to_string e)))
    flows

(* Run [poll], which hands the router a batch of uplink frames; then send
   what it left held. *)
let batch t ~send poll =
  t.in_batch <- true;
  Fun.protect poll ~finally:(fun () ->
      t.in_batch <- false;
      flush ~send t)
