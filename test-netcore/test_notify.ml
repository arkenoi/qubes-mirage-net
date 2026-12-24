(* The names of the qrexec services the notifications call: qrexec takes 63
   characters with the argument, and in the argument only letters, digits
   and _ - . What is sent when is the notify suite's (scripts/test-notify.sh). *)
open World

(* the calls of a notifier that [f] is done to, over a minute *)
let calls ?(config = Notify.default_config) ?(up = false) f =
  let sent = ref [] in
  let send ~vm:_ ~service =
    sent := service :: !sent;
    Lwt.return `Ok
  in
  let n = Notify.create ~config ~send ~link:up ~bound:up () in
  run (fun () -> f n; Lwt.return_unit);
  Clock.advance 60_000_000_000L ~settle;
  let sent = List.rev !sent in
  List.iter
    (fun s ->
      let safe = function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' | '+' -> true | _ -> false in
      if String.length s > 63 then bad "%s: %d characters" s (String.length s);
      if not (String.for_all safe s) || List.length (String.split_on_char '+' s) <> 2 then bad "%S: not a service name" s)
    sent;
  sent

(* Reasons the unikernel gives, and what dom0 is told *)
let reasons =
  let options = "bad command line (qvm-prefs kernelopts): " and uplink e = "no uplink: " ^ Printexc.to_string e in
  [
    (uplink (Failure "igc: no supported Intel I225/I226 controller on the PCI bus"),
     "no_uplink_Failure_igc_no_supported_Intel_I225_I2");
    (uplink (Failure "igc: cannot map BAR0 at 0x80000000 (1048576 bytes): out of page directories"),
     "no_uplink_Failure_igc_cannot_map_BAR0_at_0x80000");
    (uplink (Failure "igc: PHY reset: MDI operation did not complete"),
     "no_uplink_Failure_igc_PHY_reset_MDI_operation_di");
    (uplink (Failure "igc: autonegotiation: MDI error (PHY reg 0x4)"),
     "no_uplink_Failure_igc_autonegotiation_MDI_error_");
    (uplink Out_of_memory, "no_uplink_Out_of_memory");
    (options ^ "--idle-poll-ms: 1 to 1000", "bad_command_line_qvm-prefs_kernelopts_--idle-pol");
    (options ^ "--ipv4 \"192.168.1.50\": invalid prefix", "bad_command_line_qvm-prefs_kernelopts_--ipv4_192");
    ("", "");
    ("caf\xc3\xa9 + \"$(reboot)\"\n", "caf_reboot_");
    (String.make 2000 'x', String.make 48 'x');
  ]

let failure () =
  List.iter
    (fun (why, told) ->
      let want = [ "liteqube.SignalWifi+ST-0"; "liteqube.SignalWifi+AP-"; "liteqube.Error+" ^ told ] in
      match calls (fun n -> Notify.failed n why) with
      | l when l = want -> ()
      | l -> bad "%S: %s" why (String.concat ", " l))
    reasons;
  Printf.sprintf "%d reasons, the cause first" (List.length reasons)

(* The longest name of a network that is taken *)
let long_name () =
  let name = String.make 31 'n' in
  if not (Notify.valid_name name) then bad "no name of 31 characters";
  let config = { Notify.default_config with name; tor = Some "core-tor" } in
  match calls ~config ~up:true ignore with
  | [ ap; "liteqube.SignalWifi+ST-100"; tor ]
    when ap = "liteqube.SignalWifi+AP-" ^ name && tor = "liteqube.TorSetAP+" ^ name ->
      "goes out whole"
  | l -> bad "%s" (String.concat ", " l); ""

(* What --net-name takes: the Tor qube keeps a directory of that name *)
let names () =
  let check want l =
    List.iter (fun s -> if Notify.valid_name s <> want then bad "%S: %s" s (if want then "refused" else "taken")) l
  in
  let good = [ "home"; "Cafe_2.4-GHz"; "a.b"; "..."; ".hidden" ]
  and no_good = [ "."; ".."; ""; "a/b"; "../x"; "a b"; "a+b"; "a\n"; String.make 32 'n' ] in
  check true good;
  check false no_good;
  Printf.sprintf "%d taken, %d refused" (List.length good) (List.length no_good)

let () =
  case "why there is no uplink, to dom0" failure;
  case "a network's name of 31 characters" long_name;
  case "names of a network" names;
  finish ()
