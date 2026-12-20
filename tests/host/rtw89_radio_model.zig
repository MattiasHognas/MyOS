//! The radio side of the RTL8922AE's model (`rtw89_model.zig`): the RF
//! registers behind the baseband's serial interface, and the firmware's
//! answers to the calibration commands.
//!
//! The serial interface as Linux's `rtw89_phy_read_rf_v2` and
//! `rtw89_phy_write_rf_v2` use it: a write of address and value to the
//! path's data register stores the value; the read bit set in the path's
//! control register puts the addressed value and the done bit in the
//! path's value register. A calibration command is recorded and answered
//! with the report its function is set to give here, or with none.

const std = @import("std");
const rtw = @import("rtw89");
const phy = rtw.radio.phy;
const rfk = rtw.radio.rfk;
const r = rtw.radio.regs_phy;

pub const RfWrite = struct { path: u8, addr: u8, value: u32 };
pub const Outsrc = struct { class: u8, func: u8, body: []u8 };

const hwsi_ctl = [2]u32{ 0x2ADC, 0x2BDC };
const hwsi_val = [2]u32{ 0x2C24, 0x2D24 };
const hwsi_data = [2]u32{ 0x2AE0, 0x2BE0 };

pub const Radio = struct {
    rf: [2][256]u32 = @splat(@splat(0)),
    rf_writes: std.ArrayList(RfWrite) = .empty,
    cmds: std.ArrayList(Outsrc) = .empty,
    /// The state each calibration function reports; null: it never does.
    rfk_state: [16]?u8 = @splat(rfk.STATE_OK),
    /// The calibration engine does not answer its check.
    nctl_dead: bool = false,

    pub fn deinit(rad: *Radio, gpa: std.mem.Allocator) void {
        for (rad.cmds.items) |c| gpa.free(c.body);
        rad.cmds.deinit(gpa);
        rad.rf_writes.deinit(gpa);
    }

    fn get(reg: []u8, off: u32) u32 {
        return std.mem.readInt(u32, reg[off..][0..4], .little);
    }
    fn put(reg: []u8, off: u32, v: u32) void {
        std.mem.writeInt(u32, reg[off..][0..4], v, .little);
    }

    /// The serial interface of `path` stuck busy, or let go.
    pub fn stick(_: *Radio, reg: []u8, path: u8, on: bool) void {
        const off = phy.CR_BASE + hwsi_val[path];
        put(reg, off, if (on) get(reg, off) | r.B_HWSI_VAL_BUSY else get(reg, off) & ~r.B_HWSI_VAL_BUSY);
    }

    /// A register written: the card model calls this after its own part.
    pub fn wrote(rad: *Radio, gpa: std.mem.Allocator, reg: []u8, base: u32, old: u32, new: u32) void {
        for (0..2) |path| {
            if (base == phy.CR_BASE + hwsi_data[path]) {
                if (get(reg, phy.CR_BASE + hwsi_val[path]) & r.B_HWSI_VAL_BUSY != 0) return;
                const addr: u8 = @truncate(new);
                const value = (new >> 8) & phy.RFREG_MASK;
                rad.rf[path][addr] = value;
                rad.rf_writes.append(gpa, .{ .path = @intCast(path), .addr = addr, .value = value }) catch {};
            } else if (base == phy.CR_BASE + hwsi_ctl[path]) {
                const voff = phy.CR_BASE + hwsi_val[path];
                const busy = get(reg, voff) & r.B_HWSI_VAL_BUSY;
                if (new & r.B_HWSI_ADD_RD != 0 and old & r.B_HWSI_ADD_RD == 0 and busy == 0) {
                    const addr: u8 = @truncate((new & r.B_HWSI_ADD_MASK) >> 4);
                    put(reg, voff, rad.rf[path][addr] | r.B_HWSI_VAL_RDONE);
                } else if (new & r.B_HWSI_ADD_RD == 0) {
                    put(reg, voff, busy);
                }
            }
        }
        if (rad.nctl_dead and base == phy.CR_BASE + r.R_NCTL_RW) put(reg, base, 0);
    }

    /// A command of category OUTSRC: recorded, a calibration answered.
    /// `m` is the card model, for its RX queue.
    pub fn command(rad: *Radio, m: anytype, class: u8, func: u8, body: []const u8) void {
        const copy = m.gpa.dupe(u8, body) catch return;
        rad.cmds.append(m.gpa, .{ .class = class, .func = func, .body = copy }) catch return m.gpa.free(copy);
        if (m.mute or class != phy.H2C_CL_OUTSRC_RF_FW_RFK or func >= rad.rfk_state.len) return;
        const state = rad.rfk_state[func] orelse return;
        rad.report(m, state);
    }

    /// A calibration's report (`struct rtw89_c2h_rfk_report`).
    pub fn report(_: *Radio, m: anytype, state: u8) void {
        var p: [10]u8 = undefined;
        std.mem.writeInt(u32, p[0..4], @as(u32, rfk.C2H_CAT_OUTSRC) | @as(u32, rfk.C2H_CLASS_RFK_REPORT) << 2 | @as(u32, rfk.C2H_FUNC_RFK_REPORT_STATE) << 8, .little);
        std.mem.writeInt(u32, p[4..8], p.len, .little);
        p[8] = state;
        p[9] = 0;
        m.queue(10, &p, null);
    }
};
