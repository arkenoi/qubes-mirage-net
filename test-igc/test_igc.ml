(* New for qubes-mirage-net: the driver (igc/nic.ml) against a simulated card
   (card.ml) whose transmitter stands still, or only seems to. *)
open Lwt.Infix
module N = Nic

let failed = ref 0
let passed = ref 0

let check name ok fmt =
  Printf.ksprintf
    (fun s ->
      incr (if ok then passed else failed);
      Printf.printf "%s %s: %s\n%!" (if ok then "PASS" else "FAIL") name s)
    fmt

(* What the driver logs at error level *)
let errors = ref []

let () =
  let report _src level ~over k msgf =
    msgf (fun ?header:_ ?tags:_ fmt ->
        Format.kasprintf
          (fun s ->
            if level = Logs.Error then errors := s :: !errors;
            over ();
            k ())
          fmt)
  in
  Logs.set_reporter { Logs.report };
  Logs.set_level (Some Logs.Info)

(* Time passes, 10 ms at a time; [f] runs after each step *)
let step () =
  Mirage_sleep.pass (Card.ms 10);
  while Lwt.paused_count () > 0 do Lwt.wakeup_paused () done

let run ?(f = fun () -> ()) seconds =
  for _ = 1 to int_of_float (seconds *. 100.) do
    step ();
    f ()
  done

let frame n = Printf.sprintf "\x02\x00\x00\x00\x00\x01\x00\x1b\x21\x5a\x5b\x5c\x08\x00frame %8d%s" n (String.make 60 '.')

(* What became of a write: [None] while it waits *)
let write nic n =
  let result = ref None and f = frame n in
  Lwt.async (fun () ->
      N.write nic ~size:(String.length f) (fun b ->
          Cstruct.blit_from_string f 0 b 0 (String.length f);
          String.length f)
      >|= fun r -> result := Some r);
  result

(* The same with a frame for the NIC to segment *)
let write_tso nic =
  let c = Cstruct.create (14 + 40 + 3000) in
  let result = ref None in
  Cstruct.BE.set_uint16 c 12 0x0800;
  Cstruct.set_uint8 c 14 0x45;
  Cstruct.BE.set_uint16 c 16 (40 + 3000);
  Cstruct.set_uint8 c 23 6;
  Cstruct.set_uint8 c 46 0x50;
  Lwt.async (fun () -> N.write_tso nic ~mss:1000 c >|= fun r -> result := Some r);
  result

let shown = function
  | None -> "waits"
  | Some (Ok ()) -> "sent"
  | Some (Error e) -> Format.asprintf "%a" N.pp_error e

let sent () = List.rev !Card.sent
let resets () = List.length !Card.resets

(* The driver on a card as good as new, its receive loop running *)
type driver = { nic : N.t; received : int ref; links : string list ref }

let start ?accept ?rx_batch ?rx_gather_us ?flow_control ?(half_duplex = false) () =
  Card.half_duplex := half_duplex;
  Card.(cable := true; stuck := false; reset_helps := true; paused := false; phy_dead := false; nvm := true; flapped := false; xoffs := 0);
  Card.power_on ();
  let nic = ref None in
  Lwt.async (fun () -> N.connect ?rx_gather_us ?flow_control () >|= fun n -> nic := Some n);
  while !nic = None do step () done;
  let nic = Option.get !nic in
  let received = ref 0 and links = ref [] in
  N.on_link_change nic (fun l -> links := (match l with None -> "down" | Some _ -> "up") :: !links);
  Lwt.async (fun () -> N.listen_csum ?rx_batch ?accept nic (fun _ _ -> incr received; Lwt.return_unit) >|= ignore);
  run 2.;
  Card.(sent := []; resets := []; faults := []; lost := 0);
  errors := [];
  { nic; received; links }

(* The end: nothing by DMA any more, and the firmware has the card *)
let quiet () = not Card.(bus_master () || on Regs.rctl Regs.rctl_en || on Regs.tctl Regs.tctl_en || taken ())

let stop d =
  Lwt.async (fun () -> N.disconnect d.nic);
  run 1.

let faults () = String.concat "; " !Card.faults

(* ---- The decision alone ---- *)

let decision () =
  let module W = Watchdog in
  let s n = Card.ms (n * 1000) in
  let look ?(held = false) ?(moved = false) w n head = W.look w ~now:(s n) ~held ~moved ~head in
  let all ?held ?moved head = let w = W.create () in List.init 100 (fun n -> look ?held ?moved w n (head n)) in
  let fine = List.for_all (( = ) W.Fine) in
  check "nothing waits, no link or a pause" (fine (all ~held:true (fun _ -> 7))) "100 s at one place";
  check "the head goes on, no frame is done yet" (fine (all (fun n -> n / 4 mod 256))) "a step every 4 s";
  check "round the ring to the same place" (fine (all ~moved:true (fun _ -> 7))) "frames were done";
  let w = W.create () in
  let r = List.init 12 (fun n -> look w n 7) in
  check "5 s in one place" (List.nth r 5 = W.Restart && fine (List.filteri (fun i _ -> i < 5) r)) "a restart";
  check "and 5 s more" (List.nth r 11 = W.Stall) "said, no restart";
  let r = List.init 53 (fun n -> look w (12 + n) 7) in
  check "a minute after the first restart" (List.nth r 52 = W.Fine && look w 65 7 = W.Restart && fine r) "the next";
  check "counted" (w.stalls = 2 && w.restarts = 2) "%d stalls, %d restarts" w.stalls w.restarts;
  let w = W.create () in
  ignore (look w 0 7);
  ignore (look w 4 7);
  ignore (look ~held:true w 5 0);
  let r = List.init 6 (fun n -> look w (6 + n) 7) in
  check "a pause in between" (List.nth r 5 = W.Restart && fine (List.filteri (fun i _ -> i < 5) r)) "the time begins again"

(* ---- A card that has reason to wait ---- *)

let healthy () =
  let d = start () in
  let n = ref 0 and ok = ref 0 in
  run 600. ~f:(fun () ->
      incr n;
      let r = write d.nic !n in
      if !r = Some (Ok ()) then incr ok;
      if !n mod 7 = 0 then Card.receive (frame !n));
  check "a card at work" (resets () = 0 && !ok = !n && List.length !Card.sent = !n && !(d.received) = !n / 7)
    "10 minutes, %d of %d frames sent, %d received, %d restarts" (List.length !Card.sent) !n !(d.received) (resets ());
  run 600.;
  check "a card with nothing to do" (resets () = 0 && !errors = []) "10 minutes, %d restarts" (resets ());
  let taken = Card.taken () in
  stop d;
  check "it is given back at the end" (taken && quiet ()) "bus mastering %s" (if Card.bus_master () then "on" else "off")

let short_of_memory () =
  let d = start () in
  let collections = ref 0 in
  N.on_out_of_memory d.nic (fun () -> incr collections);
  Cstruct.fail_next := 3;
  for i = 1 to 10 do Card.receive (frame i) done;
  run 1.;
  check "no memory for a frame" (!(d.received) = 7 && N.rx_oom_drops d.nic = 3 && !collections = 1)
    "%d of 10 received, %d dropped, %d collections" !(d.received) (N.rx_oom_drops d.nic) !collections;
  stop d

(* Whoever listens says before each frame whether it may have a buffer: more
   frames than the ring has places, and none is made for them *)
let not_accepted () =
  let accepts = ref true and asked = ref 0 in
  let d = start ~accept:(fun () -> incr asked; !accepts) () in
  let burst n =
    let made = !Cstruct.made and received = !(d.received) and dropped = N.rx_oom_drops d.nic and before = !asked in
    for i = 1 to n do Card.receive (frame i); if i mod 50 = 0 then run 0.01 done;
    run 1.;
    (!Cstruct.made - made, !(d.received) - received, N.rx_oom_drops d.nic - dropped, !asked - before)
  in
  let first = burst 10 in
  accepts := false;
  let short = burst 3000 in
  accepts := true;
  let again = burst 10 in
  let pp (made, received, dropped, asked) =
    Printf.sprintf "%d buffers, %d received, %d dropped, asked %d times" made received dropped asked in
  check "frames nobody has room for" (first = (10, 10, 0, 10) && short = (0, 0, 3000, 3000) && again = (10, 10, 0, 10) && !errors = [])
    "3000: %s; 10 before: %s; 10 after: %s" (pp short) (pp first) (pp again);
  stop d

(* What stood before the link went says nothing of what stands after it *)
let link_flaps () =
  let d = start () in
  Card.stuck := true;
  ignore (write d.nic 1);
  run 4.5;
  Card.flap ();
  run 4.5;
  let before = resets () in
  run 3.;
  check "the link goes and comes while it stands" (before = 0 && resets () = 1 && List.length !(d.links) >= 2)
    "%d restarts 4.5 s later, %d after 3 s more" before (resets ());
  stop d

let without_link () =
  let d = start () in
  Card.stuck := true;
  let r = write d.nic 1 in
  run 0.1;
  Card.(cable := false; stuck := false);
  run 300.;
  let before = resets () in
  Card.cable := true;
  run 2.;
  Card.transmit ();
  run 10.;
  check "no link" (before = 0 && resets () = 0 && !r = Some (Ok ()) && sent () = [ frame 1 ])
    "a frame waited 5 minutes for it: %d restarts, %d sent then" (resets ()) (List.length (sent ()));
  stop d

let held_back () =
  let d = start () in
  Card.paused := true;
  ignore (write d.nic 1);
  run 300.;
  let before = resets () in
  Card.paused := false;
  Card.transmit ();
  run 10.;
  check "a pause the other end asked for" (before = 0 && resets () = 0 && sent () = [ frame 1 ])
    "5 minutes: %d restarts, %d frames sent then" (resets ()) (List.length (sent ()));
  (* seen only in the count of PAUSE frames *)
  Card.stuck := true;
  ignore (write d.nic 2);
  run 300. ~f:Card.xoff;
  Card.stuck := false;
  Card.transmit ();
  run 10.;
  check "one pause after another" (resets () = 0 && sent () = [ frame 1; frame 2 ]) "5 minutes: %d restarts, %d frames sent"
    (resets ()) (List.length (sent ()));
  stop d

(* What the card is told about PAUSE frames, and what it tells the router *)
let flow_control () =
  let both = Regs.(nway_ar_pause lor nway_ar_asm_dir) in
  let advertised () = Card.phy.(Regs.phy_autoneg_adv) land both in
  let obeys () = Card.on Regs.ctrl Regs.ctrl_rfce and sends () = Card.on Regs.ctrl Regs.ctrl_tfce in
  let shown () = Printf.sprintf "advertised %#x, obeyed %b, sent %b" (advertised ()) (obeys ()) (sends ()) in
  let as_linux () = advertised () = both && obeys () && not (sends ()) in
  (* one second of a router that asks for it all the time *)
  let paused_second d =
    Card.paused := true;
    let r = write d.nic 1 in
    run 1.;
    let n = List.length (sent ()) in
    Card.paused := false;
    Card.transmit ();
    run 1.;
    (!r = Some (Ok ()), n, List.length (sent ()))
  in
  let d = start () in
  check "PAUSE frames" (as_linux () && Card.(get Regs.fct = 0x8808 && get Regs.fcal = 0xC28001 && get Regs.fcah = 0x100))
    "%s" (shown ());
  check "a router that asks us to wait" (paused_second d = (true, 0, 1)) "nothing sent until it is over";
  (* the count is the status line's as well as the watchdog's *)
  Card.xoff (); Card.xoff ();
  let n = (N.hw_counters d.nic).xoff in
  Card.xoff ();
  check "they are counted" (n = 2 && (N.hw_counters d.nic).xoff = 3) "%d, then one more" n;
  Card.(cable := false); run 3.;
  Card.(cable := true; set Regs.ctrl (get Regs.ctrl land lnot Regs.ctrl_rfce)); run 5.;
  check "after the link has gone and come" (as_linux ()) "%s" (shown ());
  Card.stuck := true;
  ignore (write d.nic 2);
  run 12.;
  check "after a restart of the card" (resets () = 1 && as_linux ()) "%s" (shown ());
  stop d;
  let d = start ~flow_control:false () in
  let off = advertised () = 0 && not (obeys () || sends ()) in
  check "switched off" (off && paused_second d = (true, 1, 1)) "%s, a frame sent all the same" (shown ());
  stop d;
  let d = start ~half_duplex:true () in
  check "a half-duplex link" (not (obeys () || sends ())) "%s" (shown ());
  stop d;
  (* the status is read all the time: the watchdog must still see the pauses *)
  let d = start () in
  Card.stuck := true;
  ignore (write d.nic 1);
  run 60. ~f:(fun () -> Card.xoff (); ignore (N.hw_counters d.nic));
  check "the watchdog sees a pause that the status line has counted" (resets () = 0) "%d restarts in a minute" (resets ());
  stop d

(* ---- A card that stands still ---- *)

let stands_still () =
  let d = start () in
  (* somewhere in the ring, with frames received as well *)
  for i = 1 to 300 do ignore (write d.nic i); Card.receive (frame i); step () done;
  Card.sent := [];
  (* the restart comes with a frame half received, and the card loses its
     address *)
  Card.receive ~eop:false (frame 301);
  step ();
  Card.(stuck := true; nvm := false);
  for i = 1 to 3 do ignore (write d.nic (1000 + i)) done;
  run 4.;
  check "4 s without a frame sent" (resets () = 0 && !errors = []) "%d restarts" (resets ());
  let status () = ignore (N.hw_counters d.nic) in
  status ();
  let refused = ref 0 in
  let n = ref 2000 in
  run 3.5 ~f:(fun () ->
      status ();
      incr n;
      if resets () > 0 then
        match !(write d.nic !n) with Some (Error _) -> incr refused | _ -> ());
  check "then the card is started again" (resets () = 1 && N.tx_restarts d.nic = 1 && N.tx_stalls d.nic = 1)
    "%d resets, %d stalls, %d restarts" (resets ()) (N.tx_stalls d.nic) (N.tx_restarts d.nic);
  check "said once" (List.length !errors = 1) "%s" (String.concat " / " !errors);
  check "no frame taken until the link is back" (!refused > 100 && sent () = []) "%d refused, %d sent" !refused
    (List.length (sent ()));
  run 3.;
  check "the link went and came" (!(d.links) = [ "up"; "down" ]) "%s" (String.concat " after " !(d.links));
  check "the card is set up as at the start" Card.(taken () && !autonegotiations = 1 && get (Regs.ral 0) = mac_low)
    "%d autonegotiations" !Card.autonegotiations;
  let r0 = !(d.received) in
  let r = List.init 2500 (fun i -> let r = write d.nic (3000 + i) in Card.receive (frame i); step (); r) in
  run 1.;
  check "and it sends again" (List.for_all (fun r -> !r = Some (Ok ())) r && sent () = List.init 2500 (fun i -> frame (3000 + i)))
    "%d frames, those of before gone" (List.length (sent ()));
  check "and receives" (!(d.received) - r0 = 2500 && !Card.lost = 0) "%d frames, %d lost" (!(d.received) - r0) !Card.lost;
  check "the whole ring is free" (N.tx_free d.nic = N.n_tx - 1) "%d descriptors" (N.tx_free d.nic);
  run 120. ~f:(fun () -> ignore (write d.nic 1));
  check "once was enough" (resets () = 1 && List.length !errors = 1) "%d resets in 2 minutes more" (resets ());
  check "the card was let be while it was reset" (!Card.faults = []) "%s" (faults ());
  stop d

let full_ring () =
  let d = start () in
  Card.stuck := true;
  (* these wait for room when the restart comes: they poll the ring, 2000
     times 10 ms in this clock *)
  let filling = List.init (N.n_tx - 1) (fun i -> write d.nic i) in
  let waiting = write_tso d.nic :: List.init 20 (fun i -> write d.nic (1000 + i)) in
  run 1.;
  let ready = List.for_all (fun r -> !r = Some (Ok ())) filling && List.for_all (fun r -> !r = None) waiting in
  run 5.5;
  check "writers that wait for room" (ready && resets () = 1 && List.for_all (fun r -> match !r with Some (Error _) -> true | _ -> false) waiting)
    "are told at the restart: %s" (shown !(List.hd waiting));
  run 5.;
  ignore (write d.nic 2000);
  run 1.;
  check "and none of it is sent later" (sent () = [ frame 2000 ] && !Card.faults = []) "%d frames %s" (List.length (sent ())) (faults ());
  stop d

let no_help () =
  let d = start () in
  Card.(stuck := true; reset_helps := false);
  run 600. ~f:(fun () -> ignore (write d.nic 1));
  let rec apart = function a :: (b :: _ as l) -> Int64.sub a b >= Card.ms 59_990 && apart l | _ -> true in
  let n = resets () in
  check "a card it does not help" (n >= 8 && n <= 10 && apart !Card.resets) "%d restarts in 10 minutes, a minute apart" n;
  check "said twice each time, at the most" (List.length !errors <= 2 * n) "%d messages" (List.length !errors);
  Card.stuck := false;
  run 10. ~f:(fun () -> ignore (write d.nic 2));
  check "until it works" (List.mem (frame 2) !Card.sent && !Card.faults = []) "%d frames %s" (List.length !Card.sent) (faults ());
  stop d

let bad_phy () =
  let d = start () in
  Card.stuck := true;
  ignore (write d.nic 1);
  Card.phy_dead := true;
  run 12.;
  ignore (write d.nic 2);
  run 1.;
  check "a PHY that does not answer" (resets () = 1 && sent () = [ frame 2 ]) "%d restarts, %d frames sent, %d messages" (resets ())
    (List.length (sent ())) (List.length !errors);
  stop d

let switched_off () =
  let d = start () in
  N.set_tx_watchdog d.nic false;
  Card.stuck := true;
  ignore (write d.nic 1);
  run 300.;
  check "switched off" (resets () = 0 && !errors = [] && N.tx_stalls d.nic = 0) "%d restarts, %d messages" (resets ())
    (List.length !errors);
  stop d

(* [ms] after the reset: for the first three the card must be let be *)
let ends_meanwhile ms =
  let d = start () in
  Card.stuck := true;
  ignore (write d.nic 1);
  let pass_1ms () = Mirage_sleep.pass (Card.ms 1); while Lwt.paused_count () > 0 do Lwt.wakeup_paused () done in
  let tries = ref 0 in
  while resets () = 0 && !tries < 10_000 do incr tries; pass_1ms () done;
  for _ = 1 to ms do pass_1ms () done;
  ignore (Format.asprintf "%a" N.pp_state d.nic);
  Lwt.async (fun () -> N.disconnect d.nic);
  let at_once = not (Card.bus_master ()) in
  run 10.;
  check (Printf.sprintf "the unikernel ends %d ms after the reset" ms)
    (resets () = 1 && at_once && (not (Card.bus_master () || Card.receiving ())) && !Card.faults = [])
    "bus mastering %s %s" (if Card.bus_master () then "on" else "off") (faults ())

(* A stream of frames is collected, a single one is not *)
let gathering () =
  let batches = ref [] in
  let rx_batch poll = let n = poll () in if n > 0 then batches := n :: !batches; n in
  let settle () = while Lwt.paused_count () > 0 do Lwt.wakeup_paused () done in
  let us n = for _ = 1 to n / 10 do Mirage_sleep.pass 10_000L; settle () done in
  let frames n = for i = 1 to n do Card.receive (frame i) done in
  let shown () = String.concat "," (List.rev_map string_of_int !batches) in
  (* [first] frames, and 100 us after they were taken 3 more: the batches
     150 us later, and in the end *)
  let two d first =
    run 0.1;
    batches := [];
    frames first;
    let n = ref 0 in
    while !batches = [] && !n < 1000 do us 10; incr n done;
    us 100;
    frames 3;
    us 100;
    let early = shown () in
    us 200;
    (early, shown ())
  in
  let gathers d = Scanf.sscanf (Format.asprintf "%a" N.pp_poller d.nic) "sleeps=%_d woken=%_d idle_ms=%_d gathers=%d" Fun.id in
  let d = start ~rx_batch () in
  let r = two d 5 in
  check "frames are taken as they come" (r = ("5,3", "5,3") && gathers d = 0) "%s, then %s" (fst r) (snd r);
  stop d;
  let d = start ~rx_batch ~rx_gather_us:250 () in
  let g = gathers d in
  let r = two d 5 in
  check "a stream is collected for 250 us" (r = ("5", "5,3") && gathers d = g + 2) "%s, then %s" (fst r) (snd r);
  let g = gathers d in
  let r = two d 1 in
  check "a single frame holds up nothing" (r = ("1,3", "1,3") && gathers d = g + 1) "%s, then %s" (fst r) (snd r);
  let g = gathers d in
  let r = two d 48 in
  check "nor does a large batch" (r = ("48,3", "48,3") && gathers d = g + 1) "%s, then %s" (fst r) (snd r);
  batches := [];
  let before = !(d.received) in
  (* 1 Gbit/s for 0.1 s: a frame every 12 us or so *)
  for i = 1 to 8000 do Card.receive (frame i); if i mod 5 = 0 then us 60 done;
  run 0.1;
  let n = List.length !batches in
  check "1 Gbit/s of them" (!(d.received) - before = 8000 && !Card.lost = 0 && n < 450 && n > 300) "8000 frames in %d batches, %d lost" n !Card.lost;
  let r = write d.nic 1 in
  check "sending meanwhile" (!r = Some (Ok ())) "%s" (match !r with Some (Ok ()) -> "sent" | _ -> "not sent");
  stop d;
  let refused us =
    let r = ref None in
    Lwt.async (fun () -> Lwt.catch (fun () -> N.connect ~rx_gather_us:us () >|= fun _ -> r := Some false)
      (function Invalid_argument _ -> r := Some true; Lwt.return_unit | e -> Lwt.fail e));
    !r = Some true
  in
  check "a time out of bounds" (refused (-1) && refused 1001) "refused"

let () =
  decision ();
  healthy ();
  short_of_memory ();
  not_accepted ();
  link_flaps ();
  without_link ();
  held_back ();
  flow_control ();
  gathering ();
  stands_still ();
  full_ring ();
  no_help ();
  bad_phy ();
  switched_off ();
  List.iter ends_meanwhile [ 0; 1; 2; 5 ];
  Printf.printf "%d passed, %d failed\n" !passed !failed;
  exit (if !failed = 0 then 0 else 1)
