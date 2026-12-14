(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5's command.ml, modified for
   qubes-mirage-net; see LICENSE.qubes-mirage-firewall.md.

   qrexec services this VM answers. *)

open Lwt.Infix
module Flow = Qrexec_agent.Flow

let src = Logs.Src.create "command" ~doc:"qrexec command handler"

module Log = (val Logs.src_log src : Logs.LOG)

(* One line of state for liteqube.NetStatus; set by Unikernel. *)
let status : (unit -> string) ref = ref (fun () -> "starting")

(* Connection notifications (../netcore/notify.ml): send the state again,
   and answer the Tor qube; set by Unikernel once the uplink is up. *)
let wifi_monitor : (unit -> unit) ref = ref ignore
let request_ap : (unit -> unit) ref = ref ignore

(* "QUBESRPC SERVICE[+ARGUMENT] SOURCE" -> SERVICE: a call without an
   argument may come with an empty one ("SERVICE+"). *)
let service_of cmd =
  match String.split_on_char ' ' cmd with
  | "QUBESRPC" :: svc :: _ -> Some (match String.index_opt svc '+' with Some i -> String.sub svc 0 i | None -> svc)
  | _ -> None

let handler ~user:_ cmd flow =
  let error fmt =
    fmt
    |> Printf.ksprintf @@ fun s ->
       Log.warn (fun f -> f "<< %s" s);
       Flow.ewritef flow "%s [while processing %S]" s cmd >|= fun () -> 1
  in
  match service_of cmd with
  | Some "qubes.WaitForSession" -> Lwt.return 0 (* always ready *)
  | Some "qubes.SetDateTime" -> Lwt.return 0 (* no clock to set *)
  (* dom0: qvm-run --pass-io --no-gui --service core-net-u liteqube.NetStatus *)
  | Some "liteqube.NetStatus" -> Flow.writef flow "%s" (!status ()) >|= fun () -> 0
  (* dom0, as of core-net: send the connection state again *)
  | Some "liteqube.WifiMonitor" ->
      !wifi_monitor ();
      Lwt.return 0
  (* from dom0 (calls come from dom0 only: the Tor qube's own, at its boot
     and to core-net, is refused while switched by lq-mirage-net.sh's
     policy): answered with liteqube.TorSetAP, with --net-name only *)
  | Some "liteqube.WifiRequestAP" ->
      !request_ap ();
      Lwt.return 0
  | _ -> error "Unknown command %S" cmd
