(* New for qubes-mirage-net (scripts/test-gro.sh): the router's software GRO
   towards client qubes (netcore/gro.ml, as the router wires it) and the
   vendored netback's writes to a client, built natively with
   test-netback's stand-ins for mirage-xen and io-page, and the test
   playing the client's netfront on its receive ring (Rx_peer).

   Streams of TCP segments, as they arrive from the uplink after NAT, go
   through Gro in batches of up to 64 (the driver's batch) and through the
   netback, as the router sends them; the client reads what reaches its
   ring. A client that takes GSO frames (feature-gso-tcpv4) cuts each GSO
   frame again at the descriptor's gso_size, as Linux's stack does: what
   it gets must be the segments the router's plain path would have
   written, byte for byte, but for DF (which the plain path clears and a
   coalesced packet keeps) and the IP checksum with it, and, for a sender
   with a fixed id, the id (a packet cut again numbers its segments from
   the first). A mirage firewall cuts a large packet for a client of its
   own that takes no GSO frames at that link's size whatever the
   descriptor says, and only with DF (without, it fragments it): played
   too, it must get each connection's bytes, in order, with no fragment.
   A client that does not take GSO frames gets exactly the plain path's
   frames. Every frame's IP and TCP checksums are checked.

   Then the cost of each stream with GRO off and on: frames written to
   the client, ring slots, grant copy operations and hypercalls, events to
   the client, bytes allocated, and time, per MB of payload. *)
open Lwt.Infix
module B = Netif.Make (Fake_conf)

let passed = ref 0
let failed = ref 0

let check ok what detail =
  if ok then incr passed else incr failed;
  Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") what detail

(* The clients' grant numbers; [capture_run] has a range of its own below
   these *)
let next_gref = ref 100_000

let fresh_gref () =
  incr next_gref;
  !next_gref

let kick () = Xen_os.Activations.kick ()

let rec settle n = if n = 0 then Lwt.return_unit else Lwt.pause () >>= fun () -> settle (n - 1)

(* ---- a client: its rings, a backend device, the link the router sees ---- *)

let server = Ipaddr.V4.of_string_exn "192.0.2.10"
let client_ip = Ipaddr.V4.of_string_exn "10.137.0.50"
let client_mac = Macaddr.of_string_exn "00:16:3e:5e:6c:01"
let our_mac = Macaddr.of_string_exn "fe:ff:ff:ff:ff:ff"

type stats = { mutable writes : int; mutable write_errors : int }

type client = {
  backend : B.t;
  rx : Rx_peer.t;
  link : Fw_utils.client_link;
  st : stats;
  budget : Large_budget.t;
  eth : Cstruct.t; (* the Ethernet header of every frame to it *)
}

let eth_header =
  Ethernet.Packet.make_cstruct { Ethernet.Packet.source = our_mac; destination = client_mac; ethertype = `IPv4 }

let make_client ?(eth = eth_header) ~gso n =
  let tx_gref = fresh_gref () and rx_gref = fresh_gref () in
  let tx_page = Io_page.get 1 and rx_page = Io_page.get 1 in
  Hashtbl.replace Xen_os.Xen.peer_pages tx_gref tx_page;
  Hashtbl.replace Xen_os.Xen.peer_pages rx_gref rx_page;
  ignore (Ring.Rpc.of_buf ~buf:(Io_page.to_cstruct tx_page) ~idx_size:TX.total_size ~name:"gro.TX");
  ignore (Ring.Rpc.of_buf ~buf:(Io_page.to_cstruct rx_page) ~idx_size:RX.total_size ~name:"gro.RX");
  Fake_conf.frontend :=
    Some
      { S.tx_ring_ref = Int32.of_int tx_gref; rx_ring_ref = Int32.of_int rx_gref; event_channel = "5";
        feature_requests = { Features.supported with gso_tcpv4 = gso } };
  B.make_backend ~domid:7 ~device_id:n () >>= fun backend ->
  ignore (B.listen backend ~header_size:14 (fun _ -> Lwt.return_unit));
  let rx = Rx_peer.create ~page:rx_page in
  let st = { writes = 0; write_errors = 0 } and budget = Large_budget.create () in
  (* as unikernel/clients.ml's client_iface, but for its cap on frames
     pending (256) and the client's closing *)
  let link =
    object
      method mtu = B.mtu backend
      method max_ipv4 = Large_budget.max_ipv4 budget ~mtu:(B.mtu backend) ~max_frame_ipv4:(B.max_frame_size backend - 14)

      method write_ipv4 ~gso_size size fill =
        st.writes <- st.writes + 1;
        Large_budget.write budget ~mtu:(B.mtu backend) ~size (fun () ->
            B.write_gso backend ~size:(14 + size) ~gso_size (fun b ->
                Cstruct.blit eth 0 b 0 14;
                14 + max 0 (fill (Cstruct.shift b 14)))
            >|= function
            | Ok () -> ()
            | Error _ -> st.write_errors <- st.write_errors + 1)
    end
  in
  Lwt.return { backend; rx; link; st; budget; eth }

(* The router's plain path for one packet: Ethernet.write's MTU-sized
   buffer, Nat_packet.into_cstruct (Router.transmit_ipv4) *)
let plain_frame ?(eth = eth_header) packet =
  let mtu = !Fake_conf.mtu in
  let b = Cstruct.create (14 + mtu) in
  Cstruct.blit eth 0 b 0 14;
  match Nat_packet.into_cstruct packet (Cstruct.sub b 14 mtu) with
  | Ok (n, []) -> Cstruct.to_string (Cstruct.sub b 0 (14 + n))
  | Ok (_, _ :: _) -> failwith "plain path fragmented"
  | Error _ -> Cstruct.to_string (Cstruct.sub b 0 14) (* what Router.fill_packet's 0 leaves *)

let write_plain c packet =
  c.st.writes <- c.st.writes + 1;
  B.write c.backend ~size:(14 + B.mtu c.backend) (fun b ->
      Cstruct.blit c.eth 0 b 0 14;
      match Nat_packet.into_cstruct packet (Cstruct.sub b 14 (B.mtu c.backend)) with
      | Ok (n, _) -> 14 + n
      | Error _ -> 14 (* Ethernet.write's header, and Router.fill_packet's 0 *))
  >|= function
  | Ok () -> ()
  | Error _ -> c.st.write_errors <- c.st.write_errors + 1

(* As Router.gro_send, which also counts and logs *)
let fill_errors = ref 0

let gro_send c =
  {
    Gro.one = (fun _link p -> Lwt.async (fun () -> write_plain c p));
    many = (fun link co -> Lwt.async (fun () -> Gro.write ~on_error:(fun _ -> incr fill_errors) link co));
  }

(* ---- checksums and cutting, as the client sees frames ---- *)

let ip_ok f =
  let ip = Cstruct.shift f 14 in
  let ihl = (Cstruct.get_uint8 ip 0 land 0xf) * 4 in
  Tcpip_checksum.ones_complement (Cstruct.sub ip 0 ihl) = 0 && Cstruct.BE.get_uint16 ip 2 = Cstruct.length ip

let tcp_sum ip =
  let ihl = (Cstruct.get_uint8 ip 0 land 0xf) * 4 in
  let ph = Cstruct.create 12 in
  Cstruct.blit ip 12 ph 0 8;
  Cstruct.set_uint8 ph 9 6;
  Cstruct.BE.set_uint16 ph 10 (Cstruct.length ip - ihl);
  Tcpip_checksum.ones_complement_list [ ph; Cstruct.shift ip ihl ]

let tcp_ok f = tcp_sum (Cstruct.shift f 14) = 0

(* Linux's tcp_gso_segment, for TCPv4 without FIXEDID: each segment the
   headers again, its sequence number, IP id first + i, PSH and FIN on
   the last only, both checksums anew *)
let cut ~mss data =
  let f = Cstruct.of_string data in
  let ip = Cstruct.shift f 14 in
  let ihl = (Cstruct.get_uint8 ip 0 land 0xf) * 4 in
  let thl = (Cstruct.get_uint8 ip (ihl + 12) lsr 4) * 4 in
  let hl = 14 + ihl + thl in
  let total = Cstruct.length f - hl in
  let id0 = Cstruct.BE.get_uint16 ip 4 and seq0 = Cstruct.BE.get_uint32 ip (ihl + 4) in
  let flags = Cstruct.get_uint8 ip (ihl + 13) in
  let rec go i off acc =
    if off >= total then List.rev acc
    else
      let len = min mss (total - off) in
      let s = Cstruct.create (hl + len) in
      Cstruct.blit f 0 s 0 hl;
      Cstruct.blit f (hl + off) s hl len;
      let sip = Cstruct.shift s 14 in
      Cstruct.BE.set_uint16 sip 2 (ihl + thl + len);
      Cstruct.BE.set_uint16 sip 4 ((id0 + i) land 0xffff);
      Cstruct.BE.set_uint16 sip 10 0;
      Cstruct.BE.set_uint16 sip 10 (Tcpip_checksum.ones_complement (Cstruct.sub sip 0 ihl));
      Cstruct.BE.set_uint32 sip (ihl + 4) (Int32.add seq0 (Int32.of_int off));
      let last = off + len >= total in
      Cstruct.set_uint8 sip (ihl + 13) (if last then flags else flags land lnot 0x09);
      Cstruct.BE.set_uint16 sip (ihl + 16) 0;
      Cstruct.BE.set_uint16 sip (ihl + 16) (tcp_sum sip);
      go (i + 1) (off + len) (Cstruct.to_string s :: acc)
  in
  go 0 0 []

(* ---- streams of segments ---- *)

type seg = { packet : Nat_packet.t; df : bool }

let payload_byte flow seq i = Char.chr ((seq + i + (flow * 31)) mod 251)

(* [n] data segments of each of [flows] connections, as a sender writes
   them: [mss] bytes each, a write of [write] bytes ending short with PSH,
   timestamps that tick every [tick] segments (or none), DF and ids that
   count up (or a fixed id, or no DF), interleaved [burst] segments at a
   time, a pure ACK (a window update) every [acks] segments *)
let stream ?(flows = 1) ?(mss = 1448) ?(ts = true) ?(tick = 16) ?(write = 65536) ?(df = true) ?(fixed_id = false)
    ?(id_step = 1) ?(mixed_df = false) ?(burst = 64) ?(acks = 0) ~n () =
  let segs = Array.make flows [] in
  for fl = 0 to flows - 1 do
    let seq = ref (1000 + (fl * 7919)) and id = ref (100 * fl) and in_write = ref 0 and k = ref 0 in
    let acc = ref [] in
    while !k < n do
      let len = min mss (write - !in_write) in
      let psh = !in_write + len >= write in
      let options = if ts then Tcp.Options.[ Noop; Noop; Timestamp (Int32.of_int (1 + (!k / tick)), 77l) ] else [] in
      let df = if mixed_df then !k mod 2 = 0 else df in
      let mk ~len ~psh =
        let p = Cstruct.create len in
        for i = 0 to len - 1 do
          Cstruct.set_char p i (payload_byte fl !seq i)
        done;
        let ip =
          { Ipv4_packet.src = server; dst = client_ip; id = (if fixed_id then 0 else !id land 0xffff);
            off = (if df then 0x4000 else 0); ttl = 52; proto = 6; options = Cstruct.empty }
        in
        let tcp =
          { Tcp.Tcp_packet.urg = false; ack = true; psh; rst = false; syn = false; fin = false; window = 501; options;
            sequence = Tcp.Sequence.of_int !seq; ack_number = Tcp.Sequence.of_int 5555; src_port = 443;
            dst_port = 40000 + fl }
        in
        id := !id + id_step;
        { packet = `IPv4 (ip, `TCP (tcp, p)); df }
      in
      acc := mk ~len ~psh :: !acc;
      seq := !seq + len;
      in_write := if psh then 0 else !in_write + len;
      incr k;
      if acks > 0 && !k mod acks = 0 then acc := mk ~len:0 ~psh:false :: !acc
    done;
    segs.(fl) <- List.rev !acc
  done;
  (* interleave [burst] at a time *)
  let out = ref [] and left = Array.copy segs and any = ref true in
  while !any do
    any := false;
    Array.iteri
      (fun i l ->
        let rec take k l = if k = 0 then l else match l with [] -> [] | x :: r -> out := x :: !out; take (k - 1) r in
        if l <> [] then any := true;
        left.(i) <- take burst l)
      left
  done;
  List.rev !out

let payload_bytes segs =
  List.fold_left (fun a s -> match s.packet with `IPv4 (_, `TCP (_, p)) -> a + Cstruct.length p | _ -> a) 0 segs

(* ---- one run: a stream to a client, through Gro or not ---- *)

type counts = {
  frames : int; (* frames on the client's ring *)
  slots : int; (* data slots they took *)
  gso_frames : int;
  copies : int; (* grant copy operations *)
  hypercalls : int; (* grant copy hypercalls *)
  events : int; (* events the netback sent *)
  alloc : float; (* bytes allocated on the netvm's side *)
  secs : float; (* the netvm's side *)
}

let batches segs =
  let rec go acc cur n = function
    | [] -> List.rev (if cur = [] then acc else List.rev cur :: acc)
    | s :: r -> if n = 64 then go (List.rev cur :: acc) [ s ] 1 r else go acc (s :: cur) (n + 1) r
  in
  go [] [] 0 segs

(* how many frames the client had got after each batch, in the last run *)
let batch_ends = ref []

let run ?eth ~gro ~gso n segs =
  make_client ?eth ~gso n >>= fun c ->
  batch_ends := [];
  let g = Gro.create () and send = gro_send c in
  let got = ref [] and frames = ref 0 and slots = ref 0 and gso_frames = ref 0 in
  let consume () =
    List.iter
      (fun (f : Rx_peer.frame) ->
        incr frames;
        slots := !slots + f.slots;
        if f.gso <> None then incr gso_frames;
        got := f :: !got)
      (Rx_peer.frames c.rx);
    Rx_peer.refill c.rx ~fresh_gref ~kick ~level:256
  in
  consume ();
  settle 5 >>= fun () ->
  let c0 = !Xen_os.Xen.copies and h0 = !Xen_os.Xen.hypercalls and e0 = !Xen_os.Eventchn.notifications in
  let secs = ref 0. and alloc = ref 0. in
  Lwt_list.iter_s
    (fun batch ->
      let a0 = Gc.allocated_bytes () and t0 = Unix.gettimeofday () in
      let offer s = if not (Gro.offer g ~send c.link s.packet) then send.one c.link s.packet in
      (if gro then Gro.batch g ~send (fun () -> List.iter offer batch) else List.iter offer batch);
      secs := !secs +. (Unix.gettimeofday () -. t0);
      alloc := !alloc +. (Gc.allocated_bytes () -. a0);
      settle 3 >|= consume >|= fun () -> batch_ends := !frames :: !batch_ends)
    (batches segs)
  >>= fun () ->
  settle 10 >>= fun () ->
  consume ();
  let counts =
    { frames = !frames; slots = !slots; gso_frames = !gso_frames; copies = !Xen_os.Xen.copies - c0;
      hypercalls = !Xen_os.Xen.hypercalls - h0; events = !Xen_os.Eventchn.notifications - e0; alloc = !alloc;
      secs = !secs }
  in
  Lwt.return (c, List.rev !got, counts)

(* what the client makes of what it got: each GSO frame cut again *)
let as_segments frames =
  List.concat_map
    (fun (f : Rx_peer.frame) -> match f.gso with Some (mss, _) -> cut ~mss f.data | None -> [ f.data ])
    frames

(* with DF, its bit (the plain path clears it, a coalesced packet keeps
   it) and the IP checksum aside; with [mask_id] the IP id too *)
let same ~df ~mask_id got want =
  got = want
  || df
     && String.length got = String.length want
     &&
     let mask s =
       String.mapi
         (fun i ch ->
           if i = 20 || i = 24 || i = 25 || (mask_id && (i = 18 || i = 19)) then '\000' else ch)
         s
     in
     mask got = mask want

(* Per connection (the client's port): GRO keeps each connection's order,
   not the order between connections, as Linux's does *)
let port_of frame =
  if String.length frame < 14 + 20 + 4 then -1 (* a header-only frame *)
  else Char.code frame.[14 + 20 + 2] * 256 + Char.code frame.[14 + 20 + 3]

let compare_streams ?eth ?(mask_id = false) segs got =
  let want = List.map (fun s -> (plain_frame ?eth s.packet, s.df)) segs in
  let ports = List.sort_uniq compare (List.map (fun (w, _) -> port_of w) want) in
  let total_got = List.length got and total_want = List.length want in
  if total_got <> total_want then Some (Printf.sprintf "%d segments where %d were sent" total_got total_want)
  else
    List.fold_left
      (fun acc port ->
        match acc with
        | Some _ -> acc
        | None ->
            let w = List.filter (fun (f, _) -> port_of f = port) want and g = List.filter (fun f -> port_of f = port) got in
            let rec go i = function
              | [], [] -> None
              | (w, df) :: wr, g :: gr ->
                  if same ~df ~mask_id g w then go (i + 1) (wr, gr)
                  else Some (Printf.sprintf "port %d: segment %d differs" port i)
              | _ -> Some (Printf.sprintf "port %d: %d segments where %d were sent" port (List.length g) (List.length w))
            in
            go 0 (w, g))
      None ports

(* A mirage firewall's slow path for a client that takes no GSO frames
   (qubes-mirage-firewall's transmit_ipv4 and Segment.tcp): a packet over
   the link's MTU is cut at the size the MTU leaves, if DF is set;
   without DF it would be fragmented, which is counted *)
let as_segments_fw ~mtu frames =
  let fragmented = ref 0 in
  let segs =
    List.concat_map
      (fun (f : Rx_peer.frame) ->
        let d = f.data in
        if String.length d <= 14 + mtu then [ d ]
        else if Char.code d.[14 + 6] land 0x40 = 0 then begin
          incr fragmented;
          [ d ]
        end
        else
          let ihl = (Char.code d.[14] land 0xf) * 4 in
          let thl = (Char.code d.[14 + ihl + 12] lsr 4) * 4 in
          cut ~mss:(mtu - ihl - thl) d)
      frames
  in
  (segs, !fragmented)

(* Each connection's payload bytes, in order, and whether every segment's
   sequence number follows the last *)
let flow_bytes frames =
  let t = Hashtbl.create 4 in
  List.iter
    (fun d ->
      if String.length d >= 54 then begin
        let ihl = (Char.code d.[14] land 0xf) * 4 in
        let thl = (Char.code d.[14 + ihl + 12] lsr 4) * 4 in
        let port = port_of d in
        let seq = Int32.to_int (Cstruct.BE.get_uint32 (Cstruct.of_string d) (14 + ihl + 4)) land 0xffff_ffff in
        let payload = String.sub d (14 + ihl + thl) (String.length d - 14 - ihl - thl) in
        let buf, next, ok =
          match Hashtbl.find_opt t port with Some x -> x | None -> (Buffer.create 4096, seq, true)
        in
        Buffer.add_string buf payload;
        Hashtbl.replace t port (buf, (seq + String.length payload) land 0xffff_ffff, ok && seq = next)
      end)
    frames;
  List.sort compare (Hashtbl.fold (fun port (b, _, ok) acc -> (port, Buffer.contents b, ok) :: acc) t [])

let device_no = ref 100

let fresh_device () =
  incr device_no;
  !device_no

let rows = ref []

(* The smallest segment size a mirage firewall takes from a descriptor (its
   netfront's min_gso_size). Below it the firewall's own client is told the
   link's instead, larger than any segment the sender sent, so no
   descriptor of ours may say less (Gro.min_mss) *)
let min_gso_size = 536

let case ?(mask_id = false) name segs =
  let mb = float (payload_bytes segs) /. 1048576. in
  run ~gro:false ~gso:true (fresh_device ()) segs >>= fun (_, off_frames, off) ->
  run ~gro:true ~gso:true (fresh_device ()) segs >>= fun (con, on_frames, on) ->
  run ~gro:true ~gso:false (fresh_device ()) segs >>= fun (_, nogso_frames, nogso) ->
  let bad_sum =
    List.filter
      (fun (f : Rx_peer.frame) ->
        let cs = Cstruct.of_string f.data in
        f.error || (Cstruct.length cs <> 14 && (Cstruct.length cs < 54 || not (ip_ok cs && tcp_ok cs))))
      on_frames
  in
  (* the plain path writes a packet over the client's MTU with DF as an
     Ethernet header alone (Router.fill_packet's 0); GRO must not change
     that either *)
  let header_only = List.length (List.filter (fun (f : Rx_peer.frame) -> String.length f.data = 14) on_frames) in
  let gso_ok =
    List.for_all
      (fun (f : Rx_peer.frame) ->
        match f.gso with
        | None -> true
        | Some (mss, typ) -> typ = Extra.gso_type_tcpv4 && f.slots <= 18 && mss >= min_gso_size)
      on_frames
  in
  let on_segs = as_segments on_frames in
  let r_on = compare_streams ~mask_id segs on_segs in
  let fw_segs, fragmented = as_segments_fw ~mtu:!Fake_conf.mtu on_frames in
  let want_bytes = flow_bytes (List.map (fun s -> plain_frame s.packet) segs) in
  let fw_ok = fragmented = 0 && flow_bytes fw_segs = want_bytes in
  let r_off = compare_streams segs (List.map (fun (f : Rx_peer.frame) -> f.data) off_frames) in
  let r_nogso = compare_streams segs (List.map (fun (f : Rx_peer.frame) -> f.data) nogso_frames) in
  let exact_nogso =
    List.map (fun (f : Rx_peer.frame) -> f.data) nogso_frames = List.map (fun s -> plain_frame s.packet) segs
  in
  check
    (r_on = None && bad_sum = [] && gso_ok && con.st.write_errors = 0 && con.rx.Rx_peer.id_mismatches = 0)
    (name ^ ": with GRO, a client that cuts GSO frames at their gso_size gets the segments as sent")
    (Printf.sprintf "%d segments, %d frames (%d GSO, %d header-only); %s; %d bad checksums; descriptors %s"
       (List.length segs) on.frames on.gso_frames header_only (Option.value r_on ~default:"same")
       (List.length bad_sum)
       (if gso_ok then "TCPv4, <= 18 slots, >= 536" else "BAD")
     ^ match bad_sum with
       | f :: _ -> Printf.sprintf " (first bad: %d bytes, %d slots, error %b)" (String.length f.data) f.slots f.error
       | [] -> "");
  check fw_ok
    (name ^ ": with GRO, a client that cuts large packets at its MTU, and only with DF, gets each connection's bytes in order")
    (Printf.sprintf "%d frames, %d would be fragmented; bytes and sequence %s" (List.length fw_segs) fragmented
       (if flow_bytes fw_segs = want_bytes then "same" else "DIFFER"));
  check
    (r_nogso = None && exact_nogso && nogso.gso_frames = 0)
    (name ^ ": with GRO, a client without GSO gets the plain path's frames, byte for byte")
    (Printf.sprintf "%d frames, %d GSO; %s" nogso.frames nogso.gso_frames (Option.value r_nogso ~default:"same"));
  check (r_off = None) (name ^ ": without GRO, the plain path") (Option.value r_off ~default:"same");
  rows := (name, mb, off, on) :: !rows;
  Lwt.return_unit

(* The descriptor's size, the case that the MTU's size got wrong *)
let gso_size_case () =
  let segs = stream ~mss:1380 ~n:64 () in
  run ~gro:true ~gso:true (fresh_device ()) segs >>= fun (_, frames, _) ->
  let sizes = List.sort_uniq compare (List.filter_map (fun (f : Rx_peer.frame) -> Option.map fst f.gso) frames) in
  check (sizes = [ 1380 ]) "a path MSS of 1380 with timestamps: the descriptor says 1380 (the MTU gives 1448)"
    (Printf.sprintf "gso_size %s" (String.concat "," (List.map string_of_int sizes)));
  Lwt.return_unit

(* Segments under [min_gso_size] go as they came; of that size they merge *)
let floor_case () =
  let of_size len =
    let segs = stream ~mss:len ~ts:false ~n:128 () in
    run ~gro:true ~gso:true (fresh_device ()) segs >|= fun (_, frames, counts) ->
    let sizes = List.sort_uniq compare (List.filter_map (fun (f : Rx_peer.frame) -> Option.map fst f.gso) frames) in
    (counts.frames, sizes, compare_streams segs (as_segments frames))
  in
  of_size (min_gso_size - 1) >>= fun (under, under_sizes, r_under) ->
  of_size min_gso_size >>= fun (at, at_sizes, r_at) ->
  let show l = String.concat "," (List.map string_of_int l) in
  check
    (under = 128 && under_sizes = [] && r_under = None && at < 128 && at_sizes = [ min_gso_size ] && r_at = None)
    "segments of 535 bytes are not merged, of 536 they are: a mirage firewall takes no smaller gso_size"
    (Printf.sprintf "128 of 535: %d frames, gso_size [%s], %s; 128 of 536: %d frames, gso_size [%s], %s" under
       (show under_sizes)
       (Option.value r_under ~default:"same")
       at (show at_sizes)
       (Option.value r_at ~default:"same"));
  Lwt.return_unit

(* A client that stops reading its ring: Gro may leave no more than
   Large_budget.max large packets waiting for it, then sends it the
   segments as they came, until it reads again; it then gets every one,
   in order *)
let stalled_case () =
  make_client ~gso:true (fresh_device ()) >>= fun c ->
  let g = Gro.create () and send = gro_send c in
  let segs = stream ~n:(64 * 6) () in
  let peak = ref 0 and max_ipv4_full = c.link#max_ipv4 in
  Lwt_list.iter_s
    (fun batch ->
      let offer s = if not (Gro.offer g ~send c.link s.packet) then send.one c.link s.packet in
      Gro.batch g ~send (fun () -> List.iter offer batch);
      peak := max !peak (Large_budget.pending c.budget);
      settle 3)
    (batches segs)
  >>= fun () ->
  let stalled_max = c.link#max_ipv4 and stalled_pending = Large_budget.pending c.budget in
  (* the client reads again *)
  let got = ref [] in
  let rec drain k idle =
    if k = 0 || idle = 5 then Lwt.return_unit
    else begin
      let fs = Rx_peer.frames c.rx in
      got := List.rev_append fs !got;
      Rx_peer.refill c.rx ~fresh_gref ~kick ~level:256;
      settle 5 >>= fun () -> drain (k - 1) (if fs = [] then idle + 1 else 0)
    end
  in
  drain 1000 0 >>= fun () ->
  let frames = List.rev !got in
  let r = compare_streams segs (as_segments frames) in
  check
    (!peak = Large_budget.max && stalled_pending = Large_budget.max && stalled_max = c.link#mtu
    && Large_budget.pending c.budget = 0 && c.link#max_ipv4 = max_ipv4_full && r = None && !fill_errors = 0
    && c.st.write_errors = 0)
    (Printf.sprintf "a client that stops reading: at most %d large packets wait for it, then segments as they came; all arrive in order once it reads"
       Large_budget.max)
    (Printf.sprintf "peak %d large pending, %d while stalled; max_ipv4 %d stalled, %d after (of %d); %d frames (%d GSO); %s"
       !peak stalled_pending stalled_max c.link#max_ipv4 max_ipv4_full (List.length frames)
       (List.length (List.filter (fun (f : Rx_peer.frame) -> f.gso <> None) frames))
       (Option.value r ~default:"same"));
  Lwt.return_unit


(* ---- the ring as a mirage firewall's uplink netfront reads it ----

   Streams sent to a client link addressed as qubes-mirage-firewall's
   packet-path test addresses its uplink (its MAC and IPv4 address, three
   connections to ports 40001 to 40003 from 192.0.2.10:443), through Gro
   and the netback as the router sends them, to a client that takes GSO
   frames. Each frame's response slots are checked against what this
   backend promises a frontend, and with GRO_CAPTURE=FILE they are written
   to FILE, the descriptor slots included, with the bytes each data slot's
   response names in its page: the firewall's test replays them, byte for
   byte, into its own netfront. The streams are fixed, and so are the grant
   numbers of the client's requests (a descriptor's last two bytes, its
   features, are not written and keep the request's), so FILE is the same
   on every run. *)

let fw_ip = Ipaddr.V4.of_string_exn "10.137.0.5"
let fw_mac = Macaddr.of_string_exn "00:16:3e:5e:6c:05"
let fw_eth = Ethernet.Packet.make_cstruct { Ethernet.Packet.source = our_mac; destination = fw_mac; ethertype = `IPv4 }

(* one connection's sender: its next sequence number, IP id and timestamp *)
type sender = { flow : int; mutable seq : int; mutable id : int; mutable tsval : int }

let sender flow = { flow; seq = 1_000_000 + (flow * 7919); id = 1 + (100 * flow); tsval = 1 }

(* The sender's next segment of [len] bytes (a pure ACK for 0); [at] sends
   from an earlier sequence number (a retransmission) without moving on *)
let next ?(df = true) ?(ts = true) ?(sack = false) ?(psh = false) ?(fin = false) ?(id_step = 1) ?at s len =
  let seq = match at with Some q -> q | None -> s.seq in
  let p = Cstruct.create len in
  for i = 0 to len - 1 do
    Cstruct.set_char p i (payload_byte s.flow seq i)
  done;
  let ip =
    { Ipv4_packet.src = server; dst = fw_ip; id = s.id land 0xffff; off = (if df then 0x4000 else 0); ttl = 52;
      proto = 6; options = Cstruct.empty }
  in
  let options = if ts then Tcp.Options.[ Noop; Noop; Timestamp (Int32.of_int s.tsval, 77l) ] else [] in
  (* two SACK blocks (the sender has data of ours out of order): options
     a mirage firewall's fast path leaves to its slow path *)
  let options =
    if sack then
      options @ Tcp.Options.[ Noop; Noop; SACK [ (9000l, 9100l); (9200l, 9300l) ] ]
    else options
  in
  let tcp =
    { Tcp.Tcp_packet.urg = false; ack = true; psh; rst = false; syn = false; fin; window = 501; options;
      sequence = Tcp.Sequence.of_int seq; ack_number = Tcp.Sequence.of_int 5555; src_port = 443;
      dst_port = 40001 + s.flow }
  in
  s.id <- s.id + id_step;
  if at = None then s.seq <- s.seq + len + (if fin then 1 else 0);
  { packet = `IPv4 (ip, `TCP (tcp, p)); df }

let many ?df ?ts ?sack ?id_step ?(tick = 0) s n len =
  List.init n (fun k ->
      if tick > 0 && k > 0 && k mod tick = 0 then s.tsval <- s.tsval + 1;
      next ?df ?ts ?sack ?id_step s len)

(* a write of [bytes] in segments of [mss], PSH on the last *)
let write_of ?ts s ~mss bytes =
  let rec go left acc =
    if left <= mss then List.rev (next ?ts ~psh:true s left :: acc)
    else
      let x = next ?ts s mss in
      go (left - mss) (x :: acc)
  in
  go bytes []

(* [n] segments of [len] bytes for each [(n, len)] *)
let of_sizes s l = List.concat (List.rev (List.fold_left (fun acc (n, len) -> many s n len :: acc) [] l))

let swap2 i l = List.mapi (fun k x -> if k = i then List.nth l (i + 1) else if k = i + 1 then List.nth l i else x) l

(* [parts] made in order, left to right (OCaml evaluates [a @ b] from the
   right) *)
let in_order parts = List.concat (List.rev (List.fold_left (fun acc f -> f () :: acc) [] parts))

let capture_cases () =
  let s () = sender 0 in
  [
    ("bulk 1448 + timestamps", (let a = s () in many ~tick:48 a 96 1448));
    (* the same without GRO: the frames the router's plain path writes *)
    ("bulk 1448 + timestamps, GRO off", (let a = s () in many ~tick:48 a 96 1448));
    ("bulk 1460, no timestamps", (let a = s () in many ~ts:false a 90 1460));
    ("path MSS 1380 + timestamps", (let a = s () in many a 64 1380));
    ("200-byte segments, no PSH", (let a = s () in many a 64 200));
    ("536-byte segments, no PSH", (let a = s () in many a 64 536));
    (* two make a packet within the MTU, with a descriptor *)
    ( "600-byte segments, a PSH every 1200 bytes",
      let a = s () in
      in_order (List.init 3 (fun _ () -> write_of a ~mss:600 1200)) );
    ("16 KB writes (PSH)", (let a = s () in in_order (List.init 3 (fun _ () -> write_of a ~mss:1448 16384))));
    ( "3 flows, bursts of 5, window updates",
      let f = Array.init 3 sender in
      in_order
        (List.concat
           (List.init 6 (fun r ->
                List.concat
                  (List.init 3 (fun k ->
                       (fun () -> many f.(k) 5 1448) :: (if (r + k) mod 2 = 0 then [ (fun () -> [ next f.(k) 0 ]) ] else []))))))
    );
    ( "a retransmitted segment",
      let a = s () in
      let first = many a 20 1448 in
      let at = match List.nth first 10 with { packet = `IPv4 (_, `TCP (t, _)); _ } -> Int32.to_int (Tcp.Sequence.to_int32 t.Tcp.Tcp_packet.sequence) | _ -> assert false in
      in_order [ (fun () -> first); (fun () -> [ next ~at a 1448 ]); (fun () -> many a 20 1448) ] );
    ("an out-of-order segment", (let a = s () in swap2 20 (many a 40 1448)));
    ("no DF", (let a = s () in many ~df:false a 16 1448));
    ("ids 3 apart", (let a = s () in many ~id_step:3 a 16 1448));
    ("200-byte writes, PSH on each", (let a = s () in in_order (List.init 16 (fun _ () -> write_of a ~mss:1448 200))));
    ("a FIN", (let a = s () in in_order [ (fun () -> many a 9 1448); (fun () -> [ next ~fin:true a 1448 ]) ]));
    ("timestamps that change every 4 segments", (let a = s () in many ~tick:4 a 32 1448));
    ("path MSS 1300, two SACK blocks", (let a = s () in many ~sack:true a 24 1300));
    ( "the longest packet (65,535 bytes)",
      let a = s () in
      in_order
        [ (fun () -> many ~ts:false a 44 1460); (fun () -> [ next ~ts:false a 1255 ]); (fun () -> many ~ts:false a 2 1460) ] );
  ]

let le16 s o = Char.code s.[o] lor (Char.code s.[o + 1] lsl 8)

let ipv4_sum_ok ip = Tcpip_checksum.ones_complement (Cstruct.sub ip 0 20) = 0

(* the contract, for one frame: [segs] the segments it holds, as sent *)
let frame_contract (f : Rx_peer.frame) segs =
  let problems = ref [] in
  let bad m = problems := m :: !problems in
  let slots = f.raw in
  let n = List.length slots in
  let coalesced = List.length segs > 1 in
  List.iteri
    (fun k (slot, _) ->
      let flags = le16 slot 4 in
      let is_extra = coalesced && k = 1 in
      if not is_extra then begin
        if flags land Flags.to_int Flags.rx_data_validated = 0 then bad (Printf.sprintf "slot %d: no data_validated" k);
        if flags land Flags.to_int Flags.rx_checksum_blank <> 0 then bad (Printf.sprintf "slot %d: csum_blank" k);
        let last = k = n - 1 || (coalesced && n = 2) in
        if (flags land Flags.to_int Flags.more_data <> 0) = last then bad (Printf.sprintf "slot %d: more_data %b" k (not last));
        if (flags land Flags.to_int Flags.extra_info <> 0) <> (k = 0 && coalesced) then bad (Printf.sprintf "slot %d: extra_info" k);
        if le16 slot 2 <> 0 then bad (Printf.sprintf "slot %d: offset %d" k (le16 slot 2))
      end
      else begin
        if Char.code slot.[0] <> Extra.type_gso || Char.code slot.[1] <> 0 || Char.code slot.[4] <> Extra.gso_type_tcpv4
        then bad "descriptor: not one GSO TCPv4 descriptor";
        let mss = match segs with { packet = `IPv4 (_, `TCP (_, p)); _ } :: _ -> Cstruct.length p | _ -> 0 in
        if le16 slot 2 <> mss then bad (Printf.sprintf "descriptor: gso_size %d, segments of %d" (le16 slot 2) mss);
        if le16 slot 2 < min_gso_size then bad (Printf.sprintf "descriptor: gso_size %d, under %d" (le16 slot 2) min_gso_size)
      end)
    slots;
  let d = Cstruct.of_string f.data in
  (* a packet that could not be written is sent as its Ethernet header *)
  if Cstruct.length d < 14 + 40 then bad (Printf.sprintf "%d bytes: no TCP segment" (Cstruct.length d))
  else begin
    let ip = Cstruct.shift d 14 in
    if Cstruct.BE.get_uint16 ip 2 <> Cstruct.length ip then bad "IPv4 total length";
    if not (ipv4_sum_ok ip) then bad "IPv4 header checksum";
    if tcp_sum ip <> 0 then bad "TCP checksum not full and valid";
    let df = Cstruct.BE.get_uint16 ip 6 land 0x4000 <> 0 in
    if df <> coalesced then bad (Printf.sprintf "DF %b" df);
    match segs with
    | { packet = `IPv4 (ip0, _); _ } :: _ when Cstruct.BE.get_uint16 ip 4 <> ip0.Ipv4_packet.id -> bad "IP id not the first's"
    | _ -> ()
  end;
  !problems

(* The frames' segments, in the order they were offered: each frame its
   first [segments] of what is left of its connection *)
let capture_file = Sys.getenv_opt "GRO_CAPTURE"
let capture = Buffer.create (1 lsl 20)

let put_u16 b n = Buffer.add_char b (Char.chr (n land 0xff)); Buffer.add_char b (Char.chr ((n lsr 8) land 0xff))
let put_u32 b n = put_u16 b (n land 0xffff); put_u16 b ((n lsr 16) land 0xffff)

let capture_case (name, segs) =
  let gro = not (String.ends_with ~suffix:"GRO off" name) in
  run ~eth:fw_eth ~gro ~gso:true (fresh_device ()) segs >>= fun (c, frames, _) ->
  let ends = List.rev !batch_ends in
  (* each frame's segments: cut again at its descriptor, matched by
     sequence number and connection to what was sent *)
  let sent = Hashtbl.create 64 in
  List.iter
    (fun sg ->
      match sg.packet with
      | `IPv4 (_, `TCP (t, p)) ->
          (* a retransmission is found as the last sent of its sequence
             number and length *)
          Hashtbl.replace sent (t.Tcp.Tcp_packet.dst_port, Int32.to_int (Tcp.Sequence.to_int32 t.sequence), Cstruct.length p) sg
      | _ -> ())
    segs;
  let problems = ref [] and gso = ref 0 and slots = ref 0 and longest = ref 0 and sizes = ref [] in
  List.iteri
    (fun i (f : Rx_peer.frame) ->
      let parts = match f.gso with Some (mss, _) -> cut ~mss f.data | None -> [ f.data ] in
      let mine =
        List.filter_map
          (fun p ->
            let p = Cstruct.of_string p in
            if Cstruct.length p < 54 then None
            else
              let ihl = (Cstruct.get_uint8 p 14 land 0xf) * 4 in
              let thl = (Cstruct.get_uint8 p (14 + ihl + 12) lsr 4) * 4 in
              Hashtbl.find_opt sent
                (Cstruct.BE.get_uint16 p 36, Int32.to_int (Cstruct.BE.get_uint32 p 38), Cstruct.length p - 14 - ihl - thl))
          parts
      in
      if f.gso <> None then incr gso;
      (match f.gso with Some (m, _) -> sizes := m :: !sizes | None -> ());
      slots := !slots + List.length f.raw;
      longest := max !longest (String.length f.data);
      List.iter (fun m -> problems := Printf.sprintf "frame %d: %s" i m :: !problems) (frame_contract f mine))
    frames;
  let r = compare_streams ~eth:fw_eth segs (as_segments frames) in
  let ok = !problems = [] && r = None && c.st.write_errors = 0 && c.rx.Rx_peer.id_mismatches = 0 in
  check ok
    (Printf.sprintf "ring contract, %s: slot flags, descriptor, IPv4 and TCP checksums as promised" name)
    (Printf.sprintf "%d segments, %d frames (%d GSO, gso_size %s, longest %d bytes), %d slots; %s%s" (List.length segs)
       (List.length frames) !gso
       (String.concat "," (List.map string_of_int (List.sort_uniq compare !sizes)))
       !longest !slots (Option.value r ~default:"same segments")
       (match List.rev !problems with [] -> "" | p :: _ -> "; first problem: " ^ p));
  Buffer.add_char capture 'C';
  Buffer.add_char capture (Char.chr (String.length name));
  Buffer.add_string capture name;
  (* 'B' after the frames of each batch of uplink frames (the router's,
     at most 64) *)
  List.iteri
    (fun i (f : Rx_peer.frame) ->
      if List.mem i ends && i > 0 then Buffer.add_char capture 'B';
      Buffer.add_char capture 'F';
      put_u16 capture (List.length f.raw);
      List.iter
        (fun (slot, data) ->
          Buffer.add_string capture slot;
          put_u32 capture (String.length data);
          Buffer.add_string capture data)
        f.raw)
    frames;
  Buffer.add_char capture 'B';
  Lwt.return_unit

let capture_run () =
  next_gref := 5_000;
  Buffer.add_string capture "GROCAP1\n";
  Lwt_list.iter_s capture_case (capture_cases ()) >|= fun () ->
  match capture_file with
  | None -> ()
  | Some path ->
      let oc = open_out_bin path in
      Buffer.output_buffer oc capture;
      close_out oc;
      Printf.printf "capture: %d bytes written to %s\n" (Buffer.length capture) path

let report () =
  Printf.printf "\nCOST per MB of payload (GRO off -> on); netvm side: Gro and the netback's writes\n";
  Printf.printf "%-34s %14s %14s %14s %14s %14s %16s %14s\n" "stream" "frames/MB" "slots/MB" "copy ops/MB"
    "copy calls/MB" "events/MB" "alloc KB/MB" "us/MB";
  List.iter
    (fun (name, mb, off, on) ->
      let pm x = float x /. mb in
      let pair a b = Printf.sprintf "%.0f->%.0f" a b in
      Printf.printf "%-34s %14s %14s %14s %14s %14s %16s %14s\n" name
        (pair (pm off.frames) (pm on.frames))
        (pair (pm off.slots) (pm on.slots))
        (pair (pm off.copies) (pm on.copies))
        (pair (pm off.hypercalls) (pm on.hypercalls))
        (pair (pm off.events) (pm on.events))
        (pair (off.alloc /. 1024. /. mb) (on.alloc /. 1024. /. mb))
        (pair (off.secs *. 1e6 /. mb) (on.secs *. 1e6 /. mb)))
    (List.rev !rows)

let () =
  let quiet = Sys.getenv_opt "NETBACK_LOG" = None in
  Logs.set_level (Some Logs.Info);
  Logs.set_reporter
    { Logs.report =
        (fun src level ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun s ->
                  if not quiet then Printf.eprintf "[%s] %s: %s\n%!" (Logs.level_to_string (Some level)) (Logs.Src.name src) s;
                  over ();
                  k ())
                fmt)) };
  let n = try int_of_string (Sys.getenv "GRO_SEGMENTS") with Not_found -> 2000 in
  Lwt_main.run
    (case "bulk, 1448 + timestamps" (stream ~n ())
     >>= fun () -> case "bulk, 1460, no timestamps" (stream ~ts:false ~mss:1460 ~n ())
     >>= fun () -> case "path MSS 1380 + timestamps" (stream ~mss:1380 ~n ())
     >>= fun () -> case "1000-byte segments" (stream ~mss:1000 ~ts:false ~n ())
     >>= fun () -> case "16 KB writes (PSH), ts tick 4" (stream ~write:16384 ~tick:4 ~n ())
     >>= fun () -> case "3 flows, bursts of 5, window updates" (stream ~flows:3 ~burst:5 ~acks:7 ~n:(n / 3) ())
     >>= fun () -> case "no DF, ids counting up" (stream ~df:false ~n ())
     >>= fun () -> case ~mask_id:true "DF, a fixed id" (stream ~fixed_id:true ~n ())
     >>= fun () -> case "interactive: 200-byte PSH writes" (stream ~mss:1448 ~write:200 ~n:(n / 4) ())
     >>= fun () -> case "DF, ids 3 apart" (stream ~id_step:3 ~n:(n / 4) ())
     >>= fun () -> case ~mask_id:true "DF on every other segment, a fixed id" (stream ~mixed_df:true ~fixed_id:true ~n:(n / 4) ())
     >>= (fun () ->
           Fake_conf.mtu := 1400;
           case "client MTU 1400, 1448-byte segments" (stream ~n:(n / 4) ()) >>= fun () ->
           case "client MTU 1400, 1300-byte segments" (stream ~mss:1300 ~n:(n / 4) ()) >|= fun () ->
           Fake_conf.mtu := 1500)
     (* the sizes that end a packet, with no PSH there to end it *)
     >>= (fun () ->
           case "a shorter segment without PSH in a stream"
             (of_sizes (sender 0) [ (10, 1448); (1, 700); (10, 1448); (1, 1447); (10, 1448); (2, 700); (9, 1448) ]))
     >>= (fun () ->
           case "longer segments after shorter ones"
             (of_sizes (sender 0) [ (5, 700); (5, 701); (5, 1448); (1, 600); (8, 1448) ]))
     >>= gso_size_case
     >>= floor_case
     >>= stalled_case
     >>= capture_run);
  report ();
  Printf.printf "SUMMARY %d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
