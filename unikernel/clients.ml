(* From qubes-mirage-firewall 0.9.5's dispatcher.ml (Copyright 2015-2024,
   the Qubes Mirage Firewall authors), modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   The client side: a netback for every client vif that appears in
   XenStore (backend/vif/<domid>/<n>), the client's Qubes firewall rules
   from QubesDB (/qubes-firewall/<ip>/NNNN, re-read on every change), and
   each frame handed to Netcore.Router. Unchanged in substance from the
   firewall, except that the routing core is shared with the QEMU tests. *)

open Lwt.Infix
module Netback = Netif.Make (Xenstore.Make (Xen_os.Xs))
module ClientEth = Ethernet.Make (Netback)
module Router = Netcore.Router

(* EXPERIMENTAL, off by default: never run on Xen. *)
let client_gso =
  let doc =
    Cmdliner.Arg.info
      ~doc:
        "Take GSO frames from client qubes (feature-gso-tcpv4): TCP of up to 64 KB, which the NIC cuts into \
         segments of the client's size (TSO). EXPERIMENTAL."
      [ "client-gso" ]
  in
  Mirage_runtime.register_arg Cmdliner.Arg.(value & opt bool false doc)

(* EXPERIMENTAL, off by default: never run on Xen. *)
let client_gro =
  let doc =
    Cmdliner.Arg.info
      ~doc:
        "Coalesce TCP segments from the uplink into packets of up to 64 KB for client qubes that take them \
         (feature-gso-tcpv4). EXPERIMENTAL."
      [ "client-gro" ]
  in
  Mirage_runtime.register_arg Cmdliner.Arg.(value & opt bool false doc)

let src = Logs.Src.create "clients" ~doc:"Client qubes"

module Log = (val Logs.src_log src : Logs.LOG)

(* Frames waiting for room in one client's RX ring (netback blocks until the
   client posts buffers): beyond this, dropped, so a client that stops
   reading cannot fill our memory. Those still waiting when the client goes
   are dropped then ([shutdown]). *)
let max_pending_writes = 256
let max_large_pending = 4

(* Handlers of one client's frames that may sleep at once, and frames
   dropped because that many were sleeping (all clients). Above the
   uplink's 64 ARP waits and the driver's 64 TX-slot waits together, so that
   a client that reads its ring reaches it only through `dsthost=` lookups
   (one that stops reading it can also fill it with ARP replies waiting for
   its ring): at the cap every frame of the client is dropped, the
   gateway's too. *)
let max_sleeping = 256
let busy_drops = ref 0

class client_iface eth backend ~domid ~(gateway_ip : Ipaddr.V4.t) ~client_ip client_mac =
  let log_header = Fmt.str "dom%d:%a" domid Ipaddr.V4.pp client_ip in
  let eth_size = Ethernet.Packet.sizeof_ethernet in
  object (self)
    val mutable rules = []
    val mutable pending = 0
    val mutable large_pending = 0 (* of them, packets over the MTU (Gro's) *)
    val mutable dropped = 0
    val mutable send_errors = 0 (* per packet, and a hostile client can cause them: rate-limited *)
    (* Lwt.wait, not Lwt.task: the pick in writev cancels the branch that
       loses, which must leave [gone] pending for the next write. *)
    val gone = Lwt.wait ()
    method shutdown = let p, u = gone in if Lwt.is_sleeping p then Lwt.wakeup_later u ()
    method get_rules : Pf_qubes.Parse_qubes.rule list = rules
    method set_rules new_db = rules <- Dao.read_rules new_db client_ip
    method my_mac = ClientEth.mac eth
    method other_mac = client_mac
    method my_ip = gateway_ip
    method other_ip = client_ip

    method writev proto fillfn =
      self#send (fun () ->
          ClientEth.write eth client_mac proto fillfn >|= Result.map_error (Fmt.str "%a" ClientEth.pp_error))

    (* 65535 once the client's netfront asked for large packets; the MTU
       while [max_large_pending] of them wait for its ring, so a client
       that stops reading holds 256 KB of them at most, not 256 frames of
       64 KB (max_pending_writes counts frames) *)
    method max_ipv4 =
      if large_pending >= max_large_pending then Netback.mtu backend
      else Netback.max_frame_size backend - eth_size

    (* Ethernet.write takes no more than the MTU: the header is ours here *)
    method write_ipv4 size fill =
      let header =
        Ethernet.Packet.make_cstruct
          { Ethernet.Packet.source = ClientEth.mac eth; destination = client_mac; ethertype = `IPv4 }
      in
      let large = size > Netback.mtu backend in
      if large then large_pending <- large_pending + 1;
      Lwt.finalize
        (fun () ->
          self#send (fun () ->
              Netback.write backend ~size:(eth_size + size) (fun b ->
                  Cstruct.blit header 0 b 0 eth_size;
                  eth_size + max 0 (fill (Cstruct.shift b eth_size)))
              >|= Result.map_error (Fmt.str "%a" Netback.pp_error)))
        (fun () ->
          if large then large_pending <- large_pending - 1;
          Lwt.return_unit)

    method private send write =
      if not (Lwt.is_sleeping (fst gone)) then Lwt.return_unit
      else if pending >= max_pending_writes then begin
        dropped <- dropped + 1;
        if dropped land 1023 = 1 then
          Log.warn (fun f -> f "%s: not reading its ring, dropping (%d so far)" log_header dropped);
        Lwt.return_unit
      end
      else begin
        pending <- pending + 1;
        Lwt.finalize
          (fun () ->
            Lwt.catch
              (fun () ->
                Lwt.pick
                  [ (write () >|= function
                     | Ok () -> ()
                     | Error e ->
                         send_errors <- send_errors + 1;
                         if send_errors land 1023 = 1 then
                           Log.warn (fun f -> f "%s: error trying to send: @[%s@] (%d so far)" log_header e
                                        send_errors));
                    fst gone ])
              (fun ex ->
                (* Usually Netback_shutdown, because the client disconnected;
                   or a ring the client filled with bad grant references *)
                send_errors <- send_errors + 1;
                if send_errors land 1023 = 1 then
                  Log.warn (fun f -> f "%s: exception trying to send: @[%s@] (%d so far)" log_header
                               (Printexc.to_string ex) send_errors);
                Lwt.return_unit))
          (fun () ->
            pending <- pending - 1;
            Lwt.return_unit)
      end

    method log_header = log_header
  end

(* Listen on a new client's interface, and follow its firewall rules. *)
let conf_vif vif backend ~client_ip ~iface ~router ~resolver ~cleanup_tasks qubesDB =
  let { Dao.ClientVif.domid; device_id } = vif in
  Log.info (fun f -> f "Client %d:%d (IP: %a) ready" domid device_id Ipaddr.V4.pp client_ip);
  let link = (iface :> Netcore.Fw_utils.client_link) in
  let qubesdb_updater =
    Lwt.catch
      (fun () ->
        let rec update current_db current_rules =
          Qubes.DB.got_new_commit qubesDB (Dao.db_root client_ip) current_db >>= fun new_db ->
          iface#set_rules new_db;
          let new_rules = iface#get_rules in
          if current_rules = new_rules then
            Log.info (fun m -> m "Rules did not change for %a" Ipaddr.V4.pp client_ip)
          else begin
            Log.info (fun m ->
                m "New firewall rules for %a@.%a" Ipaddr.V4.pp client_ip
                  Fmt.(list ~sep:(any "@.") Pf_qubes.Parse_qubes.pp_rule)
                  new_rules);
            (* the new rules might deny connections the old ones allowed *)
            Netcore.My_nat.remove_connections router.Router.nat client_ip
          end;
          update new_db new_rules
        in
        update Qubes.DB.KeyMap.empty [])
      (function Lwt.Canceled -> Lwt.return_unit | e -> Lwt.fail e)
  in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel qubesdb_updater);
  let fixed_arp = Netcore.Client_eth.ARP.create ~net:router.Router.clients link in
  let fragment_cache = ref (Fragments.Cache.empty (256 * 1024)) in
  (* Netback 2.1.9 waits for each frame's handler before it reads the next
     frame and answers the client's TX requests, and the router can sleep on
     a frame: up to about 8 s while ARP looks for a next hop that does not
     answer, or waiting for a TX descriptor or a dsthost lookup. One such
     frame held all of this client's traffic, and by reading the netback (not
     observed) a close during the sleep could let it touch the unmapped rings
     afterwards (2026-12-15 audit, clients-2 and clients-3). So each handler
     runs on its own, as with netback 2.1.6 and in qubes-mirage-firewall: one
     that does not sleep still finishes before the next frame is read, so
     order is kept, but one that sleeps can be overtaken by the client's
     later frames. At most [max_sleeping] of this client's handlers sleep at
     once; frames past that are dropped and counted. *)
  let sleeping = ref 0 in
  let detach handle =
    if !sleeping >= max_sleeping then incr busy_drops
    else begin
      let p =
        Lwt.catch handle (fun e ->
            Log.msg (Netcore.Fw_utils.level_for "client handler") (fun f ->
                f "%s: frame handler failed: %s" link#log_header (Printexc.to_string e));
            Lwt.return_unit)
      in
      match Lwt.state p with
      | Lwt.Sleep ->
          incr sleeping;
          Lwt.on_termination p (fun () -> decr sleeping)
      | Lwt.Return () | Lwt.Fail _ -> ()
    end;
    Lwt.return_unit
  in
  let listener =
    Lwt.catch
      (fun () ->
        Netback.listen_gso backend ~header_size:Ethernet.Packet.sizeof_ethernet (fun frame gso ->
            match Ethernet.Packet.of_cstruct frame with
            | Error err ->
                Log.debug (fun f -> f "%s: invalid Ethernet frame: %s" link#log_header err);
                Lwt.return_unit
            | Ok (eth, payload) -> (
                match eth.Ethernet.Packet.ethertype with
                | `ARP -> detach (fun () -> Router.client_handle_arp ~fixed_arp ~iface:link payload)
                | `IPv4 -> detach (fun () -> Router.client_handle_ipv4 ?gso fragment_cache ~iface:link ~router resolver payload)
                | `IPv6 -> Lwt.return_unit (* not routed, as in the firewall *)))
        >|= Netcore.Fw_utils.or_raise "Listen on client interface" Netback.pp_error)
      (function Lwt.Canceled -> Lwt.return_unit | e -> Lwt.fail e)
  in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel listener);
  (* The cleanup tasks cancel both when the client goes away. A client
     controls its netback rings: netback 2.1.9 logs a malformed request and
     goes on (the log is limited, see Netcore.Log_limit), and ring indices
     out of range are ignored (patches/shared-memory-ring-3.2.1-indices.patch),
     so whatever it does stops its own traffic, not everyone's. *)
  Lwt.async (fun () ->
      Lwt.catch
        (fun () -> Lwt.pick [ qubesdb_updater; listener ])
        (fun e ->
          Log.err (fun f -> f "%s: client link failed (%s): disconnected" link#log_header (Printexc.to_string e));
          Cleanup.cleanup cleanup_tasks;
          Lwt.return_unit));
  Lwt.return_unit

(* A new client vif was found in XenStore: connect to it. *)
let add_client ~router ~resolver vif client_ip qubesDB ~cleanup_tasks =
  Log.info (fun f -> f "add client vif %a with IP %a" Dao.ClientVif.pp vif Ipaddr.V4.pp client_ip);
  let { Dao.ClientVif.domid; device_id } = vif in
  Netback.make_backend ~accept_gso:(client_gso ()) ~domid ~device_id () >>= fun backend ->
  ClientEth.connect backend >>= fun eth ->
  let client_mac = Netback.frontend_mac backend in
  let gateway_ip = Router.client_gw router in
  let iface = new client_iface eth backend ~domid ~gateway_ip ~client_ip client_mac in
  Cleanup.on_cleanup cleanup_tasks (fun () -> iface#shutdown);
  let link = (iface :> Netcore.Fw_utils.client_link) in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Router.remove_client router link);
  (* waits while an older client still holds the address; cancelled if this
     one goes first *)
  let adding = Router.add_client router link in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel adding);
  Lwt.async (fun () ->
      Lwt.catch
        (fun () -> adding)
        (function
          | Lwt.Canceled -> Lwt.return_unit
          | ex ->
              Log.warn (fun f -> f "Error with client %a: %s" Dao.ClientVif.pp vif (Printexc.to_string ex));
              Lwt.return_unit));
  Lwt.catch
    (fun () -> conf_vif vif backend ~client_ip ~iface ~router ~resolver ~cleanup_tasks qubesDB)
    (fun exn ->
      Log.warn (fun f -> f "Error with client %a: %s" Dao.ClientVif.pp vif (Printexc.to_string exn));
      Lwt.return_unit)

(* Watch XenStore for clients coming and going. *)
let wait_clients ~router ~resolver qubesDB =
  let clients : Cleanup.t Dao.VifMap.t ref = ref Dao.VifMap.empty in
  Dao.watch_clients @@ fun new_set ->
  Dao.VifMap.iter
    (fun key cleanup ->
      if not (Dao.VifMap.mem key new_set) then begin
        clients := Dao.VifMap.remove key !clients;
        Log.info (fun f -> f "client %a has gone" Dao.ClientVif.pp key);
        Cleanup.cleanup cleanup
      end)
    !clients;
  Dao.VifMap.iter
    (fun key ipaddr ->
      if not (Dao.VifMap.mem key !clients) then begin
        let cleanup_tasks = Cleanup.create () in
        Lwt.async (fun () ->
            Lwt.catch
              (fun () -> add_client ~router ~resolver key ipaddr qubesDB ~cleanup_tasks)
              (function
                | Xs_protocol.Error _ ->
                    Log.warn (fun f -> f "Client %a has not terminated its vif initialisation" Dao.ClientVif.pp key);
                    Lwt.return_unit
                | e ->
                    Log.warn (fun f -> f "Client %a: %s" Dao.ClientVif.pp key (Printexc.to_string e));
                    Lwt.return_unit));
        clients := Dao.VifMap.add key cleanup_tasks !clients
      end)
    new_set;
  Lwt.return_unit
