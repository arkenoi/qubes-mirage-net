(* A forced collection that OCaml's own collector does not rest after
   (scripts/test-memory.sh runs it natively). *)

(* Runs [gc] (Gc.full_major or Gc.compact). OCaml 5.3 compares the work its
   collector has done with what the program has allocated, and either of the
   two counts as three cycles of work in advance: alone, no automatic slice
   runs until the program has allocated as much. The buffers of the frames
   that come in meanwhile pile up, and a netvm that is short of memory
   anyway runs out of it. That is what made the heap grow with every byte
   after a Gc.compact in qubes-mirage-tor.

   So the advance is used up at once, by allocations whose only purpose is to
   be counted: with [custom_major_ratio] = 1 a bigarray of 1/150 of the heap
   counts as a whole cycle. The advance is 6 * before at most (three cycles
   that each mark and sweep the heap), and a cycle is 1.45 * after or more
   (at a space_overhead of 120 or less). A few blocks too many cost time, not
   memory: at most 64 of 1/150 of the heap each, garbage at once. *)
let run gc =
  let heap_bytes () = (Gc.quick_stat ()).Gc.heap_words * (Sys.word_size / 8) in
  let before = heap_bytes () in
  gc ();
  let after = max 65536 (heap_bytes ()) in
  let settings = Gc.get () in
  Fun.protect
    ~finally:(fun () -> Gc.set settings)
    (fun () ->
      Gc.set { settings with Gc.custom_major_ratio = 1; custom_minor_max_size = 0 };
      try
        for _ = 1 to min 64 ((600 * before / (145 * after)) + 1) do
          ignore (Sys.opaque_identity (Bigarray.Array1.create Bigarray.char Bigarray.c_layout ((after / 150) + 1)))
        done
      with Out_of_memory -> ())
