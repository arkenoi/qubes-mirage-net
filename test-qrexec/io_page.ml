(* New for qubes-mirage-net's native qrexec test: a stand-in for io-page's
   Io_page. A page can be mapped a second time, as the pages one domain
   grants another are, and that mapping taken away (pages.c). *)
type t = (char, Bigarray.int8_unsigned_elt, Bigarray.c_layout) Bigarray.Array1.t

let page_size = 4096
let files : (t * Unix.file_descr) list ref = ref []

let map fd n =
  Bigarray.array1_of_genarray (Unix.map_file fd Bigarray.char Bigarray.c_layout true [| n |])

let get n =
  let name = Filename.temp_file "page" "" in
  let fd = Unix.openfile name [ Unix.O_RDWR ] 0o600 in
  Unix.unlink name;
  Unix.ftruncate fd (n * page_size);
  let t = map fd (n * page_size) in
  files := (t, fd) :: !files;
  t

let forget t =
  Unix.close (List.assq t !files);
  files := List.filter (fun (t', _) -> t' != t) !files

let map_again (t : t) : t = map (List.assq t !files) (Bigarray.Array1.dim t)

external unmap : t -> unit = "test_unmap"

(* what has been unmapped is kept: were it collected, another page could
   come to its address *)
let gone : t list ref = ref []

let unmap t =
  gone := t :: !gone;
  unmap t

let to_cstruct (t : t) = Cstruct.of_bigarray t
let length (t : t) = Bigarray.Array1.dim t
let round_to_page_size n = (n + page_size - 1) / page_size * page_size
