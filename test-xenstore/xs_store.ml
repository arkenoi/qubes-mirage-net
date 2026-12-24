(* New for qubes-mirage-net's native XenStore test: a xenstored in memory,
   behind ocaml-xenstore's transport interface, as far as netback and
   Dao need one. Paths without a leading slash are under this qube's own
   directory. As Xen's: a write makes the directories above it; a watch
   answers with one event at once, then with one for every change at or
   below its path, also when the value stays the same; removing a
   directory also tells the watches below it. The answer to every request
   is on its way before the write that sent it returns; the test plays the
   other domains with [write] and [rm]. *)
open Lwt.Infix
module P = Xs_protocol

type 'a t = 'a Lwt.t

let return = Lwt.return
let ( >>= ) = Lwt.( >>= )

type backend = [ `xen | `unix ]

let backend = `xen (* one client for everyone, as in the unikernel *)
let home = "/local/domain/3/"
let absolute p = if p <> "" && p.[0] = '/' then p else home ^ p
let nodes : (string, string) Hashtbl.t = Hashtbl.create 64
let watches : (string * string) list ref = ref [] (* path as it was asked for, token *)
let max_watches = ref 0 (* the most there were at one time *)

(* Called with each request before it is answered, so that the test can
   change the store between two of a caller's requests *)
let before : (P.Request.payload -> unit) ref = ref ignore

(* An error for this request instead of its answer *)
let refuse : (P.Request.payload -> string option) ref = ref (fun _ -> None)

type channel = { inbuf : Buffer.t; mutable inpos : int; cond : unit Lwt_condition.t; mutable parser : P.Parser.parse }

let the = { inbuf = Buffer.create 4096; inpos = 0; cond = Lwt_condition.create (); parser = P.Parser.start () }
let create () = Lwt.return the
let destroy _ = Lwt.return_unit

let held = ref false

let push pkt =
  Buffer.add_bytes the.inbuf (P.to_bytes pkt);
  if not !held then Lwt_condition.broadcast the.cond ()

(* What dom0 does in one transaction: nobody sees half of it *)
let atomically f =
  held := true;
  f ();
  held := false;
  Lwt_condition.broadcast the.cond ()

let event path token = push (P.Response.print (P.Response.Watchevent (path, token)) 0l 0l)

let below ~dir p = p = dir || String.starts_with ~prefix:(dir ^ "/") p

(* The event names the changed path the way the watch named its own *)
let fire path =
  List.iter
    (fun (w, token) ->
      if below ~dir:(absolute w) path then
        event (w ^ String.sub path (String.length (absolute w)) (String.length path - String.length (absolute w))) token)
    !watches

let rec add_parents path =
  match String.rindex_opt path '/' with
  | Some i when i > 0 ->
      let dir = String.sub path 0 i in
      if not (Hashtbl.mem nodes dir) then Hashtbl.replace nodes dir "";
      add_parents dir
  | _ -> ()

let write path value =
  let path = absolute path in
  add_parents path;
  Hashtbl.replace nodes path value;
  fire path

let rm path =
  let path = absolute path in
  if Hashtbl.mem nodes path then begin
    let gone = Hashtbl.fold (fun p _ l -> if below ~dir:path p then p :: l else l) nodes [] in
    List.iter (Hashtbl.remove nodes) gone;
    fire path;
    List.iter (fun (w, token) -> let a = absolute w in if a <> path && List.mem a gone then event w token) !watches
  end

let read_opt path = Hashtbl.find_opt nodes (absolute path)

let children path =
  let dir = absolute path ^ "/" in
  let n = String.length dir in
  Hashtbl.fold
    (fun p _ l ->
      if String.starts_with ~prefix:dir p && not (String.contains_from p n '/') then
        String.sub p n (String.length p - n) :: l
      else l)
    nodes []
  |> List.sort compare

let transactions = ref 0l
let open_transactions = ref [] (* xenstored keeps one until it is told of its end *)

let answer tid (r : P.Request.payload) : P.Response.payload =
  match r with
  | PathOp (p, Read) -> ( match read_opt p with Some v -> Read v | None -> Error "ENOENT")
  | PathOp (p, Directory) -> if read_opt p = None then Error "ENOENT" else Directory (children p)
  | PathOp (p, Write v) -> write p v; Write
  | PathOp (p, Mkdir) -> if read_opt p = None then write p ""; Mkdir
  | PathOp (p, Rm) -> rm p; Rm
  | Watch (p, token) ->
      watches := (p, token) :: !watches;
      max_watches := max !max_watches (List.length !watches);
      Watch
  | Unwatch (p, token) ->
      if List.mem (p, token) !watches then begin
        watches := List.filter (( <> ) (p, token)) !watches;
        Unwatch
      end
      else Error "ENOENT"
  | Transaction_start ->
      transactions := Int32.succ !transactions;
      open_transactions := !transactions :: !open_transactions;
      Transaction_start !transactions
  | Transaction_end _ -> open_transactions := List.filter (( <> ) tid) !open_transactions; Transaction_end
  | _ -> Error "EINVAL"

let handle pkt =
  let reply p = push (P.Response.print p (P.get_tid pkt) (P.get_rid pkt)) in
  match P.Request.parse pkt with
  | None -> reply (P.Response.Error "EINVAL")
  | Some r -> (
      !before r;
      match !refuse r with
      | Some e -> reply (P.Response.Error e)
      | None -> (
          reply (answer (P.get_tid pkt) r);
          match r with Watch (p, token) -> event p token | _ -> ()))

let rec read c buf ofs len =
  let avail = Buffer.length c.inbuf - c.inpos in
  if avail = 0 then Lwt_condition.wait c.cond >>= fun () -> read c buf ofs len
  else begin
    let n = min avail len in
    Buffer.blit c.inbuf c.inpos buf ofs n;
    c.inpos <- c.inpos + n;
    if c.inpos = Buffer.length c.inbuf then (Buffer.clear c.inbuf; c.inpos <- 0);
    Lwt.return n
  end

let write_bytes c buf ofs len =
  let rec feed s =
    if s <> "" then
      match P.Parser.state c.parser with
      | P.Parser.Need_more_data n ->
          let k = min n (String.length s) in
          c.parser <- P.Parser.input c.parser (String.sub s 0 k);
          (match P.Parser.state c.parser with
          | P.Parser.Packet p -> c.parser <- P.Parser.start (); handle p
          | _ -> ());
          feed (String.sub s k (String.length s - k))
      | _ -> failwith "Xs_store: a request that does not parse"
  in
  feed (Bytes.sub_string buf ofs len);
  Lwt.return_unit

(* the transport ocaml-xenstore's client is built on *)
module IO = struct
  type 'a t = 'a Lwt.t
  type nonrec backend = backend
  type nonrec channel = channel

  let return = return
  let ( >>= ) = ( >>= )
  let backend = backend
  let create = create
  let destroy = destroy
  let read = read
  let write = write_bytes
end
