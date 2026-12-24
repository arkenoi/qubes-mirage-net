(* Copyright (C) 2015, Thomas Leonard <thomas.leonard@unikernel.com>
   From qubes-mirage-firewall 0.9.5, modified for qubes-mirage-net; see
   LICENSE.qubes-mirage-firewall.md.

   XenStore (client vifs) and QubesDB (firewall rules, our own settings).
   Changed from the firewall: we are the bottom netvm, so instead of our own
   uplink address (/qubes-ip, /qubes-gateway: we have no netvm) we read the
   address clients use as their gateway and the virtual resolvers they were
   given. *)

open Lwt.Infix
open Qubes

let src = Logs.Src.create "dao" ~doc:"QubesDB data access"

module Log = (val Logs.src_log src : Logs.LOG)

module ClientVif = struct
  type t = { domid : int; device_id : int }

  let pp f { domid; device_id } =
    Fmt.pf f "{domid=%d;device_id=%d}" domid device_id

  let compare = compare
end

module VifMap = struct
  include Map.Make (ClientVif)

  let rec of_list = function
    | [] -> empty
    | (k, v) :: rest -> add k v (of_list rest)

  let find key t = try Some (find key t) with Not_found -> None
end

(* Nothing is in a directory that is not there: dom0 can remove a client's
   between two of our reads. *)
let directory ~handle dir =
  Lwt.catch
    (fun () ->
      Xen_os.Xs.directory handle dir >|= function
      | [ "" ] -> [] (* XenStore client bug *)
      | items -> items)
    (function Xs_protocol.Enoent _ -> Lwt.return [] | ex -> Lwt.fail ex)

let db_root client_ip = "/qubes-firewall/" ^ Ipaddr.V4.to_string client_ip

let read_rules rules client_ip =
  let root = db_root client_ip in
  let rec get_rule n l : (Pf_qubes.Parse_qubes.rule list, string) result =
    let pattern = root ^ "/" ^ Printf.sprintf "%04d" n in
    Log.debug (fun f -> f "reading %s" pattern);
    match Qubes.DB.KeyMap.find_opt pattern rules with
    | None ->
        Log.debug (fun f -> f "rule %d does not exist; won't look for more" n);
        Ok (List.rev l)
    | Some rule -> (
        Log.debug (fun f -> f "rule %d: %s" n rule);
        match Pf_qubes.Parse_qubes.parse_qubes ~number:n rule with
        | Error e ->
            Log.warn (fun f -> f "Error parsing rule %d: %s" n e);
            Error e
        | Ok rule ->
            Log.debug (fun f ->
                f "parsed rule: %a" Pf_qubes.Parse_qubes.pp_rule rule);
            get_rule (n + 1) (rule :: l))
  in
  match get_rule 0 [] with
  | Ok l -> l
  | Error e ->
      Log.warn (fun f ->
          f "Defaulting to deny-all because of rule parse failure (%s)" e);
      [
        Pf_qubes.Parse_qubes.
          {
            action = Drop;
            proto = None;
            specialtarget = None;
            dst = `any;
            dstports = None;
            icmp_type = None;
            number = 0;
          };
      ]

let vifs client domid =
  let open Lwt.Syntax in
  match int_of_string_opt domid with
  | None ->
      Log.err (fun f -> f "Invalid domid %S" domid);
      Lwt.return []
  | Some domid ->
      let path = Fmt.str "backend/vif/%d" domid in
      let vifs_of_domain handle =
        let* devices = directory ~handle path in
        let ip_of_vif device_id =
          match int_of_string_opt device_id with
          | None ->
              Log.err (fun f ->
                  f "Invalid device ID %S for domid %d" device_id domid);
              Lwt.return_none
          | Some device_id -> (
              let vif = { ClientVif.domid; device_id } in
              let get_client_ip () =
                let* str =
                  Xen_os.Xs.read handle (Fmt.str "%s/%d/ip" path device_id)
                in
                let client_ip = List.hd (String.split_on_char ' ' str) in
                (* NOTE(dinosaure): it's safe to use [List.hd] here,
               [String.split_on_char] can not return an empty list. *)
                Lwt.return_some (vif, Ipaddr.V4.of_string_exn client_ip)
              in
              Lwt.catch get_client_ip @@ function
              | Xs_protocol.Enoent _ -> Lwt.return_none
              | Ipaddr.Parse_error (msg, client_ip) ->
                  Log.err (fun f ->
                      f "Error parsing IP address of %a from %s: %s"
                        ClientVif.pp vif client_ip msg);
                  Lwt.return_none
              | exn ->
                  (* not that it is gone: see watch_clients *)
                  Log.err (fun f ->
                      f "Error getting IP address of %a: %s" ClientVif.pp vif
                        (Printexc.to_string exn));
                  Lwt.fail exn)
        in
        Lwt_list.filter_map_p ip_of_vif devices
      in
      Xen_os.Xs.immediate client vifs_of_domain

(* Does not end: that would end the unikernel. Any exception but Eagain, from
   what is done here or from the watch itself, ends the wait; the clients then
   stay as they were last told to [fn], and are looked at again in a second,
   by a new watch (which tells of what has changed until then). *)
let rec watch_clients fn =
  let backend_vifs = "backend/vif" in
  Log.info (fun f -> f "Watching %s" backend_vifs);
  Lwt.catch
    (fun () ->
      Xen_os.Xs.make () >>= fun xs ->
      Xen_os.Xs.wait xs (fun handle ->
          directory ~handle backend_vifs >>= fun items ->
          Xen_os.Xs.make () >>= fun xs ->
          Lwt_list.map_p (vifs xs) items >>= fun items ->
          fn (List.concat items |> VifMap.of_list) >>= fun () ->
          (* Wait for further updates *)
          Lwt.fail Xs_protocol.Eagain))
    (function
      | Lwt.Canceled -> Lwt.fail Lwt.Canceled
      | ex ->
          Log.err (fun f ->
              f "Cannot tell which clients there are (%s): again in a second"
                (Printexc.to_string ex));
          Mirage_sleep.ns (Duration.of_sec 1) >>= fun () -> watch_clients fn)

(* The driver domain's part of a vif's removal, once its state is Closed and
   either dom0 asked for that or the client's own directory is gone. libxl
   waits for Closed and then, up to 10 s, for the directory to disappear, and
   does nothing about it itself until those have passed; but it also fails if
   the directory is gone before it has read the state, so that stays there
   for a second. One that is no longer Closed is another vif's, which dom0
   has made since. The transaction's body does not fail: xenstored would
   keep the transaction open. *)
let finish_removal { ClientVif.domid; device_id } =
  let path = Fmt.str "backend/vif/%d/%d" domid device_id in
  let failed ex =
    Log.warn (fun f -> f "Cannot remove %s: %s" path (Printexc.to_string ex));
    Lwt.return_unit
  in
  Mirage_sleep.ns (Duration.of_sec 1) >>= fun () ->
  Xen_os.Xs.make () >>= fun xs ->
  Lwt.catch
    (fun () ->
      Xen_os.Xs.transaction xs (fun handle ->
          Lwt.catch
            (fun () ->
              Xen_os.Xs.read handle (path ^ "/state") >>= fun state ->
              if Xen_os.Device_state.(of_string state = Closed) then Xen_os.Xs.rm handle path else Lwt.return_unit)
            (function Xs_protocol.Enoent _ -> Lwt.return_unit | ex -> failed ex)))
    failed

type netvm_config = {
  client_gw : Ipaddr.V4.t; (* our address on every client link *)
  virtual_dns : Ipaddr.V4.t list; (* resolvers clients were told to use *)
}

let default_virtual_dns = List.map Ipaddr.V4.of_string_exn [ "10.139.1.1"; "10.139.1.2" ]

(* qubes-core-admin writes, for a qube with provides_network:
   /qubes-netvm-gateway (its own IP, the clients' gateway),
   /qubes-netvm-primary-dns and /qubes-netvm-secondary-dns. *)
let try_read_netvm_config db =
  match DB.KeyMap.find_opt "/qubes-netvm-gateway" db with
  | None -> None
  | Some gw -> (
      match Ipaddr.V4.of_string gw with
      | Error (`Msg m) ->
          Log.err (fun f -> f "bad /qubes-netvm-gateway %S: %s" gw m);
          None
      | Ok client_gw ->
          let dns =
            List.filter_map
              (fun key ->
                Option.bind (DB.KeyMap.find_opt key db) (fun v -> Result.to_option (Ipaddr.V4.of_string v)))
              [ "/qubes-netvm-primary-dns"; "/qubes-netvm-secondary-dns" ]
          in
          Some { client_gw; virtual_dns = (if dns = [] then default_virtual_dns else dns) })

let read_netvm_config qubesDB =
  let rec aux bindings =
    match try_read_netvm_config bindings with
    | Some c -> Lwt.return c
    | None ->
        Log.warn (fun f ->
            f "QubesDB has no usable /qubes-netvm-gateway (is provides_network set?); waiting for QubesDB to change...");
        DB.after qubesDB bindings >>= aux
  in
  aux (DB.bindings qubesDB)

let print_netvm_config c =
  Log.info (fun f ->
      f "@[<v2>Client side (QubesDB):@,gateway for clients: %a@,virtual resolvers:   %a@]" Ipaddr.V4.pp c.client_gw
        Fmt.(list ~sep:(any ", ") Ipaddr.V4.pp)
        c.virtual_dns)

let set_iptables_error db = Qubes.DB.write db "/qubes-iptables-error"
