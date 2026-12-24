(* Copyright (C) 2015, Thomas Leonard
   See the README file for details. *)

(* mirage-qubes 2.0.0's lib/rExec.ml (BSD-2, LICENSE.mirage-qubes.md), so
   that this qube can make qrexec calls (liteqube.SignalWifi to dom0). In
   2.0.0 no call gets through: the request id fails its own length check,
   the MSG_TRIGGER_SERVICE3 payload carries the request id where the
   service name goes, and the MSG_SERVICE_CONNECT handler cuts the request
   id out of range. Fixed here as mirage-qubes 2.1.0 fixes them, with its
   chunk-length fix in [send]; 2.1.0 itself speaks only qrexec V4 (Qubes
   4.3), this copy V3 (Qubes 4.2, and accepted by 4.3). New here: the
   MSG_CONNECTION_TERMINATED that lets dom0's qrexec-daemon free the vchan
   port of a call to dom0 (2.1.0 does not send it either),
   [Client_flow.close], [qrexec]'s [?timeout], and a connection no call
   waits for any more is closed; a message's length is checked before it
   is read (2.0.0 and 2.1.0 read whatever length the peer's header gives);
   a hello must be 4 bytes and, on a call's connection, come within 15 s,
   and one that fails closes that vchan; exec takes calls from dom0 only; a
   message of an unknown kind in such a call ends what the call reads, and
   no longer closes the vchan on which the call's end sends its exit code; a
   service name longer than dom0's daemon takes is refused. Otherwise the
   agent side (connect, listen, Flow, exec) is 2.0.0's. Each change is
   marked "qubes-mirage-net". *)

open Lwt.Infix
open Qubes (* qubes-mirage-net: outside the library *)
open Formats.Qrexec

module QV = Msg_chan.Make(Framing)

let src = Logs.Src.create "qubes.rexec" ~doc:"Qubes qrexec-agent"
module Log = (val Logs.src_log src : Logs.LOG)

let (>>!=) = Msg_chan.(>>!=)

let split chr s =
  try
    let i = String.index s chr in
    Some (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1))
  with Not_found ->
    None

let or_fail = function
  | `Ok y -> Lwt.return y
  | `Error (`Unknown msg) -> failwith msg
  | `Eof -> raise End_of_file

let vchan_base_port =
  match Vchan.Port.of_string "512" with
  | Error (`Msg msg) -> failwith msg
  | Ok port -> port


let max_data_chunk_v2 = 4096
(** Max size for data chunks. See MAX_DATA_CHUNK in qubes-linux-utils/qrexec-lib/qrexec.h *)

let max_data_chunk_v3 = 65536
(** protocol version 3+ *)

let max_data_chunk : Formats.Qrexec.version -> int = function
  | `V2 -> max_data_chunk_v2
  | `V3 -> max_data_chunk_v3

let rec send t ~version ~ty data =
  let ldata = String.length data in
  let lmin = min (max_data_chunk version) ldata in
  let hdr =
    Formats.of_int32_le (int_of_type ty) ^
    Formats.of_int32_le (Int32.of_int lmin) (* qubes-mirage-net: this chunk's length, as 2.1.0 *)
  in
  if ldata = lmin
  then QV.send t [hdr; data]
  else
    let data' = String.sub data lmin (ldata-lmin) in
    let data = String.sub data 0 lmin in
    QV.send t [hdr; data] >>= function
      | `Eof -> Lwt.return `Eof
      | `Ok () ->
        send t ~version ~ty data'

(* qubes-mirage-net: the length is checked before anything is read for
   it, as libqrexec does for V3 (a data chunk over MAX_DATA_CHUNK_V3, 65536,
   is an error; for a V2 peer libqrexec allows 4096); the daemon takes
   control messages up to MAX_QREXEC_CMD_LEN, 65535. 2.0.0 read whatever
   length the header gave, into one string. A longer message ends the
   stream, as if the peer had closed it. *)
let max_msg_len = 65536

let recv t =
  QV.recv_fixed t sizeof_msg_header >>!= fun hdr ->
  let len = Int32.to_int (get_msg_header_len hdr) in
  if len < 0 || len > max_msg_len then begin
    Log.warn (fun f -> f "qrexec message of %d bytes (at most %d): reading no more of this stream" len max_msg_len);
    Lwt.return `Eof
  end
  else
    QV.recv_fixed t len >>!= fun data ->
    let ty = get_msg_header_ty hdr |> type_of_int in
    Lwt.return (`Ok (ty, data))

module Flow = struct
  type t = {
    dstream : QV.t;
    mutable stdin_buf : string;
    ty : [`Just_exec | `Exec_cmdline];
    version : Formats.Qrexec.version;
  }

  let create ~version ~ty dstream =
    {dstream; stdin_buf = ""; ty; version}

  let push ~stream flow buf =
    match flow.ty with
    | `Just_exec -> Lwt.return_unit
    | `Exec_cmdline ->
    if String.length buf > 0 then
      send flow.dstream ~version:flow.version ~ty:stream buf >>= or_fail
    else
      Lwt.return_unit

  let pushf ~stream flow fmt =
    fmt |> Printf.ksprintf @@ fun s ->
      push ~stream flow (s ^ "\n")

  let write = push ~stream:`Data_stdout
  let ewrite = push ~stream:`Data_stderr

  let writef fmt = pushf ~stream:`Data_stdout fmt
  let ewritef fmt = pushf ~stream:`Data_stderr fmt

  let read_raw flow =
    match flow.ty with
    | `Just_exec -> Lwt.return `Eof
    | `Exec_cmdline ->
    recv flow.dstream >>!= function
    | `Data_stdin, empty when String.length empty = 0 -> Lwt.return `Eof
    | `Data_stdin, data -> Lwt.return (`Ok data)
    | ty, _ ->
      (* qubes-mirage-net: no disconnect here (2.0.0's): the end of the call
         (with_flow) sends its exit code on the flow, then closes it *)
      Log.err (fun f -> f "Unknown message type %ld received" (int_of_type ty));
      Lwt.return `Eof

  let read flow =
    if String.length flow.stdin_buf > 0 then (
      let retval = flow.stdin_buf in
      flow.stdin_buf <- "";
      Lwt.return (`Ok retval)
    ) else read_raw flow

  let rec read_line flow =
    let buf = flow.stdin_buf in
    let i =
      try Some (String.index buf '\n')
      with Not_found -> None in
    match i with
    | Some i ->
        let retval = String.sub buf 0 i in
        flow.stdin_buf <- String.sub flow.stdin_buf i (String.length buf-i);
        Lwt.return (`Ok retval)
    | None ->
        read_raw flow >>!= fun buf ->
        flow.stdin_buf <- flow.stdin_buf ^ buf;
        read_line flow

  let close flow return_code =
    let msg = Formats.of_int32_le (Int32.of_int return_code) in
    Lwt.finalize
      (fun () ->
        send flow.dstream ~version:flow.version ~ty:`Data_stdout ("") >>!= fun () ->
        send flow.dstream ~version:flow.version ~ty:`Data_exit_code msg >>!= fun () ->
        Lwt.return (`Ok ())
      )
      (fun () -> QV.disconnect flow.dstream)
end

module Client_flow = struct
  type t = {
    dstream : QV.t;
    mutable stdout_buf : string;
    mutable stderr_buf : string;
    version : Formats.Qrexec.version;
  }

  let create ~version dstream =
    { dstream; stdout_buf = "";
      stderr_buf = ""; version }

  let write t data = send ~version:t.version ~ty:`Data_stdin t.dstream data

  let writef t fmt =
    fmt |> Printf.ksprintf @@ fun s ->
    send ~version:t.version ~ty:`Data_stdin t.dstream s

  let next_msg t =
    recv t.dstream >>= function
    | `Ok (`Data_stdout, data) ->
      t.stdout_buf <- t.stdout_buf ^ data;
      Lwt.return (`Ok t)
    | `Ok (`Data_stderr, data) ->
      t.stderr_buf <- t.stderr_buf ^ data;
      Lwt.return (`Ok t)
    | `Ok (`Data_exit_code, data) ->
      Lwt.return (`Exit_code (Formats.Qrexec.get_exit_status_return_code data))
    | `Ok (ty, _) ->
      (* qubes-mirage-net: no disconnect here (2.0.0's): its caller closes
         the flow, and a close started here could be cancelled with the
         read, which would leave the vchan's grant unreleased *)
      Log.err Formats.Qrexec.(fun f -> f "unexpected message of type %ld (%s) received; \
                                          ending the call" (int_of_type ty) (string_of_type ty));
      Lwt.return `Eof
    | `Eof -> Lwt.return `Eof

  let read t =
    let rec aux = function
      | `Eof | `Exit_code _ as s -> Lwt.return s
      | `Ok t ->
        let drain_stdout () =
          let output = t.stdout_buf in
          t.stdout_buf <- "";
          Lwt.return (`Stdout output)
        and drain_stderr () =
          let output = t.stderr_buf in
          t.stderr_buf <- "";
          Lwt.return (`Stderr output)
        in
        if String.length t.stdout_buf > 0
        then drain_stdout ()
        else if String.length t.stderr_buf > 0
        then drain_stderr ()
        else next_msg t >>= aux
    in
    aux (`Ok t)

  (* qubes-mirage-net: release the vchan (2.0.0 has no way to) *)
  let close t = QV.disconnect t.dstream (* qubes-mirage-net *)
end

type identifier = string
(** [identifier] is used to distinguish client qrexec calls *)

type client = [`Ok of Client_flow.t | `Closed | `Permission_denied | `Error of string] -> unit Lwt.t

type t = {
  t : QV.t;
  clients : (identifier, client) Hashtbl.t;
  mutable counter : int;
  version : version;
}

let disconnect t =
  QV.disconnect t.t

type handler = user:string -> string -> Flow.t -> int Lwt.t

let send_hello t =
  let version = `V3 in
  let hello = Formats.of_int32_le (int_of_version version) in
  send t ~version ~ty:`Hello hello >>= function
  | `Eof -> Fmt.failwith "End-of-file sending msg_hello"
  | `Ok () -> Lwt.return_unit

let recv_hello t =
  recv t >>= function
  | `Eof -> Fmt.failwith "End-of-file waiting for msg_hello"
  (* qubes-mirage-net: exactly struct peer_info, as libqrexec wants it *)
  | `Ok (`Hello, resp) when String.length resp = sizeof_peer_info ->
    let peer_version = get_peer_info_version resp in
    Lwt.return (version_of_int peer_version)
  | `Ok (`Hello, resp) -> (* qubes-mirage-net *)
    Fmt.failwith "msg_hello of %d bytes, want %d" (String.length resp) sizeof_peer_info
  | `Ok (ty, _) -> Fmt.failwith "Expected msg_hello, got %ld" (int_of_type ty)

let negotiate_version (peer_version : [ version | `Unknown_version of int32 ])
  : version =
  let version =
    match peer_version with
    | `Unknown_version x -> if x < int_of_version `V2
      then Fmt.failwith "Unsupported qrexec version %lu" x
      else `V3
    | #version as version -> version
  in
  Log.debug (fun f -> f "remote end wants to use protocol version %lu, \
                         continuing with version %lu"
                (int_of_version peer_version) (int_of_version version));
  version



let try_close flow return_code =
  Flow.close flow return_code >|= function
  | `Ok () -> ()
  | `Eof -> Log.warn (fun f -> f "End-of-file while closing flow (with exit status %d)" return_code)

let with_flow ~ty ~domid ~port fn =
  Lwt.try_bind
    (fun () ->
      QV.client ~domid ~port () >>= fun client ->
      Lwt.catch
        (fun () ->
          recv_hello client >>= fun peer_version ->
          send_hello client >|= fun () ->
          let version = negotiate_version peer_version in
          Flow.create ~version ~ty client
        )
        (fun ex -> QV.disconnect client >>= fun () -> Lwt.reraise ex)
    )
    (fun flow ->
      Lwt.try_bind
        (fun () -> fn flow)
        (fun return_code -> try_close flow return_code)
        (fun ex ->
          Log.warn (fun f -> f "uncaught exception: %s" (Printexc.to_string ex));
          try_close flow 255
        )
    )
    (fun ex ->
      Log.warn (fun f -> f "Error setting up vchan (domain %d, port %s): %s"
        domid (Vchan.Port.to_string port) (Printexc.to_string ex));
      Lwt.return_unit
    )

let port_of_int i =
  match Int32.to_string i |> Vchan.Port.of_string with
  | Ok p -> p
  | Error (`Msg msg) -> failwith msg

let parse_cmdline cmd =
  if cmd.[String.length cmd - 1] <> '\x00' then
    failwith "Command not null-terminated"
  else (
    let cmd = String.sub cmd 0 (String.length cmd - 1) in
    match cmd |> split ':' with
    | None -> Fmt.failwith "Missing ':' in %S" cmd
    | Some (user, cmd) -> Lwt.return (user, cmd)
  )

let exec t ~ty ~handler msg =
  Lwt.async (fun () ->
    let domid = get_exec_params_connect_domain msg |> Int32.to_int in
    let port = get_exec_params_connect_port msg |> port_of_int in
    let len = String.length msg in
    let cmdline = String.sub msg sizeof_exec_params (len - sizeof_exec_params) in
    Log.debug (fun f -> f "Execute %S" cmdline);
    Lwt.finalize
      (fun () ->
        (* qubes-mirage-net: calls from dom0 only. For a call from another
           qube this side is the vchan client, of rings that qube sizes (up
           to 2 MiB each, mapped from the pool netback maps client frames
           with) and with no time limit; 2.0.0 took a call from anyone the
           policy allowed. Refused without connecting. *)
        if domid <> 0 then begin
          Log.warn (fun f -> f "qrexec call from domain %d refused: only dom0 may call this qube (%S)" domid cmdline);
          Lwt.return_unit
        end else
        with_flow ~ty ~domid ~port (fun flow ->
          parse_cmdline cmdline >>= fun (user, cmd) ->
          handler ~user cmd flow >>= fun return_code ->
          Log.debug (fun f -> f "%S returned exit status %d" cmd return_code);
          Lwt.return return_code
        )
      )
      (fun () ->
        let reply = String.sub msg 0 sizeof_exec_params in
        send t.t ~version:t.version ~ty:`Connection_terminated reply >|= function
        | `Ok () | `Eof -> ()
      )
  )

let start_connection t params = (* qubes-mirage-net: t, for its control channel *)
  let clients = t.clients in
  let domid = Formats.Qrexec.get_exec_params_connect_domain params in
  let port = Formats.Qrexec.get_exec_params_connect_port params in
  (* qubes-mirage-net: the length, as 2.1.0 *)
  let request_id = String.sub params sizeof_exec_params (String.length params - sizeof_exec_params) in
  Log.debug (fun f -> f "service_connect message received: domain %lu, port %lu, request_id %S" domid port request_id);
  Log.debug (fun f -> f "Connecting...");
  match Vchan.Port.of_string (Int32.to_string port) with
  (* XXX: When does this ever happen? *)
  | Error (`Msg msg) ->
    begin match Hashtbl.find_opt clients request_id with
      | Some client ->
        Hashtbl.remove clients request_id;
        client (`Error msg)
      | None ->
        Log.debug (fun f -> f "request_id %S without client" request_id);
        Lwt.return_unit
    end
  | Ok port ->
    (* qubes-mirage-net: once the connection is over (the client has
       returned), MSG_CONNECTION_TERMINATED with its exec_params, so that
       dom0's qrexec-daemon frees the vchan port, as qrexec-agent's
       release_connection does; 2.0.0 never sent it, and each call to dom0
       kept one of the daemon's ports (MAX_CLIENTS of them) for good. *)
    Lwt.finalize
      (fun () ->
    QV.server ~domid:(Int32.to_int domid) ~port () >>= fun remote ->
    (* qubes-mirage-net: a hello that fails, or takes over 15 s, closes the
       vchan and fails the call; 2.0.0 left both open *)
    Lwt.try_bind
      (fun () ->
        Lwt.pick [
          (send_hello remote >>= fun () ->
           recv_hello remote >|= negotiate_version);
          (Mirage_sleep.ns (Duration.of_sec 15) >>= fun () ->
           Fmt.failwith "no msg_hello in 15 s");
        ])
      (fun version ->
        Log.debug (fun f -> f "server connected on port %s, using protocol version %ld" (Vchan.Port.to_string port) (int_of_version version));
        match Hashtbl.find_opt clients request_id with
        | Some client ->
          Hashtbl.remove clients request_id;
          client (`Ok (Client_flow.create ~version remote))
        | None ->
          Log.debug (fun f -> f "request_id %S without client" request_id);
          (* qubes-mirage-net: the call timed out; let the service end *)
          QV.disconnect remote)
      (fun ex -> (* qubes-mirage-net: the call fails first: the close waits
                    until the peer has unmapped the page *)
        Log.warn (fun f -> f "qrexec connection to domain %lu, port %s: %s"
                     domid (Vchan.Port.to_string port) (Printexc.to_string ex));
        (match Hashtbl.find_opt clients request_id with
         | Some client ->
           Hashtbl.remove clients request_id;
           client (`Error (Printexc.to_string ex))
         | None -> Lwt.return_unit) >>= fun () ->
        QV.disconnect remote))
      (fun () ->
        send t.t ~version:t.version ~ty:`Connection_terminated
          (String.sub params 0 sizeof_exec_params) >|= function
        | `Ok () | `Eof -> ())

let listen t handler =
  let rec loop () =
    recv t.t >>= function
    | `Ok (`Just_exec | `Exec_cmdline as ty, data) ->
        exec t ~ty ~handler data; loop ()
    | `Ok (`Service_refused, data) ->
      let request_id = data in
      Log.debug (fun f -> f "Service refused for %S" request_id);
      begin match Hashtbl.find_opt t.clients request_id with
        | Some client ->
          Hashtbl.remove t.clients request_id;
          Lwt.async (fun () -> client `Permission_denied);
          loop ()
        | None ->
          Log.warn (fun f -> f "No client for request id %S" request_id);
          loop ()
      end
    | `Ok (`Service_connect, data) ->
      Lwt.async (fun () -> start_connection t data); (* qubes-mirage-net: t *)
      loop ()
    | `Ok (ty, _) ->
        Log.warn (fun f -> f "unhandled qrexec message type received: %lu (%s)"
          (int_of_type ty) (string_of_type ty));
        loop ()
    | `Eof ->
        Log.info (fun f -> f "dom0 rexec vchan connection closed; ending listen loop");
        (* Clean up client callbacks that will no longer be called *)
        Hashtbl.reset t.clients;
        Lwt.return `Done in
  loop () >|= fun `Done -> ()

let service_params ~version ~service ~vm ~request_id =
  let zero_pad s len =
    String.init len (fun i -> if i < String.length s then s.[i] else '\000')
  in
  match version with
  | `V2 ->
    let service_len = 64
    and target_domain_len = 32
    and request_id_len = 32 in
    if String.length service >= service_len ||
       String.length vm >= target_domain_len ||
       String.length request_id > request_id_len (* qubes-mirage-net: >, as 2.1.0 *)
    then raise (Invalid_argument "Qubes.RExec.qrexec: vm or service or request_id arguments too long");
    let buf = String.concat "" [
        (zero_pad service service_len) ;
        (zero_pad vm target_domain_len) ;
        (zero_pad request_id request_id_len) ;
        (* Not sure why we don't also add request_id as in `V3? *)
    ] in
    `Trigger_service, buf
  | `V3 ->
    let target_domain_len = 64
    and request_id_len = 32 in
    if String.length vm >= target_domain_len ||
       String.length request_id > request_id_len (* qubes-mirage-net: >, as 2.1.0 *)
    then raise (Invalid_argument "Qubes.RExec.qrexec: vm or request_id arguments too long");
    (* qubes-mirage-net: struct trigger_service_params3, then the service
       name and argument, NUL-terminated (2.0.0 sent the request id again),
       as 2.1.0 does; the check for a NUL in it is new here *)
    if String.contains service '\000'
    then raise (Invalid_argument "Qubes.RExec.qrexec: NUL in service");
    (* qubes-mirage-net: MAX_SERVICE_NAME_LEN, 65000 with the NUL. At a
       longer one dom0's qrexec-daemon for this qube ends itself. *)
    if String.length service >= 65000
    then raise (Invalid_argument "Qubes.RExec.qrexec: service too long");
    let buf = String.concat "" [
        (zero_pad vm target_domain_len);
        (zero_pad request_id request_id_len);
        service; "\000";
    ] in
    `Trigger_service3, buf

let qrexec ?timeout t ~vm ~service client = (* qubes-mirage-net: ?timeout *)
  (* XXX: This *should* be unique. The counter could overflow, though *)
  let request_id =
    let id = t.counter in
    t.counter <- id + 1;
    (* a '\000' terminated string of length 32 including '\000' *)
    Printf.sprintf "MIRAGE%025u\000" id in
  let ty, trigger_service_params =
    service_params ~version:t.version ~service ~vm ~request_id in
  Hashtbl.add t.clients request_id client;
  send t.t ~version:t.version ~ty trigger_service_params >>= function
  | `Eof ->
    (* XXX: Should we handle this differently? *)
    Hashtbl.remove t.clients request_id; (* qubes-mirage-net *)
    Lwt.async (fun () -> client (`Error "dom0 closed connection"));
    Lwt.return `Closed
  | `Ok () ->
    (* qubes-mirage-net: no answer from dom0 by [timeout]: the call fails,
       and an answer that still comes is closed (start_connection) *)
    Option.iter (fun timeout ->
        Lwt.async (fun () ->
            timeout >>= fun () ->
            match Hashtbl.find_opt t.clients request_id with
            | Some client ->
              Hashtbl.remove t.clients request_id;
              client (`Error "no answer from dom0")
            | None -> Lwt.return_unit))
      timeout;
    Lwt.return `Ok

let connect ~domid () =
  QV.server ~domid ~port:vchan_base_port () >>= fun t ->
  send_hello t >>= fun () ->
  recv_hello t >>= fun peer_version ->
  let version = negotiate_version peer_version in
  Log.info (fun f -> f "client connected, using protocol version %ld" (int_of_version version));
  Lwt.return { t; clients = Hashtbl.create 4; counter = 0; version; }
