(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5's command.ml, modified for
   qubes-mirage-net; see LICENSE.qubes-mirage-firewall.md.

   qrexec services this VM answers. *)

open Lwt.Infix
module Flow = Qubes.RExec.Flow

let src = Logs.Src.create "command" ~doc:"qrexec command handler"

module Log = (val Logs.src_log src : Logs.LOG)

(* One line of state for liteqube.NetStatus; set by Unikernel. *)
let status : (unit -> string) ref = ref (fun () -> "starting")

let handler ~user:_ cmd flow =
  let error fmt =
    fmt
    |> Printf.ksprintf @@ fun s ->
       Log.warn (fun f -> f "<< %s" s);
       Flow.ewritef flow "%s [while processing %S]" s cmd >|= fun () -> 1
  in
  match String.split_on_char ' ' cmd with
  | [ "QUBESRPC"; "qubes.WaitForSession"; _ ] -> Lwt.return 0 (* always ready *)
  | [ "QUBESRPC"; "qubes.SetDateTime"; _ ] -> Lwt.return 0 (* no clock to set *)
  (* dom0: qvm-run --pass-io --no-gui --service core-net-u liteqube.NetStatus *)
  | [ "QUBESRPC"; "liteqube.NetStatus"; _ ] -> Flow.writef flow "%s" (!status ()) >|= fun () -> 0
  | _ -> error "Unknown command %S" cmd
