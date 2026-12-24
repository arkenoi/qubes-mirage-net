(* The clock of these tests: it stands still until World.wait moves it. *)

let now = ref 1_000_000_000L

type sleeper = { time : int64; thread : unit Lwt.u }

(* first the one to wake first; of the same time, in the order they came *)
let sleepers : sleeper list ref = ref []

let sleep n =
  let p, thread = Lwt.task () in
  let s = { time = Int64.add !now n; thread } in
  Lwt.on_cancel p (fun () -> sleepers := List.filter (fun x -> x != s) !sleepers);
  let rec insert = function
    | x :: l when Int64.compare x.time s.time <= 0 -> x :: insert l
    | l -> s :: l
  in
  sleepers := insert !sleepers;
  p

(* It goes on by [n]; [settle] runs what each one woken leads to. *)
let advance n ~settle =
  let until = Int64.add !now n in
  let rec go () =
    match !sleepers with
    | s :: l when Int64.compare s.time until <= 0 ->
        sleepers := l;
        now := max s.time !now;
        Lwt.wakeup s.thread ();
        settle ();
        go ()
    | _ -> now := until
  in
  go ()
