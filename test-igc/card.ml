(* New for qubes-mirage-net: an I226-V for the driver's native test, as far
   as the driver can tell: registers, configuration space, PHY, and the two
   rings, which it works on by DMA. It can be made to stand still, and it
   writes down what a driver must not do to it. Its time is the test's
   (test-clients/mirage_sleep.ml). *)

let bar = 0xf000_0000
let bar_size = 0x10_0000
let mac = "\x00\x1b\x21\x5a\x5b\x5c"
let ms n = Int64.mul 1_000_000L (Int64.of_int n)
let now () = !Mirage_sleep.now

(* What the test sets *)
let cable = ref true
let stuck = ref false (* sends nothing any more *)
let reset_helps = ref true (* against that *)
let paused = ref false (* asked for by the other end, once and for all *)
let half_duplex = ref false
let phy_dead = ref false (* answers with errors *)
let nvm = ref true (* its address and settings are loaded after a reset; if not, all is zero *)

(* What the test looks at *)
let sent : string list ref = ref [] (* frames on the wire, the last first *)
let resets : int64 list ref = ref [] (* when, the last first *)
let faults : string list ref = ref []
let lost = ref 0 (* received frames without room *)

let fault fmt = Printf.ksprintf (fun s -> if not (List.mem s !faults) then faults := s :: !faults) fmt

(* ---- Memory ---- *)

(* What the driver has shown us of its memory: each buffer at an address of
   its own *)
let regions : (int * Cstruct.buffer) list ref = ref []

let address (c : Cstruct.t) =
  let base =
    match List.find_opt (fun (_, b) -> b == c.buffer) !regions with
    | Some (base, _) -> base
    | None ->
        let base = 0x10_0000 + (List.length !regions * 0x100_0000) in
        regions := (base, c.buffer) :: !regions;
        base
  in
  base + c.off

let memory a len =
  match List.find_opt (fun (base, b) -> a >= base && a + len <= base + Bigarray.Array1.dim b) !regions with
  | Some (base, b) -> Cstruct.of_bigarray b ~off:(a - base) ~len
  | None -> failwith (Printf.sprintf "the card was told to reach %#x" a)

(* ---- Registers ---- *)

let regs : (int, int) Hashtbl.t = Hashtbl.create 64
let get r = Option.value ~default:0 (Hashtbl.find_opt regs r)
let set r v = Hashtbl.replace regs r v
let on r bit = get r land bit <> 0
let command = ref 0
let bus_master () = !command land 4 <> 0
let quiet_until = ref 0L
let link_from = ref 0L (* autonegotiation is done *)
let link () = !cable && now () >= !link_from && on Regs.ctrl Regs.ctrl_slu
let last_link = ref false
let flapped = ref false
let autonegotiations = ref 0 (* asked for since the last reset *)
let taken () = on Regs.ctrl_ext Regs.ctrl_ext_drv_load (* by the driver, from the firmware *)
let xoffs = ref 0
let holds () = !paused && on Regs.ctrl Regs.ctrl_rfce

let mac_low = String.get_int32_le mac 0 |> Int32.to_int |> ( land ) 0xffff_ffff
let mac_high = String.get_uint16_le mac 4 lor 0x8000_0000

let power_on () =
  Hashtbl.reset regs;
  autonegotiations := 0;
  if !nvm then begin
    set (Regs.ral 0) mac_low;
    set (Regs.rah 0) mac_high;
    set Regs.eecd Regs.eecd_auto_rd
  end;
  set Regs.i225_phpm Regs.phpm_rst_compl

let receiving () = bus_master () && on Regs.rctl Regs.rctl_en && on Regs.rxdctl Regs.rxdctl_queue_enable
let sending () = bus_master () && on Regs.tctl Regs.tctl_en && on Regs.txdctl Regs.txdctl_queue_enable

let part = Buffer.create 2048

(* What the transmitter does by itself: the frames up to the tail *)
let transmit () =
  if sending () && link () && (not !stuck) && not (holds ()) then
    while get Regs.tdh <> get Regs.tdt do
      let i = get Regs.tdh in
      let d = memory (get Regs.tdbal lor (get Regs.tdbah lsl 32) + (16 * i)) 16 in
      let cmd = Int32.to_int (Cstruct.LE.get_uint32 d 8) in
      if cmd land Regs.advtxd_dtyp_data = Regs.advtxd_dtyp_data then begin
        let b = memory (Int64.to_int (Cstruct.LE.get_uint64 d 0)) (cmd land 0xffff) in
        Buffer.add_string part (Cstruct.to_string b);
        if cmd land Regs.advtxd_dcmd_eop <> 0 then begin
          sent := Buffer.contents part :: !sent;
          Buffer.clear part;
          Cstruct.LE.set_uint32 d 12 (Int32.of_int Regs.txd_stat_dd)
        end
      end;
      set Regs.tdh ((i + 1) mod (get Regs.tdlen / 16))
    done

(* A frame from the wire, for this card's address; or, without [eop], the
   part of one that filled a buffer *)
let receive ?(eop = true) frame =
  if link () && get (Regs.ral 0) = mac_low && get (Regs.rah 0) = mac_high then
    if not (receiving () && get Regs.rdh <> get Regs.rdt) then incr lost
    else begin
      let i = get Regs.rdh in
      let d = memory (get Regs.rdbal lor (get Regs.rdbah lsl 32) + (16 * i)) 16 in
      let len = String.length frame in
      Cstruct.blit_from_string frame 0 (memory (Int64.to_int (Cstruct.LE.get_uint64 d 0)) len) 0 len;
      Cstruct.LE.set_uint32 d 8 (Int32.of_int (Regs.rxd_stat_dd lor if eop then Regs.rxd_stat_eop else 0));
      Cstruct.LE.set_uint16 d 12 len;
      set Regs.rdh ((i + 1) mod (get Regs.rdlen / 16))
    end

(* The link goes and comes back, too soon for STATUS to be read in between *)
let flap () = flapped := true

(* A PAUSE frame from the wire *)
let xoff () = incr xoffs

let phy = Array.make 32 0

let mdic v =
  let reg = (v land Regs.mdic_reg_mask) lsr Regs.mdic_reg_shift in
  if !phy_dead then Regs.mdic_ready lor Regs.mdic_error
  else if v land Regs.mdic_op_read <> 0 then Regs.mdic_ready lor (reg lsl Regs.mdic_reg_shift) lor phy.(reg)
  else begin
    phy.(reg) <- v land 0xffff land lnot (if reg = Regs.phy_control then Regs.mii_cr_restart_auto_neg else 0);
    if reg = Regs.phy_control && v land Regs.mii_cr_restart_auto_neg <> 0 then begin
      incr autonegotiations;
      link_from := Int64.add (now ()) (ms 2500)
    end;
    Regs.mdic_ready lor (v land 0x03ff_ffff)
  end

let device_reset () =
  if bus_master () then fault "reset with bus mastering on";
  resets := now () :: !resets;
  power_on ();
  xoffs := 0;
  Buffer.clear part;
  if !reset_helps then stuck := false;
  quiet_until := Int64.add (now ()) (ms 3);
  link_from := Int64.add (now ()) (ms 2500)

let watch r = if now () < !quiet_until then fault "register %#x touched within 3 ms of a reset" r

let read r =
  watch r;
  if r = Regs.status then
    (if link () then Regs.status_lu lor (if !half_duplex then 0 else Regs.status_fd) lor Regs.status_speed_2500 else 0)
    lor (if holds () then Regs.status_txoff else 0)
    lor if bus_master () && not (on Regs.ctrl Regs.ctrl_gio_master_disable) then Regs.status_gio_master_enable else 0
  else if r = Regs.icr then begin
    let changed = !flapped || link () <> !last_link in
    flapped := false;
    last_link := link ();
    if changed then Regs.icr_lsc else 0
  end
  else if r = Regs.swsm then begin
    (* reading it takes it *)
    let v = get r in
    set r (v lor Regs.swsm_smbi);
    v
  end
  else if r = Regs.xoffrxc then begin
    let n = !xoffs in
    xoffs := 0;
    n
  end
  else get r

let write r v =
  watch r;
  if r = Regs.ctrl && v land Regs.ctrl_dev_rst <> 0 then device_reset ()
  else if r = Regs.mdic then set r (mdic v)
  else begin
    set r v;
    if r = Regs.tdt && v <> 0 then
      if sending () then transmit () else fault "frames announced to a transmitter that is off"
  end

(* ---- Configuration space: one device, 00:05.0 ---- *)

let config_address = ref 0
let config_bar = ref bar

let config_read () =
  if !config_address land 0xffff_ff00 <> 0x8000_2800 then 0xffff_ffff
  else
    match !config_address land 0xff with
    | 0 -> 0x125c_8086
    | 0x04 -> !command
    | 0x10 -> !config_bar
    | _ -> 0

let config_write v =
  match !config_address land 0xff with
  | 0x04 -> command := v land 0xffff
  | 0x10 -> config_bar := v land lnot (bar_size - 1)
  | _ -> ()
