//! The numbers the RTL8922AE's driver and its firmware agree on, written
//! out: the commands' categories, classes and functions, their lengths,
//! the firmware's messages and its error codes, as Linux's rtw89 has
//! them in fw.h, fw.c, mac.h, phy.h and core.h. The model of the card
//! takes them from the driver's own constants, so a wrong one passes
//! there; here it fails.

const std = @import("std");
const rtw = @import("rtw89");
const assoc = rtw.assoc;
const role = rtw.role;
const scan = rtw.scan;
const port = rtw.port;
const cam = rtw.cam;
const dbcc = rtw.dbcc;
const fw = rtw.fw;
const rx = rtw.rx;
const ser = rtw.ser;
const phy = rtw.radio.phy;
const rfk = rtw.radio.rfk;

fn eq(want: u32, got: u32) !void {
    try std.testing.expectEqual(want, got);
}

test "rtw89 constants: the commands' categories, classes and functions are Linux's numbers" {
    // fw.h: the header and the categories.
    try eq(8, fw.H2C_HDR_LEN);
    try eq(0x1, fw.H2C_CAT_MAC);
    try eq(0x2, phy.H2C_CAT_OUTSRC);
    // The firmware's download.
    try eq(0x3, fw.H2C_CL_MAC_FWDL);
    try eq(0x0, fw.H2C_FUNC_MAC_FWHDR_DL);
    // H2C_CL_FW_INFO.
    try eq(0x0, assoc.H2C_CL_FW_INFO);
    try eq(0x1, assoc.H2C_FUNC_MAC_GENERAL_PKT);
    // H2C_CL_MAC_FR_EXCHG.
    try eq(0x5, port.H2C_CL_MAC_FR_EXCHG);
    try eq(0xc, port.H2C_FUNC_MAC_DCTLINFO_UD_V2);
    try eq(0x11, port.H2C_FUNC_MAC_CCTLINFO_UD_G7);
    try eq(0x5, cam.H2C_CL_MAC_FR_EXCHG);
    try eq(0xc, cam.H2C_FUNC_MAC_DCTLINFO_UD_V2);
    // H2C_CL_MAC_ADDR_CAM_UPDATE.
    try eq(0x6, role.H2C_CL_MAC_ADDR_CAM_UPDATE);
    try eq(0x0, role.H2C_FUNC_MAC_ADDR_CAM_UPD);
    // H2C_CL_MAC_MEDIA_RPT.
    try eq(0x8, role.H2C_CL_MAC_MEDIA_RPT);
    try eq(0x0, role.H2C_FUNC_MAC_JOININFO);
    try eq(0x4, role.H2C_FUNC_MAC_FWROLE_MAINTAIN);
    try eq(0x8, dbcc.H2C_CL_MAC_MEDIA_RPT);
    try eq(0x5, dbcc.H2C_FUNC_NOTIFY_DBCC);
    // H2C_CL_MAC_FW_OFLD (`enum rtw89_fw_ofld_h2c_func`).
    try eq(0x9, role.H2C_CL_MAC_FW_OFLD);
    try eq(0x9, scan.H2C_CL_MAC_FW_OFLD);
    try eq(0x9, assoc.H2C_CL_MAC_FW_OFLD);
    try eq(0x1, scan.H2C_FUNC_PACKET_OFLD);
    try eq(0x8, role.H2C_FUNC_MAC_MACID_PAUSE);
    try eq(0xF, assoc.H2C_FUNC_USR_EDCA);
    try eq(0x16, scan.H2C_FUNC_ADD_SCANOFLD_CH);
    try eq(0x28, role.H2C_FUNC_MAC_MACID_PAUSE_SLEEP);
    try eq(0x2c, scan.H2C_FUNC_SCANOFLD_BE);
    try eq(0x34, assoc.H2C_FUNC_TRX_PROTECT);
    // H2C_CL_MAC_SEC_CAM.
    try eq(0xa, cam.H2C_CL_MAC_SEC_CAM);
    try eq(0x1, cam.H2C_FUNC_MAC_SEC_UPD);
    // The baseband's and the RF's.
    try eq(0x1, assoc.H2C_CL_OUTSRC_RA);
    try eq(0x0, assoc.H2C_FUNC_OUTSRC_RA_MACIDCFG);
    try eq(0x8, phy.H2C_CL_OUTSRC_RF_REG_A);
    try eq(0x9, phy.H2C_CL_OUTSRC_RF_REG_B);
    try eq(0xa, phy.H2C_CL_OUTSRC_RF_FW_NOTIFY);
    try eq(0xb, phy.H2C_CL_OUTSRC_RF_FW_RFK);
    try eq(0xf, rfk.H2C_FUNC_OUTSRC_RF_MCC_INFO);
    // `enum rtw89_rfk_offload_h2c_func`.
    try eq(0x0, rfk.H2C_FUNC_RFK_TSSI_OFFLOAD);
    try eq(0x1, rfk.H2C_FUNC_RFK_IQK_OFFLOAD);
    try eq(0x3, rfk.H2C_FUNC_RFK_DPK_OFFLOAD);
    try eq(0x4, rfk.H2C_FUNC_RFK_TXGAPK_OFFLOAD);
    try eq(0x5, rfk.H2C_FUNC_RFK_DACK_OFFLOAD);
    try eq(0x6, rfk.H2C_FUNC_RFK_RXDCK_OFFLOAD);
    try eq(0x8, rfk.H2C_FUNC_RFK_PRE_NOTIFY);
}

test "rtw89 constants: the commands' lengths are Linux's" {
    // fw.c's `H2C_EDCA_LEN`, `H2C_GENERAL_PKT_LEN`, `H2C_LEN_PKT_OFLD`
    // (the header before the packet); fw.h's `H2C_SEC_CAM_LEN`.
    try eq(12, assoc.EDCA_LEN);
    try eq(6, assoc.GENERAL_PKT_LEN);
    try eq(24, cam.SEC_KEY_CMD_LEN);
    // The sizes of fw.h's structures: `rtw89_h2c_ra_v1` (6 words),
    // `rtw89_h2c_trx_protect` (6), `rtw89_h2c_cctlinfo_ud_g7` and
    // `rtw89_h2c_dctlinfo_ud_v2` (a word, 16 values, 16 masks).
    try eq(24, assoc.RA_LEN);
    try eq(24, assoc.TRX_PROTECT_LEN);
    try eq(132, port.CCTL_G7_LEN);
    try eq(132, port.DCTL_V2_LEN);
    try eq(132, cam.DCTL_V2_LEN);
    // `rtw89_fw_h2c_rfk_pre_info_v0`, `_v1`, `_v2`, `_mcc_v0`, `_mcc_v1`
    // with 2 paths and 3 tables; `rtw89_h2c_rf_tssi`.
    try eq(128, rfk.PRE_NTFY_V0_SIZE);
    try eq(76, rfk.PRE_NTFY_V1_SIZE);
    try eq(84, rfk.PRE_NTFY_V2_SIZE);
    try eq(36, rfk.PRE_NTFY_MCC_V0_SIZE);
    try eq(30, rfk.PRE_NTFY_MCC_V1_SIZE);
    try eq(300, rfk.TSSI_SIZE);

    // What the builders give out, by their bytes.
    var eb: [assoc.EDCA_LEN]u8 = undefined;
    try eq(12, @intCast(assoc.edcaBody(&eb, 0, 0, 0).len));
    var gb: [assoc.GENERAL_PKT_LEN]u8 = undefined;
    try eq(6, @intCast(assoc.generalPktBody(&gb, 0, 1, 2, 3).len));
    var tb: [assoc.TRX_PROTECT_LEN]u8 = undefined;
    try eq(24, @intCast(assoc.trxProtectBody(&tb, 0, true).len));
    try eq(4, @intCast(dbcc.notifyBody(true).len));
    // `struct rtw89_h2c_role_maintain` (a word), `rtw89_h2c_join_v1`
    // (three), `rtw89_h2c_addr_cam` (16, the first layout 15),
    // `rtw89_fw_macid_pause_grp` (8) and `_sleep_grp` (64).
    const l: role.Link = .{};
    var rb: [4]u8 = undefined;
    try eq(4, @intCast(role.roleMaintain(&rb, &l, role.ROLE_CREATE).len));
    var jb: [12]u8 = undefined;
    try eq(12, @intCast(role.joinInfo(&jb, &l, false).len));
    var cb: [role.ADDR_CAM_MAX]u8 = undefined;
    try eq(64, @intCast(role.addrCam(&cb, &l, null, 0, .{ .addr_cam_v0 = false, .macid_pause_sleep = true }).len));
    try eq(60, @intCast(role.addrCam(&cb, &l, null, 0, .{ .addr_cam_v0 = true, .macid_pause_sleep = false }).len));
    var pb: [role.MACID_PAUSE_MAX]u8 = undefined;
    const sleep = role.macidPause(&pb, 0, true, .{ .addr_cam_v0 = false, .macid_pause_sleep = true });
    try eq(0x28, sleep.func);
    try eq(256, @intCast(sleep.body.len));
    const pause = role.macidPause(&pb, 0, true, .{ .addr_cam_v0 = true, .macid_pause_sleep = false });
    try eq(0x8, pause.func);
    try eq(32, @intCast(pause.body.len));
    // A packet for the firmware: 4 bytes ahead of it.
    var ob: [64]u8 = undefined;
    try eq(4 + 10, @intCast(scan.pktOfld(&ob, 1, scan.PKT_OFLD_ADD, &@as([10]u8, @splat(0))).?.len));
}

test "rtw89 constants: the firmware's messages, roles and scan reasons are Linux's numbers" {
    // fw.h: `RTW89_C2H_HEADER_LEN`, `enum rtw89_c2h_cat`.
    try eq(8, rx.C2H_HDR_LEN);
    try eq(1, rx.C2H_CAT_MAC);
    try eq(2, rfk.C2H_CAT_OUTSRC);
    // mac.h: `enum rtw89_mac_c2h_class`, `_info_func`, `_ofld_func`.
    try eq(0, rx.C2H_CLASS_INFO);
    try eq(1, rx.C2H_CLASS_OFLD);
    try eq(0, rx.C2H_FUNC_REC_ACK);
    try eq(1, rx.C2H_FUNC_DONE_ACK);
    try eq(2, rx.C2H_FUNC_LOG);
    try eq(2, rx.C2H_FUNC_PKT_OFLD_RSP);
    try eq(9, rx.C2H_FUNC_SCANOFLD_RSP);
    // phy.h: `enum rtw89_phy_c2h_class`, `_rfk_report_func`.
    try eq(0x8, rfk.C2H_CLASS_RFK_LOG);
    try eq(0x9, rfk.C2H_CLASS_RFK_REPORT);
    try eq(0, rfk.C2H_FUNC_RFK_REPORT_STATE);
    try eq(6, rfk.C2H_FUNC_RFK_REPORT_TAS_PWR);
    // fw.h: `enum rtw89_scanofld_notify_reason`, `_status`,
    // `enum rtw89_pkt_offload_op`, `RTW89_SCANOFLD_PKT_NONE`,
    // `H2C_GENERAL_PKT_ID_UND`.
    try eq(3, rx.SCAN_ENTER_CH);
    try eq(4, rx.SCAN_LEAVE_CH);
    try eq(5, rx.SCAN_END);
    try eq(1, rx.SCAN_STATUS_SUCCESS);
    try eq(0, scan.PKT_OFLD_ADD);
    try eq(1, scan.PKT_OFLD_DEL);
    try eq(0xFF, scan.PKT_NONE);
    try eq(0xFF, assoc.PKT_UND);
    // core.h: `enum rtw89_upd_mode`, `_self_role`, `_net_type`,
    // `_addr_cam_sec_mode`.
    try eq(0, role.ROLE_CREATE);
    try eq(1, role.ROLE_REMOVE);
    try eq(3, role.ROLE_INFO_CHANGE);
    try eq(4, role.ROLE_CON_DISCONN);
    try eq(0, role.SELF_ROLE_CLIENT);
    try eq(0, role.NET_TYPE_NO_LINK);
    try eq(2, role.NET_TYPE_INFRA);
    try eq(0, role.SEC_NONE);
    try eq(1, role.SEC_ALL_UNI);
    try eq(2, role.SEC_NORMAL);
    try eq(3, role.SEC_4GROUP);
}

test "rtw89 constants: the firmware's error codes and the recovery's steps are Linux's numbers" {
    // mac.h: `enum mac_ax_err_info`.
    try eq(0x0001, ser.ERR_L0_ERR_CMAC0);
    try eq(0x0002, ser.ERR_L0_ERR_CMAC1);
    try eq(0x0003, ser.ERR_L0_RESET_DONE);
    try eq(0x0010, ser.ERR_L0_PROMOTE_TO_L1);
    try eq(0x0999, ser.ERR_L1_PREERR_DMAC);
    try eq(0x1000, ser.ERR_L1_ERR_DMAC);
    try eq(0x1001, ser.ERR_L1_RESET_DISABLE_DMAC_DONE);
    try eq(0x1002, ser.ERR_L1_RESET_RECOVERY_DONE);
    try eq(0x1010, ser.ERR_L1_PROMOTE_TO_L2);
    try eq(0x2000, ser.ERR_L2_ERR_AH_DMA);
    try eq(0x2599, ser.ERR_L2_ERR_WDT_TIMEOUT_INT);
    try eq(0x3000, ser.ERR_CPU_EXCEPTION);
    try eq(0x4000, ser.ERR_ASSERTION);
    try eq(0x5000, ser.ERR_RXI300);
    // What the host sets (`MAC_AX_ERR_L1_DISABLE_EN`, `_RCVY_EN`,
    // `_RESET_START_DMAC`).
    try eq(0x0001, ser.SET_L1_DISABLE_EN);
    try eq(0x0002, ser.SET_L1_RCVY_EN);
    try eq(0x000A, ser.SET_L1_RESET_START_DMAC);
    // How each is taken.
    try std.testing.expectEqual(ser.Level.l1, ser.level(0x1000));
    try std.testing.expectEqual(ser.Level.l1, ser.level(0x0999));
    try std.testing.expectEqual(ser.Level.l1, ser.level(0x0010));
    try std.testing.expectEqual(ser.Level.l0, ser.level(0x0001));
    try std.testing.expectEqual(ser.Level.l2, ser.level(0x1010));
    try std.testing.expectEqual(ser.Level.l2, ser.level(0x2599));
    try std.testing.expectEqual(ser.Level.l2, ser.level(0x5000));
}
