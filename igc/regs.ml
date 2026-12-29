(* Register offsets and bits for the Intel I225/I226 (igc) family, transcribed
   from FreeBSD's sys/dev/igc (igc_regs.h, igc_defines.h, igc_hw.h, igc_phy.h,
   igc_i225.h, igc_base.h; Copyright 2021 Intel Corp, Copyright 2021 Rubicon
   Communications, LLC (Netgate); BSD-3-Clause), the queue thresholds from
   if_igc.h (BSD-2-Clause; Intel, Nicole Graziano, Netgate). Both notices
   are in LICENSE.freebsd-igc.
   The queue-0 data path registers and advanced descriptors are shared with
   the 82576 (igb), which is what QEMU emulates and what the test harness
   runs against. *)

(* PCI device IDs (vendor 0x8086), FreeBSD igc_hw.h. *)
let igc_ids =
  [ 0x15F2, "I225-LM"; 0x15F3, "I225-V"; 0x3100, "I225-K"; 0x15F8, "I225-I";
    0x15F7, "I220-V"; 0x3101, "I225-K2"; 0x5502, "I225-LMVP"; 0x3102, "I226-K";
    0x5503, "I226-LMVP"; 0x0D9F, "I225-IT"; 0x125B, "I226-LM"; 0x125C, "I226-V";
    0x125D, "I226-IT"; 0x125E, "I221-V"; 0x125F, "I226 (blank NVM)";
    0x15FD, "I225 (blank NVM)" ]

(* QEMU's "-device igb". Test harness only. *)
let igb_82576_id = 0x10C9

(* Device registers *)
let ctrl = 0x00000
let status = 0x00008
let eecd = 0x00010
let ctrl_ext = 0x00018
let mdic = 0x00020
let rctl = 0x00100
let tctl = 0x00400
let icr = 0x01500
let imc = 0x0150C

(* The 82576's interrupt cause and mask clear registers at their legacy
   (e1000) offsets: QEMU's igb has them only there (reads at 0x1500 return
   0), and Linux's igb uses these on real 82576s. *)
let icr_82576 = 0x000C0
let imc_82576 = 0x000D8
let eimc = 0x01528
let rxcsum = 0x05000
let ipcnfg = 0x0E38 (* internal PHY configuration *)
let eeer = 0x0E30 (* Energy Efficient Ethernet *)
let mta i = 0x05200 + (4 * i)
let ral i = 0x05400 + (8 * i)
let rah i = 0x05404 + (8 * i)
let vfta i = 0x05600 + (4 * i)
let manc = 0x05820
let swsm = 0x05B50
let sw_fw_sync = 0x05B5C
let i225_phpm = 0x00E14
let wuc = 0x05800

(* Queue 0 (the 0xC000/0xE000 layout; I225 and QEMU's igb both decode it). *)
let rdbal = 0x0C000
let rdbah = 0x0C004
let rdlen = 0x0C008
let srrctl = 0x0C00C
let rdh = 0x0C010
let rdt = 0x0C018
let rxdctl = 0x0C028
let tdbal = 0x0E000
let tdbah = 0x0E004
let tdlen = 0x0E008
let tdh = 0x0E010
let tdt = 0x0E018
let txdctl = 0x0E028

(* CTRL *)
let ctrl_gio_master_disable = 0x00000004
let ctrl_slu = 0x00000040
let ctrl_frcspd = 0x00000800
let ctrl_frcdpx = 0x00001000
let ctrl_rst = 0x04000000 (* 82576 global reset *)
let ctrl_rfce = 0x08000000 (* obey PAUSE frames *)
let ctrl_tfce = 0x10000000 (* send them *)
let ctrl_dev_rst = 0x20000000 (* I225 device reset *)
let ctrl_phy_rst = 0x80000000

(* STATUS *)
let status_fd = 0x00000001
let status_lu = 0x00000002
let status_txoff = 0x00000010 (* sending is paused (PAUSE received) *)
let status_speed_mask = 0x000000C0
let status_speed_100 = 0x00000040
let status_speed_1000 = 0x00000080
let status_speed_2500 = 0x00400000
let status_gio_master_enable = 0x00080000

let eecd_auto_rd = 0x00000200
let ctrl_ext_drv_load = 0x10000000
let manc_blk_phy_rst_on_ide = 0x00040000

(* SWSM / SW_FW_SYNC *)
let swsm_smbi = 0x1
let swsm_swesmbi = 0x2
let swfw_phy0_sm = 0x02

(* I225 PHY power management *)
let phpm_go_linkd = 0x0020
let phpm_rst_compl = 0x0100

(* MDIC *)
let mdic_reg_shift = 16
let mdic_reg_mask = 0x001F0000
let mdic_phy_shift = 21
let mdic_op_write = 0x04000000
let mdic_op_read = 0x08000000
let mdic_ready = 0x10000000
let mdic_error = 0x40000000

(* PHY registers and bits *)
let phy_control = 0x00
let phy_status = 0x01
let phy_id1 = 0x02
let phy_id2 = 0x03
let phy_autoneg_adv = 0x04
let phy_1000t_ctrl = 0x09
let mmdac = 13
let mmdaad = 14
let mmdac_func_data = 0x4000
let mii_cr_restart_auto_neg = 0x0200
let mii_cr_power_down = 0x0800
let mii_cr_auto_neg_en = 0x1000
let nway_ar_10t_hd = 0x0020
let nway_ar_10t_fd = 0x0040
let nway_ar_100tx_hd = 0x0080
let nway_ar_100tx_fd = 0x0100
let nway_ar_pause = 0x0400
let nway_ar_asm_dir = 0x0800
let cr_1000t_hd = 0x0100
let cr_1000t_fd = 0x0200
let cr_2500t_fd = 0x0080
(* MMD 7 (auto-negotiation), register 0x20: MULTI-GBT AN control *)
let aneg_multigbt_an_ctrl = (0x0007 lsl 16) lor 0x0020

(* RCTL *)
let rctl_en = 0x00000002
let rctl_sbp = 0x00000004
let rctl_upe = 0x00000008
let rctl_mpe = 0x00000010
let rctl_lpe = 0x00000020
let rctl_mo_shift = 12
let rctl_bam = 0x00008000
let rctl_vfe = 0x00040000
let rctl_secrc = 0x04000000

(* TCTL *)
let tctl_en = 0x00000002
let tctl_psp = 0x00000008
let tctl_ct = 0x00000ff0
let tctl_rtlc = 0x01000000
let collision_threshold = 15
let ct_shift = 4

(* SRRCTL / RXDCTL / TXDCTL *)
let srrctl_bsizepkt_shift = 10
let srrctl_desctype_adv_onebuf = 0x02000000
let rxdctl_queue_enable = 0x02000000
let txdctl_queue_enable = 0x02000000
let rx_pthresh = 8
let rx_hthresh = 8
(* FreeBSD uses 4 (interrupt-driven). Polled with interrupts masked, write
   back every descriptor so a lone frame is never held waiting for three more. *)
let rx_wthresh = 1
let tx_pthresh = 8
let tx_hthresh = 1

(* Advanced descriptors *)
let rxd_stat_dd = 0x01
let rxd_stat_eop = 0x02
let rxdext_staterr_rxe = 0x80000000

(* RX checksum offload (igc_defines.h): RXCSUM's IPv4 and TCP/UDP enables;
   the descriptor's status (low 16 bits) and error (top 8 bits) flags *)
let rxcsum_ipofl = 0x100
let rxcsum_tuofl = 0x200
let rxd_stat_ixsm = 0x04
let rxd_stat_udpcs = 0x10
let rxd_stat_tcpcs = 0x20
let rxd_stat_ipcs = 0x40
let rxdext_staterr_tcpe = 0x20000000
let rxdext_staterr_ipe = 0x40000000
let advtxd_dtyp_data = 0x00300000
let advtxd_dcmd_eop = 0x01000000
let advtxd_dcmd_ifcs = 0x02000000
let advtxd_dcmd_rs = 0x08000000
let advtxd_dcmd_dext = 0x20000000
let advtxd_paylen_shift = 14

(* TCP segmentation offload (igc_base.h, igc_defines.h): the advanced
   context descriptor's type and fields, the data descriptor's TSE, and the
   checksum insertion options (POPTS, at bit 8 of the data descriptor's
   olinfo_status) *)
let advtxd_dtyp_ctxt = 0x00200000
let advtxd_dcmd_tse = 0x80000000
let advtxd_maclen_shift = 9
let advtxd_tucmd_ipv4 = 0x00000400
let advtxd_tucmd_l4t_tcp = 0x00000800
let advtxd_l4len_shift = 8
let advtxd_mss_shift = 16
let txd_popts_ixsm = 0x01
let txd_popts_txsm = 0x02

(* TSO's TCP flag masks: first segment (bits 0-11) and middle (16-27) in
   DTXTCPFLGL, last (0-11) in DTXTCPFLGH *)
let dtxtcpflgl = 0x0359C
let dtxtcpflgh = 0x035A0
let txd_stat_dd = 0x1

(* What a PAUSE frame looks like (igc_setup_link): its address and type *)
let fcal = 0x00028
let fcah = 0x0002C
let fct = 0x00030
let flow_control_address_low = 0x00C28001
let flow_control_address_high = 0x00000100
let flow_control_type = 0x8808

(* Statistics (clear on read) and long-packet limit, igc_regs.h *)
let crcerrs = 0x04000
let mpc = 0x04010
let xoffrxc = 0x04050 (* PAUSE frames received *)
let rnbc = 0x040A0
let ruc = 0x040A4
let roc = 0x040AC
let rlpml = 0x05004

(* IPCNFG / EEER (igc_defines.h): EEE in the autonegotiation advertisement,
   low-power idle; ICR's link status change cause *)
let ipcnfg_eee_2_5g_an = 0x10
let ipcnfg_eee_1g_an = 0x08
let ipcnfg_eee_100m_an = 0x04
let eeer_tx_lpi_en = 0x10000
let eeer_rx_lpi_en = 0x20000
let eeer_lpi_fc = 0x40000
let icr_lsc = 0x04
