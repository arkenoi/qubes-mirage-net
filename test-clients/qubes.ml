(* New for qubes-mirage-net's native test of the client side: as much of
   mirage-qubes as dao.ml names, with nothing behind it. *)
module DB = struct
  module KeyMap = Map.Make (String)

  type t = string KeyMap.t ref

  let bindings (t : t) = !t
  let after _ _ : string KeyMap.t Lwt.t = fst (Lwt.wait ())
  let write (t : t) k v = t := KeyMap.add k v !t; Lwt.return_unit
end
