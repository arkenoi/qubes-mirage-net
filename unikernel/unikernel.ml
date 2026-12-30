(* qubes-mirage-net: liteqube's core-net, the netvm that holds the physical
   NIC, as a MirageOS unikernel. EXPERIMENTAL.

   Uplink: an Intel I225/I226 passed through to this HVM qube, driven by
   ../igc (polled, no interrupts), addressed by DHCP or --ipv4. Clients:
   Qubes vifs (netback), with each client's Qubes firewall rules, NAT, DNS
   to the virtual resolvers redirected to the uplink's, and checksums
   verified (../netcore, mostly from qubes-mirage-firewall). Startup and the
   client side follow qubes-mirage-firewall 0.9.5's unikernel.ml (Copyright
   (C) 2015, Thomas Leonard; BSD-2, see LICENSE.qubes-mirage-firewall.md). *)

open Lwt.Syntax
open Qubes
open Cmdliner
module RExec = Qrexec_agent (* mirage-qubes' RExec, with calls that work *)

let src = Logs.Src.create "unikernel" ~doc:"Main unikernel code"

module Log = (val Logs.src_log src : Logs.LOG)
module Uplink = Netcore.Uplink
module Router = Netcore.Router
module Notify = Netcore.Notify

let nat_table_size =
  let doc =
    Arg.info ~doc:"NAT entries, shared by all clients (a connection takes two, and about 310 bytes)."
      [ "nat-table-size" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt int 8_192 doc)

let alloc_profile =
  let doc =
    Arg.info
      ~doc:"Sample OCaml's allocations at this rate (samples per word, 1e-5 is light; 0, the default: off) and show where they come from (netcore/alloc_prof.ml)."
      [ "alloc-profile" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt float 0. doc)

let gc_space_overhead =
  let doc =
    Arg.info
      ~doc:"OCaml's space_overhead (Gc.set; OCaml's own default is 120): lower keeps less garbage, so the heap peaks lower, for more collector work. 80 here: on the hardware it halved the heap's peak under torrents, with OCaml's major collections about twice as often."
      [ "gc-space-overhead" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt int 80 doc)

let idle_poll_ms =
  let doc =
    Arg.info
      ~doc:
        "After a second without uplink traffic, poll the NIC every this many ms (1 to 1000) instead of every \
         1 ms; a frame sent ends the wait at once. 1 polls every 1 ms throughout."
      [ "idle-poll-ms" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt int Igc.Nic.default_idle_poll_ms doc)

let rx_gather_us =
  let doc =
    Arg.info
      ~doc:
        "While a stream of frames comes in, let the uplink NIC collect them for $(docv) microseconds before they are \
         taken (0 to 1000; 0: take them at once). Larger batches let --client-gro join more packets, for less CPU time \
         here and in the clients; each packet of a stream comes up to that much later. EXPERIMENTAL."
      ~docv:"US" [ "rx-gather-us" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt int 0 doc)

let flow_control =
  let doc =
    Arg.info
      ~doc:
        "Stop sending for a while when the router or switch asks for it with an Ethernet PAUSE frame, as Linux does \
         (--flow-control=false: go on sending). Counted as xoff in NetStatus."
      [ "flow-control" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt bool true doc)

let tx_watchdog =
  let doc =
    Arg.info
      ~doc:
        "Restart the NIC when it has sent nothing for 5 s though frames wait, the link is up and no PAUSE holds \
         it (igc/watchdog.ml), at most once a minute (--tx-watchdog=false: never)."
      [ "tx-watchdog" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt bool true doc)

let ipv4 =
  let doc =
    Arg.info ~doc:"Static uplink address with its prefix length (192.168.1.10/24); default: DHCP." [ "ipv4" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt (some string) None doc)

let ipv4_gw =
  let doc = Arg.info ~doc:"Uplink gateway, with --ipv4." [ "ipv4-gw" ] in
  Mirage_runtime.register_arg Arg.(value & opt (some string) None doc)

let ipv4_dns =
  let doc = Arg.info ~doc:"Uplink resolvers, comma-separated, with --ipv4." [ "ipv4-dns" ] in
  Mirage_runtime.register_arg Arg.(value & opt (list string) [] doc)

let notify =
  let doc =
    Arg.info
      ~doc:
        "Connection notifications as liteqube's core-net sends them: liteqube.SignalWifi to dom0, \
         liteqube.TorSetAP to the Tor qube (with --net-name only) (--notify=false: none)."
      [ "notify" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt bool true doc)

let net_name =
  let doc =
    Arg.info
      ~doc:
        "The network's name: dom0 shows it (Connected to NAME; without this option, Ethernet), and only with \
         this option does the Tor qube get liteqube.TorSetAP+NAME. liteqube's core-tor deletes Tor's state \
         (guards, cached directory) when NAME differs from the name it has stored (/rw/config/tor/ap; \
         liteqube's wired core-net stores its interface, such as eth0), so give that name. 1 to 31 of \
         A-Z a-z 0-9 _ - ., and not . or .."
      [ "net-name" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt (some string) None doc)

let tor_qube =
  let doc =
    Arg.info ~doc:"The qube that gets liteqube.TorSetAP (with --net-name only); empty: none." [ "tor-qube" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt string "core-tor" doc)

let notify_config () =
  if not (notify ()) then Ok None
  else
    let tor = match tor_qube () with "" -> Ok None | q when Notify.valid_qube q -> Ok (Some q) | q -> Error q in
    match (net_name (), tor) with
    | Some name, _ when not (Notify.valid_name name) ->
        Error (Fmt.str "--net-name %S: 1 to 31 of A-Z a-z 0-9 _ - ., and not . or .." name)
    | _, Error q -> Error (Fmt.str "--tor-qube %S: not a qube name" q)
    | None, Ok _ -> Ok (Some { Notify.default_config with tor = None })
    | Some name, Ok tor -> Ok (Some { Notify.default_config with name; tor })

(* A qrexec call from this qube, as qrexec-client-vm makes it with no input:
   `Ok once the service has exited 0. The connection is closed however the
   call ends; 15 s without an answer from dom0, or without the service's
   exit code, and it has failed. *)
let qrexec_call agent ~vm ~service =
  let deadline = Mirage_sleep.ns (Duration.of_sec 15) in
  let result, u = Lwt.wait () in
  let finish r = if Lwt.is_sleeping result then Lwt.wakeup_later u r in
  let client = function
    | `Ok flow ->
        let rec drain () =
          let* r = RExec.Client_flow.read flow in
          match r with
          | `Stdout _ | `Stderr _ -> drain ()
          | `Exit_code 0l -> Lwt.return `Ok
          | `Exit_code c -> Lwt.return (`Error (Fmt.str "exit code %ld" c))
          | `Eof -> Lwt.return (`Error "closed before the exit code")
        in
        (* pick: at the deadline the reader stops too. [deadline] is also
           the call's timeout in RExec.qrexec, which the cancel must not
           reach: protected. *)
        let* r =
          Lwt.catch
            (fun () ->
              Lwt.pick
                [
                  (let* _ = RExec.Client_flow.write flow "" (* end of input *) in
                   drain ());
                  (let* () = Lwt.protected deadline in
                   Lwt.return (`Error "no exit code in 15 s"));
                ])
            (fun e -> Lwt.return (`Error (Printexc.to_string e)))
        in
        finish r;
        RExec.Client_flow.close flow
    | `Permission_denied ->
        finish `Denied;
        Lwt.return_unit
    | `Closed ->
        finish (`Error "qrexec closed");
        Lwt.return_unit
    | `Error e ->
        finish (`Error e);
        Lwt.return_unit
  in
  let* r = RExec.qrexec ~timeout:deadline agent ~vm ~service client in
  match r with `Closed -> Lwt.return (`Error "qrexec closed") | `Ok -> result

let static_addr () =
  let ( let* ) = Result.bind in
  let ip what s = Result.map_error (fun (`Msg m) -> Fmt.str "%s %S: %s" what s m) (Ipaddr.V4.of_string s) in
  match ipv4 () with
  | None ->
      if ipv4_gw () <> None || ipv4_dns () <> [] then Error "--ipv4-gw and --ipv4-dns need --ipv4" else Ok None
  | Some s ->
      let* cidr = Result.map_error (fun (`Msg m) -> Fmt.str "--ipv4 %S: %s" s m) (Ipaddr.V4.Prefix.of_string s) in
      let* gateway =
        match ipv4_gw () with None -> Ok None | Some g -> Result.map Option.some (ip "--ipv4-gw" g)
      in
      let* dns =
        List.fold_right
          (fun s acc ->
            let* l = acc in
            let* d = ip "--ipv4-dns" s in
            Ok (d :: l))
          (ipv4_dns ()) (Ok [])
      in
      Ok (Some { Uplink.cidr; gateway; dns })

(* Exceptions from Lwt.async threads: counted, and logged the first time and
   then one in 1024 (a per-packet thread could raise for every packet, and
   console writes wait for xenconsoled). Lwt's default prints and exits, and
   a netvm that exits takes every qube's network with it; the thread that
   raised is gone either way. *)
let async_errors = ref 0

let () =
  Lwt.async_exception_hook :=
    fun e ->
      incr async_errors;
      if !async_errors land 1023 = 1 then
        Log.err (fun f ->
            f "uncaught exception in a background thread: %s (%d so far)" (Printexc.to_string e) !async_errors)

let notify_status = function None -> "notify=off" | Some n -> Fmt.str "%a" Notify.pp_status n

let status uplink router nat notifier () =
  let nic = Uplink.nic uplink in
  let c = Router.counters router in
  let s = Igc.Nic.get_stats_counters nic in
  Fmt.str
    "link=%s uplink=[%a] mac=%a rx_pkts=%lu tx_pkts=%lu rx_errors=%d rx_busy_drops=%d link_flaps=%d hw=[%a] offload=[%a] poll=[%a] bad_checksum=%d csum_offloaded=%d csum_by_nic=%d \
     gso_frames=%d gso_refused=%d gro_frames=%d gro_segments=%d unparseable=%d dns_redirected=%d arp_drops=%d link_down_drops=%d uplink_write_errors=%d \
     tx_holds=%d tx_hold_timeouts=%d tx_stalls=%d tx_restarts=%d client_busy_drops=%d client_tx_null=%d client_tx_unreadable=%d log_held=%d async_errors=%d mem_free=%.0f%% gc=[%a] ocaml=[%a] nat=%a rx_oom_drops=%d client_oom_drops=%d%s %s"
    (Option.value ~default:"down" (Igc.Nic.link nic))
    Fmt.(option ~none:(any "none") Uplink.pp_addr)
    (Uplink.addr uplink) Macaddr.pp (Uplink.mac uplink) s.Mirage_net.rx_pkts s.Mirage_net.tx_pkts
    (Igc.Nic.rx_errors nic) (Igc.Nic.rx_busy_drops nic) (Igc.Nic.link_flaps nic) Igc.Nic.pp_counters (Igc.Nic.hw_counters nic) Igc.Nic.pp_offload nic Igc.Nic.pp_poller nic
    c.Router.bad_checksum !Netcore.Verify.offloaded !Netcore.Verify.nic_checked c.gso_frames c.gso_refused c.gro_frames c.gro_segments c.unparseable c.dns_redirected (Uplink.arp_drops uplink) (Uplink.link_down_drops uplink)
    (Uplink.write_errors uplink)
    (Igc.Nic.tx_holds nic) (Igc.Nic.tx_hold_timeouts nic) (Igc.Nic.tx_stalls nic) (Igc.Nic.tx_restarts nic)
    !Netcore.Client_frames.busy_drops (fst (Netif.tx_faults ())) (snd (Netif.tx_faults ()))
    (Netcore.Log_limit.held ()) !async_errors
    (100. *. Memory_pressure.fraction_free ())
    Memory_pressure.pp_gc ()
    Memory_pressure.pp_ocaml ()
    Netcore.My_nat.pp_summary nat (Igc.Nic.rx_oom_drops nic) c.Router.client_oom_drops
    (if Netcore.Alloc_prof.enabled () then Fmt.str " alloc=[%a]" Netcore.Alloc_prof.pp () else "")
    (notify_status notifier)

let rec every seconds f =
  let* () = Mirage_sleep.ns (Duration.of_sec seconds) in
  f ();
  every seconds f

(* Without a usable uplink, stay up for qrexec, so that liteqube.NetStatus
   and the console say why, and a notification (liteqube.Error) if they
   are on, until dom0 shuts us down. *)
let degraded ?notifier ~agent_listener ~shutdown_rq why =
  Log.err (fun f -> f "%s" why);
  Command.status := (fun () -> "FAILED: " ^ why);
  Option.iter
    (fun n ->
      Command.wifi_monitor := (fun () -> Notify.refresh n);
      Notify.failed n why)
    notifier;
  let* () = Lwt.choose [ agent_listener; shutdown_rq ] in
  Mirage_sleep.ns (Duration.of_sec 1)

let start () =
  (* the libraries' per-packet messages: the first, then one in 1024 *)
  Netcore.Log_limit.install ();
  let* qrexec = RExec.connect ~domid:0 () in
  let agent_listener = RExec.listen qrexec Command.handler in
  let* qubesDB = DB.connect ~domid:0 () in
  let shutdown_rq =
    let* (`Poweroff | `Reboot) = Xen_os.Lifecycle.await_shutdown_request () in
    Lwt.return_unit
  in
  let* config = Dao.read_netvm_config qubesDB in
  Dao.print_netvm_config config;
  match notify_config () with
  | Error e ->
      (* dom0 is told, without the name and the qube that are refused *)
      let notifier =
        Notify.create ~config:{ Notify.default_config with tor = None } ~send:(qrexec_call qrexec) ~link:false ~bound:false ()
      in
      degraded ~notifier ~agent_listener ~shutdown_rq (Notify.bad_options e)
  | Ok notify_config -> (
  (match notify_config with
   | Some { Notify.tor = Some q; name; _ } ->
       Log.info (fun m -> m "notifications: to dom0, and liteqube.TorSetAP+%s to %s" name q)
   | Some _ ->
       Log.info (fun m ->
           m "notifications: to dom0; no liteqube.TorSetAP (%s)"
             (if net_name () = None then "no --net-name" else "--tor-qube empty"))
   | None -> Log.info (fun m -> m "notifications: off"));
  let notifier ~link =
    Option.map (fun config -> Notify.create ~config ~send:(qrexec_call qrexec) ~link ~bound:false ()) notify_config
  in
  let idle_ms = idle_poll_ms () and gather_us = rx_gather_us () in
  match
    if idle_ms < 1 || idle_ms > 1000 then Error "--idle-poll-ms: 1 to 1000"
    else if gather_us < 0 || gather_us > Igc.Nic.max_gather_us then Error "--rx-gather-us: 0 to 1000"
    else static_addr ()
  with
  | Error e -> degraded ?notifier:(notifier ~link:false) ~agent_listener ~shutdown_rq (Notify.bad_options e)
  | Ok static -> (
      let* uplink =
        Lwt.catch
          (fun () -> Lwt.map Result.ok (Uplink.connect ~idle_poll_ms:idle_ms ~rx_gather_us:gather_us ~flow_control:(flow_control ()) ()))
          (fun e -> Lwt.return (Error (Notify.no_uplink e)))
      in
      match uplink with
      | Error e -> degraded ?notifier:(notifier ~link:false) ~agent_listener ~shutdown_rq e
      | Ok uplink ->
          (* Before the receive loop starts, which samples the link: the
             first "link up" comes through the hook. *)
          let nic = Uplink.nic uplink in
          Igc.Nic.set_tx_watchdog nic (tx_watchdog ());
          let notifier = notifier ~link:(Option.is_some (Igc.Nic.link nic)) in
          Option.iter
            (fun n ->
              Igc.Nic.on_link_change nic (fun l -> Notify.set_link n (Option.is_some l));
              Command.wifi_monitor := (fun () -> Notify.refresh n);
              Command.request_ap := fun () -> Notify.request_ap n)
            notifier;
          let on_bound = Option.map Notify.set_bound notifier in
          (* However this unikernel ends (return, exit, uncaught exception),
             stop the NIC's DMA first: Xen is about to take this memory back. *)
          Mirage_runtime.at_exit (fun () -> Uplink.disconnect uplink);
          let nat = Netcore.My_nat.create ~max_entries:(nat_table_size ()) in
          let router =
            Router.create
              ~config:{ Router.client_gw = config.Dao.client_gw; virtual_dns = config.virtual_dns }
              ~nat ~uplink ~memory_ok:Memory_pressure.ok ~gro:(Clients.client_gro ()) ()
          in
          let uplink_listener =
            let* r =
              Uplink.listen uplink ~rx_batch:(Router.uplink_batch router)
                ~accept:(fun () -> Router.accepts_frame router)
                ~ipv4:(Router.uplink_ipv4 router)
            in
            (match r with
             | Ok () -> Log.err (fun f -> f "uplink receive loop stopped")
             | Error e -> Log.err (fun f -> f "uplink receive loop failed: %a" Igc.Nic.pp_error e));
            Lwt.return_unit
          in
          let on_change () = Router.uplink_changed router in
          let* () =
            match static with
            | Some a ->
                let* () = Uplink.set_addr uplink a in
                Option.iter (fun f -> f true) on_bound;
                on_change ()
            | None ->
                Lwt.async (fun () ->
                    Lwt.catch
                      (fun () -> Uplink.dhcp ?on_bound uplink ~on_change)
                      (fun e ->
                        Log.err (fun f -> f "DHCP client failed: %s" (Printexc.to_string e));
                        Lwt.return_unit));
                Lwt.return_unit
          in
          let resolver = Router.dns_resolver router in
          let* () = Dao.set_iptables_error qubesDB "" in
          Netcore.Alloc_prof.start (alloc_profile ());
          (let o = gc_space_overhead () in
           Gc.set { (Gc.get ()) with space_overhead = o };
           Log.info (fun f -> f "GC space_overhead %d" o));
          Command.status := status uplink router nat notifier;
          Memory_pressure.init ();
          Igc.Nic.on_out_of_memory nic (fun () -> ignore (Memory_pressure.status ()));
          Lwt.async (fun () ->
              every 300 (fun () -> Log.info (fun f -> f "status %s" (status uplink router nat notifier ()))));
          let* () =
            Lwt.choose
              [ agent_listener; uplink_listener; Clients.wait_clients ~router ~resolver qubesDB; shutdown_rq ]
          in
          (* Stop the NIC's DMA before Xen takes this memory back. *)
          Log.info (fun f -> f "shutting down");
          let* () = Uplink.disconnect uplink in
          Mirage_sleep.ns (Duration.of_sec 1)))
