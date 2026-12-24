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

    (* As mirage-xen's copy_batch (patches/mirage-xen-9.0.1-copy-batch.patch):
       each operation checked and done as copy_from or copy_to does it, one
       hypercall for all of them; GNTST_bad_copy_arg (-10) for one that
       breaks the rules, the stand-in's own failures as -3 (GNTST_bad_gntref
       stands in for any refusal). *)
    let copy_batch_max = 32

    let copy_batch ~local ~domid:_ ~to_remote ~ops ~n ~status =
      if n < 0 || n > copy_batch_max || Array.length ops < 4 * n || Array.length status < n then
        Error (`Msg "grant copy batch failed: -10")
      else begin
        let submitted = ref 0 in
        for i = 0 to n - 1 do
          let local_off = ops.(4 * i) and gref = ops.(4 * i + 1) and remote_off = ops.(4 * i + 2)
          and len = ops.(4 * i + 3) in
          if local_bad local local_off len || remote_off < 0 || remote_off + len > Io_page.page_size then
            status.(i) <- -10
          else begin
            incr submitted;
            incr copies;
            status.(i) <-
              (match check ~gref ~off:remote_off ~len with
               | Error _ -> -3
               | Ok p ->
                   if to_remote then
                     Cstruct.blit (Io_page.to_cstruct local) local_off (Io_page.to_cstruct p) remote_off len
                   else Cstruct.blit (Io_page.to_cstruct p) remote_off (Io_page.to_cstruct local) local_off len;
                   0)
          end
        done;
        if !submitted > 0 then incr hypercalls;
        Ok ()
      end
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
  let bound = ref 0
  let bind_interdomain () _domid port = incr bound; port
  let bind_unbound_port () _domid = 99
  let fail_unbind = ref false
  let unbind () _ = decr bound; if !fail_unbind then failwith "unbind: refused (test)"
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
