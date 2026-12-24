(* New for qubes-mirage-net's native test of the driver: Cstruct, whose
   allocations are counted, and fail when the test wants them to; the build
   opens this module in front of all the others. *)
module Cstruct = struct
  include Cstruct

  let fail_next = ref 0
  let made = ref 0

  let create_unsafe len =
    incr made;
    if !fail_next > 0 then begin decr fail_next; raise Out_of_memory end;
    create_unsafe len
end
