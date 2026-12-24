(* New for qubes-mirage-net's native test of the client side: a clock that
   stands still until the test moves it on. *)
let now = ref 0L
let sleepers : (int64 * unit Lwt.u) list ref = ref []

let ns d =
  if d <= 0L then Lwt.return_unit
  else begin
    let p, u = Lwt.task () in
    let s = (Int64.add !now d, u) in
    sleepers := s :: !sleepers;
    Lwt.on_cancel p (fun () -> sleepers := List.filter (( != ) s) !sleepers);
    p
  end

(* [d] ns pass *)
let pass d =
  now := Int64.add !now d;
  let due, later = List.partition (fun (at, _) -> at <= !now) !sleepers in
  sleepers := later;
  List.iter (fun (_, u) -> Lwt.wakeup u ()) (List.sort (fun (a, _) (b, _) -> compare a b) due)
