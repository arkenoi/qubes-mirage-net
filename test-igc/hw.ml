(* igc/hw.ml for the native test: the hardware is card.ml *)
let outl port v = if port = 0xcf8 then Card.config_address := v else Card.config_write v
let inl _ = Card.config_read ()
let outw port v = if port = 0xcfc then Card.config_write v
let rd32 a = Card.read (a - Card.bar)
let wr32 a v = Card.write (a - Card.bar) v
let fence () = ()
let map_mmio _ _ = 0
let pte_of _ = -2
let addr = Card.address

let dma_alloc ~align size =
  let c = Cstruct.create (size + align) in
  let pad = -addr c land (align - 1) in
  Cstruct.sub c pad size

let sleep_us us = Mirage_sleep.ns (Int64.of_int (us * 1000))
