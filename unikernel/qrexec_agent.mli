(* Copyright (C) 2015, Thomas Leonard
   See the README file for details. *)

(* mirage-qubes 2.0.0's lib/rExec.mli (BSD-2, LICENSE.mirage-qubes.md),
   with qubes-mirage-net's changes marked; see qrexec_agent.ml. *)

(** QubesOS qrexec agent protocol.
    See: https://www.qubes-os.org/doc/qrexec3/ *)

type t

module Flow : Qubes.S.FLOW (* qubes-mirage-net: outside the library *)

module Client_flow : sig
  type t

  val write : t -> string -> [`Ok of unit | `Eof] Lwt.t
  (** Write to stdin *)

  val writef : t -> ('a, unit, string, [`Ok of unit | `Eof] Lwt.t) format4 -> 'a
  (* Write a formatted string to stdin *)

  val read : t -> [`Stdout of string | `Stderr of string
                  | `Eof | `Exit_code of int32] Lwt.t
  (** Read from stdout and stderr *)

  val close : t -> unit Lwt.t
  (** qubes-mirage-net: release the vchan, once done with the call. *)
end

type handler = user:string -> string -> Flow.t -> int Lwt.t
(** A handler gets a command-line and a two-way connection to the requesting
    client each time the remote client sends a MSG_EXEC_CMDLINE request. The
    "exit code" from the handler is returned to the client. *)

type client = [`Ok of Client_flow.t | `Closed | `Permission_denied | `Error of string]  -> unit Lwt.t
(** [client] is a callback for unikernel-initiated qrexec calls. The callback
    is called exactly once, and is given either a flow if successful, [`Closed]
    if the control channel has been closed, [`Permission_denied] if dom0 says
    so, or an error. *)

val connect : domid:int -> unit -> t Lwt.t
(** [connect ~domid ()] is a qrexec agent to which a client in [domid] has connected.
    Internally, it creates a server endpoint and places the endpoint information
    in XenStore, then waits for a client to connect. *)

val listen :  t -> handler -> unit Lwt.t
(** [listen t handler] is a thread that reads incoming requests from [t]
    and handles each one asynchronously with [handler]. The loop ends if
    the client disconnects. qubes-mirage-net: or if a message over 64 KiB
    arrives; a request from a domain other than dom0 is refused. *)

val qrexec : ?timeout:unit Lwt.t -> t -> vm:string -> service:string -> client -> [`Ok | `Closed] Lwt.t
(** [qrexec t ~vm ~service ~client] initiates a qrexec call to [vm]'s service
    [service], and calls [client] with the result. If the control channel to
    dom0 is closed the result is [`Closed]. Otherwise [`Ok] is returned.
    Argument [vm] must have length less than 32 while [service] must have
    length less than 64. Otherwise [Invalid_argument] is raised.
    qubes-mirage-net: if [timeout] resolves before dom0 has answered, the
    call fails ([client] gets [`Error]). In qrexec V3, [service] (with its
    "+argument") may have 64999 bytes, [vm] 63, and [service] no NUL. The
    connection is over, and dom0 is told so, once [client] has returned:
    use the flow, and close it, before that. *)

val disconnect : t -> unit Lwt.t
(** Close the underlying vchan. This will cause any listening thread to finish. *)
