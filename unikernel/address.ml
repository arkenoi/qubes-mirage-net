(* New for qubes-mirage-net: which client connection has an address, when
   several come with the same one: an HVM's stub domain and the HVM itself,
   or a qube that has started again before its old vif is gone.

   Of those that are connected, the vif that came last has it, to send and to
   receive; the others neither. A vif comes with its first connection: one
   that closes and connects again takes nothing from a newer one. *)

let src = Logs.Src.create "address" ~doc:"Which vif has a client's address"

module Log = (val Logs.src_log src : Logs.LOG)
module Map = Map.Make (Ipaddr.V4)

type place = int option ref (* when a vif came, among the others *)
type holder = { name : string; came : int; gain : unit -> unit; lose : unit -> unit }

type t = {
  mutable holders : holder list Map.t; (* the newest vif first, which has the address; no list is empty *)
  mutable next : int;
}

let create () = { holders = Map.empty; next = 0 }
let new_place () : place = ref None
let holders t ip = Option.value ~default:[] (Map.find_opt ip t.holders)

(* A connection of the vif with this place. [gain] is called when it has the
   address, at once and perhaps again later; [lose] when it no longer has it.
   Never two at a time. *)
let take t ip (place : place) ~name ~gain ~lose =
  let came =
    match !place with
    | Some came -> came
    | None ->
        t.next <- t.next + 1;
        place := Some t.next;
        t.next
  in
  let holder = { name; came; gain; lose } in
  let newer, older = List.partition (fun h -> h.came > came) (holders t ip) in
  t.holders <- Map.add ip (newer @ (holder :: older)) t.holders;
  (match (newer, older) with
   | first :: _, _ -> Log.info (fun f -> f "%s does not have the address, %s came later" name first.name)
   | [], last :: _ ->
       Log.info (fun f -> f "%s has the address now, no longer %s" name last.name);
       last.lose ();
       gain ()
   | [], [] -> gain ());
  holder

(* The connection has ended *)
let release t ip holder =
  match holders t ip with
  | first :: others when first == holder -> (
      first.lose ();
      match others with
      | [] -> t.holders <- Map.remove ip t.holders
      | next :: _ ->
          t.holders <- Map.add ip others t.holders;
          Log.info (fun f -> f "%s has the address again, %s has ended" next.name first.name);
          next.gain ())
  | [] -> ()
  | all -> t.holders <- Map.add ip (List.filter (( != ) holder) all) t.holders
