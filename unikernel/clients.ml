(* From qubes-mirage-firewall 0.9.5's dispatcher.ml (Copyright 2015-2024,
   the Qubes Mirage Firewall authors), modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   The client side: a netback for every client vif that appears in
   XenStore (backend/vif/<domid>/<n>), the client's Qubes firewall rules
   from QubesDB (/qubes-firewall/<ip>/NNNN, re-read on every change), and
   each frame handed to Netcore.Router. Unchanged in substance from the
   firewall, except that the routing core is shared with the QEMU tests. *)

open Lwt.Infix
module Netback = Client_vif.Netback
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

class client_iface eth backend ~domid ~(gateway_ip : Ipaddr.V4.t) ~client_ip client_mac =
  let log_header = Fmt.str "dom%d:%a" domid Ipaddr.V4.pp client_ip in
  let eth_size = Ethernet.Packet.sizeof_ethernet in
  object (self)
    val mutable rules = []
    val mutable pending = 0
    val large = Netcore.Large_budget.create () (* of them, packets over the MTU (Gro's) *)
    val mutable dropped = 0
    val mutable send_errors = 0 (* per packet, and a hostile client can cause them: rate-limited *)
    (* Lwt.wait, not Lwt.task: the pick in writev cancels the branch that
       loses, which must leave [gone] pending for the next write. *)
    val gone = Lwt.wait ()
    method shutdown = let p, u = gone in if Lwt.is_sleeping p then Lwt.wakeup_later u ()
    val mutable has_address = false (* see Address: without it, nothing is taken from the client or sent to it *)
    method has_address = has_address
    method set_has_address b = has_address <- b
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
       while Large_budget.max of them wait for its ring, so a client that
       stops reading holds 256 KB of them at most, not 256 frames of 64 KB
       (max_pending_writes counts frames) *)
    method max_ipv4 =
      Netcore.Large_budget.max_ipv4 large ~mtu:(Netback.mtu backend)
        ~max_frame_ipv4:(Netback.max_frame_size backend - eth_size)

    method mtu = Netback.mtu backend

    (* Ethernet.write takes no more than the MTU: the header is ours here *)
    method write_ipv4 ~gso_size size fill =
      let header =
        Ethernet.Packet.make_cstruct
          { Ethernet.Packet.source = ClientEth.mac eth; destination = client_mac; ethertype = `IPv4 }
      in
      Netcore.Large_budget.write large ~mtu:(Netback.mtu backend) ~size (fun () ->
          self#send (fun () ->
              Netback.write_gso backend ~size:(eth_size + size) ~gso_size (fun b ->
                  Cstruct.blit header 0 b 0 eth_size;
                  eth_size + max 0 (fill (Cstruct.shift b eth_size)))
              >|= Result.map_error (Fmt.str "%a" Netback.pp_error)))

    method private send write =
      if not (has_address && Lwt.is_sleeping (fst gone)) then Lwt.return_unit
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

(* Listen on a new client's interface, and follow its firewall rules, until
   the connection ends. [applied]: the rules under which each address has its
   connections in the NAT table, whichever vif they were made over. *)
let conf_vif vif backend ~client_ip ~iface ~router ~resolver ~applied ~cleanup_tasks qubesDB =
  let { Dao.ClientVif.domid; device_id } = vif in
  Log.info (fun f -> f "Client %d:%d (IP: %a) ready" domid device_id Ipaddr.V4.pp client_ip);
  let link = (iface :> Netcore.Fw_utils.client_link) in
  let qubesdb_updater =
    Lwt.catch
      (fun () ->
        let rec update current_db =
          Qubes.DB.got_new_commit qubesDB (Dao.db_root client_ip) current_db >>= fun new_db ->
          iface#set_rules new_db;
          let new_rules = iface#get_rules in
          if Ipaddr.V4.Map.find_opt client_ip !applied = Some new_rules then
            Log.info (fun m -> m "Rules did not change for %a" Ipaddr.V4.pp client_ip)
          else begin
            Log.info (fun m ->
                m "New firewall rules for %a@.%a" Ipaddr.V4.pp client_ip
                  Fmt.(list ~sep:(any "@.") Pf_qubes.Parse_qubes.pp_rule)
                  new_rules);
            (* the new rules might deny connections the old ones allowed.
               This goes through the whole table: not for a client that only
               closes and comes back, as often as it likes. *)
            Netcore.My_nat.remove_connections router.Router.nat client_ip;
            applied := Ipaddr.V4.Map.add client_ip new_rules !applied
          end;
          update new_db
        in
        update Qubes.DB.KeyMap.empty)
      (function Lwt.Canceled -> Lwt.return_unit | e -> Lwt.fail e)
  in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel qubesdb_updater);
  let fixed_arp = Netcore.Client_eth.ARP.create ~net:router.Router.clients link in
  let fragment_cache = ref (Fragments.Cache.empty (256 * 1024)) in
  (* Netback 2.1.9 waits for each frame's callback before it reads the next
     frame and answers the client's TX requests, and the router can sleep on
     a frame: up to about 8 s while ARP looks for a next hop that does not
     answer, or for a dsthost lookup. One such frame held all of this
     client's traffic (2026-12-15 audit, clients-2). So each handler runs on
     its own, as netback 2.1.6 ran them (qubes-mirage-firewall, built with
     2.1.8 or later, waits for each): one that does not sleep still finishes
     before the next frame is read, so order is kept, but one that sleeps
     can be overtaken by the client's later frames. The callback waits only
     for room in the NIC's TX ring, so that a client sending faster than
     the wire is held in its own ring instead of having frames dropped (R1
     of the review of those fixes); the netback then answers its TX requests
     only once the frame is handed on. See Netcore.Client_frames. A callback
     that sleeps across the client's close is safe with
     patches/mirage-net-xen-2.1.9-close.patch (clients-3). *)
  let frames = Netcore.Client_frames.create ~log_header:link#log_header in
  let room () = Netcore.Uplink.wait_room router.Router.uplink in
  let listener =
    Lwt.catch
      (fun () ->
        Netback.listen_gso backend ~header_size:Ethernet.Packet.sizeof_ethernet (fun frame gso ->
            match Ethernet.Packet.of_cstruct frame with
            | _ when not iface#has_address -> Lwt.return_unit
            | Error err ->
                Log.debug (fun f -> f "%s: invalid Ethernet frame: %s" link#log_header err);
                Lwt.return_unit
            | Ok (eth, payload) -> (
                match eth.Ethernet.Packet.ethertype with
                | `ARP ->
                    (* answered on this link, nothing for the uplink *)
                    Netcore.Client_frames.dispatch frames (fun () ->
                        Router.client_handle_arp ~fixed_arp ~iface:link payload)
                | `IPv4 ->
                    Netcore.Client_frames.dispatch ~room frames (fun () ->
                        Router.client_handle_ipv4 ?gso fragment_cache ~iface:link ~router resolver payload)
                | `IPv6 -> Lwt.return_unit (* not routed, as in the firewall *)))
        >|= Netcore.Fw_utils.or_raise "Listen on client interface" Netback.pp_error)
      (function Lwt.Canceled -> Lwt.return_unit | e -> Lwt.fail e)
  in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Lwt.cancel listener);
  (* The cleanup tasks cancel both when the client goes away (a cancel that
     lands in the callback's wait for room ends the listener, see
     patches/mirage-net-xen-2.1.9-close.patch). A client controls its
     netback rings: netback 2.1.9 logs a malformed request and goes on (the
     log is limited, see Netcore.Log_limit), and ring indices out of range
     are ignored (patches/shared-memory-ring-3.2.1-indices.patch), so
     whatever it does stops its own traffic, not everyone's. *)
  Lwt.pick [ qubesdb_updater; listener ]

(* A client vif's frontend has connected (Client_vif) *)
let add_client ~router ~resolver ~addresses ~place ~applied vif client_ip qubesDB backend ~cleanup_tasks =
  let domid = vif.Dao.ClientVif.domid in
  ClientEth.connect backend >>= fun eth ->
  let client_mac = Netback.frontend_mac backend in
  let gateway_ip = Router.client_gw router in
  let iface = new client_iface eth backend ~domid ~gateway_ip ~client_ip client_mac in
  Cleanup.on_cleanup cleanup_tasks (fun () -> iface#shutdown);
  let link = (iface :> Netcore.Fw_utils.client_link) in
  let gain () =
    iface#set_has_address true;
    (* at once: whoever had it before has been removed *)
    Lwt.async (fun () -> Router.add_client router link)
  and lose () =
    iface#set_has_address false;
    Router.remove_client router link
  in
  let holder = Address.take addresses client_ip place ~name:iface#log_header ~gain ~lose in
  Cleanup.on_cleanup cleanup_tasks (fun () -> Address.release addresses client_ip holder);
  conf_vif vif backend ~client_ip ~iface ~router ~resolver ~applied ~cleanup_tasks qubesDB

(* Watch XenStore for clients coming and going. *)
let wait_clients ~router ~resolver qubesDB =
  let clients : Client_vif.t Dao.VifMap.t ref = ref Dao.VifMap.empty in
  let last_set = ref Dao.VifMap.empty in
  let addresses = Address.create () in
  let applied = ref Ipaddr.V4.Map.empty in
  let rec serve key ipaddr =
    Log.info (fun f -> f "add client vif %a with IP %a" Dao.ClientVif.pp key Ipaddr.V4.pp ipaddr);
    let client, served =
      Client_vif.serve key ~accept_gso:(client_gso ())
        (add_client ~router ~resolver ~addresses ~place:(Address.new_place ()) ~applied key ipaddr qubesDB)
    in
    clients := Dao.VifMap.add key client !clients;
    (* dom0 can make the vif again before we have seen that it was gone, and
       before this one has ended: nothing more may tell us of it then *)
    Lwt.on_success served (fun made_again ->
        applied := Ipaddr.V4.Map.remove ipaddr !applied;
        match Dao.VifMap.find key !clients with
        | Some current when current == client ->
            clients := Dao.VifMap.remove key !clients;
            if made_again then Option.iter (serve key) (Dao.VifMap.find key !last_set)
        | _ -> ())
  in
  Dao.watch_clients @@ fun new_set ->
  last_set := new_set;
  Dao.VifMap.iter
    (fun key client ->
      if not (Dao.VifMap.mem key new_set) then begin
        clients := Dao.VifMap.remove key !clients;
        Log.info (fun f -> f "client %a has gone" Dao.ClientVif.pp key);
        Client_vif.stop client
      end)
    !clients;
  Dao.VifMap.iter (fun key ipaddr -> if not (Dao.VifMap.mem key !clients) then serve key ipaddr) new_set;
  Lwt.return_unit
