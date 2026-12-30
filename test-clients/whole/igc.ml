(* New for qubes-mirage-net's native test of the client side: in place of the
   driver (igc/), a card whose wire the test holds, and no DHCP. As much of
   both as netcore/ names. *)
module Nic = struct
  type error = [ Mirage_net.Net.error | `Hw of string ]

  let pp_error ppf = function `Hw s -> Fmt.string ppf s | #Mirage_net.Net.error as e -> Mirage_net.Net.pp_error ppf e

  type t = {
    sent : string Queue.t; (* frames, on their way to the LAN *)
    mutable receive : Cstruct.t -> bool -> unit Lwt.t;
    stats : Mirage_net.stats;
  }

  let max_tx_frame = 1514
  let mac _ = Macaddr.of_string_exn "02:00:00:00:00:01"
  let mtu _ = 1500
  let link _ = Some "up"
  let on_link_change _ _ = ()
  let get_stats_counters t = t.stats
  let reset_stats_counters t = Mirage_net.Stats.reset t.stats

  let connect ?qemu_igb:_ ?rx_test:_ ?idle_poll_ms:_ ?rx_gather_us:_ ?flow_control:_ () =
    Lwt.return
      { sent = Queue.create (); receive = (fun _ _ -> Lwt.return_unit); stats = Mirage_net.Stats.create () }

  let write t ~size fill =
    let b = Cstruct.create size in
    Queue.add (Cstruct.to_string ~len:(fill b) b) t.sent;
    Lwt.return (Ok ())

  let write_tso t ~mss:_ frame = Queue.add (Cstruct.to_string frame) t.sent; Lwt.return (Ok ())
  let wait_room _ = Lwt.return_unit
  let listen_csum ?rx_batch:_ ?accept:_ t fn = t.receive <- fn; fst (Lwt.wait ())
  let listen t ~header_size:_ fn = listen_csum t (fun frame _ -> fn frame)
  let disconnect _ = Lwt.return_unit
end

module Dhcp = struct
  type lease = { cidr : Ipaddr.V4.Prefix.t; gateway : Ipaddr.V4.t option; dns : Ipaddr.V4.t list }
  type t = unit

  let create ~mac:_ ~send:_ = ()
  let is_reply _ = false
  let input () _ = Lwt.return_unit
  let acquire () = fst (Lwt.wait ())
  let maintain ?on_bound:_ () ~on_change:_ = Lwt.return_unit
  let link_hook () ~up:_ _ = ()
end
