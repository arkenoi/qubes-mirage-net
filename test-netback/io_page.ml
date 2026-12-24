(* New for qubes-mirage-net's native netback test: a stand-in for io-page's
   Io_page, which allocates aligned pages through C stubs. Here a page is a
   plain bigarray; nothing in the test needs alignment. *)
type buf = Cstruct.t
type t = (char, Bigarray.int8_unsigned_elt, Bigarray.c_layout) Bigarray.Array1.t

let page_size = 4096

let refuse = ref false (* there is no memory for more *)

let get n =
  if !refuse then raise Out_of_memory;
  let a = Bigarray.Array1.create Bigarray.char Bigarray.c_layout (n * page_size) in
  Bigarray.Array1.fill a '\000';
  a

let to_cstruct (t : t) = Cstruct.of_bigarray t

let to_pages (t : t) =
  List.init (Bigarray.Array1.dim t / page_size) (fun i -> Bigarray.Array1.sub t (i * page_size) page_size)

let round_to_page_size n = (n + page_size - 1) / page_size * page_size

let length (t : t) = Bigarray.Array1.dim t
