(* igc driver and netcore router tests under QEMU (-device igb), solo5 virtio
   target, no Xen needed. Three modes (--mode):

   slirp   DHCP lease and renewal from QEMU's user-mode network, a TCP
           download from and upload to the host (SHA-256 checked by
           scripts/test-virtio.sh), TCP echo on port 7 through hostfwd.
   raw     the igb is wired to scripts/rawpeer.py, which plays the whole LAN
           (DHCP server, gateway, hosts) and throws bad frames at us; we
           serve ICMP echo, UDP echo (7) and TCP echo (7).
   router  the netcore router as in the Xen core-net: uplink = igb on
           QEMU's user network (DHCP, DNS, host services), one client link
           = the virtio-net device, wired to rawpeer.py playing a client
           qube (--uplink=hostile adds a second client, see [sink_client]).

   --rx-test=split|jumbo selects the driver's test RX layouts. Lines
   starting with "TEST" are what the scripts look for.

   Router mode's client link (class [test_client] and the listener in
   [router]) is cut down from ../unikernel/clients.ml, that is from
   qubes-mirage-firewall 0.9.5's dispatcher.ml (BSD-2, see
   LICENSE.qubes-mirage-firewall.md). The rest of this file is new. *)

open Lwt.Syntax
open Cmdliner

let src = Logs.Src.create "igc-test" ~doc:"igc driver test"

module Log = (val Logs.src_log src : Logs.LOG)

let mode =
  let doc = Arg.info ~doc:"slirp, raw or router" [ "mode" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "slirp" doc)

let rx_test =
  let doc = Arg.info ~doc:"none, split (1 KB RX buffers) or jumbo (LPE)" [ "rx-test" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "none" doc)

let client_ip =
  let doc = Arg.info ~doc:"router mode: the test client's address" [ "client-ip" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "10.137.0.50" doc)

let client_gw =
  let doc = Arg.info ~doc:"router mode: our address on the client link" [ "client-gw" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "10.137.0.1" doc)

let client_mac =
  let doc = Arg.info ~doc:"router mode: the test client's MAC" [ "client-mac" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "00:16:3e:5e:6c:00" doc)

module N = Igc.Nic
module E = Ethernet.Make (N)
module A = Arp.Make (E)
module I = Static_ipv4.Make (E) (A)
module Icmp = Icmpv4.Make (I)
module U = Udp.Make (I)
module T = Tcp.Flow.Make (I)

let mem label =
  let s = Solo5_os.Memory.quick_stat () in
  let g = Gc.quick_stat () in
  Log.info (fun m ->
      m "[mem] %s: heap %d KB, top_heap %d KB, arena free %d%%" label (g.heap_words * 8 / 1024)
        (g.top_heap_words * 8 / 1024)
        (s.free_words * 100 / max 1 s.heap_words))

let uplink_mode =
  let doc =
    Arg.info ~doc:"router mode: dhcp (from QEMU), or hostile: a static lease whose gateway and resolver are the client's address"
      [ "uplink" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt string "dhcp" doc)

let rx_test_mode () =
  match rx_test () with
  | "split" -> Some `Split
  | "jumbo" -> Some `Jumbo
  | "none" -> None
  | s -> failwith ("unknown --rx-test " ^ s)

let now () = Mirage_mtime.elapsed_ns ()
let secs t0 = Int64.to_float (Int64.sub (now ()) t0) /. 1e9
let mbps bytes t = float bytes /. t /. 1e6
let hex d = Digestif.SHA256.to_hex d

let every seconds f =
  let rec loop () =
    let* () = Mirage_sleep.ns (Int64.mul 1_000_000_000L (Int64.of_int seconds)) in
    f ();
    loop ()
  in
  Lwt.async loop

(* ---- driver self-tests: Mirage_net.write argument checks ---- *)

let write_validation nic =
  let expect what size fill =
    let* r = N.write nic ~size fill in
    match r with
    | Error `Invalid_length -> Lwt.return true
    | Ok () ->
        Log.err (fun m -> m "write %s was accepted" what);
        Lwt.return false
    | Error e ->
        Log.err (fun m -> m "write %s: %a" what N.pp_error e);
        Lwt.return false
  in
  let* a = expect "size 0" 0 (fun _ -> 0) in
  let* b = expect "size 1515" 1515 (fun _ -> 60) in
  let* c = expect "size 9000" 9000 (fun _ -> 60) in
  let* d = expect "fill > size" 100 (fun _ -> 101) in
  let* e = expect "fill 0" 100 (fun _ -> 0) in
  let ok = a && b && c && d && e in
  Log.info (fun m -> m "TEST write-validation %s" (if ok then "ok" else "FAIL"));
  Lwt.return_unit

(* ---- slirp mode ---- *)

let download tcp host port =
  let* r = T.create_connection tcp (host, port) in
  match r with
  | Error e ->
      Log.err (fun m -> m "TEST download FAIL connect: %a" T.pp_error e);
      Lwt.return_unit
  | Ok flow ->
      let t0 = now () in
      let rec loop ctx n =
        let* r = T.read flow in
        match r with
        | Ok (`Data b) ->
            loop (Digestif.SHA256.feed_bigstring ctx b.Cstruct.buffer ~off:b.Cstruct.off ~len:b.Cstruct.len)
              (n + b.Cstruct.len)
        | Ok `Eof | Error _ -> Lwt.return (Digestif.SHA256.get ctx, n)
      in
      let* d, n = loop Digestif.SHA256.empty 0 in
      let t = secs t0 in
      let* () = T.close flow in
      Log.info (fun m -> m "TEST download bytes=%d sha256=%s secs=%.2f MB/s=%.2f" n (hex d) t (mbps n t));
      Lwt.return_unit

(* Deterministic pseudo-random payload (xorshift64), so a lost, duplicated or
   reordered chunk changes the hash. *)
let fill_chunk state (c : Cstruct.t) =
  let s = ref !state in
  for i = 0 to (Cstruct.length c / 8) - 1 do
    let x = !s in
    let x = Int64.logxor x (Int64.shift_left x 13) in
    let x = Int64.logxor x (Int64.shift_right_logical x 7) in
    let x = Int64.logxor x (Int64.shift_left x 17) in
    s := x;
    Cstruct.LE.set_uint64 c (i * 8) x
  done;
  state := !s

let upload tcp host port total =
  let* r = T.create_connection tcp (host, port) in
  match r with
  | Error e ->
      Log.err (fun m -> m "TEST upload FAIL connect: %a" T.pp_error e);
      Lwt.return_unit
  | Ok flow ->
      let t0 = now () in
      let state = ref 0x9E3779B97F4A7C15L in
      let chunk = 65536 in
      let rec loop ctx sent =
        if sent >= total then Lwt.return (Ok ctx)
        else
          let c = Cstruct.create chunk in
          fill_chunk state c;
          let* r = T.write flow c in
          match r with
          | Ok () -> loop (Digestif.SHA256.feed_bigstring ctx c.Cstruct.buffer ~off:0 ~len:chunk) (sent + chunk)
          | Error e -> Lwt.return (Error (Fmt.str "%a" T.pp_write_error e))
      in
      let* r = loop Digestif.SHA256.empty 0 in
      let t = secs t0 in
      let* () = T.close flow in
      (match r with
       | Ok ctx ->
           Log.info (fun m ->
               m "TEST upload bytes=%d sha256=%s secs=%.2f MB/s=%.2f" total (hex (Digestif.SHA256.get ctx)) t
                 (mbps total t))
       | Error e -> Log.err (fun m -> m "TEST upload FAIL %s" e));
      Lwt.return_unit

let tcp_echo flow =
  let rec loop () =
    let* r = T.read flow in
    match r with
    | Ok (`Data b) -> (
        let* w = T.write flow b in
        match w with Ok () -> loop () | Error _ -> T.close flow)
    | Ok `Eof | Error _ -> T.close flow
  in
  loop ()

(* The plain stack used by the slirp and raw modes. *)
let plain_stack () =
  let* nic = N.connect ~qemu_igb:true ?rx_test:(rx_test_mode ()) () in
  let* eth = E.connect nic in
  let* arp = A.connect eth in
  let stack = ref None in
  let send fill =
    let* r = N.write nic ~size:N.max_tx_frame fill in
    (match r with Ok () -> () | Error e -> Log.warn (fun m -> m "DHCP send: %a" N.pp_error e));
    Lwt.return_unit
  in
  let dhcp = Igc.Dhcp.create ~mac:(N.mac nic) ~send in
  let ipv4 frame =
    match !stack with
    | None -> Lwt.return_unit
    | Some (ip, icmp, udp, tcp) ->
        I.input ip ~tcp:(T.input tcp) ~udp:(U.input udp)
          ~default:(fun ~proto ~src ~dst buf -> if proto = 1 then Icmp.input icmp ~src ~dst buf else Lwt.return_unit)
          frame
  in
  Lwt.async (fun () ->
      let* r =
        N.listen nic ~header_size:14 (fun frame ->
            if Igc.Dhcp.is_reply frame then Igc.Dhcp.input dhcp frame
            else E.input eth ~arpv4:(A.input arp) ~ipv4 ~ipv6:(fun _ -> Lwt.return_unit) frame)
      in
      (match r with Ok () -> () | Error e -> Log.err (fun m -> m "listen: %a" N.pp_error e));
      Lwt.return_unit);
  every 2 (fun () ->
      let s = N.get_stats_counters nic in
      Log.info (fun m -> m "debug %a rx %ld tx %ld" N.pp_state nic s.rx_pkts s.tx_pkts));
  let t0 = now () in
  let* lease = Igc.Dhcp.acquire dhcp in
  Log.info (fun m -> m "TEST dhcp-lease %a secs=%.2f" Igc.Dhcp.pp_lease lease (secs t0));
  let* ip = I.connect ~cidr:lease.cidr ?gateway:lease.gateway eth arp in
  let* icmp = Icmp.connect ip in
  let* udp = U.connect ip in
  let* tcp = T.connect ip in
  stack := Some (ip, icmp, udp, tcp);
  Lwt.return (nic, dhcp, lease, udp, tcp)

let slirp () =
  let* nic, dhcp, lease, _udp, tcp = plain_stack () in
  let* () = write_validation nic in
  T.listen tcp ~port:7 tcp_echo;
  mem "stack-up";
  let host = Option.value lease.gateway ~default:(Ipaddr.V4.of_string_exn "10.0.2.2") in
  let* () = download tcp host 8001 in
  mem "after-download";
  let* () = upload tcp host 8002 (16 * 1024 * 1024) in
  mem "after-upload";
  let* r = Igc.Dhcp.renew_once dhcp in
  Log.info (fun m -> m "TEST dhcp-renew %s" (match r with `Acked -> "ok" | `No_answer | `Unbound -> "FAIL"));
  Log.info (fun m -> m "TEST ready-for-echo");
  every 10 (fun () ->
      let s = N.get_stats_counters nic in
      Log.info (fun m ->
          m "stats rx %ld pkts %Ld B, tx %ld pkts %Ld B; link %s" s.rx_pkts s.rx_bytes s.tx_pkts s.tx_bytes
            (Option.value (N.link nic) ~default:"down"));
      mem "periodic");
  fst (Lwt.wait ())

(* ---- raw mode ---- *)

let raw () =
  let* nic, dhcp, lease, udp, tcp = plain_stack () in
  let* () = write_validation nic in
  U.listen udp ~port:7 (fun ~src ~dst:_ ~src_port buf ->
      let* r = U.write ~src_port:7 ~dst:src ~dst_port:src_port udp buf in
      (match r with Ok () -> () | Error e -> Log.warn (fun m -> m "udp echo: %a" U.pp_error e));
      Lwt.return_unit);
  T.listen tcp ~port:7 tcp_echo;
  Lwt.async (fun () ->
      Igc.Dhcp.maintain dhcp ~on_change:(fun l ->
          Log.info (fun m -> m "TEST dhcp-changed %a" Igc.Dhcp.pp_lease l);
          Lwt.return_unit));
  Lwt.async (fun () -> Igc.Dhcp.watch_link dhcp ~is_up:(fun () -> Option.is_some (N.link nic)));
  Log.info (fun m -> m "TEST raw-ready %a" Ipaddr.V4.Prefix.pp lease.cidr);
  every 10 (fun () -> mem "periodic");
  fst (Lwt.wait ())

(* ---- router mode ---- *)

module Main (Client : Mirage_net.S) = struct
  module CE = Ethernet.Make (Client)

  class test_client eth ~client_ip ~client_mac ~gateway_ip rules : Netcore.Fw_utils.client_link =
    object
      method my_mac = CE.mac eth
      method other_mac = client_mac
      method my_ip = gateway_ip
      method other_ip = client_ip
      method get_rules = rules
      method log_header = "test-client"

      method writev proto fill =
        let* r = CE.write eth client_mac proto fill in
        (match r with Ok () -> () | Error e -> Log.warn (fun m -> m "client write: %a" CE.pp_error e));
        Lwt.return_unit
    end

  (* A second client with no link: it logs what the router hands it, so a
     test can see whether one client's traffic reached another. *)
  class sink_client ~client_ip ~gateway_ip rules : Netcore.Fw_utils.client_link =
    object
      method my_mac = Macaddr.of_string_exn "fe:ff:ff:ff:ff:fe"
      method other_mac = Macaddr.of_string_exn "00:16:3e:5e:6c:01"
      method my_ip = gateway_ip
      method other_ip = client_ip
      method get_rules = rules
      method log_header = "sink-client"

      method writev _proto fill =
        let b = Cstruct.create 1514 in
        let n = fill b in
        let proto = if n >= 20 then Cstruct.get_uint8 b 9 else -1 in
        let ihl = if n >= 20 then (Cstruct.get_uint8 b 0 land 0xf) * 4 else 0 in
        let dport = if n >= ihl + 4 && (proto = 6 || proto = 17) then Cstruct.BE.get_uint16 b (ihl + 2) else -1 in
        Log.info (fun m -> m "TEST client2-received proto=%d dport=%d len=%d" proto dport n);
        Lwt.return_unit
    end

  let rules =
    List.mapi
      (fun number s ->
        match Pf_qubes.Parse_qubes.parse_qubes ~number s with
        | Ok r -> r
        | Error e -> failwith (Fmt.str "rule %S: %s" s e))
      [ "action=drop proto=tcp dstports=8009-8009"; "action=accept" ]

  let router client_net =
    let open Netcore in
    let* uplink = Uplink.connect ~qemu_igb:true ?rx_test:(rx_test_mode ()) () in
    let nat = My_nat.create ~max_entries:5000 in
    let config =
      {
        Router.client_gw = Ipaddr.V4.of_string_exn (client_gw ());
        virtual_dns = List.map Ipaddr.V4.of_string_exn [ "10.139.1.1"; "10.139.1.2" ];
      }
    in
    let r = Router.create ~config ~nat ~uplink ~memory_ok:(fun () -> true) in
    let resolver = Router.dns_resolver r in
    Lwt.async (fun () ->
        let* res = Uplink.listen uplink ~ipv4:(Router.uplink_ipv4 r) in
        (match res with Ok () -> () | Error e -> Log.err (fun m -> m "uplink listen: %a" N.pp_error e));
        Lwt.return_unit);
    let on_change () =
      Log.info (fun m -> m "TEST router-uplink %a" Fmt.(option Uplink.pp_addr) (Uplink.addr uplink));
      Router.uplink_changed r
    in
    let* () =
      match uplink_mode () with
      | "hostile" ->
          (* what a rogue DHCP server could hand out: gateway and resolver
             equal to another client's address *)
          let c2 = Ipaddr.V4.of_string_exn "10.137.0.51" in
          let* () = Router.add_client r (new sink_client ~client_ip:c2 ~gateway_ip:config.client_gw rules) in
          let* () =
            Uplink.set_addr uplink
              { Uplink.cidr = Ipaddr.V4.Prefix.of_string_exn "10.0.2.15/24"; gateway = Some c2; dns = [ c2 ] }
          in
          on_change ()
      | _ -> Uplink.dhcp uplink ~on_change
    in
    let* ceth = CE.connect client_net in
    let iface =
      new test_client ceth
        ~client_ip:(Ipaddr.V4.of_string_exn (client_ip ()))
        ~client_mac:(Macaddr.of_string_exn (client_mac ()))
        ~gateway_ip:config.client_gw rules
    in
    let* () = Router.add_client r iface in
    let fixed_arp = Client_eth.ARP.create ~net:r.Router.clients iface in
    let frags = ref (Fragments.Cache.empty (256 * 1024)) in
    Lwt.async (fun () ->
        let* res =
          Client.listen client_net ~header_size:14 (fun frame ->
              match Ethernet.Packet.of_cstruct frame with
              | Error _ -> Lwt.return_unit
              | Ok (eth, payload) -> (
                  match eth.Ethernet.Packet.ethertype with
                  | `ARP -> Router.client_handle_arp ~fixed_arp ~iface payload
                  | `IPv4 -> Router.client_handle_ipv4 frags ~iface ~router:r resolver payload
                  | `IPv6 -> Lwt.return_unit))
        in
        (match res with Ok () -> () | Error e -> Log.err (fun m -> m "client listen: %a" Client.pp_error e));
        Lwt.return_unit);
    every 2 (fun () ->
        let c = Router.counters r in
        let s = N.get_stats_counters (Uplink.nic uplink) in
        Log.info (fun m ->
            m "debug %a rx %ld tx %ld; router bad_checksum=%d unparseable=%d dns_redirected=%d arp_drops=%d"
              N.pp_state (Uplink.nic uplink) s.rx_pkts s.tx_pkts c.bad_checksum c.unparseable c.dns_redirected
              (Uplink.arp_drops uplink)));
    every 10 (fun () -> mem "periodic");
    Log.info (fun m -> m "TEST router-ready");
    fst (Lwt.wait ())

  let start client_net =
    Netcore.Log_limit.install ();
    mem "boot";
    match mode () with
    | "slirp" -> slirp ()
    | "raw" -> raw ()
    | "router" -> router client_net
    | m -> failwith ("unknown --mode " ^ m)
end
