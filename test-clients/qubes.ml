(* New for qubes-mirage-net's native test of the client side: as much of
   mirage-qubes as dao.ml names, with nothing behind it. *)
module DB = struct
  module KeyMap = Map.Make (String)

  type t = string KeyMap.t ref

  let bindings (t : t) = !t
  let after _ _ : string KeyMap.t Lwt.t = fst (Lwt.wait ())
  let changed = Lwt_condition.create ()
  let write (t : t) k v = t := KeyMap.add k v !t; Lwt_condition.broadcast changed (); Lwt.return_unit

  (* What is below [prefix], once it is not [old] *)
  let rec got_new_commit (t : t) prefix old =
    let now = KeyMap.filter (fun k _ -> String.starts_with ~prefix:(prefix ^ "/") k) !t in
    if KeyMap.equal String.equal now old then Lwt.bind (Lwt_condition.wait changed) (fun () -> got_new_commit t prefix old)
    else Lwt.return now
end
