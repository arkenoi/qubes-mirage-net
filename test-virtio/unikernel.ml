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

   notify  ../netcore/notify.ml against a fake clock (no network): boot,
           flaps, rate limit, refusals, slow and hung calls.

   Raw mode also runs the connection notifier, as the Xen unikernel wires
   it, with the console for qrexec: "NOTIFY <vm> <service>" lines.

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
  let doc = Arg.info ~doc:"slirp, raw, router or notify" [ "mode" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "slirp" doc)

let rx_test =
  let doc = Arg.info ~doc:"none, split (1 KB RX buffers) or jumbo (LPE)" [ "rx-test" ] in
  Mirage_runtime.register_arg Arg.(value & opt string "none" doc)

let idle_poll_ms =
  let doc = Arg.info ~doc:"the uplink's poll interval after a second without traffic" [ "idle-poll-ms" ] in
  Mirage_runtime.register_arg Arg.(value & opt int Igc.Nic.default_idle_poll_ms doc)

let client_gro =
  let doc = Arg.info ~doc:"router mode: coalesce uplink TCP segments for the test client (Gro)" [ "client-gro" ] in
  Mirage_runtime.register_arg Arg.(value & opt bool false doc)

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

(* ---- connection notifications (../netcore/notify.ml) ---- *)

module Notify = Netcore.Notify

(* The console as qrexec: each call a "NOTIFY <vm> <service>" line. *)
let console_send ~vm ~service =
  Log.info (fun m -> m "NOTIFY %s %s" vm service);
  Lwt.return `Ok

(* A clock that moves only when told to, waking sleepers in order. *)
module Clock = struct
  let t = ref 0L
  let seq = ref 0
  let waiters = ref []

  let sleep d =
    let p, u = Lwt.wait () in
    incr seq;
    waiters := (Int64.add !t d, !seq, u) :: !waiters;
    p

  let now () = !t

  let reset () =
    t := 0L;
    waiters := []

  let settle () =
    let rec go n =
      if n = 0 then Lwt.return_unit
      else
        let* () = Lwt.pause () in
        go (n - 1)
    in
    go 5

  let rec run_to until =
    let* () = settle () in
    let due = List.filter (fun (d, _, _) -> Int64.compare d until <= 0) !waiters in
    match List.sort (fun (d1, s1, _) (d2, s2, _) -> compare (d1, s1) (d2, s2)) due with
    | [] ->
        t := until;
        settle ()
    | (d, s, u) :: _ ->
        waiters := List.filter (fun (_, s', _) -> s' <> s) !waiters;
        if Int64.compare d !t > 0 then t := d;
        Lwt.wakeup u ();
        run_to until
end

let ms n = Int64.mul (Int64.of_int n) 1_000_000L

(* --mode=notify. Each scenario: a notifier made at time 0 (default
   config: 3 s debounce, 15 s boot grace, 4 tokens and one per 15 s, 10 s
   between WifiRequestAP answers, 20 s call timeout; with TorSetAP to
   core-tor, as with --net-name=Ethernet, unless it says otherwise), events
   at given milliseconds, and the calls it made, as "ms vm service". *)
let notify_unit () =
  let failures = ref 0 in
  let with_tor = { Notify.default_config with tor = Some "core-tor" } in
  let scenario name ?(config = with_tor) ?(send = fun ~vm:_ ~service:_ -> Lwt.return `Ok) ?(link = false)
      ?(bound = false) ~until events verdict =
    Clock.reset ();
    let calls = ref [] in
    let send ~vm ~service =
      calls := Fmt.str "%Ld %s %s" (Int64.div !Clock.t 1_000_000L) vm service :: !calls;
      send ~vm ~service
    in
    let n = Notify.create ~sleep:Clock.sleep ~now:Clock.now ~config ~send ~link ~bound () in
    let rec go = function
      | [] -> Clock.run_to (ms until)
      | (at, f) :: rest ->
          let* () = Clock.run_to (ms at) in
          f n;
          go rest
    in
    let* () = go events in
    let got = List.rev !calls in
    let ok, why = verdict got in
    if ok then Log.info (fun m -> m "TEST notify ok %s" name)
    else begin
      incr failures;
      Log.err (fun m -> m "TEST notify FAIL %s: %s; got [%s]" name why (String.concat "; " got))
    end;
    Lwt.return_unit
  in
  let exactly want got = (got = want, "want [" ^ String.concat "; " want ^ "]") in
  let sw t code = Fmt.str "%d dom0 liteqube.SignalWifi+%s" t code in
  let tor t = Fmt.str "%d core-tor liteqube.TorSetAP+Ethernet" t in
  let connected t = [ sw t "AP-Ethernet"; sw t "ST-100"; tor t ] in
  let disconnected t = [ sw t "ST-0"; sw t "AP-" ] in
  let link b n = Notify.set_link n b and bound b n = Notify.set_bound n b in
  let toggles ~from ~every ~count =
    List.init count (fun i -> (from + (i * every), link (i mod 2 = 1)))
  in
  let* () =
    scenario "boot: one announcement, 3 s after the lease" ~until:60_000
      [ (1000, link true); (2000, bound true) ]
      (exactly (connected 5000))
  in
  let* () = scenario "boot without a link: disconnected after the 15 s grace" ~until:60_000 [] (exactly (disconnected 15000)) in
  let* () =
    scenario "boot with a link but no lease: connecting at 15 s, then connected" ~until:60_000
      [ (1000, link true); (30_000, bound true) ]
      (exactly ([ sw 15000 "ST-30" ] @ connected 33000))
  in
  let* () =
    scenario "a 1 s link flap sends nothing" ~link:true ~bound:true ~until:60_000
      [ (10_000, link false); (11_000, link true) ]
      (exactly (connected 3000))
  in
  let* () =
    scenario "link down 10 s: disconnected, then connected again" ~link:true ~bound:true ~until:60_000
      [ (10_000, link false); (20_000, link true) ]
      (exactly (connected 3000 @ disconnected 13000 @ connected 23000))
  in
  let* () =
    scenario "link flapping every second for a minute sends nothing" ~link:true ~bound:true ~until:100_000
      (toggles ~from:10_000 ~every:1000 ~count:60)
      (exactly (connected 3000))
  in
  let* () =
    scenario "link changing every 4 s for 2 minutes: rate limited, ends connected" ~link:true ~bound:true
      ~until:200_000
      (toggles ~from:10_000 ~every:4000 ~count:30)
      (fun got ->
        (* 45 s of credit left after the boot announcement, 15 s a state:
           at most (45 + 137) / 15 = 12 more by the end, at 140 s *)
        let ends suffix c = String.ends_with ~suffix c in
        let n = List.length (List.filter (fun c -> ends "+ST-0" c || ends "+ST-100" c) got) - 1 in
        let last_connected = match List.rev got with c :: _ -> ends "liteqube.TorSetAP+Ethernet" c | [] -> false in
        ( n >= 4 && n <= 12 && last_connected,
          Fmt.str "%d states sent for the 30 changes, want 4 to 12, the last one connected" n ))
  in
  let refuse_signal ~vm:_ ~service =
    Lwt.return (if String.starts_with ~prefix:"liteqube.SignalWifi" service then `Denied else `Ok)
  in
  let* () =
    scenario "refused SignalWifi: not called again, TorSetAP still is" ~send:refuse_signal ~link:true ~bound:true
      ~until:60_000
      [ (10_000, link false); (20_000, link true) ]
      (exactly [ sw 3000 "AP-Ethernet"; tor 3000; tor 23000 ])
  in
  let* () =
    scenario "dom0 asks again (WifiMonitor): the state without TorSetAP" ~link:true ~bound:true ~until:30_000
      [ (10_000, Notify.refresh) ]
      (exactly (connected 3000 @ [ sw 10000 "AP-Ethernet"; sw 10000 "ST-100" ]))
  in
  let* () =
    scenario "asked (WifiRequestAP): answered once connected, at most every 10 s" ~until:30_000
      [
        (1000, Notify.request_ap);
        (2000, fun n -> link true n; bound true n);
        (6000, Notify.request_ap);
        (8000, Notify.request_ap);
        (16_000, Notify.request_ap);
      ]
      (exactly (connected 5000 @ [ tor 16000 ]))
  in
  let refuse_tor_first =
    let first = ref true in
    fun ~vm:_ ~service ->
      if !first && String.starts_with ~prefix:"liteqube.TorSetAP" service then begin
        first := false;
        Lwt.return `Denied
      end
      else Lwt.return `Ok
  in
  let* () =
    scenario "TorSetAP refused (core-tor not running yet), then asked: answered" ~send:refuse_tor_first
      ~link:true ~bound:true ~until:30_000
      [ (10_000, Notify.request_ap) ]
      (exactly (connected 3000 @ [ tor 10000 ]))
  in
  let refuse_tor ~vm:_ ~service =
    Lwt.return (if String.starts_with ~prefix:"liteqube.TorSetAP" service then `Denied else `Ok)
  in
  let* () =
    scenario "TorSetAP refused every time: still sent with each connection" ~send:refuse_tor ~link:true ~bound:true
      ~until:60_000
      [ (10_000, link false); (20_000, link true) ]
      (exactly (connected 3000 @ disconnected 13000 @ connected 23000))
  in
  let* () =
    scenario "asked during a 1 s link glitch: answered once the state has held again" ~link:true ~bound:true
      ~until:30_000
      [ (10_000, link false); (10_500, Notify.request_ap); (11_000, link true) ]
      (exactly (connected 3000 @ [ tor 14000 ]))
  in
  let* () =
    scenario "no --net-name: no TorSetAP, not even when asked" ~config:Notify.default_config ~link:true
      ~bound:true ~until:30_000
      [ (10_000, Notify.request_ap) ]
      (exactly [ sw 3000 "AP-Ethernet"; sw 3000 "ST-100" ])
  in
  let* () =
    scenario "uplink failure: disconnected, and the reason" ~until:60_000
      [ (0, fun n -> Notify.failed n "no uplink: igc: no I225/I226 (PCI 8086:15f3?)") ]
      (exactly
         (disconnected 0 @ [ "0 dom0 liteqube.Error+Ethernet_failed_no_uplink_igc_no_I225_I226_PCI_8086_15f3_" ]))
  in
  let hang_first =
    let first = ref true in
    fun ~vm:_ ~service:_ ->
      if !first then begin
        first := false;
        fst (Lwt.wait ())
      end
      else Lwt.return `Ok
  in
  let* () =
    scenario "a call that hangs times out at 20 s, the rest still goes out" ~send:hang_first ~link:true
      ~bound:true ~until:60_000
      [ (10_000, link false) ]
      (exactly [ sw 3000 "AP-Ethernet"; sw 23000 "ST-100"; tor 23000; sw 23000 "ST-0"; sw 23000 "AP-" ])
  in
  let slow ~vm:_ ~service:_ =
    let* () = Clock.sleep (ms 5000) in
    Lwt.return `Ok
  in
  let* () =
    scenario "a change during slow calls goes out after them, in order" ~send:slow ~link:true ~bound:true
      ~until:60_000
      [ (4000, link false) ]
      (exactly [ sw 3000 "AP-Ethernet"; sw 8000 "ST-100"; tor 13000; sw 18000 "ST-0"; sw 23000 "AP-" ])
  in
  Log.info (fun m -> m "TEST notify-done failures=%d" !failures);
  fst (Lwt.wait ())

(* The plain stack used by the slirp and raw modes; [on_nic] sees the NIC
   before its receive loop starts. *)
let plain_stack ?(on_nic = ignore) () =
  let* nic = N.connect ~qemu_igb:true ?rx_test:(rx_test_mode ()) ~idle_poll_ms:(idle_poll_ms ()) () in
  on_nic nic;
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
      Log.info (fun m -> m "debug %a rx %ld tx %ld ms=%Ld" N.pp_state nic s.rx_pkts s.tx_pkts (Int64.div (now ()) 1_000_000L)));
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
  Log.info (fun m -> m "TEST dhcp-renew %s" (match r with `Acked -> "ok" | `No_answer | `Unbound | `Relinked -> "FAIL"));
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
  (* the notifier as ../unikernel wires it, before the receive loop; with
     room for 50 states back to back: the flaps the suite makes would use up
     the default 4 tokens, and the rate limit is tested in --mode=notify *)
  let notifier = ref None in
  let on_nic nic =
    let config = { Notify.default_config with burst = 50; tor = Some "core-tor" (* as --net-name=Ethernet *) } in
    let n = Notify.create ~config ~send:console_send ~link:(Option.is_some (N.link nic)) ~bound:false () in
    N.on_link_change nic (fun l -> Notify.set_link n (Option.is_some l));
    notifier := Some n
  in
  let* nic, dhcp, lease, udp, tcp = plain_stack ~on_nic () in
  let* () = write_validation nic in
  U.listen udp ~port:7 (fun ~src ~dst:_ ~src_port buf ->
      let* r = U.write ~src_port:7 ~dst:src ~dst_port:src_port udp buf in
      (match r with Ok () -> () | Error e -> Log.warn (fun m -> m "udp echo: %a" U.pp_error e));
      Lwt.return_unit);
  T.listen tcp ~port:7 tcp_echo;
  (* TSO: "tso SIZE MSS SPORT DPORT SEQ OPTS MAC" to UDP port 9000 has the
     guest send the sender one TCP frame of SIZE payload bytes (byte i is
     i mod 251) through N.write_tso, to MAC, FIN and PSH set; OPTS 1 adds 12
     bytes of options (NOP, NOP, timestamps), a 32-byte TCP header *)
  U.listen udp ~port:9000 (fun ~src ~dst ~src_port:_ buf ->
      match String.split_on_char ' ' (String.trim (Cstruct.to_string buf)) with
      | [ "tso"; size; mss; sport; dport; seq; opts; mac ] -> (
          match Macaddr.of_string mac with
          | Error _ -> Lwt.return_unit
          | Ok mac ->
              let size = int_of_string size and mss = int_of_string mss in
              let olen = if opts = "1" then 12 else 0 in
              let total = 20 + 20 + olen + size in
              let f = Cstruct.create (14 + total) in
              Cstruct.blit_from_string (Macaddr.to_octets mac) 0 f 0 6;
              Cstruct.blit_from_string (Macaddr.to_octets (N.mac nic)) 0 f 6 6;
              Cstruct.BE.set_uint16 f 12 0x0800;
              Cstruct.set_uint8 f 14 0x45;
              Cstruct.BE.set_uint16 f 16 (min total 0xffff);
              Cstruct.BE.set_uint16 f 18 0x1234;
              Cstruct.BE.set_uint16 f 20 0x4000;
              Cstruct.set_uint8 f 22 64;
              Cstruct.set_uint8 f 23 6;
              Cstruct.BE.set_uint32 f 26 (Ipaddr.V4.to_int32 dst);
              Cstruct.BE.set_uint32 f 30 (Ipaddr.V4.to_int32 src);
              let tcp = 34 in
              Cstruct.BE.set_uint16 f tcp (int_of_string sport);
              Cstruct.BE.set_uint16 f (tcp + 2) (int_of_string dport);
              Cstruct.BE.set_uint32 f (tcp + 4) (Int64.to_int32 (Int64.of_string seq));
              Cstruct.set_uint8 f (tcp + 12) (((20 + olen) / 4) lsl 4);
              Cstruct.set_uint8 f (tcp + 13) 0x19 (* FIN PSH ACK *);
              Cstruct.BE.set_uint16 f (tcp + 14) 65535;
              if olen > 0 then
                Cstruct.blit_from_string "\x01\x01\x08\x0a\x01\x02\x03\x04\x05\x06\x07\x08" 0 f (tcp + 20) 12;
              let data = tcp + 20 + olen in
              for i = 0 to size - 1 do
                Cstruct.set_uint8 f (data + i) (i mod 251)
              done;
              let* r = N.write_tso nic ~mss f in
              (match r with
               | Ok () -> Log.info (fun m -> m "TEST tso sent %d bytes, mss %d" size mss)
               | Error e -> Log.info (fun m -> m "TEST tso refused %d bytes, mss %d: %a" size mss N.pp_error e));
              Lwt.return_unit)
      | _ -> Lwt.return_unit);
  Lwt.async (fun () ->
      Igc.Dhcp.maintain ?on_bound:(Option.map Notify.set_bound !notifier) dhcp ~on_change:(fun l ->
          Log.info (fun m -> m "TEST dhcp-changed %a" Igc.Dhcp.pp_lease l);
          Lwt.return_unit));
  N.on_link_change nic (Igc.Dhcp.link_hook dhcp ~up:(Option.is_some (N.link nic)));
  Log.info (fun m -> m "TEST raw-ready %a" Ipaddr.V4.Prefix.pp lease.cidr);
  every 10 (fun () -> mem "periodic");
  fst (Lwt.wait ())

(* ---- router mode ---- *)

module Main (Client : Mirage_net.S) = struct
  module CE = Ethernet.Make (Client)

  (* The ones' complement sum of an IPv4 packet's TCP pseudo-header and
     segment: 0 when the segment's checksum is right *)
  let tcp_sum p ~ihl =
    let ph = Cstruct.create 12 in
    Cstruct.blit p 12 ph 0 8;
    Cstruct.set_uint8 ph 9 6;
    Cstruct.BE.set_uint16 ph 10 (Cstruct.length p - ihl);
    Tcpip_checksum.ones_complement_list [ ph; Cstruct.shift p ihl ]

  (* A coalesced packet from the router: a netback hands it whole to a
     netfront that asked for such (feature-gso-tcpv4). This link is virtio
     without offloads, so it is checked here, then cut into 1500-byte
     packets (as a forwarding client's stack cuts it), PSH on the last. *)
  let cut_coalesced write p =
    let ihl = (Cstruct.get_uint8 p 0 land 0xf) * 4 in
    let thl = (Cstruct.get_uint8 p (ihl + 12) lsr 4) * 4 in
    let hl = ihl + thl in
    let total = Cstruct.length p - hl and mss = 1500 - hl in
    let ip_ok = Cstruct.BE.get_uint16 p 2 = Cstruct.length p && Tcpip_checksum.ones_complement (Cstruct.sub p 0 ihl) = 0 in
    let tcp_ok = tcp_sum p ~ihl = 0 in
    let flags = Cstruct.get_uint8 p (ihl + 13) and seq0 = Cstruct.BE.get_uint32 p (ihl + 4) in
    Log.info (fun m ->
        m "TEST gro-frame len=%d segments=%d ip=%s tcp=%s flags=%#x" (Cstruct.length p) ((total + mss - 1) / mss)
          (if ip_ok then "ok" else "BAD") (if tcp_ok then "ok" else "BAD") flags);
    let rec go off =
      if off >= total then Lwt.return_unit
      else begin
        let len = min mss (total - off) in
        let s = Cstruct.create (hl + len) in
        Cstruct.blit p 0 s 0 hl;
        Cstruct.blit p (hl + off) s hl len;
        Cstruct.BE.set_uint16 s 2 (hl + len);
        Cstruct.BE.set_uint16 s 10 0;
        Cstruct.BE.set_uint16 s 10 (Tcpip_checksum.ones_complement (Cstruct.sub s 0 ihl));
        Cstruct.BE.set_uint32 s (ihl + 4) (Int32.add seq0 (Int32.of_int off));
        Cstruct.set_uint8 s (ihl + 13) (if off + len < total then flags land lnot 0x08 else flags);
        Cstruct.BE.set_uint16 s (ihl + 16) 0;
        Cstruct.BE.set_uint16 s (ihl + 16) (tcp_sum s ~ihl);
        let* () = write s in
        go (off + len)
      end
    in
    go 0

  class test_client eth ~client_ip ~client_mac ~gateway_ip rules : Netcore.Fw_utils.client_link =
    object (self)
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

      (* as a netfront with feature-gso-tcpv4 *)
      method max_ipv4 = 0xffff

      method write_ipv4 size fill =
        let b = Cstruct.create size in
        let n = fill b in
        let copy p d =
          Cstruct.blit p 0 d 0 (Cstruct.length p);
          Cstruct.length p
        in
        if n <= 0 then Lwt.return_unit
        else if n <= 1500 then self#writev `IPv4 (copy (Cstruct.sub b 0 n))
        else cut_coalesced (fun s -> self#writev `IPv4 (copy s)) (Cstruct.sub b 0 n)
    end

  (* A second client with no link: it logs what the router hands it, so a
     test can see whether one client's traffic reached another. *)
  class sink_client ~client_ip ~gateway_ip rules : Netcore.Fw_utils.client_link =
    object (self)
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

      method max_ipv4 = 1500
      method write_ipv4 _size fill = self#writev `IPv4 fill
    end

  (* Gro's rules on packets built here, without the router: one case a
     batch, each with the packets Gro sends, in order, as
     "port/seq/payload/segments/psh/intact" (segments 0: not taken, sent
     by the caller). A case can make the link stop taking large packets
     ("max 1500") mid-batch, as a client whose ring is backed up. *)
  (* Router.fill_tso writes what fill_whole writes, byte for byte, but for
     the TCP checksum: DF as fill_whole leaves it, TCP options, and a packet
     with IP options left to fill_whole (checksum included) *)
  (* The main-loop fix (patches/mirage-solo5-0.10.0-sleepers.patch, the
     same as the Xen image's mirage-xen patch): a sleep started while another
     thread keeps pausing, as the driver's poller does under sustained
     receive, fires on time, not when the pausing stops. Unpatched, a 20 ms
     sleep here takes the whole 400 ms. *)
  let sleep_unit () =
    let busy_until = Int64.add (now ()) 400_000_000L in
    let rec spin () = if now () < busy_until then Lwt.bind (Lwt.pause ()) spin else Lwt.return_unit in
    let spinner = spin () in
    let* () = Lwt.pause () in
    let t0 = now () in
    let* () = Mirage_sleep.ns 20_000_000L in
    let waited = Int64.div (Int64.sub (now ()) t0) 1_000_000L in
    let* () = spinner in
    if waited < 200L then
      Log.info (fun m -> m "TEST sleep-unit ok (a 20 ms sleep took %Ld ms while a thread kept pausing)" waited)
    else Log.info (fun m -> m "TEST sleep-unit FAIL: a 20 ms sleep took %Ld ms while a thread kept pausing" waited);
    Lwt.return_unit

  let tso_fill_unit () =
    let open Netcore in
    let src = Ipaddr.V4.of_string_exn "10.137.0.50" and dst = Ipaddr.V4.of_string_exn "192.0.2.1" in
    let pkt ?ts ?(ip_options = false) len =
      let payload = Cstruct.create len in
      for i = 0 to len - 1 do
        Cstruct.set_uint8 payload i (i mod 251)
      done;
      let options = match ts with None -> [] | Some v -> Tcp.Options.[ Noop; Noop; Timestamp (Int32.of_int v, 7l) ] in
      `IPv4
        ( { Ipv4_packet.src; dst; id = 0x1234; off = 0x4000; ttl = 64; proto = 6;
            options = (if ip_options then Cstruct.of_string "\x01\x01\x01\x00" else Cstruct.empty) },
          `TCP
            ( { Tcp.Tcp_packet.urg = false; ack = true; psh = true; rst = false; syn = false; fin = false; window = 5000;
                options; sequence = Tcp.Sequence.of_int 77; ack_number = Tcp.Sequence.of_int 99; src_port = 40000;
                dst_port = 8003 },
              payload ) )
    in
    let cases =
      [ ("plain", pkt 30000, true); ("timestamps", pkt ~ts:5 60000, true); ("IP options", pkt ~ip_options:true 3000, false) ]
    in
    let failed =
      List.filter_map
        (fun (name, p, sum_may_differ) ->
          let a = Cstruct.create 0xffff and b = Cstruct.create 0xffff in
          let na = Router.fill_whole p ~peer:dst a and nb = Router.fill_tso p ~peer:dst b in
          let ihl = if na > 0 then (Cstruct.get_uint8 a 0 land 0xf) * 4 else 0 in
          let differ = ref 0 in
          for i = 0 to na - 1 do
            if Cstruct.get_uint8 a i <> Cstruct.get_uint8 b i && not (sum_may_differ && (i = ihl + 16 || i = ihl + 17))
            then incr differ
          done;
          if na > 0 && na = nb && !differ = 0 then None
          else Some (Fmt.str "%s: %d and %d bytes, %d differ" name na nb !differ))
        cases
    in
    if failed = [] then Log.info (fun m -> m "TEST tso-fill ok (%d cases)" (List.length cases))
    else Log.info (fun m -> m "TEST tso-fill FAIL %s" (String.concat " | " failed))

  let gro_unit () =
    let open Netcore in
    let src = Ipaddr.V4.of_string_exn "192.0.2.1" and dst = Ipaddr.V4.of_string_exn "10.137.0.50" in
    let pkt ?(port = 40000) ?(ack = 1) ?(window = 1000) ?(ttl = 63) ?(psh = false) ?(fin = false) ?(rst = false)
        ?(syn = false) ?(urg = false) ?(has_ack = true) ?(ip_options = false) ?(off = 0x4000) ?ts seq len =
      let payload = Cstruct.create len in
      for i = 0 to len - 1 do
        Cstruct.set_uint8 payload i ((seq + i) mod 251)
      done;
      let options = match ts with None -> [] | Some v -> Tcp.Options.[ Noop; Noop; Timestamp (Int32.of_int v, 7l) ] in
      let ip_opts = if ip_options then Cstruct.of_string "\x01\x01\x01\x00" else Cstruct.empty in
      `P
        (`IPv4
          ( { Ipv4_packet.src; dst; id = 0; off; ttl; proto = 6; options = ip_opts },
            `TCP
              ( { Tcp.Tcp_packet.urg; ack = has_ack; psh; rst; syn; fin; window; options;
                  sequence = Tcp.Sequence.of_int seq; ack_number = Tcp.Sequence.of_int ack; src_port = 8003;
                  dst_port = port },
                payload ) ))
    in
    let max = ref 0xffff in
    let link =
      object
        method my_mac = Macaddr.broadcast
        method other_mac = Macaddr.broadcast
        method my_ip = dst
        method other_ip = dst
        method get_rules = []
        method log_header = "gro-unit"
        method writev _ _ = Lwt.return_unit
        method max_ipv4 = !max
        method write_ipv4 _ _ = Lwt.return_unit
      end
    in
    let sent = ref [] in
    let note p ~segments =
      match p with
      | `IPv4 (_, `TCP (tcp, payload)) ->
          let seq = Tcp.Sequence.to_int tcp.Tcp.Tcp_packet.sequence in
          let intact = ref true in
          for i = 0 to Cstruct.length payload - 1 do
            if Cstruct.get_uint8 payload i <> (seq + i) mod 251 then intact := false
          done;
          sent :=
            Fmt.str "%d/%d/%d/%d/%b/%b" tcp.dst_port seq (Cstruct.length payload) segments tcp.psh !intact :: !sent
      | _ -> ()
    in
    let send _link p ~segments = note p ~segments in
    let run g steps =
      List.iter
        (function `P p -> if not (Gro.offer g ~send link p) then note p ~segments:0 | `Max m -> max := m)
        steps
    in
    let s ?(port = 40000) ?(psh = false) seq len segments = Fmt.str "%d/%d/%d/%d/%b/true" port seq len segments psh in
    let full = List.init 45 (fun i -> pkt (1000 + (i * 1460)) 1460) in
    let nine = List.init 9 (fun i -> pkt ~port:(40000 + i) 1000 100) @ [ pkt 1100 100 ] in
    let cases =
      [ ("merged", `Batch, [ pkt 1000 1460; pkt 2460 1460 ], [ s 1000 2920 2 ]);
        ("gap", `Batch, [ pkt 1000 1460; pkt 2560 1460 ], [ s 1000 1460 1; s 2560 1460 1 ]);
        ("ack", `Batch, [ pkt 1000 1460; pkt ~ack:2 2460 1460 ], [ s 1000 1460 1; s 2460 1460 1 ]);
        ("window", `Batch, [ pkt 1000 1460; pkt ~window:2000 2460 1460 ], [ s 1000 1460 1; s 2460 1460 1 ]);
        ("ttl", `Batch, [ pkt 1000 1460; pkt ~ttl:62 2460 1460 ], [ s 1000 1460 1; s 2460 1460 1 ]);
        ("options", `Batch, [ pkt ~ts:5 1000 500; pkt ~ts:6 1500 500 ], [ s 1000 500 1; s 1500 500 1 ]);
        ("longer", `Batch, [ pkt 1000 1000; pkt 2000 1460 ], [ s 1000 1000 1; s 2000 1460 1 ]);
        ("shorter ends", `Batch, [ pkt 1000 1460; pkt 2460 1000; pkt 3460 1460 ], [ s 1000 2460 2; s 3460 1460 1 ]);
        ( "PSH ends",
          `Batch,
          [ pkt 1000 1460; pkt ~psh:true 2460 1460; pkt 3920 1460 ],
          [ s ~psh:true 1000 2920 2; s 3920 1460 1 ] );
        ("PSH first", `Batch, [ pkt ~psh:true 1000 1460; pkt 2460 1460 ], [ s ~psh:true 1000 1460 0; s 2460 1460 1 ]);
        ("FIN", `Batch, [ pkt 1000 1460; pkt ~fin:true 2460 0 ], [ s 1000 1460 1; s 2460 0 0 ]);
        ("RST", `Batch, [ pkt 1000 1460; pkt ~rst:true 2460 100 ], [ s 1000 1460 1; s 2460 100 0 ]);
        ("SYN", `Batch, [ pkt 1000 1460; pkt ~syn:true 2460 100 ], [ s 1000 1460 1; s 2460 100 0 ]);
        ("URG", `Batch, [ pkt 1000 1460; pkt ~urg:true 2460 100 ], [ s 1000 1460 1; s 2460 100 0 ]);
        ("no ACK", `Batch, [ pkt 1000 1460; pkt ~has_ack:false 2460 100 ], [ s 1000 1460 1; s 2460 100 0 ]);
        ("IP options", `Batch, [ pkt ~ip_options:true 1000 1460; pkt 2460 1460 ], [ s 1000 1460 0; s 2460 1460 1 ]);
        ("fragment", `Batch, [ pkt ~off:0x2000 1000 1460; pkt 2460 1460 ], [ s 1000 1460 0; s 2460 1460 1 ]);
        ("64 KB", `Batch, full, [ s 1000 64240 44; s 65240 1460 1 ]);
        ( "two connections",
          `Batch,
          [ pkt 1000 1460; pkt ~port:40001 5000 1460; pkt 2460 1460; pkt ~port:40001 6460 1460 ],
          [ s 1000 2920 2; s ~port:40001 5000 2920 2 ] );
        ( "nine connections",
          `Batch,
          nine,
          List.init 9 (fun i -> s ~port:(40000 + i) 1000 100 1) @ [ s 1100 100 1 ] );
        ( "backed up mid-batch",
          `Batch,
          [ pkt 1000 1460; pkt 2460 1460; `Max 1500; pkt 3920 1460 ],
          [ s 1000 1460 1; s 2460 1460 1; s 3920 1460 0 ] );
        ("backed up at the end", `Batch, [ pkt 1000 1460; pkt 2460 1460; `Max 1500 ], [ s 1000 1460 1; s 2460 1460 1 ]);
        ("no large packets", `Batch, [ `Max 1500; pkt 1 100; pkt 101 100 ], [ s 1 100 0; s 101 100 0 ]);
        ("outside a batch", `Outside, [ pkt 1000 1460; pkt 2460 1460 ], [ s 1000 1460 0; s 2460 1460 0 ]);
        ("poll raises", `Raises, [ pkt 1000 1460; pkt 2460 1460 ], [ s 1000 2920 2 ]) ]
    in
    let failed =
      List.filter_map
        (fun (name, mode, steps, want) ->
          max := 0xffff;
          sent := [];
          let g = Gro.create () in
          (match mode with
           | `Batch -> Gro.batch g ~send (fun () -> run g steps)
           | `Outside -> run g steps
           | `Raises -> ( try Gro.batch g ~send (fun () -> run g steps; failwith "poll") with Failure _ -> ()));
          let got = List.rev !sent in
          if got = want then None else Some (Fmt.str "%s: [%s]" name (String.concat "; " got)))
        cases
    in
    if failed = [] then Log.info (fun m -> m "TEST gro-unit ok (%d cases)" (List.length cases))
    else Log.info (fun m -> m "TEST gro-unit FAIL %s" (String.concat " | " failed))

  (* GSO from a client, which virtio cannot carry: "gso SIZE MSS SPORT DST
     DPORT SEQ ACK OPTS" to the gateway's UDP port 9001 has the guest build
     the frame a Linux netfront sends with TSO on (one TCP/IPv4 packet of
     SIZE payload bytes, byte i = i mod 251, DF, ACK and PSH, the checksum
     left to the backend: the folded pseudo-header sum; OPTS 1: timestamps,
     a 32-byte TCP header, as Linux sends) and hand it to the router with
     the segment size MSS, as the netback does. *)
  let gso_frame ~src cmd =
    match String.split_on_char ' ' (String.trim cmd) with
    | [ "gso"; size; mss; sport; dst; dport; seq; ack; opts ] ->
        let size = int_of_string size and dst = Ipaddr.V4.of_string_exn dst in
        let thl = if opts = "1" then 32 else 20 in
        let p = Cstruct.create (20 + thl + size) in
        Cstruct.set_uint8 p 0 0x45;
        Cstruct.BE.set_uint16 p 2 (20 + thl + size);
        Cstruct.BE.set_uint16 p 4 0x4242;
        Cstruct.BE.set_uint16 p 6 0x4000;
        Cstruct.set_uint8 p 8 64;
        Cstruct.set_uint8 p 9 6;
        Cstruct.BE.set_uint32 p 12 (Ipaddr.V4.to_int32 src);
        Cstruct.BE.set_uint32 p 16 (Ipaddr.V4.to_int32 dst);
        let sum b off len init =
          let s = ref init in
          for i = 0 to (len / 2) - 1 do
            s := !s + Cstruct.BE.get_uint16 b (off + (2 * i))
          done;
          let s = (!s land 0xffff) + (!s lsr 16) in
          (s land 0xffff) + (s lsr 16)
        in
        Cstruct.BE.set_uint16 p 10 (lnot (sum p 0 20 0) land 0xffff);
        Cstruct.BE.set_uint16 p 20 (int_of_string sport);
        Cstruct.BE.set_uint16 p 22 (int_of_string dport);
        Cstruct.BE.set_uint32 p 24 (Int64.to_int32 (Int64.of_string seq));
        Cstruct.BE.set_uint32 p 28 (Int64.to_int32 (Int64.of_string ack));
        Cstruct.set_uint8 p 32 ((thl / 4) lsl 4);
        Cstruct.set_uint8 p 33 0x18;
        Cstruct.BE.set_uint16 p 34 65535;
        if thl > 20 then Cstruct.blit_from_string "\x01\x01\x08\x0a\x00\x00\x00\x01\x00\x00\x00\x00" 0 p 40 12;
        for i = 0 to size - 1 do
          Cstruct.set_uint8 p (20 + thl + i) (i mod 251)
        done;
        Cstruct.BE.set_uint16 p 36 (sum p 12 8 (6 + thl + size));
        Some (p, int_of_string mss)
    | _ -> None

  let gso_request ~gw payload =
    let ihl = (Cstruct.get_uint8 payload 0 land 0xf) * 4 in
    if Cstruct.length payload >= ihl + 8
       && Cstruct.get_uint8 payload 9 = 17
       && Ipaddr.V4.compare (Ipaddr.V4.of_int32 (Cstruct.BE.get_uint32 payload 16)) gw = 0
       && Cstruct.BE.get_uint16 payload (ihl + 2) = 9001
    then
      gso_frame
        ~src:(Ipaddr.V4.of_int32 (Cstruct.BE.get_uint32 payload 12))
        (Cstruct.to_string ~off:(ihl + 8) payload)
    else None

  let rules =
    List.mapi
      (fun number s ->
        match Pf_qubes.Parse_qubes.parse_qubes ~number s with
        | Ok r -> r
        | Error e -> failwith (Fmt.str "rule %S: %s" s e))
      [ "action=drop proto=tcp dstports=8009-8009"; "action=accept" ]

  let router client_net =
    let open Netcore in
    let* uplink = Uplink.connect ~qemu_igb:true ?rx_test:(rx_test_mode ()) ~idle_poll_ms:(idle_poll_ms ()) () in
    let nat = My_nat.create ~max_entries:5000 in
    let config =
      {
        Router.client_gw = Ipaddr.V4.of_string_exn (client_gw ());
        virtual_dns = List.map Ipaddr.V4.of_string_exn [ "10.139.1.1"; "10.139.1.2" ];
      }
    in
    let r = Router.create ~config ~nat ~uplink ~memory_ok:(fun () -> true) ~gro:(client_gro ()) () in
    let resolver = Router.dns_resolver r in
    gro_unit ();
    tso_fill_unit ();
    Lwt.async sleep_unit;
    Lwt.async (fun () ->
        let* res = Uplink.listen uplink ~rx_batch:(Router.uplink_batch r) ~ipv4:(Router.uplink_ipv4 r) in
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
                  | `IPv4 -> (
                      match gso_request ~gw:config.client_gw payload with
                      | Some (frame, mss) ->
                          Log.info (fun m -> m "TEST gso frame %d bytes, mss %d" (Cstruct.length frame) mss);
                          Router.client_handle_ipv4 ~gso:mss frags ~iface ~router:r resolver frame
                      | None -> Router.client_handle_ipv4 frags ~iface ~router:r resolver payload)
                  | `IPv6 -> Lwt.return_unit))
        in
        (match res with Ok () -> () | Error e -> Log.err (fun m -> m "client listen: %a" Client.pp_error e));
        Lwt.return_unit);
    every 2 (fun () ->
        let c = Router.counters r in
        let s = N.get_stats_counters (Uplink.nic uplink) in
        Log.info (fun m ->
            m "debug %a rx %ld tx %ld; router bad_checksum=%d csum_offloaded=%d csum_by_nic=%d gso_frames=%d gso_refused=%d gro_frames=%d gro_segments=%d unparseable=%d dns_redirected=%d arp_drops=%d ms=%Ld"
              N.pp_state (Uplink.nic uplink) s.rx_pkts s.tx_pkts c.bad_checksum !Netcore.Verify.offloaded
              !Netcore.Verify.nic_checked c.gso_frames c.gso_refused c.gro_frames c.gro_segments c.unparseable c.dns_redirected
              (Uplink.arp_drops uplink) (Int64.div (now ()) 1_000_000L)));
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
    | "notify" -> notify_unit ()
    | m -> failwith ("unknown --mode " ^ m)
end
