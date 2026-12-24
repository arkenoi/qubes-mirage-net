(* From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   UDP transport for Dns_client, used to resolve the host names in Qubes
   firewall rules ("dsthost=..."). Queries leave from the uplink address on
   a port reserved in the NAT table; [Router] hands what comes from the
   resolver to that port to [responses]. The resolver follows the uplink
   lease, so [nameserver] is read at send time rather than fixed at
   creation. *)

open Lwt.Infix

type +'a io = 'a Lwt.t
type io_addr = Ipaddr.V4.t * int

type stack = {
  nat : My_nat.t;
  src_ip : unit -> Ipaddr.V4.t option;
  nameserver : unit -> Ipaddr.V4.t option;
  send :
    src_port:int ->
    dst:Ipaddr.V4.t ->
    dst_port:int ->
    string ->
    (unit, [ `Msg of string ]) result Lwt.t;
  responses : (Udp_packet.t * string) Lwt_mvar.t;
}

module IM = Map.Make (Int)

(* A query that is out: what an answer has to be about, and who waits for it *)
type request = { question : string; answer : string Lwt.u }

type t = {
  protocol : Dns.proto;
  stack : stack;
  timeout_ns : int64;
  mutable requests : request IM.t; (* by [key] *)
}

type context = t

let nameservers { protocol; stack; _ } =
  match stack.nameserver () with
  | Some ip -> (protocol, [ (ip, 53) ])
  | None -> (protocol, [])

let rng = Mirage_crypto_rng.generate ?g:None
let clock = Mirage_mtime.elapsed_ns

(* Of the ids alone, which are random, two queries that are out can have the same *)
let key ~port message = (port lsl 16) lor String.get_uint16_be message 0

(* The question in a message: a name, which some resolvers send back in small
   letters, its type and its class *)
let question message =
  let rec name_end i =
    match String.get_uint8 message i with 0 -> i + 1 | n -> name_end (i + 1 + n)
  in
  match String.sub message 12 (name_end 12 + 4 - 12) with
  | q -> Some (String.lowercase_ascii q)
  | exception Invalid_argument _ -> None

let rec read t =
  Lwt_mvar.take t.stack.responses >>= fun (udp, data) ->
  (match question data with
   | None -> ()
   | Some q ->
       let key = key ~port:udp.Udp_packet.dst_port data in
       (match IM.find_opt key t.requests with
        | Some { question; answer } when question = q ->
            t.requests <- IM.remove key t.requests;
            Lwt.wakeup_later answer data
        | _ -> ()));
  read t

let create ?nameservers:_ ~timeout stack =
  let t = { protocol = `Udp; stack; timeout_ns = timeout; requests = IM.empty } in
  Lwt.async (fun () -> read t);
  t

let with_timeout timeout_ns f =
  let timeout =
    Mirage_sleep.ns timeout_ns >|= fun () -> Error (`Msg "DNS request timeout")
  in
  Lwt.pick [ f; timeout ]

let connect (t : t) = Lwt.return (Ok (t.protocol, t))

let send_recv (ctx : context) buf : (string, [> `Msg of string ]) result Lwt.t =
  match (ctx.stack.nameserver (), ctx.stack.src_ip ()) with
  | None, _ -> Lwt.return (Error (`Msg "no DNS resolver known on the uplink"))
  | _, None -> Lwt.return (Error (`Msg "uplink has no address"))
  | Some dst, Some src -> (
      match question buf with
      | None -> Lwt.return (Error (`Msg "not a DNS query"))
      | Some question ->
          let src_port, evict = My_nat.free_udp_port ctx.stack.nat ~src ~dst ~dst_port:53 in
          let key = key ~port:src_port buf in
          if IM.mem key ctx.requests then
            (* on the port for queries that find no free one *)
            Lwt.return (Error (`Msg "too many DNS queries"))
          else
            let response, answer = Lwt.wait () in
            ctx.requests <- IM.add key { question; answer } ctx.requests;
            Lwt.finalize
              (fun () ->
                with_timeout ctx.timeout_ns
                  (ctx.stack.send ~src_port ~dst ~dst_port:53 buf >>= function
                   | Ok () -> response >|= Result.ok
                   | Error (`Msg m) -> Lwt.return (Error (`Msg m))))
              (fun () ->
                ctx.requests <- IM.remove key ctx.requests;
                evict ();
                Lwt.return_unit))

let close _ = Lwt.return_unit
let bind = Lwt.bind
let lift = Lwt.return
