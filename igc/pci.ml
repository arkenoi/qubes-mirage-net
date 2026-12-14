(* PCI configuration space through I/O ports 0xCF8/0xCFC (mechanism #1).
   Under Xen HVM these accesses go to the device model (QEMU in the
   stubdomain), which forwards them to the passed-through device. *)

type dev = { bus : int; slot : int; fn : int; vendor : int; device : int }

let pp ppf d =
  Fmt.pf ppf "%02x:%02x.%d [%04x:%04x]" d.bus d.slot d.fn d.vendor d.device

let cfg_addr d off =
  0x8000_0000 lor (d.bus lsl 16) lor (d.slot lsl 11) lor (d.fn lsl 8)
  lor (off land 0xfc)

let read32 d off =
  Hw.outl 0xcf8 (cfg_addr d off);
  Hw.inl 0xcfc

let write32 d off v =
  Hw.outl 0xcf8 (cfg_addr d off);
  Hw.outl 0xcfc (v land 0xffff_ffff)

let read16 d off = (read32 d off lsr ((off land 2) * 8)) land 0xffff

(* A 16-bit access to the half of the dword at [off]: a 32-bit
   read-modify-write of COMMAND would also write STATUS back, clearing its
   write-1-to-clear error bits. *)
let write16 d off v =
  Hw.outl 0xcf8 (cfg_addr d off);
  Hw.outw (0xcfc + (off land 2)) (v land 0xffff)

let probe ~bus ~slot ~fn =
  let d = { bus; slot; fn; vendor = 0; device = 0 } in
  let id = read32 d 0 in
  let vendor = id land 0xffff in
  if vendor = 0xffff || vendor = 0 then None
  else Some { d with vendor; device = id lsr 16 }

(* All functions on buses 0..[max_bus]. *)
let scan ?(max_bus = 255) () =
  let found = ref [] in
  for bus = 0 to max_bus do
    for slot = 0 to 31 do
      match probe ~bus ~slot ~fn:0 with
      | None -> ()
      | Some d0 ->
          found := d0 :: !found;
          let header_type = (read32 d0 0x0c lsr 16) land 0xff in
          if header_type land 0x80 <> 0 then
            for fn = 1 to 7 do
              match probe ~bus ~slot ~fn with
              | Some d -> found := d :: !found
              | None -> ()
            done
    done
  done;
  List.rev !found

(* Command register bits. *)
let cmd_mem = 0x2
let cmd_bus_master = 0x4
let cmd_intx_disable = 0x400

let command d = read16 d 0x04
let set_command d v = write16 d 0x04 v

type bar = { base : int; size : int; is64 : bool }

(* Memory BAR [i]: address and size (by the all-ones probe, with memory
   decoding turned off around it). *)
let mem_bar d i =
  let off = 0x10 + (4 * i) in
  let lo = read32 d off in
  if lo land 1 <> 0 then Error (Fmt.str "BAR%d is an I/O BAR" i)
  else
    let is64 = (lo lsr 1) land 3 = 2 in
    let hi = if is64 then read32 d (off + 4) else 0 in
    let cmd = command d in
    set_command d (cmd land lnot cmd_mem);
    write32 d off 0xffff_ffff;
    let mask = read32 d off land 0xffff_fff0 in
    write32 d off lo;
    set_command d cmd;
    let size = if mask = 0 then 0 else (lnot mask + 1) land 0xffff_ffff in
    Ok { base = (hi lsl 32) lor (lo land 0xffff_fff0); size; is64 }
