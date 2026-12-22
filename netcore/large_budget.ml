(* New for qubes-mirage-net: how many packets over a client's MTU (Gro's
   coalesced ones) may wait for that client's receive ring at once.

   A client link takes up to 256 frames waiting for its ring
   (unikernel/clients.ml's max_pending_writes); 256 of 64 KB would be
   16 MB. While [max] large ones wait, the link offers only its MTU
   ([max_ipv4]), so Gro builds nothing larger for that client until one
   of them is written: a client that stops reading holds 256 KB of them,
   not 16 MB. Gro asks [max_ipv4] again when it sends what it holds
   (Gro.takes_large), and a write counts as soon as it is called, before
   it waits, so no more than [max] are ever pending.

   unikernel/clients.ml uses it; here, not there, so that the native GRO
   test (scripts/test-gro.sh) runs it with the netback. *)

let max = 4

(* bound: [pending] counts writes in progress: each [write] adds one and
   its finaliser takes it off again, whatever the write does *)
type t = { mutable pending : int }

let create () = { pending = 0 }
let pending t = t.pending

(* [max_frame_ipv4]: the largest IPv4 packet the client's netfront takes *)
let max_ipv4 t ~mtu ~max_frame_ipv4 = if t.pending >= max then mtu else max_frame_ipv4

(* [f] writes one packet of [size] bytes *)
let write t ~mtu ~size f =
  let large = size > mtu in
  if large then t.pending <- t.pending + 1;
  Lwt.finalize f (fun () ->
      if large then t.pending <- t.pending - 1;
      Lwt.return_unit)
