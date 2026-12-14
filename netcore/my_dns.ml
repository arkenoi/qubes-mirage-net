(* From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   UDP transport for Dns_client, used to resolve the host names in Qubes
   firewall rules ("dsthost=..."). Queries leave from the uplink address on
   a port reserved in the NAT table; [Router] hands the replies to
   [responses]. The resolver follows the uplink lease, so [nameserver] is
   read at send time rather than fixed at creation. *)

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

type t = {
  protocol : Dns.proto;
  stack : stack;
  timeout_ns : int64;
  mutable requests : string Lwt_condition.t IM.t;
}

type context = t

let nameservers { protocol; stack; _ } =
  match stack.nameserver () with
  | Some ip -> (protocol, [ (ip, 53) ])
  | None -> (protocol, [])

let rng = Mirage_crypto_rng.generate ?g:None
let clock = Mirage_mtime.elapsed_ns

let rec read t =
  Lwt_mvar.take t.stack.responses >>= fun (_, data) ->
  (if String.length data > 2 then
     match IM.find_opt (String.get_uint16_be data 0) t.requests with
     | Some cond -> Lwt_condition.broadcast cond data
     | None -> ());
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
  | Some dst, Some src ->
      if String.length buf < 2 then Lwt.return (Error (`Msg "short DNS query"))
      else
        let src_port, evict = My_nat.free_udp_port ctx.stack.nat ~src ~dst ~dst_port:53 in
        let id = String.get_uint16_be buf 0 in
        with_timeout ctx.timeout_ns
          (let cond = Lwt_condition.create () in
           ctx.requests <- IM.add id cond ctx.requests;
           ctx.stack.send ~src_port ~dst ~dst_port:53 buf >>= function
           | Ok () -> Lwt_condition.wait cond >|= fun dns_response -> Ok dns_response
           | Error (`Msg m) -> Lwt.return (Error (`Msg m)))
        >|= fun result ->
        ctx.requests <- IM.remove id ctx.requests;
        evict ();
        result

let close _ = Lwt.return_unit
let bind = Lwt.bind
let lift = Lwt.return
