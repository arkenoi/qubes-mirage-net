(* New for qubes-mirage-net's native netback tests: the receive side of the
   client's netfront, played by the test. It posts RX requests (a granted
   page each) into the shared RX ring, stores req_prod and decides on the
   notification apart, as a frontend does with ring.h's
   RING_PUSH_REQUESTS_AND_CHECK_NOTIFY: notify only when req_event lies in
   (old, new], compared modulo 2^32 (Linux's netfront, and a mirage
   frontend with masked compares). The vendored Ring.Rpc.Front is not used
   for that decision: only its back end is patched, and its signed compare
   notifies in cases ring.h does not. It reads responses back as frames:
   the slots of one frame (NETRXF_more_data), the GSO descriptor that
   follows a first slot with NETRXF_extra_info, each slot's data from its
   page. Like Linux's netfront it pairs responses with requests by ring
   position (each response slot, a GSO descriptor's too, answers the next
   request posted) and checks the response's id against that request's. *)

type t = {
  ring : (RX.Response.t, int) Ring.Rpc.Front.t;
  page : Io_page.t; (* the shared ring page *)
  posted : (int * int * Io_page.t) Queue.t; (* id, gref, page; in ring order *)
  mutable id_mismatches : int; (* responses whose id is not their request's *)
  mutable next_id : int;
  mutable notifies : int; (* events this frontend sent for its refills *)
  mutable pushes : int;
}

let mask = 0xffff_ffff
let req_prod t = Cstruct.LE.get_uint32 (Io_page.to_cstruct t.page) 0 |> Int32.to_int |> ( land ) mask
let req_event t = Cstruct.LE.get_uint32 (Io_page.to_cstruct t.page) 4 |> Int32.to_int |> ( land ) mask

let create ~page =
  let sring = Ring.Rpc.of_buf_no_init ~buf:(Io_page.to_cstruct page) ~idx_size:RX.total_size ~name:"test.RX" in
  { ring = Ring.Rpc.Front.init ~sring; page; posted = Queue.create (); id_mismatches = 0; next_id = 0; notifies = 0;
    pushes = 0 }

let free t = Ring.Rpc.Front.get_free_requests t.ring
let outstanding t = Queue.length t.posted

(* [n] requests written to the ring, not pushed *)
let write_requests t ~fresh_gref n =
  for _ = 1 to n do
    let id = t.next_id in
    t.next_id <- (t.next_id + 1) land 0xffff;
    let gref = fresh_gref () in
    let page = Io_page.get 1 in
    Hashtbl.replace Xen_os.Xen.peer_pages gref page;
    Queue.push (id, gref, page) t.posted;
    let slot = Ring.Rpc.Front.slot t.ring (Ring.Rpc.Front.next_req_id t.ring) in
    RX.Request.write { RX.Request.id; gref = Int32.of_int gref } slot
  done

(* The grant of the [i]th request posted and not answered yet *)
let nth_gref t i =
  let _, g, _ = List.nth (List.of_seq (Queue.to_seq t.posted)) i in
  g

(* The store of req_prod alone; returns the old value, for [decide] *)
let store t =
  let old = req_prod t in
  Ring.Rpc.Front.push_requests t.ring;
  t.pushes <- t.pushes + 1;
  old

(* ring.h's check, after the store: whether to notify *)
let decide t ~old =
  let nw = req_prod t in
  let notify = (nw - req_event t) land mask < (nw - old) land mask in
  if notify then t.notifies <- t.notifies + 1;
  notify

(* Post [n] requests and notify as ring.h says ([kick] delivers the event) *)
let post t ~fresh_gref ~kick n =
  if n > 0 then begin
    write_requests t ~fresh_gref n;
    let old = store t in
    if decide t ~old then kick ()
  end

(* Top the ring up to [level] requests outstanding *)
let refill t ~fresh_gref ~kick ~level =
  post t ~fresh_gref ~kick (min (free t) (level - outstanding t))

type frame = {
  data : string;
  gso : (int * int) option; (* gso_size, gso_type *)
  slots : int; (* data slots *)
  flags : int; (* the first slot's *)
  error : bool; (* a slot answered with an error status *)
  raw : (string * string) list;
      (* each response slot of the frame in ring order, the descriptor's
         included: its 8 bytes as written, and for a data slot the bytes
         its response names in its page ("" for the descriptor) *)
}

(* Every response written so far, as frames, in ring order. A frame cut
   off by the end of what is pushed raises: the backend pushes a frame
   whole. *)
let frames t =
  let slots = ref [] in
  Ring.Rpc.Front.ack_responses t.ring (fun s -> slots := Cstruct.of_string (Cstruct.to_string s) :: !slots);
  let slots = List.rev !slots in
  let rec go acc = function
    | [] -> List.rev acc
    | first :: rest -> (
        match RX.Response.read first with
        | Error e -> failwith ("bad RX response: " ^ e)
        | Ok r0 ->
            let next_request () =
              match Queue.take_opt t.posted with
              | Some x -> x
              | None -> failwith "a response with no request posted"
            in
            let buf = Buffer.create 2048 and error = ref false and raw = ref [] in
            let take slot (r : RX.Response.t) =
              let id, _gref, page = next_request () in
              if id <> r.id then t.id_mismatches <- t.id_mismatches + 1;
              raw :=
                ( Cstruct.to_string (Cstruct.sub slot 0 8),
                  match r.size with
                  | Ok n when n <= 0x7fff && r.offset + n <= Io_page.page_size ->
                      Cstruct.to_string (Cstruct.sub (Io_page.to_cstruct page) r.offset n)
                  | _ -> "" )
                :: !raw;
              (* the status is an int16 on the wire (Linux's netfront reads
                 it so); RX.Response.read takes it unsigned, so an error
                 status reads as a size over 32767 *)
              match r.size with
              | Ok n when n <= 0x7fff ->
                  Buffer.add_string buf (Cstruct.to_string (Cstruct.sub (Io_page.to_cstruct page) r.offset n))
              | Ok _ | Error _ -> error := true
            in
            take first r0;
            let gso, rest =
              if Flags.mem Flags.extra_info r0.RX.Response.flags then
                match rest with
                | x :: rest -> (
                    ignore (next_request ());
                    raw := (Cstruct.to_string (Cstruct.sub x 0 8), "") :: !raw;
                    match Extra.read x with
                    | Ok e -> (Some (e.Extra.gso_size, e.Extra.gso_type), rest)
                    | Error m -> failwith ("bad extra: " ^ m))
                | [] -> failwith "extra_info set, no descriptor"
              else (None, rest)
            in
            let rec more n (r : RX.Response.t) rest =
              if Flags.mem Flags.more_data r.flags then
                match rest with
                | s :: rest -> (
                    match RX.Response.read s with
                    | Ok r' ->
                        take s r';
                        more (n + 1) r' rest
                    | Error e -> failwith ("bad RX response: " ^ e))
                | [] -> failwith "more_data set, no next slot"
              else (n, rest)
            in
            let n, rest = more 1 r0 rest in
            go
              ({ data = Buffer.contents buf; gso; slots = n; flags = Flags.to_int r0.flags; error = !error;
                 raw = List.rev !raw }
               :: acc)
              rest)
  in
  go [] slots
