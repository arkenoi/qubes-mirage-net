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

let src = Logs.Src.create "unikernel" ~doc:"Main unikernel code"

module Log = (val Logs.src_log src : Logs.LOG)
module Uplink = Netcore.Uplink
module Router = Netcore.Router

let nat_table_size =
  let doc =
    Arg.info ~doc:"NAT entries, shared by all clients (a connection takes two; about 300 bytes each)."
      [ "nat-table-size" ]
  in
  Mirage_runtime.register_arg Arg.(value & opt int 16_384 doc)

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

let status uplink router () =
  let nic = Uplink.nic uplink in
  let c = Router.counters router in
  let s = Igc.Nic.get_stats_counters nic in
  Fmt.str
    "link=%s uplink=[%a] mac=%a rx_pkts=%lu tx_pkts=%lu rx_errors=%d rx_busy_drops=%d hw=[%a] bad_checksum=%d \
     unparseable=%d dns_redirected=%d arp_drops=%d link_down_drops=%d async_errors=%d mem_free=%.0f%%"
    (Option.value ~default:"down" (Igc.Nic.link nic))
    Fmt.(option ~none:(any "none") Uplink.pp_addr)
    (Uplink.addr uplink) Macaddr.pp (Uplink.mac uplink) s.Mirage_net.rx_pkts s.Mirage_net.tx_pkts
    (Igc.Nic.rx_errors nic) (Igc.Nic.rx_busy_drops nic) Igc.Nic.pp_counters (Igc.Nic.hw_counters nic)
    c.Router.bad_checksum c.unparseable c.dns_redirected (Uplink.arp_drops uplink) (Uplink.link_down_drops uplink)
    !async_errors
    (100. *. Memory_pressure.fraction_free ())

let rec every seconds f =
  let* () = Mirage_sleep.ns (Duration.of_sec seconds) in
  f ();
  every seconds f

(* Without a usable uplink, stay up for qrexec, so that liteqube.NetStatus
   and the console say why, until dom0 shuts us down. *)
let degraded ~agent_listener ~shutdown_rq why =
  Log.err (fun f -> f "%s" why);
  Command.status := (fun () -> "FAILED: " ^ why);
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
  match static_addr () with
  | Error e -> degraded ~agent_listener ~shutdown_rq ("bad command line (qvm-prefs kernelopts): " ^ e)
  | Ok static -> (
      let* uplink =
        Lwt.catch
          (fun () -> Lwt.map Result.ok (Uplink.connect ()))
          (fun e -> Lwt.return (Error (Printexc.to_string e)))
      in
      match uplink with
      | Error e -> degraded ~agent_listener ~shutdown_rq ("no uplink: " ^ e)
      | Ok uplink ->
          (* However this unikernel ends (return, exit, uncaught exception),
             stop the NIC's DMA first: Xen is about to take this memory back. *)
          Mirage_runtime.at_exit (fun () -> Uplink.disconnect uplink);
          let nat = Netcore.My_nat.create ~max_entries:(nat_table_size ()) in
          let router =
            Router.create
              ~config:{ Router.client_gw = config.Dao.client_gw; virtual_dns = config.virtual_dns }
              ~nat ~uplink ~memory_ok:Memory_pressure.ok
          in
          let uplink_listener =
            let* r = Uplink.listen uplink ~ipv4:(Router.uplink_ipv4 router) in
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
                on_change ()
            | None ->
                Lwt.async (fun () ->
                    Lwt.catch
                      (fun () -> Uplink.dhcp uplink ~on_change)
                      (fun e ->
                        Log.err (fun f -> f "DHCP client failed: %s" (Printexc.to_string e));
                        Lwt.return_unit));
                Lwt.return_unit
          in
          let resolver = Router.dns_resolver router in
          let* () = Dao.set_iptables_error qubesDB "" in
          Command.status := status uplink router;
          Memory_pressure.init ();
          Lwt.async (fun () -> every 300 (fun () -> Log.info (fun f -> f "status %s" (status uplink router ()))));
          let* () =
            Lwt.choose
              [ agent_listener; uplink_listener; Clients.wait_clients ~router ~resolver qubesDB; shutdown_rq ]
          in
          (* Stop the NIC's DMA before Xen takes this memory back. *)
          Log.info (fun f -> f "shutting down");
          let* () = Uplink.disconnect uplink in
          Mirage_sleep.ns (Duration.of_sec 1))
