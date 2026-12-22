(* New for qubes-mirage-net's native netback test: a stand-in for
   mirage-xen's Xen_os, as much of it as mirage-net-xen's netif.ml uses, so
   the vendored netback (as patched) runs natively against a peer the test
   plays. The peer's granted pages live in [Xen.peer_pages]; a grant copy
   copies between them and the backend's pages, and fails as Xen's does for
   a range past the page or an unknown grant, or when [Xen.fail_copy] says
   so. Event channels are one counter, bumped by [Activations.kick]. *)
open Lwt.Infix

module Xen = struct
  module Gntref = struct
    type t = int

    let to_int32 = Int32.of_int
    let of_int32 = Int32.to_int
    let to_string = string_of_int
    let pp f t = Format.fprintf f "%u" t
  end

  let peer_pages : (int, Io_page.t) Hashtbl.t = Hashtbl.create 64
  let fail_copy : (int -> bool) ref = ref (fun _ -> false)
  let copies = ref 0 (* grant copy operations *)
  let hypercalls = ref 0 (* grant copy hypercalls *)

  (* What the backend's mappings of the peer's ring pages are doing. *)
  let mapped = ref 0
  let unmapped = ref 0

  module Import = struct
    type t = { domid : int; ref : Gntref.t }

    module Local_mapping = struct
      type t = { page : Io_page.t; mutable live : bool }

      let to_buf t = t.page

      let unmap_exn t =
        if not t.live then failwith "unmap of a mapping already unmapped";
        t.live <- false;
        incr unmapped
    end

    let map_exn g ~writable:_ =
      match Hashtbl.find_opt peer_pages g.ref with
      | None -> failwith (Printf.sprintf "map: no grant %d" g.ref)
      | Some page ->
          incr mapped;
          { Local_mapping.page; live = true }

    let check ~gref ~off ~len =
      if !fail_copy gref then Error (`Msg "grant copy failed with status 3 (test)")
      else if off < 0 || len < 0 || off + len > Io_page.page_size then
        Error (`Msg "grant copy failed with status 8")
      else
        match Hashtbl.find_opt peer_pages gref with
        | None -> Error (`Msg "grant copy failed with status 4")
        | Some p -> Ok p

    (* the local side as mirage-xen's stub checks it: inside the buffer,
       not across a page *)
    let local_bad page off len =
      off < 0 || len < 0 || len > Io_page.page_size || off + len > Io_page.length page
      || (off land (Io_page.page_size - 1)) + len > Io_page.page_size

    let copy_from ~domid:_ ~gref ~src_off ~dst ~dst_off ~len =
      incr copies;
      incr hypercalls;
      if local_bad dst dst_off len then Error (`Msg "grant copy failed with status 8")
      else
        match check ~gref ~off:src_off ~len with
        | Error e -> Error e
        | Ok p ->
            Cstruct.blit (Io_page.to_cstruct p) src_off (Io_page.to_cstruct dst) dst_off len;
            Ok ()

    let copy_to ~src ~src_off ~domid:_ ~gref ~dst_off ~len =
      incr copies;
      incr hypercalls;
      if local_bad src src_off len then Error (`Msg "grant copy failed with status 8")
      else
        match check ~gref ~off:dst_off ~len with
        | Error e -> Error e
        | Ok p ->
            Cstruct.blit (Io_page.to_cstruct src) src_off (Io_page.to_cstruct p) dst_off len;
            Ok ()

  end

  module Export = struct
    let next = ref 1000

    let get () =
      incr next;
      Lwt.return !next

    let grant_access ~domid:_ ~writable:_ gnt page = Hashtbl.replace peer_pages gnt page
    let end_access ~release_ref:_ _ = Lwt.return_unit
  end
end

module Eventchn = struct
  type handle = unit
  type t = int

  let notifications = ref 0
  let init () = ()
  let to_int t = t
  let notify () _ = incr notifications
  let bind_interdomain () _domid port = port
  let bind_unbound_port () _domid = 99
  let unbind () _ = ()
  let unmask () _ = ()
end

module Activations = struct
  type event = int

  let program_start = 0
  let counter = ref 0
  let cond = Lwt_condition.create ()

  let kick () =
    incr counter;
    Lwt_condition.broadcast cond ()

  let rec after ch event =
    if !counter > event then Lwt.return !counter else Lwt_condition.wait cond >>= fun () -> after ch event
end

module Xs = struct end
