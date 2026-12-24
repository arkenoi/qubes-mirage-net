(* In place of the library: clock.ml *)
let ns = Clock.sleep

type t = { time : int64; mutable canceled : bool; thread : unit Lwt.u }

let new_sleepers () = []
