(* New for qubes-mirage-net's native netback test: the backend's view of
   XenStore (S.CONFIGURATION), answered by the test. [closing] is the
   frontend moving to Closing: resolving it makes the backend tear down. *)
let frontend : S.frontend_configuration option ref = ref None
let closing : unit Lwt.t ref = ref (fst (Lwt.wait ()))
let close : unit Lwt.u ref = ref (snd (Lwt.wait ()))

let read_frontend_mac _ = Lwt.return (Macaddr.of_string_exn "00:16:3e:5e:6c:01")
let read_backend_mac _ = Lwt.return (Macaddr.of_string_exn "fe:ff:ff:ff:ff:ff")
let mtu = ref 1500
let read_mtu _ = Lwt.return !mtu

let wait_frontend_ready _ = Lwt.return_unit
let wait_removed _ = fst (Lwt.wait ())

let read_frontend_configuration _ =
  match !frontend with Some f -> Lwt.return f | None -> Lwt.fail_with "no frontend configuration"

let write_frontend_configuration _ _ = Lwt.fail_with "unused"
let enumerate () = Lwt.return []
let connect _ = Lwt.return_unit
let disconnect_frontend _ = Lwt.return_unit
let disconnect_backend _ = Lwt.return_unit
let wait_until_backend_connected _ = Lwt.return_unit
let read_backend _ = Lwt.fail_with "unused"

let init_backend _ features =
  Lwt.return { S.frontend_id = 7; backend_id = 0; backend = "backend/vif/7/0"; features_available = features }

let description = "netback test"
let wait_for_frontend_closing _ = !closing
let wait_for_backend_closing _ = fst (Lwt.wait ())
