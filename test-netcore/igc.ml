(* In place of the driver (igc/): a network card whose wire the test holds,
   and a DHCP client that has its lease. Only what netcore/ uses of them. *)

module Nic = struct
  type error = [ Mirage_net.Net.error | `Hw of string ]

  let pp_error ppf = function `Hw s -> Fmt.string ppf s | #Mirage_net.Net.error as e -> Mirage_net.Net.pp_error ppf e

  type t = {
    mac : Macaddr.t;
    mutable link : string option;
    mutable link_hooks : (string option -> unit) list;
    mutable receive : Cstruct.t -> bool -> unit Lwt.t;
    mutable accept : unit -> bool; (* asked before a frame is copied *)
    sent : string Queue.t; (* frames, on their way to the LAN *)
    stats : Mirage_net.stats;
  }

  let max_tx_frame = 1514
  let mac t = t.mac
  let mtu _ = 1500
  let link t = t.link
  let on_link_change t f = t.link_hooks <- t.link_hooks @ [ f ]
  let get_stats_counters t = t.stats
  let reset_stats_counters t = Mirage_net.Stats.reset t.stats

  let connect ?qemu_igb:_ ?rx_test:_ ?idle_poll_ms:_ ?rx_gather_us:_ ?flow_control:_ () =
    Lwt.return
      { mac = Macaddr.of_string_exn "02:00:00:00:00:01"; link = Some "up"; link_hooks = [];
        receive = (fun _ _ -> Lwt.return_unit); accept = (fun () -> true); sent = Queue.create (); stats = Mirage_net.Stats.create () }

  let put t size fill =
    if t.link = None then Lwt.return (Error `Disconnected)
    else begin
      let b = Cstruct.create size in
      let n = fill b in
      if n <= 0 || n > size then Lwt.return (Error `Invalid_length)
      else begin
        Queue.add (Cstruct.to_string ~len:n b) t.sent;
        Lwt.return (Ok ())
      end
    end

  let write t ~size fill = put t (max size 60) fill

  let write_tso t ~mss:_ frame =
    put t (Cstruct.length frame) (fun b ->
        Cstruct.blit frame 0 b 0 (Cstruct.length frame);
        Cstruct.length frame)

  let wait_room _ = Lwt.return_unit

  let listen_csum ?rx_batch:_ ?(accept = fun () -> true) t fn =
    t.receive <- fn;
    t.accept <- accept;
    fst (Lwt.wait ())

  let listen t ~header_size:_ fn = listen_csum t (fun frame _ -> fn frame)
  let disconnect _ = Lwt.return_unit
  let set_link t l = t.link <- l; List.iter (fun f -> f l) t.link_hooks
end

module Dhcp = struct
  type lease = {
    cidr : Ipaddr.V4.Prefix.t;
    gateway : Ipaddr.V4.t option;
    dns : Ipaddr.V4.t list;
    seconds : int;
    t1 : int option;
  }

  type t = unit

  let create ~mac:_ ~send:_ = ()
  let is_reply _ = false
  let input () _ = Lwt.return_unit
  let acquire () = fst (Lwt.wait ())
  let maintain ?on_bound:_ () ~on_change:_ = Lwt.return_unit
  let link_hook () ~up:_ _ = ()
end
