(* New for qubes-mirage-net: which client connection has an address, when
   several come with the same one: an HVM's stub domain and the HVM itself,
   or a qube that has started again before its old vif is gone.

   The one made last has it, to send and to receive; the others neither. When
   it ends, the one made last of those that are left has it. *)

let src = Logs.Src.create "address" ~doc:"Which vif has a client's address"

module Log = (val Logs.src_log src : Logs.LOG)
module Map = Map.Make (Ipaddr.V4)

type holder = { name : string; gain : unit -> unit; lose : unit -> unit }
type t = holder list Map.t ref (* the one that has it first; never empty *)

let create () : t = ref Map.empty
let holders t ip = Option.value ~default:[] (Map.find_opt ip !t)

(* [gain] is called when the connection has the address, at once and perhaps
   again later; [lose] when it no longer has it. Never two at a time. *)
let take t ip ~name ~gain ~lose =
  let holder = { name; gain; lose } and others = holders t ip in
  (match others with
   | last :: _ ->
       Log.info (fun f -> f "%s has the address now, no longer %s" name last.name);
       last.lose ()
   | [] -> ());
  t := Map.add ip (holder :: others) !t;
  gain ();
  holder

(* The connection has ended *)
let release t ip holder =
  match holders t ip with
  | last :: others when last == holder -> (
      last.lose ();
      match others with
      | [] -> t := Map.remove ip !t
      | next :: _ ->
          t := Map.add ip others !t;
          Log.info (fun f -> f "%s has the address again, %s has ended" next.name last.name);
          next.gain ())
  | [] -> ()
  | all -> t := Map.add ip (List.filter (( != ) holder) all) !t
