(* A sampling allocation profile (OCaml 5.3's Gc.Memprof), off unless
   started: where the words that OCaml allocates per forwarded frame come
   from. Each sample is one word out of about 1/rate allocated; [pp]
   prints the [top] allocation sites and the [top] "owners" (see
   [record]), file:line, each with its share of all samples.

   Cost: a callback per sample, and the stack's slots converted to text
   each time; at a rate of 1e-5 and the 20 million words a second seen
   under load on the hardware, about 200 samples a second. Memprof does
   not sample the callback's own allocations. Blocks allocated outside
   OCaml's heap (bigarrays: Cstruct buffers) are not counted, only their
   headers. *)

let top = 10
let sites : (string, int ref) Hashtbl.t = Hashtbl.create 512
let owners : (string, int ref) Hashtbl.t = Hashtbl.create 512
let samples = ref 0
let running = ref false
let rate = ref 0.

(* the last path component: "duniverse/lwt/src/core/lwt.ml" -> "lwt.ml" *)
let base f = match String.rindex_opt f '/' with None -> f | Some i -> String.sub f (i + 1) (String.length f - i - 1)

(* plumbing: Lwt's and the standard library's frames say little about who
   allocates *)
let plumbing f =
  List.mem f [ "list.ml"; "array.ml"; "hashtbl.ml"; "fun.ml"; "option.ml"; "result.ml"; "bytes.ml"; "string.ml";
               "buffer.ml"; "format.ml"; "printf.ml"; "seq.ml"; "stdlib.ml"; "int64.ml"; "int32.ml"; "map.ml"; "set.ml" ]
  || (String.length f >= 3 && String.sub f 0 3 = "lwt")
  || (String.length f > 11 && String.sub f 0 11 = "camlinterna")

let add tbl k n =
  match Hashtbl.find_opt tbl k with
  | Some r -> r := !r + n
  | None -> if Hashtbl.length tbl < 4096 then Hashtbl.add tbl k (ref n)

let loc l = base l.Printexc.filename ^ ":" ^ string_of_int l.Printexc.line_number

(* counted twice: by the allocation's own site, and by the innermost frame
   outside the plumbing ("owner"; Lwt runs callbacks from its scheduler,
   so a promise's allocation often has none: "-") *)
let record (a : Gc.Memprof.allocation) =
  samples := !samples + a.n_samples;
  (match Printexc.backtrace_slots a.callstack with
   | None -> add sites "?" a.n_samples
   | Some slots ->
       let locs = Array.to_list slots |> List.filter_map Printexc.Slot.location in
       (match locs with [] -> add sites "?" a.n_samples | l :: _ -> add sites (loc l) a.n_samples);
       (match List.find_opt (fun l -> not (plumbing (base l.Printexc.filename))) locs with
        | Some l -> add owners (loc l) a.n_samples
        | None -> add owners "-" a.n_samples));
  None

let start r =
  if r > 0. && not !running then begin
    running := true;
    rate := r;
    let tracker = { Gc.Memprof.null_tracker with alloc_minor = record; alloc_major = record } in
    ignore (Gc.Memprof.start ~sampling_rate:r ~callstack_size:64 tracker)
  end

let enabled () = !running

let pp_top ppf tbl =
  let l = Hashtbl.fold (fun k r acc -> (!r, k) :: acc) tbl [] |> List.sort (fun (a, _) (b, _) -> compare b a) in
  let rec take n = function x :: xs when n > 0 -> x :: take (n - 1) xs | _ -> [] in
  let total = max 1 !samples in
  Fmt.(list ~sep:(any "; ") (fun ppf (n, k) -> pf ppf "%d%% %s" (100 * n / total) k)) ppf (take top l)

(* "samples=N words~W sites=[P% file:line; ...] owners=[...]", W = N / rate *)
let pp ppf () =
  Fmt.pf ppf "samples=%d words~%.0f sites=[%a] owners=[%a]" !samples
    (if !rate > 0. then float !samples /. !rate else 0.)
    pp_top sites pp_top owners
