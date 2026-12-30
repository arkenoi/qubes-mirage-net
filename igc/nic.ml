(* Polling driver for the Intel I225/I226 (igc) 2.5 GbE controller, as a
   Mirage_net.S network device.

   Transcribed from FreeBSD's sys/dev/igc: the reset, semaphore, PHY, link
   and EEE sequences from igc_i225.c, igc_base.c, igc_mac.c and igc_phy.c
   (BSD-3-Clause), the ring setup, the settle time after a reset and the
   firmware handover from if_igc.c, the RX checksum verdict and the TSO
   context and data descriptors (write_tso, after igc_tso_setup and
   igc_isc_txd_encap) from igc_txrx.c (both BSD-2-Clause), and the TSO
   header preparation after iflib_parse_header from sys/net/iflib.c (its
   own notice); the notices are in LICENSE.freebsd-igc.
   One RX and one TX queue, advanced descriptors, 2 KB buffers copied in
   both directions, RX checksum offload and TSO, no interrupts: the device is
   polled, back-to-back while frames flow and less often the longer there
   has been no traffic (see [listen]).

   The same data path runs on QEMU's emulated 82576 ("-device igb"), which
   shares the queue registers and descriptor formats; the test harness uses
   that. The I225/I226-specific steps (device reset, GPY PHY reset, 2.5G
   advertisement, PHPM) only run on real hardware. *)

open Lwt.Syntax

let src = Logs.Src.create "igc" ~doc:"Intel I225/I226 driver"

module Log = (val Logs.src_log src : Logs.LOG)

type family = I225 | I82576

type hw = {
  pci : Pci.dev;
  bar : int;
  family : family;
  phy_addr : int;
  mutable clear_semaphore_once : bool;
}

let rd hw r = Hw.rd32 (hw.bar + r)
let wr hw r v = Hw.wr32 (hw.bar + r) v
let flush hw = ignore (rd hw Regs.status)
let ( let*? ) = Lwt_result.bind

(* Poll [f] every [us] microseconds, at most [tries] times. *)
let poll ~tries ~us f =
  let rec go i =
    if f () then Lwt.return true
    else if i >= tries then Lwt.return false
    else
      let* () = Hw.sleep_us us in
      go (i + 1)
  in
  go 1

(* --- SW/FW semaphores (igc_get_hw_semaphore_i225, igc_put_hw_semaphore_generic,
       igc_acquire_swfw_sync_i225, igc_release_swfw_sync_i225) --- *)

let semaphore_tries = 2049

let put_hw_semaphore hw =
  let v = rd hw Regs.swsm in
  wr hw Regs.swsm (v land lnot (Regs.swsm_smbi lor Regs.swsm_swesmbi))

let get_hw_semaphore hw =
  (* Reading SWSM with SMBI clear sets SMBI: the read that sees 0 wins it. *)
  let smbi () = poll ~tries:semaphore_tries ~us:50 (fun () -> rd hw Regs.swsm land Regs.swsm_smbi = 0) in
  let* got = smbi () in
  let* got =
    if got || not hw.clear_semaphore_once then Lwt.return got
    else begin
      (* "In rare circumstances, the SW semaphore may already be held
         unintentionally. Clear the semaphore once before giving up." *)
      hw.clear_semaphore_once <- false;
      put_hw_semaphore hw;
      smbi ()
    end
  in
  if not got then Lwt.return (Error "SWSM.SMBI is stuck set")
  else
    let* got =
      poll ~tries:semaphore_tries ~us:50 (fun () ->
          wr hw Regs.swsm (rd hw Regs.swsm lor Regs.swsm_swesmbi);
          rd hw Regs.swsm land Regs.swsm_swesmbi <> 0)
    in
    if got then Lwt.return (Ok ())
    else (
      put_hw_semaphore hw;
      Lwt.return (Error "cannot take SWSM.SWESMBI"))

let acquire_swfw_sync hw mask =
  let fwmask = mask lsl 16 in
  let rec go i =
    if i >= 200 then Lwt.return (Error "SW_FW_SYNC timeout")
    else
      let*? () = get_hw_semaphore hw in
      let sync = rd hw Regs.sw_fw_sync in
      if sync land (fwmask lor mask) = 0 then begin
        wr hw Regs.sw_fw_sync (sync lor mask);
        put_hw_semaphore hw;
        Lwt.return (Ok ())
      end
      else begin
        put_hw_semaphore hw;
        let* () = Hw.sleep_us 5000 in
        go (i + 1)
      end
  in
  go 0

let release_swfw_sync hw mask =
  (* FreeBSD spins forever here; give up after a while instead. *)
  let rec go i =
    let* r = get_hw_semaphore hw in
    match r with
    | Ok () ->
        wr hw Regs.sw_fw_sync (rd hw Regs.sw_fw_sync land lnot mask);
        put_hw_semaphore hw;
        Lwt.return_unit
    | Error e when i >= 10 ->
        Log.err (fun m -> m "release_swfw_sync: %s" e);
        Lwt.return_unit
    | Error _ -> go (i + 1)
  in
  go 0

let phy_mask hw = if hw.pci.Pci.fn = 1 then 0x04 else Regs.swfw_phy0_sm

(* --- PHY access (igc_read/write_phy_reg_mdic, _gpy, __igc_access_xmdio_reg) --- *)

let mdic_op hw word offset =
  if offset > 0x1f then Lwt.return (Error (Fmt.str "PHY register %#x out of range" offset))
  else begin
    wr hw Regs.mdic (word lor (offset lsl Regs.mdic_reg_shift) lor (hw.phy_addr lsl Regs.mdic_phy_shift));
    let last = ref 0 in
    let* () = Hw.sleep_us 50 in
    let* ready =
      poll ~tries:(640 * 3) ~us:50 (fun () ->
          last := rd hw Regs.mdic;
          !last land Regs.mdic_ready <> 0)
    in
    let v = !last in
    if not ready then Lwt.return (Error "MDI operation did not complete")
    else if v land Regs.mdic_error <> 0 then Lwt.return (Error (Fmt.str "MDI error (PHY reg %#x)" offset))
    else if (v land Regs.mdic_reg_mask) lsr Regs.mdic_reg_shift <> offset then
      Lwt.return (Error "MDI offset mismatch")
    else Lwt.return (Ok (v land 0xffff))
  end

let with_phy hw f =
  let*? () = acquire_swfw_sync hw (phy_mask hw) in
  let* r = f () in
  let* () = release_swfw_sync hw (phy_mask hw) in
  Lwt.return r

(* Clause-22 register, or (MMD lsl 16) lor register for clause-45 through
   MMDAC/MMDAAD (I225 GPY PHY). *)
let rec phy_read hw reg =
  let mmd = (reg lsr 16) land 0xffff and reg = reg land 0xffff in
  if mmd = 0 then with_phy hw (fun () -> mdic_op hw Regs.mdic_op_read reg)
  else
    let*? () = phy_write hw Regs.mmdac mmd in
    let*? () = phy_write hw Regs.mmdaad reg in
    let*? () = phy_write hw Regs.mmdac (Regs.mmdac_func_data lor mmd) in
    let*? v = phy_read hw Regs.mmdaad in
    let*? () = phy_write hw Regs.mmdac 0 in
    Lwt.return (Ok v)

and phy_write hw reg data =
  let mmd = (reg lsr 16) land 0xffff and reg = reg land 0xffff in
  if mmd = 0 then
    with_phy hw (fun () -> Lwt_result.map ignore (mdic_op hw (Regs.mdic_op_write lor (data land 0xffff)) reg))
  else
    let*? () = phy_write hw Regs.mmdac mmd in
    let*? () = phy_write hw Regs.mmdaad reg in
    let*? () = phy_write hw Regs.mmdac (Regs.mmdac_func_data lor mmd) in
    let*? () = phy_write hw Regs.mmdaad data in
    phy_write hw Regs.mmdac 0

(* igc_phy_hw_reset_generic *)
let phy_reset hw =
  if rd hw Regs.manc land Regs.manc_blk_phy_rst_on_ide <> 0 then begin
    Log.info (fun m -> m "PHY reset blocked by manageability firmware (MANC), skipping");
    Lwt.return (Ok ())
  end
  else
    with_phy hw (fun () ->
        let ctrl = rd hw Regs.ctrl in
        wr hw Regs.ctrl (ctrl lor Regs.ctrl_phy_rst);
        flush hw;
        let* () = Hw.sleep_us 100 in
        wr hw Regs.ctrl ctrl;
        flush hw;
        let* () = Hw.sleep_us 150 in
        let* () =
          if hw.family <> I225 then Lwt.return_unit
          else
            let* ok = poll ~tries:100 ~us:100 (fun () -> rd hw Regs.i225_phpm land Regs.phpm_rst_compl <> 0) in
            if not ok then Log.warn (fun m -> m "timeout waiting for PHY reset to complete");
            Lwt.return_unit
        in
        Lwt.return (Ok ()))

(* igc_power_up_phy_copper *)
let phy_power_up hw =
  let*? c = phy_read hw Regs.phy_control in
  let*? () = phy_write hw Regs.phy_control (c land lnot Regs.mii_cr_power_down) in
  let* () = Hw.sleep_us 300 in
  Lwt.return (Ok ())

(* igc_phy_setup_autoneg + igc_copper_link_autoneg: advertise every speed
   the family supports, full duplex only at 1G/2.5G. With [flow_control]
   both PAUSE bits, as there is no way to say that we obey PAUSE frames but
   send none; without it neither. *)
let phy_autoneg hw ~flow_control =
  let*? adv = phy_read hw Regs.phy_autoneg_adv in
  let*? t1000 = phy_read hw Regs.phy_1000t_ctrl in
  let adv =
    adv
    land lnot (Regs.nway_ar_100tx_fd lor Regs.nway_ar_100tx_hd lor Regs.nway_ar_10t_fd
               lor Regs.nway_ar_10t_hd lor Regs.nway_ar_asm_dir lor Regs.nway_ar_pause)
    lor Regs.nway_ar_10t_hd lor Regs.nway_ar_10t_fd lor Regs.nway_ar_100tx_hd lor Regs.nway_ar_100tx_fd
    lor (if flow_control then Regs.nway_ar_pause lor Regs.nway_ar_asm_dir else 0)
  in
  let t1000 = t1000 land lnot (Regs.cr_1000t_hd lor Regs.cr_1000t_fd) lor Regs.cr_1000t_fd in
  let*? () = phy_write hw Regs.phy_autoneg_adv adv in
  let*? () = phy_write hw Regs.phy_1000t_ctrl t1000 in
  let*? () =
    if hw.family <> I225 then Lwt.return (Ok ())
    else
      let*? mg = phy_read hw Regs.aneg_multigbt_an_ctrl in
      phy_write hw Regs.aneg_multigbt_an_ctrl (mg lor Regs.cr_2500t_fd)
  in
  let*? c = phy_read hw Regs.phy_control in
  phy_write hw Regs.phy_control (c lor Regs.mii_cr_auto_neg_en lor Regs.mii_cr_restart_auto_neg)

(* --- MAC reset (igc_disable_pcie_master_generic, igc_reset_hw_i225,
       igc_get_auto_rd_done_generic) --- *)

let icr hw = match hw.family with I225 -> Regs.icr | I82576 -> Regs.icr_82576
let imc hw = match hw.family with I225 -> Regs.imc | I82576 -> Regs.imc_82576

let reset hw =
  wr hw Regs.ctrl (rd hw Regs.ctrl lor Regs.ctrl_gio_master_disable);
  let* ok = poll ~tries:800 ~us:100 (fun () -> rd hw Regs.status land Regs.status_gio_master_enable = 0) in
  if not ok then Log.warn (fun m -> m "PCIe master requests still pending before reset");
  wr hw (imc hw) 0xffff_ffff;
  wr hw Regs.rctl 0;
  wr hw Regs.tctl Regs.tctl_psp;
  flush hw;
  let* () = Hw.sleep_us 10_000 in
  let ctrl = rd hw Regs.ctrl in
  wr hw Regs.ctrl (ctrl lor (match hw.family with I225 -> Regs.ctrl_dev_rst | I82576 -> Regs.ctrl_rst));
  (* "Do not access device registers for at least 3 ms after DEV_RST"
     (if_igc.c, igc_prepare_fatal_error_reset). *)
  let* () = Hw.sleep_us 3_000 in
  let* ok = poll ~tries:10 ~us:1000 (fun () -> rd hw Regs.eecd land Regs.eecd_auto_rd <> 0) in
  (* "When auto config read does not complete, do not return with an error.
     This can happen in situations where there is no eeprom." *)
  if not ok then Log.info (fun m -> m "NVM auto-read not reported done after reset");
  wr hw (imc hw) 0xffff_ffff;
  ignore (rd hw (icr hw));
  Lwt.return_unit

(* --- Device --- *)

type error = [ Mirage_net.Net.error | `Hw of string ]

let pp_error ppf = function
  | #Mirage_net.Net.error as e -> Mirage_net.Net.pp_error ppf e
  | `Hw s -> Fmt.pf ppf "igc: %s" s

let n_rx = 1024
let n_tx = 256
let buf_size = 2048
let desc_size = 16

(* Polling with the receive ring empty (see [listen]): [fast_polls] times
   [fast_poll_us] apart after traffic, as a reply is likely; then every
   [poll_us]; after [deep_idle_after] ns without traffic, every
   [idle_poll_ms] ([connect]'s argument), a sleep that the next frame
   written ends. The link is sampled every [link_check_ns]. *)
let fast_polls = 8
let fast_poll_us = 50
let poll_us = 1000
let deep_idle_after = 1_000_000_000L
let default_idle_poll_ms = 10
let link_check_ns = 1_000_000_000L

(* Gathering ([connect]'s [rx_gather_us], off by default): a batch of
   [gather_from] frames or more says that a stream comes in; the poller then
   sleeps [rx_gather_us] before it looks again, so that the next batch is
   larger, as an interrupt throttle does. Without it a poller that keeps up
   finds a few frames each time, and coalescing toward the clients
   (netcore/gro.ml), which holds nothing past a batch, joins only those. A
   batch of [gather_enough] shows frames coming fast enough. One frame alone
   (a ping, a key stroke) is not made to wait, nor is the one after it. *)
let gather_from = 2
let gather_enough = 48
let max_gather_us = 1000

(* Bounds on work queued behind a slow consumer: frames whose handler has
   not finished (it may wait on ARP, a full client ring, ...), and writers
   waiting for a TX descriptor. Beyond them, frames are dropped. *)
let max_rx_inflight = 1024
let max_tx_waiters = 64

(* Descriptors kept free while client frames wait for room ([wait_room]):
   more than one write takes (a full TSO frame, 34), so the netvm's own
   frames (ARP, DHCP, DNS) and a client's frames that waited for ARP first
   find one while clients send faster than the wire. *)
let tx_reserve = 64

(* MTU 1500 plus the Ethernet header; the MAC appends the FCS (TX IFCS) and
   strips it on receive (RCTL.SECRC). *)
let max_tx_frame = 1514

(* No VLAN support (CTRL.VME clear, Mirage drops 802.1Q frames), so the
   largest frame delivered is the untagged maximum; with RCTL.LPE clear the
   MAC already drops longer ones, this also covers the test LPE mode. *)
let max_rx_frame = 1514

(* 64-byte Ethernet minimum less the FCS. TCTL.PSP pads too; padding here as
   well keeps stale ring-buffer bytes off the wire (CVE-2003-0001 class). *)
let min_frame = 60

(* Test-only receive layouts, so a harness can exercise frames that span
   several buffers: [`Split] makes each buffer 1 KB, [`Jumbo] sets RCTL.LPE
   with RLPML 9018 so 9000-byte frames reach the ring. *)
type rx_test = [ `Split | `Jumbo ]

type counters = {
  mutable crcerrs : int;
  mutable mpc : int;  (* missed: no room in the FIFO *)
  mutable rnbc : int; (* arrived with no free descriptor *)
  mutable ruc : int;  (* undersize *)
  mutable roc : int;  (* oversize, dropped by the MAC *)
  mutable xoff : int; (* PAUSE frames that asked us to stop *)
}

type t = {
  hw : hw;
  model : string;
  mac : Macaddr.t;
  rx_ring : Cstruct.t;
  rx_bufs : Cstruct.t;
  mutable rx_next : int;
  tx_ring : Cstruct.t;
  tx_bufs : Cstruct.t;
  mutable tx_tail : int;
  mutable tx_clean : int;
  stats : Mirage_net.stats;
  mutable active : bool;
  mutable link : string option;
  rx_test : rx_test option;
  rx_limit : int; (* bytes the device may write into one RX buffer *)
  mutable rx_discard : bool; (* inside a frame that spans RX buffers *)
  mutable rx_errors : int; (* error-flagged, runt or oversize frames *)
  mutable rx_multi : int; (* frames dropped for spanning RX buffers *)
  mutable rx_inflight : int; (* frames handed to the listener, not finished *)
  mutable rx_busy_drops : int; (* frames dropped at the [max_rx_inflight] cap *)
  mutable rx_oom_drops : int; (* frames dropped for lack of memory, without a buffer *)
  mutable rx_oom_gc : int64; (* when [free_memory] was last called for one *)
  mutable free_memory : unit -> unit; (* see [on_out_of_memory] *)
  mutable tx_waiters : int; (* writers waiting for a free TX descriptor *)
  mutable tx_holds : int; (* waits in [wait_room] *)
  mutable tx_hold_timeouts : int; (* of them, ended by the time limit, not by room *)
  idle_poll_us : int; (* the poller's sleep after [deep_idle_after] without traffic *)
  rx_gather_us : int; (* see [gather_from]; 0: never *)
  mutable gathers : int; (* sleeps for that *)
  mutable traffic : bool; (* a unicast frame delivered or any frame written since the poller last looked *)
  mutable waker : unit Lwt.u option; (* set while the poller is in that long sleep: [wake] ends it *)
  mutable sleeps : int; (* the poller's sleeps; each ends in a wake-up *)
  mutable woken : int; (* long sleeps that [wake] ended early *)
  mutable link_checks : int; (* link samples, about one a second *)
  mutable link_flaps : int; (* down-and-up between two samples, from ICR.LSC *)
  mutable tx_watchdog : bool; (* restart a card whose transmitter stands still *)
  watchdog : Watchdog.t;
  mutable tx_moved : bool; (* a frame sent and taken back since the last link sample *)
  flow_control : bool; (* obey PAUSE frames, see [obey_pause] *)
  mutable xoff_seen : int; (* [hwc.xoff] when [tx_stands_still] last looked *)
  mutable resetting : bool; (* its registers must not be touched, see [reset] *)
  tx_eop : int array; (* the packet starting at descriptor i ends at tx_eop.(i) *)
  mutable tso_frames : int;
  mutable tso_segments : int;
  mutable tso_refused : int; (* frames write_tso would not take *)
  (* the NIC's checksum verdicts on delivered frames: TCP/UDP right, IPv4
     header only checked, an error, nothing checked *)
  mutable csum_good : int;
  mutable csum_ip : int;
  mutable csum_bad : int;
  mutable csum_none : int;
  hwc : counters;
  mutable link_hooks : (string option -> unit) list;
}

let mac t = t.mac
let mtu _ = 1500
let get_stats_counters t = t.stats
let reset_stats_counters t = Mirage_net.Stats.reset t.stats
let model t = t.model
let pci t = t.hw.pci
let link t = t.link

(* [f] runs on every link change, with the new state, from the receive loop:
   it must return at once. *)
let on_link_change t f = t.link_hooks <- t.link_hooks @ [ f ]

(* [f] runs instead of Gc.full_major, at most every 100 ms, while there is no
   memory for received frames. *)
let on_out_of_memory t f = t.free_memory <- f
let rx_errors t = t.rx_errors
let rx_busy_drops t = t.rx_busy_drops
let rx_oom_drops t = t.rx_oom_drops
let link_flaps t = t.link_flaps
let rx_multi t = t.rx_multi
let tx_holds t = t.tx_holds
let tx_hold_timeouts t = t.tx_hold_timeouts

(* Whether to look for a transmitter that stands still (on by default), how
   often it did, and how often the card was restarted for it. *)
let set_tx_watchdog t on = t.tx_watchdog <- on
let tx_stalls t = t.watchdog.Watchdog.stalls
let tx_restarts t = t.watchdog.Watchdog.restarts

(* The poller's sleeps (their rate is the driver's wake-ups per second when
   idle), the long ones a write ended early, and the long sleep's length. *)
let pp_poller ppf t = Fmt.pf ppf "sleeps=%d woken=%d idle_ms=%d gathers=%d" t.sleeps t.woken (t.idle_poll_us / 1000) t.gathers

(* Fold the clear-on-read hardware drop counters into [t.hwc]. *)
let hw_counters t =
  let c = t.hwc and r x = rd t.hw x in
  if not t.resetting then begin
    c.crcerrs <- c.crcerrs + r Regs.crcerrs;
    c.mpc <- c.mpc + r Regs.mpc;
    c.rnbc <- c.rnbc + r Regs.rnbc;
    c.ruc <- c.ruc + r Regs.ruc;
    c.roc <- c.roc + r Regs.roc;
    c.xoff <- c.xoff + r Regs.xoffrxc
  end;
  c

let pp_counters ppf c =
  Fmt.pf ppf "crcerrs=%d missed=%d no_desc=%d undersize=%d oversize=%d xoff=%d" c.crcerrs c.mpc c.rnbc c.ruc c.roc c.xoff

(* What the offloads did: the NIC's checksum verdicts on received TCP/UDP
   ([rx_l4_ok]) and the frames and segments of [write_tso] *)
let pp_offload ppf t =
  Fmt.pf ppf "csum_good=%d csum_ip=%d csum_bad=%d csum_none=%d tso_frames=%d tso_segments=%d tso_refused=%d"
    t.csum_good t.csum_ip t.csum_bad t.csum_none t.tso_frames t.tso_segments t.tso_refused

let read_mac hw =
  let lo = rd hw (Regs.ral 0) and hi = rd hw (Regs.rah 0) in
  let b = Bytes.create 6 in
  for i = 0 to 3 do Bytes.set_uint8 b i ((lo lsr (8 * i)) land 0xff) done;
  Bytes.set_uint8 b 4 (hi land 0xff);
  Bytes.set_uint8 b 5 ((hi lsr 8) land 0xff);
  Macaddr.of_octets_exn (Bytes.to_string b)

let write_rar0 hw mac =
  let s = Macaddr.to_octets mac in
  let byte i = Char.code s.[i] in
  wr hw (Regs.ral 0) (byte 0 lor (byte 1 lsl 8) lor (byte 2 lsl 16) lor (byte 3 lsl 24));
  wr hw (Regs.rah 0) (byte 4 lor (byte 5 lsl 8) lor 0x8000_0000)

let link_status hw =
  let s = rd hw Regs.status in
  if s land Regs.status_lu = 0 then None
  else
    let speed =
      if s land Regs.status_speed_2500 <> 0 then "2500"
      else
        match s land Regs.status_speed_mask with
        | 0 -> "10"
        | x when x = Regs.status_speed_100 -> "100"
        | _ -> "1000"
    in
    Some (Fmt.str "%s Mb/s %s" speed (if s land Regs.status_fd <> 0 then "full-duplex" else "half-duplex"))

let rx_desc t i = Cstruct.sub t.rx_ring (i * desc_size) desc_size
let tx_desc t i = Cstruct.sub t.tx_ring (i * desc_size) desc_size

let rx_post t i =
  let d = rx_desc t i in
  Cstruct.LE.set_uint64 d 0 (Int64.of_int (Hw.addr t.rx_bufs + (i * buf_size)));
  Cstruct.LE.set_uint64 d 8 0L

(* Data path setup: igc_initialize_transmit_unit and
   igc_initialize_receive_unit for a single queue. *)
let setup_rings t =
  let hw = t.hw in
  let tx_pa = Hw.addr t.tx_ring in
  wr hw Regs.tdlen (n_tx * desc_size);
  wr hw Regs.tdbah (tx_pa lsr 32);
  wr hw Regs.tdbal (tx_pa land 0xffff_ffff);
  wr hw Regs.tdt 0;
  wr hw Regs.tdh 0;
  wr hw Regs.txdctl (Regs.tx_pthresh lor (Regs.tx_hthresh lsl 8) lor Regs.txdctl_queue_enable);
  (* The TCP flags TSO keeps in the first, middle and last segment: left at
     their reset values, as FreeBSD's igc does (it only offers them as
     sysctls), and logged, as FIN and PSH must survive on the last one only.
     QEMU's igb does not model them (it clears FIN and PSH on every segment). *)
  (let l = rd hw Regs.dtxtcpflgl and h = rd hw Regs.dtxtcpflgh in
   Log.info (fun m ->
       m "TSO TCP flag masks: first %#x, middle %#x, last %#x" (l land 0xfff) ((l lsr 16) land 0xfff)
         (h land 0xfff)));
  let tctl = rd hw Regs.tctl land lnot Regs.tctl_ct in
  wr hw Regs.tctl
    (tctl lor Regs.tctl_psp lor Regs.tctl_rtlc lor Regs.tctl_en
    lor (Regs.collision_threshold lsl Regs.ct_shift));
  (* RX: disabled while the ring is set up *)
  let rctl = rd hw Regs.rctl in
  wr hw Regs.rctl (rctl land lnot Regs.rctl_en);
  let rctl =
    rctl land lnot (3 lsl Regs.rctl_mo_shift)
    land lnot (Regs.rctl_sbp lor Regs.rctl_lpe lor Regs.rctl_vfe lor Regs.rctl_upe lor Regs.rctl_mpe)
    lor Regs.rctl_en lor Regs.rctl_bam lor Regs.rctl_secrc
  in
  let rctl =
    if t.rx_test = Some `Jumbo then (wr hw Regs.rlpml 9018; rctl lor Regs.rctl_lpe) else rctl
  in
  (* the NIC checks IPv4 header and TCP/UDP checksums and reports them in
     each descriptor ([rx_l4_ok]); it drops nothing for them *)
  wr hw Regs.rxcsum (rd hw Regs.rxcsum lor Regs.rxcsum_ipofl lor Regs.rxcsum_tuofl);
  let srrctl = (t.rx_limit lsr Regs.srrctl_bsizepkt_shift) lor Regs.srrctl_desctype_adv_onebuf in
  let rx_pa = Hw.addr t.rx_ring in
  wr hw Regs.rdlen (n_rx * desc_size);
  wr hw Regs.rdbah (rx_pa lsr 32);
  wr hw Regs.rdbal (rx_pa land 0xffff_ffff);
  wr hw Regs.srrctl srrctl;
  wr hw Regs.rdh 0;
  wr hw Regs.rdt 0;
  let rxdctl = rd hw Regs.rxdctl land lnot 0x1f1f1f in
  wr hw Regs.rxdctl
    (rxdctl lor Regs.rx_pthresh lor (Regs.rx_hthresh lsl 8) lor (Regs.rx_wthresh lsl 16)
    lor Regs.rxdctl_queue_enable);
  wr hw Regs.rctl rctl;
  (* Hand all but one descriptor to the device (RDT = n-1). *)
  for i = 0 to n_rx - 1 do rx_post t i done;
  Hw.fence ();
  wr hw Regs.rdt (n_rx - 1)

(* --- TX --- *)

(* Descriptors come back a packet at a time: only a packet's last
   descriptor (EOP) has RS, so only it gets DD, once the NIC is done with
   all of them; [t.tx_eop.(first)] is its index. *)
let tx_reclaim t =
  let rec go () =
    if t.tx_clean <> t.tx_tail then begin
      let eop = t.tx_eop.(t.tx_clean) in
      let d = tx_desc t eop in
      if Int32.to_int (Cstruct.LE.get_uint32 d 12) land Regs.txd_stat_dd <> 0 then begin
        t.tx_clean <- (eop + 1) mod n_tx;
        t.tx_moved <- true;
        go ()
      end
    end
  in
  go ()

(* One slot stays empty, so that tail = clean means an empty ring. *)
let free_slots t = (t.tx_clean - t.tx_tail - 1 + n_tx) mod n_tx

(* Free TX descriptors now (for the tests and the log). *)
let tx_free t =
  tx_reclaim t;
  free_slots t

(* Wait for [need] free TX descriptors: at most [max_tx_waiters] writers
   wait, for up to 100 ms each; none while the link is down, when the MAC
   does not send and a full ring would only fill with stale frames. *)
let wait_slots t need =
  let has_slot () =
    tx_reclaim t;
    free_slots t >= need
  in
  if has_slot () then Lwt.return true
  else if t.tx_waiters >= max_tx_waiters || t.link = None then Lwt.return false
  else begin
    t.tx_waiters <- t.tx_waiters + 1;
    let rec go tries =
      if has_slot () then Lwt.return true
      else if tries >= 2000 || not t.active then Lwt.return false
      else
        let* () = Hw.sleep_us 50 in
        go (tries + 1)
    in
    Lwt.finalize (fun () -> go 0) (fun () ->
        t.tx_waiters <- t.tx_waiters - 1;
        Lwt.return_unit)
  end

(* Wait until [tx_reserve] descriptors are free, polling every 50 us as
   [wait_slots] does, for up to [hold_limit_ns] of elapsed time (however
   coarse the sleeps); resolved at once (no yield) when they are, when
   the link is down or the driver stopped, and ended when the link goes
   down. For a caller that can hold back what it forwards: the client
   netback's callback waits here before it hands on a client's frame, so a
   client sending faster than the wire is held in its own TX ring (its
   netfront stops its queue), as netback 2.1.9's wait for each frame's
   handler held it before the 2026-12-15 audit fixes. Without it, frames
   past this ring and [max_tx_waiters], which every client and the netvm
   itself share, were dropped (review of those fixes, R1). Outside
   [max_tx_waiters]: the netback hands over one frame at a time, so at most
   one wait per client. Counted in [tx_holds], and in [tx_hold_timeouts]
   when the time ran out first; the frame then goes on to [write], whose
   own wait decides. *)
let hold_limit_ns = 100_000_000L

let wait_room t =
  let room () =
    tx_reclaim t;
    free_slots t >= tx_reserve
  in
  if room () || t.link = None || not t.active then Lwt.return_unit
  else begin
    t.tx_holds <- t.tx_holds + 1;
    let deadline = Int64.add (Mirage_mtime.elapsed_ns ()) hold_limit_ns in
    let rec go () =
      if room () || t.link = None || not t.active then Lwt.return_unit
      else if Mirage_mtime.elapsed_ns () >= deadline then begin
        t.tx_hold_timeouts <- t.tx_hold_timeouts + 1;
        Lwt.return_unit
      end
      else
        let* () = Hw.sleep_us 50 in
        go ()
    in
    go ()
  end

(* For the QEMU tests only, never on hardware: [true] stops the NIC
   sending (TCTL.EN clear), so that the TX ring fills as behind a slow
   wire; [false] lets it send again, and the tail written again makes
   QEMU's igb send what was queued (it starts sending only on a tail
   write). *)
let test_pause_tx t paused =
  let tctl = rd t.hw Regs.tctl in
  if paused then wr t.hw Regs.tctl (tctl land lnot Regs.tctl_en)
  else begin
    wr t.hw Regs.tctl (tctl lor Regs.tctl_en);
    wr t.hw Regs.tdt t.tx_tail
  end

(* End the poller's long sleep, if it is in one; the poller then resumes
   from the scheduler, not from the caller's stack (see [long_sleep]). *)
let wake t =
  match t.waker with
  | None -> ()
  | Some u ->
      t.waker <- None;
      Lwt.wakeup_later u ()

let rec write t ~size fill =
  if not t.active then Lwt.return (Error `Disconnected)
  else if size <= 0 || size > max_tx_frame then Lwt.return (Error `Invalid_length)
  else if t.link = None then Lwt.return (Error (`Hw "link down"))
  else
    let* ok = wait_slots t 1 in
    if not ok then Lwt.return (Error (`Hw "TX ring full"))
    else if not t.active then Lwt.return (Error `Disconnected)
    else if t.link = None then
      (* it went down meanwhile, maybe for a restart of the card, when the
         ring must be left alone *)
      Lwt.return (Error (`Hw "link down"))
    else if free_slots t < 1 then
      (* another writer took the slot while this one was being woken *)
      write t ~size fill
    else begin
      (* From here to the doorbell nothing yields, so concurrent writers
         cannot claim the same slot. *)
      let i = t.tx_tail in
      let slot_buf = Cstruct.sub t.tx_bufs (i * buf_size) buf_size in
      (* Zero what [fill] may write and the minimum-frame padding: Mirage's
         encoders (Ipv4_packet's TOS and checksum fields, ...) assume a fresh
         zeroed buffer, as mirage-net-solo5 and netfront hand out, and the
         padding must not leak an earlier frame's bytes. *)
      Cstruct.memset (Cstruct.sub slot_buf 0 (max size min_frame)) 0;
      let len = fill (Cstruct.sub slot_buf 0 size) in
      (* 14 bytes or fewer: no more than an Ethernet header. Ethernet.write
         adds its 14 to what the payload's fill returns, 0 when it had
         nothing to write (a packet the router could not marshal: DF over
         the MTU, ...), and padded to 60 bytes it would go on the wire as
         an empty IPv4 frame (audit router-4). Refused, the caller counts
         it (uplink_write_errors). *)
      if len <= 14 || len > size then Lwt.return (Error `Invalid_length)
      else begin
        let len = max len min_frame in
        let d = tx_desc t i in
        Cstruct.LE.set_uint64 d 0 (Int64.of_int (Hw.addr slot_buf));
        Cstruct.LE.set_uint32 d 8
          (Int32.of_int
             (len lor Regs.advtxd_dtyp_data lor Regs.advtxd_dcmd_dext lor Regs.advtxd_dcmd_ifcs
            lor Regs.advtxd_dcmd_eop lor Regs.advtxd_dcmd_rs));
        Cstruct.LE.set_uint32 d 12 (Int32.of_int (len lsl Regs.advtxd_paylen_shift));
        t.tx_eop.(i) <- i;
        t.tx_tail <- (i + 1) mod n_tx;
        wr t.hw Regs.tdt t.tx_tail;
        Mirage_net.Stats.tx t.stats (Int64.of_int len);
        (* an answer may follow: poll at once, and often for a while *)
        t.traffic <- true;
        wake t;
        Lwt.return (Ok ())
      end
    end

(* --- TCP segmentation offload --- *)

let max_tso_frame = 14 + 0xffff

(* [frame]'s IPv4 and TCP header lengths, if TSO can take it: Ethernet II,
   IPv4 not fragmented and with a total length that is the rest of the
   frame, TCP, a payload. *)
let tso_headers frame =
  let len = Cstruct.length frame in
  if len < 14 + 20 + 20 + 1 || len > max_tso_frame || Cstruct.BE.get_uint16 frame 12 <> 0x0800 then None
  else
    let v = Cstruct.get_uint8 frame 14 in
    let iplen = (v land 0x0f) * 4 in
    if v lsr 4 <> 4 || iplen < 20 || len < 14 + iplen + 20 + 1 then None
    else if Cstruct.get_uint8 frame (14 + 9) <> 6 then None
    else if Cstruct.BE.get_uint16 frame (14 + 6) land 0x3fff <> 0 then None
    else if Cstruct.BE.get_uint16 frame (14 + 2) <> len - 14 then None
    else
      let l4len = (Cstruct.get_uint8 frame (14 + iplen + 12) lsr 4) * 4 in
      if l4len < 20 || len < 14 + iplen + l4len + 1 then None else Some (iplen, l4len)

(* The headers as FreeBSD's iflib prepares a TSO frame for igc
   (iflib_parse_header; igc sets IFLIB_TSO_INIT_IP): the IPv4 checksum 0,
   which the NIC computes for every segment (IXSM), and the IPv4 total
   length that of one full segment, which the NIC sets for every segment;
   in the TCP checksum field the pseudo-header sum of the addresses and
   protocol, folded, without the length, which differs per segment and
   which the NIC adds (TXSM). On the copy in the first data buffer. *)
let prepare_tso_headers b ~iplen ~l4len ~seg =
  Cstruct.BE.set_uint16 b (14 + 2) (iplen + l4len + seg);
  Cstruct.BE.set_uint16 b (14 + 10) 0;
  let w o = Cstruct.BE.get_uint16 b (14 + o) in
  let s = w 12 + w 14 + w 16 + w 18 + 6 in
  let s = (s land 0xffff) + (s lsr 16) in
  let s = (s land 0xffff) + (s lsr 16) in
  Cstruct.BE.set_uint16 b (14 + iplen + 16) s

(* Send [frame], one Ethernet + IPv4 + TCP frame of up to [max_tso_frame]
   bytes, as TCP segments of [mss] payload bytes each: the NIC repeats the
   headers and sets in each segment the IPv4 total length, identification
   (counting up) and checksum, the TCP sequence number and checksum, and
   FIN and PSH on the last only. After igc_tso_setup and igc_isc_txd_encap
   (FreeBSD's igc_txrx.c): a context descriptor (header lengths, MSS), then
   the frame copied into 2 KB buffers, a data descriptor each, all with TSE,
   the checksum options and the payload length, EOP and RS on the last.
   [frame] itself is not changed. A segment, headers included, must fit
   [max_tx_frame]. *)
let rec write_tso t ~mss frame =
  match tso_headers frame with
  | None ->
      t.tso_refused <- t.tso_refused + 1;
      Lwt.return (Error (`Hw "TSO: not a TCP/IPv4 frame"))
  | Some (iplen, l4len) ->
      let len = Cstruct.length frame in
      let n_data = (len + buf_size - 1) / buf_size in
      if not t.active then Lwt.return (Error `Disconnected)
      else if mss <= 0 || 14 + iplen + l4len + mss > max_tx_frame then begin
        t.tso_refused <- t.tso_refused + 1;
        Lwt.return (Error `Invalid_length)
      end
      else if t.link = None then Lwt.return (Error (`Hw "link down"))
      else
        let* ok = wait_slots t (1 + n_data) in
        if not ok then Lwt.return (Error (`Hw "TX ring full"))
        else if not t.active then Lwt.return (Error `Disconnected)
        else if t.link = None then Lwt.return (Error (`Hw "link down")) (* as in [write] *)
        else if free_slots t < 1 + n_data then write_tso t ~mss frame
        else begin
          (* nothing yields from here to the doorbell, as in [write] *)
          let first = t.tx_tail in
          let paylen = len - 14 - iplen - l4len in
          let c = tx_desc t first in
          Cstruct.LE.set_uint32 c 0 (Int32.of_int ((14 lsl Regs.advtxd_maclen_shift) lor iplen));
          Cstruct.LE.set_uint32 c 4 0l;
          Cstruct.LE.set_uint32 c 8
            (Int32.of_int
               (Regs.advtxd_tucmd_ipv4 lor Regs.advtxd_dcmd_dext lor Regs.advtxd_dtyp_ctxt
              lor Regs.advtxd_tucmd_l4t_tcp));
          Cstruct.LE.set_uint32 c 12
            (Int32.of_int ((mss lsl Regs.advtxd_mss_shift) lor (l4len lsl Regs.advtxd_l4len_shift)));
          let cmd = Regs.advtxd_dtyp_data lor Regs.advtxd_dcmd_ifcs lor Regs.advtxd_dcmd_dext lor Regs.advtxd_dcmd_tse in
          let olinfo =
            ((Regs.txd_popts_ixsm lor Regs.txd_popts_txsm) lsl 8) lor (paylen lsl Regs.advtxd_paylen_shift)
          in
          let last = (first + n_data) mod n_tx in
          for k = 0 to n_data - 1 do
            let i = (first + 1 + k) mod n_tx in
            let off = k * buf_size in
            let n = min buf_size (len - off) in
            let b = Cstruct.sub t.tx_bufs (i * buf_size) n in
            Cstruct.blit frame off b 0 n;
            if k = 0 then prepare_tso_headers b ~iplen ~l4len ~seg:(min mss paylen);
            let d = tx_desc t i in
            Cstruct.LE.set_uint64 d 0 (Int64.of_int (Hw.addr b));
            Cstruct.LE.set_uint32 d 8
              (Int32.of_int (cmd lor n lor if i = last then Regs.advtxd_dcmd_eop lor Regs.advtxd_dcmd_rs else 0));
            Cstruct.LE.set_uint32 d 12 (Int32.of_int olinfo)
          done;
          t.tx_eop.(first) <- last;
          t.tx_tail <- (last + 1) mod n_tx;
          wr t.hw Regs.tdt t.tx_tail;
          Mirage_net.Stats.tx t.stats (Int64.of_int len);
          t.tso_frames <- t.tso_frames + 1;
          t.tso_segments <- t.tso_segments + ((paylen + mss - 1) / mss);
          t.traffic <- true;
          wake t;
          Lwt.return (Ok ())
        end

(* --- RX --- *)

(* Exceptions from the listener: one per frame, and the LAN chooses the
   frames, so logged the first time and then one in 1024 (solo5-xen's
   console writes wait for xenconsoled). *)
let listener_errors = ref 0

(* Deliver up to [budget] completed frames; returns how many descriptors
   were consumed. *)
(* Whether the NIC checked the frame's TCP or UDP checksum and found it
   right, after igc_rx_checksum (FreeBSD's igc_txrx.c): no "ignore
   checksum" (IXSM), neither error (IPE, TCPE), the IPv4 header checked
   (IPCS) and the TCP or UDP checksum checked (TCPCS, UDPCS; a fragment's
   is not). *)
let rx_l4_ok t staterr =
  if staterr land Regs.rxd_stat_ixsm <> 0 then (t.csum_none <- t.csum_none + 1; false)
  else if staterr land (Regs.rxdext_staterr_ipe lor Regs.rxdext_staterr_tcpe) <> 0 then begin
    t.csum_bad <- t.csum_bad + 1;
    false
  end
  else if staterr land Regs.rxd_stat_ipcs = 0 then (t.csum_none <- t.csum_none + 1; false)
  else if staterr land (Regs.rxd_stat_tcpcs lor Regs.rxd_stat_udpcs) = 0 then (t.csum_ip <- t.csum_ip + 1; false)
  else (t.csum_good <- t.csum_good + 1; true)

let rx_poll t budget ~accept fn =
  let rec go n last =
    if n >= budget then (n, last)
    else
      let i = t.rx_next in
      let d = rx_desc t i in
      let staterr = Int32.to_int (Cstruct.LE.get_uint32 d 8) land 0xffff_ffff in
      if staterr land Regs.rxd_stat_dd = 0 then (n, last)
      else begin
        let len = Cstruct.LE.get_uint16 d 12 in
        let eop = staterr land Regs.rxd_stat_eop <> 0 in
        if t.rx_discard then begin
          (* rest of a frame that did not fit one buffer: dropped whole *)
          if eop then begin
            t.rx_discard <- false;
            t.rx_multi <- t.rx_multi + 1
          end
        end
        else if not eop then t.rx_discard <- true
        else if staterr land Regs.rxdext_staterr_rxe <> 0 || len < 14 || len > max_rx_frame
                || len > t.rx_limit
        then t.rx_errors <- t.rx_errors + 1
        else if t.rx_inflight >= max_rx_inflight then t.rx_busy_drops <- t.rx_busy_drops + 1
        else if not (accept ()) then t.rx_oom_drops <- t.rx_oom_drops + 1
        else begin
          match Cstruct.create_unsafe len with
          | exception Out_of_memory ->
              (* The frame's own buffer is allocated outside OCaml's heap,
                 so a burst can use up memory before a collection frees the
                 buffers of frames already handled: drop this one and
                 collect (at most every 100 ms), rather than let the
                 exception end the unikernel (as it did on the hardware). *)
              t.rx_oom_drops <- t.rx_oom_drops + 1;
              let now = Mirage_mtime.elapsed_ns () in
              if t.rx_oom_gc = 0L || Int64.sub now t.rx_oom_gc >= 100_000_000L then begin
                t.free_memory ();
                t.rx_oom_gc <- Mirage_mtime.elapsed_ns ();
                Log.warn (fun m -> m "out of memory for a received frame: dropped (%d so far)" t.rx_oom_drops)
              end
          | frame ->
          let l4_ok = rx_l4_ok t staterr in
          Cstruct.blit t.rx_bufs (i * buf_size) frame 0 len;
          Mirage_net.Stats.rx t.stats (Int64.of_int len);
          (* Broadcast and multicast (the destination's group bit) are
             delivered as well, but not counted as traffic: a LAN's
             background chatter must not keep the poller out of its long
             sleep. *)
          if Cstruct.get_uint8 frame 0 land 1 = 0 then t.traffic <- true;
          t.rx_inflight <- t.rx_inflight + 1;
          Lwt.async (fun () ->
              Lwt.finalize
                (fun () ->
                  Lwt.catch (fun () -> fn frame l4_ok) (fun e ->
                      incr listener_errors;
                      if !listener_errors land 1023 = 1 then
                        Log.warn (fun m ->
                            m "listener raised %s (%d so far)" (Printexc.to_string e) !listener_errors);
                      Lwt.return_unit))
                (fun () ->
                  t.rx_inflight <- t.rx_inflight - 1;
                  Lwt.return_unit))
        end;
        rx_post t i;
        t.rx_next <- (i + 1) mod n_rx;
        go (n + 1) i
      end
  in
  let n, last = go 0 (-1) in
  if n > 0 then wr t.hw Regs.rdt last;
  n

let pp_state ppf t =
  let hw = t.hw in
  let rd hw r = if t.resetting then 0 else rd hw r in
  Fmt.pf ppf
    "RDH=%d RDT=%d rx_next=%d TDH=%d TDT=%d tx_clean=%d tx_tail=%d rx_errors=%d rx_multi=%d \
     rx_inflight=%d rx_busy_drops=%d tx_waiters=%d tx_holds=%d tx_hold_timeouts=%d %a link_checks=%d link_flaps=%d csum_good=%d csum_ip=%d \
     csum_bad=%d csum_none=%d tso_frames=%d tso_segments=%d tso_refused=%d STATUS=%#x %a"
    (rd hw Regs.rdh) (rd hw Regs.rdt) t.rx_next (rd hw Regs.tdh) (rd hw Regs.tdt) t.tx_clean t.tx_tail
    t.rx_errors t.rx_multi t.rx_inflight t.rx_busy_drops t.tx_waiters t.tx_holds t.tx_hold_timeouts pp_poller t t.link_checks t.link_flaps
    t.csum_good t.csum_ip t.csum_bad t.csum_none t.tso_frames t.tso_segments t.tso_refused (rd hw Regs.status)
    pp_counters
    (hw_counters t)

(* Stop sending when the other end asks for it with a PAUSE frame, as Linux
   and FreeBSD do unless told otherwise. A router whose line is slower than
   our link asks for it when its buffer fills; to a card that goes on
   sending it loses frames, which TCP takes for congestion: uploads on the
   hardware were a third slower than with Linux's core-net (2026-12-29).
   While the card holds, the TX ring fills and clients wait in their own
   rings ([wait_room]).
   We send no PAUSE frames ourselves. For such a card
   igc_config_fc_after_link_up ends with RFCE set whatever the other end
   has advertised (one that did not ask for flow control sends no PAUSE),
   but on a half-duplex link, which has none: so the PHY is not asked. *)
let obey_pause t =
  let hw = t.hw in
  let on = t.flow_control && rd hw Regs.status land Regs.status_fd <> 0 in
  let ctrl = rd hw Regs.ctrl land lnot (Regs.ctrl_rfce lor Regs.ctrl_tfce) in
  wr hw Regs.ctrl (if on then ctrl lor Regs.ctrl_rfce else ctrl);
  on

(* The link's new state, for [write] and for the hooks *)
let set_link t l =
  t.link <- l;
  Watchdog.start_over t.watchdog;
  (match l with
   | Some s ->
       let on = obey_pause t in
       Log.info (fun m -> m "link up, %s, PAUSE frames %s" s (if on then "obeyed" else "ignored"))
   | None -> Log.warn (fun m -> m "link down"));
  List.iter
    (fun f -> try f l with e -> Log.warn (fun m -> m "link hook raised %s" (Printexc.to_string e)))
    t.link_hooks

(* ICR's link status change cause latches with every interrupt masked. Set
   while STATUS shows the link it showed last time, the link went down and
   came back in between, which the hooks then see as a down and an up.
   ICR is read-to-clear and write-1-to-clear (igc_regs.h: RC/W1C); whether
   a read alone clears it when no interrupt was ever asserted depends on
   GPIE.NSICR (FreeBSD sets it for MSI-X and in legacy mode trusts a read
   only with INT_ASSERTED), so the bit is written back as well. Untested on
   an I226: QEMU's igb (the 82576 offset, not the I225's) latches it and
   clears it on any read. *)
let check_link t =
  let flapped = rd t.hw (icr t.hw) land Regs.icr_lsc <> 0 in
  if flapped then wr t.hw (icr t.hw) Regs.icr_lsc;
  let l = link_status t.hw in
  if l <> t.link then begin
    (* the change just seen may have latched the cause again after the read *)
    wr t.hw (icr t.hw) Regs.icr_lsc;
    (* up at one speed or duplex and up at another: it went down in between,
       so the hooks get the down too (2026-12-15 audit, driver-3) *)
    if flapped && t.link <> None && l <> None then begin
      t.link_flaps <- t.link_flaps + 1;
      Log.warn (fun m -> m "the link went down and came back at another speed since the last sample (ICR.LSC)");
      set_link t None
    end;
    set_link t l
  end
  else if flapped && l <> None then begin
    t.link_flaps <- t.link_flaps + 1;
    Log.warn (fun m -> m "the link went down and came back since the last sample (ICR.LSC)");
    set_link t None;
    set_link t l
  end

(* Whether the transmitter stands still and the card is to be restarted for
   it (watchdog.ml). Once a second, after [check_link]; the registers are
   read only while frames wait. If the other end's PAUSE frames hold it,
   there is nothing to repair. *)
let tx_stands_still t now =
  let hw = t.hw in
  let waits = t.tx_clean <> t.tx_tail && t.link <> None in
  let held =
    (not waits)
    || rd hw Regs.status land Regs.status_txoff <> 0
    ||
    let n = (hw_counters t).xoff in
    let asked = n <> t.xoff_seen in
    t.xoff_seen <- n;
    asked
  in
  let head = if held then 0 else rd hw Regs.tdh in
  let moved = t.tx_moved in
  t.tx_moved <- false;
  let say what =
    Log.err (fun m ->
        m "the transmitter stands still: %d descriptors wait, TDH=%d TDT=%d tx_clean=%d tx_tail=%d TCTL=%#x \
           TXDCTL=%#x STATUS=%#x CTRL=%#x; %s"
          (n_tx - 1 - free_slots t) head (rd hw Regs.tdt) t.tx_clean t.tx_tail (rd hw Regs.tctl)
          (rd hw Regs.txdctl) (rd hw Regs.status) (rd hw Regs.ctrl) what)
  in
  match Watchdog.look t.watchdog ~now ~held ~moved ~head with
  | Fine -> false
  | Stall ->
      say "the card was restarted less than a minute ago, so not again yet";
      false
  | Restart ->
      say "restarting the card";
      true

(* Stop both queues and turn off bus mastering, so that nothing is DMA'd any
   more. *)
let quiesce hw =
  wr hw (imc hw) 0xffff_ffff;
  wr hw Regs.rctl (rd hw Regs.rctl land lnot Regs.rctl_en);
  wr hw Regs.tctl (rd hw Regs.tctl land lnot Regs.tctl_en);
  wr hw Regs.rxdctl (rd hw Regs.rxdctl land lnot Regs.rxdctl_queue_enable);
  wr hw Regs.txdctl (rd hw Regs.txdctl land lnot Regs.txdctl_queue_enable);
  flush hw;
  Pci.set_command hw.pci (Pci.command hw.pci land lnot Pci.cmd_bus_master)

(* After a reset: our address alone, no multicast or VLAN filters, the link
   (igc_init_hw_i225, igc_setup_copper_link_i225). An error names the step. *)
let init_hw hw ~flow_control mac =
  write_rar0 hw mac;
  for i = 1 to 15 do
    wr hw (Regs.ral i) 0;
    wr hw (Regs.rah i) 0
  done;
  for i = 0 to 127 do wr hw (Regs.mta i) 0 done;
  for i = 0 to 127 do wr hw (Regs.vfta i) 0 done;
  (* igc_setup_copper_link_i225 *)
  let ctrl = rd hw Regs.ctrl in
  wr hw Regs.ctrl
    (ctrl lor Regs.ctrl_slu
    land lnot (Regs.ctrl_frcspd lor Regs.ctrl_frcdpx lor Regs.ctrl_rfce lor Regs.ctrl_tfce));
  (* igc_setup_link; RFCE waits for the link ([obey_pause]) *)
  wr hw Regs.fct Regs.flow_control_type;
  wr hw Regs.fcah Regs.flow_control_address_high;
  wr hw Regs.fcal Regs.flow_control_address_low;
  if hw.family = I225 then begin
    wr hw Regs.i225_phpm (rd hw Regs.i225_phpm land lnot Regs.phpm_go_linkd);
    (* igc_set_eee_i225 as FreeBSD runs it by default
       (hw.igc.eee_setting=1, which is eee_disable): EEE out of
       the advertisement and no low-power idle. Done before
       autonegotiation, which carries the advertisement; FreeBSD
       does it at the end of igc_if_init. *)
    wr hw Regs.ipcnfg
      (rd hw Regs.ipcnfg
      land lnot (Regs.ipcnfg_eee_2_5g_an lor Regs.ipcnfg_eee_1g_an lor Regs.ipcnfg_eee_100m_an));
    wr hw Regs.eeer
      (rd hw Regs.eeer land lnot (Regs.eeer_tx_lpi_en lor Regs.eeer_rx_lpi_en lor Regs.eeer_lpi_fc));
    Log.info (fun m -> m "EEE off: IPCNFG=%#x EEER=%#x" (rd hw Regs.ipcnfg) (rd hw Regs.eeer))
  end;
  let at where = Lwt_result.map_error (fun e -> (where, e)) in
  let*? () = at "PHY power-up" (phy_power_up hw) in
  at "autonegotiation" (phy_autoneg hw ~flow_control)

(* Stop the card, reset it and set it up again, as Linux's igc does for a
   transmitter that hangs (igc_reset_task): the link goes down, and comes
   back in the time autonegotiation takes, which [check_link] sees. Until
   then [write] turns every frame away. What waited in the rings is
   forgotten, once, and only when the card can reach neither ring: their
   buffers are the driver's own. *)
let restart t =
  let hw = t.hw in
  ignore (hw_counters t); (* the reset clears them *)
  set_link t None;
  quiesce hw;
  t.resetting <- true;
  let* () = reset hw in
  t.resetting <- false;
  wr hw Regs.wuc 0;
  let* r = init_hw hw ~flow_control:t.flow_control t.mac in
  (* the PHY was not reset: the link may well come back as it was *)
  (match r with Ok () -> () | Error (where, e) -> Log.err (fun m -> m "restart: %s: %s" where e));
  (* nothing yields from here on; [disconnect] may have come meanwhile *)
  if t.active then begin
    t.tx_tail <- 0;
    t.tx_clean <- 0;
    t.rx_next <- 0;
    t.rx_discard <- false;
    Pci.set_command hw.pci (Pci.command hw.pci lor Pci.cmd_mem lor Pci.cmd_intx_disable lor Pci.cmd_bus_master);
    setup_rings t;
    wr hw Regs.ctrl_ext (rd hw Regs.ctrl_ext lor Regs.ctrl_ext_drv_load)
  end;
  Lwt.return_unit

let sleep t us =
  t.sleeps <- t.sleeps + 1;
  Hw.sleep_us us

(* [t.idle_poll_us], or until [wake]. [wake] runs in a writer, on whose
   stack the poller must not go on (it would deliver frames from inside
   [write]): woken, it yields first. *)
let long_sleep t =
  let woken, waker = Lwt.wait () in
  t.waker <- Some waker;
  t.sleeps <- t.sleeps + 1;
  let* () = Lwt.pick [ Hw.sleep_us t.idle_poll_us; woken ] in
  match t.waker with
  | Some _ ->
      t.waker <- None;
      Lwt.return_unit
  | None ->
      t.woken <- t.woken + 1;
      Lwt.pause ()

(* With frames in the ring, look again at once, or after [rx_gather_us]
   (see [gather_from]). Otherwise, by the time since
   the last traffic (a unicast frame received, any frame written):
   [fast_polls] rounds [fast_poll_us] apart, then every [poll_us] until
   [deep_idle_after], then [long_sleep]. The link is sampled by the clock,
   as a round takes from microseconds to [t.idle_poll_us]. *)
(* [listen], with each frame the NIC's TCP/UDP checksum verdict
   ([rx_l4_ok]). [accept] is asked before each frame is copied into a buffer
   of its own: one it does not want is dropped without a buffer
   ([rx_oom_drops]). *)
let listen_csum ?(rx_batch = fun poll -> poll ()) ?(accept = fun () -> true) t fn =
  let start = Mirage_mtime.elapsed_ns () in
  let last_link = ref start and last_traffic = ref start in
  let rec loop fast =
    if not t.active then Lwt.return (Ok ())
    else begin
      let n = rx_batch (fun () -> rx_poll t 64 ~accept fn) in
      tx_reclaim t;
      let now = Mirage_mtime.elapsed_ns () in
      let stands_still =
        Int64.sub now !last_link >= link_check_ns
        && begin
          last_link := now;
          t.link_checks <- t.link_checks + 1;
          check_link t;
          t.tx_watchdog && tx_stands_still t now
        end
      in
      if stands_still then
        let* () = restart t in
        loop 0
      else
      let fast =
        if t.traffic then begin
          t.traffic <- false;
          last_traffic := now;
          0
        end
        else fast
      in
      if n > 0 then
        let* () =
          if t.rx_gather_us > 0 && n >= gather_from && n < gather_enough then begin
            t.gathers <- t.gathers + 1;
            sleep t t.rx_gather_us
          end
          else Lwt.pause ()
        in
        loop fast
      else if fast < fast_polls then
        let* () = sleep t fast_poll_us in
        loop (fast + 1)
      else if Int64.sub now !last_traffic < deep_idle_after then
        let* () = sleep t poll_us in
        loop fast
      else
        let* () = long_sleep t in
        loop fast
    end
  in
  loop 0

let listen t ~header_size:_ fn = listen_csum t (fun frame _ -> fn frame)

(* [quiesce], so that nothing is DMA'd into memory Xen is about to take
   back, and release the device to firmware (igc_release_hw_control). While
   the card is reset for a [restart] there is nothing to do: it has been
   quiet since before, its registers must not be touched, and the reset
   itself releases it. *)
let disconnect t =
  if t.active then begin
    t.active <- false;
    wake t;
    let hw = t.hw in
    if not t.resetting then begin
      quiesce hw;
      wr hw Regs.ctrl_ext (rd hw Regs.ctrl_ext land lnot Regs.ctrl_ext_drv_load)
    end
  end;
  Lwt.return_unit

(* --- Discovery and bring-up --- *)

(* QEMU's emulated 82576 is accepted only when [qemu_igb] is set (the test
   harness): that code path follows QEMU's model, not real 82576 silicon. *)
let family_of ~qemu_igb (d : Pci.dev) =
  if d.vendor <> 0x8086 then None
  else
    match List.assoc_opt d.device Regs.igc_ids with
    | Some name -> Some (I225, name)
    | None ->
        if qemu_igb && d.device = Regs.igb_82576_id then Some (I82576, "82576 (QEMU igb, test only)") else None

let find ~qemu_igb =
  let devs = Pci.scan () in
  List.iter (fun d -> Log.info (fun m -> m "PCI %a" Pci.pp d)) devs;
  List.find_map (fun d -> Option.map (fun f -> (d, f)) (family_of ~qemu_igb d)) devs

let connect ?(qemu_igb = false) ?rx_test ?(idle_poll_ms = default_idle_poll_ms) ?(rx_gather_us = 0) ?(flow_control = true) () =
  if rx_gather_us < 0 || rx_gather_us > max_gather_us then
    Lwt.fail (Invalid_argument "Igc.Nic.connect: rx_gather_us must be 0 to 1000")
  else if idle_poll_ms < 1 || idle_poll_ms > 1000 then
    Lwt.fail (Invalid_argument "Igc.Nic.connect: idle_poll_ms must be 1 to 1000")
  else
  match find ~qemu_igb with
  | None -> Lwt.fail_with "igc: no supported Intel I225/I226 controller on the PCI bus"
  | Some (pci, (family, model)) -> (
      Log.info (fun m -> m "using %a: %s" Pci.pp pci model);
      match Pci.mem_bar pci 0 with
      | Error e -> Lwt.fail_with ("igc: " ^ e)
      | Ok bar ->
          Log.info (fun m -> m "BAR0 at %#x, %d KB" bar.Pci.base (bar.Pci.size / 1024));
          let mapped = if bar.Pci.base = 0 || bar.Pci.size = 0 then -1 else Hw.map_mmio bar.Pci.base bar.Pci.size in
          if mapped <> 0 then
            Lwt.fail_with
              (Fmt.str "igc: cannot map BAR0 at %#x (%d bytes): %s" bar.Pci.base bar.Pci.size
                 (match mapped with
                  | 1 -> "bad range"
                  | 2 -> "no page tables for the low 512 GB"
                  | 3 -> "out of page directories"
                  | 4 -> "above 4 GB, which solo5-xen does not map for devices"
                  | n -> Fmt.str "error %d" n))
          else begin
            (match Hw.pte_of bar.Pci.base with
             | -2 -> Log.info (fun m -> m "BAR0 mapping: solo5-xen identity map")
             | -1 -> Log.warn (fun m -> m "BAR0 mapping: not mapped after map_mmio")
             | pde -> Log.info (fun m -> m "BAR0 mapping: PDE %#x" pde));
            (* Memory decoding now; bus mastering only after the MAC reset, so
               that a device left running by its previous owner cannot DMA
               through stale ring addresses meanwhile. *)
            let cmd = Pci.command pci in
            Pci.set_command pci (cmd lor Pci.cmd_mem lor Pci.cmd_intx_disable land lnot Pci.cmd_bus_master);
            let hw =
              { pci; bar = bar.Pci.base; family; clear_semaphore_once = true;
                phy_addr = (match family with I225 -> 0 | I82576 -> 1) }
            in
            Log.info (fun m -> m "CTRL=%#x STATUS=%#x before reset" (rd hw Regs.ctrl) (rd hw Regs.status));
            let fail where e =
              Pci.set_command pci (Pci.command pci land lnot Pci.cmd_bus_master);
              Lwt.fail_with (Fmt.str "igc: %s: %s" where e)
            in
            (* attach: igc_init_phy_params_i225 resets the PHY and reads its ID *)
            let* r = if family = I225 then phy_reset hw else Lwt.return (Ok ()) in
            let* () = match r with Ok () -> Lwt.return_unit | Error e -> fail "PHY reset" e in
            let* id1 = phy_read hw Regs.phy_id1 in
            let* id2 = phy_read hw Regs.phy_id2 in
            (match (id1, id2) with
             | Ok a, Ok b -> Log.info (fun m -> m "PHY id %04x:%04x" a b)
             | Error e, _ | _, Error e -> Log.warn (fun m -> m "PHY id read failed: %s" e));
            (* igc_reset: take control, reset, init_hw *)
            wr hw Regs.ctrl_ext (rd hw Regs.ctrl_ext lor Regs.ctrl_ext_drv_load);
            let* () = reset hw in
            Pci.set_command pci (Pci.command pci lor Pci.cmd_mem lor Pci.cmd_intx_disable lor Pci.cmd_bus_master);
            wr hw Regs.wuc 0;
            (* RAR0 is loaded from the NVM after the reset; a zero, multicast or
               broadcast address means it was read too early or not at all. *)
            let valid m =
              let o = Macaddr.to_octets m in
              o <> "\000\000\000\000\000\000" && Char.code o.[0] land 1 = 0
            in
            let* mac =
              let m = read_mac hw in
              if valid m then Lwt.return m
              else
                let* () = Hw.sleep_us 10_000 in
                Lwt.return (read_mac hw)
            in
            let* () =
              if valid mac then Lwt.return_unit
              else fail "MAC address" (Fmt.str "invalid address %a in RAR0 after reset" Macaddr.pp mac)
            in
            let* r = init_hw hw ~flow_control mac in
            let* () = match r with Ok () -> Lwt.return_unit | Error (where, e) -> fail where e in
            let t =
              { hw; model; mac;
                rx_ring = Hw.dma_alloc ~align:4096 (n_rx * desc_size);
                rx_bufs = Hw.dma_alloc ~align:4096 (n_rx * buf_size);
                rx_next = 0;
                tx_ring = Hw.dma_alloc ~align:4096 (n_tx * desc_size);
                tx_bufs = Hw.dma_alloc ~align:4096 (n_tx * buf_size);
                tx_tail = 0; tx_clean = 0;
                stats = Mirage_net.Stats.create (); active = true; link = None;
                rx_test; rx_limit = (if rx_test = Some `Split then 1024 else buf_size);
                rx_discard = false; rx_errors = 0; rx_multi = 0;
                rx_inflight = 0; rx_busy_drops = 0; rx_oom_drops = 0; rx_oom_gc = 0L; free_memory = Gc.full_major; tx_waiters = 0; tx_holds = 0; tx_hold_timeouts = 0; link_hooks = [];
                idle_poll_us = idle_poll_ms * 1000; rx_gather_us; gathers = 0; traffic = false; waker = None;
                sleeps = 0; woken = 0; link_checks = 0; link_flaps = 0;
                tx_watchdog = true; watchdog = Watchdog.create (); tx_moved = false; resetting = false;
                flow_control; xoff_seen = 0;
                tx_eop = Array.make n_tx 0; tso_frames = 0; tso_segments = 0; tso_refused = 0;
                csum_good = 0; csum_ip = 0; csum_bad = 0; csum_none = 0;
                hwc = { crcerrs = 0; mpc = 0; rnbc = 0; ruc = 0; roc = 0; xoff = 0 } }
            in
            setup_rings t;
            (* igc_if_init ends by taking control from firmware again (igc_get_hw_control). *)
            wr hw Regs.ctrl_ext (rd hw Regs.ctrl_ext lor Regs.ctrl_ext_drv_load);
            ignore (hw_counters t);
            Log.info (fun m -> m "MAC %a, RX %d x %d B, TX %d x %d B, polling (idle: every %d ms)%s" Macaddr.pp mac n_rx t.rx_limit n_tx buf_size idle_poll_ms
                         (match rx_test with None -> "" | Some `Split -> " (TEST: 1 KB RX buffers)"
                                             | Some `Jumbo -> " (TEST: LPE, RLPML 9018)"));
            (* Wait up to 5 s for link so the first DHCP packets are not lost. *)
            let* _ = poll ~tries:50 ~us:100_000 (fun () -> link_status hw <> None) in
            check_link t;
            if t.link = None then Log.warn (fun m -> m "no link yet (cable? autonegotiation?)");
            Lwt.return t
          end)
