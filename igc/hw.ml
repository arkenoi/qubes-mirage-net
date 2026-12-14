(* Raw hardware access (igc_stubs.c). Addresses are guest-physical and,
   under solo5's identity map, also virtual. *)

external inl : int -> int = "caml_igc_inl" [@@noalloc]
external outl : int -> int -> unit = "caml_igc_outl" [@@noalloc]
external outw : int -> int -> unit = "caml_igc_outw" [@@noalloc]
external rd32 : int -> int = "caml_igc_rd32" [@@noalloc]
external wr32 : int -> int -> unit = "caml_igc_wr32" [@@noalloc]
external fence : unit -> unit = "caml_igc_fence" [@@noalloc]
external ba_addr : Cstruct.buffer -> int = "caml_igc_ba_addr" [@@noalloc]

(* Make [base, base + size) reachable, uncached (see igc_stubs.c). On
   solo5-virtio, which maps only the first 1 GB, by adding identity
   mappings; on solo5-xen, which maps 0-5 GB from tables we cannot reach,
   by checking the BAR lies below 4 GB. 0 on success, else an error code. *)
external map_mmio : int -> int -> int = "caml_igc_map_mmio" [@@noalloc]

(* The page-table entry mapping an address: -1 unmapped, -2 solo5-xen's
   identity map (its tables are unreachable). For logs and tests. *)
external pte_of : int -> int = "caml_igc_pte_of" [@@noalloc]

(* Physical address of the first byte of a Cstruct. *)
let addr (c : Cstruct.t) = ba_addr c.Cstruct.buffer + c.Cstruct.off

(* A zeroed DMA region of [size] bytes whose physical address is a multiple
   of [align]. The returned Cstruct must stay referenced for as long as the
   device may access it. *)
let dma_alloc ~align size =
  let raw = Cstruct.create (size + align) in
  let a = addr raw in
  let pad = (align - (a land (align - 1))) land (align - 1) in
  Cstruct.sub raw pad size

let sleep_us us = Mirage_sleep.ns (Int64.of_int (us * 1000))
