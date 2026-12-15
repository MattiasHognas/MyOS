//! Host tests for classic BPF (`src/kernel/bpf.zig`): what the checker
//! lets through and what it refuses, as Linux's `bpf_check_classic`
//! does, and what the interpreter returns, among it the filter libudev's
//! monitors attach.

const std = @import("std");
const bpf = @import("bpf");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const stmt = bpf.stmt;
const jump = bpf.jump;

var masks: [bpf.MAX_INSNS]u16 = undefined;

fn check(prog: []const bpf.Insn) bpf.CheckError!void {
    return bpf.check(prog, &masks);
}

test "the simplest programs: accept all, drop all" {
    const all = [_]bpf.Insn{stmt(bpf.RET | bpf.K, 0xffff_ffff)};
    try check(&all);
    try expectEqual(@as(u32, 0xffff_ffff), bpf.run(&all, "hello", .network));
    const none = [_]bpf.Insn{stmt(bpf.RET | bpf.K, 0)};
    try check(&none);
    try expectEqual(@as(u32, 0), bpf.run(&none, "hello", .network));
}

test "refused: empty, too long, not ending in a return" {
    try expectError(error.Invalid, check(&.{}));
    var long: [bpf.MAX_INSNS + 1]bpf.Insn = @splat(stmt(bpf.RET | bpf.K, 1));
    try expectError(error.Invalid, check(&long));
    // The longest there may be is let through.
    try check(long[0..bpf.MAX_INSNS]);
    try expectError(error.Invalid, check(&.{stmt(bpf.LD | bpf.IMM, 1)}));
    // Not enough room for the checker.
    try expectError(error.Invalid, bpf.check(&.{stmt(bpf.RET | bpf.K, 1)}, &.{}));
}

test "refused: codes that are not of the language" {
    // eBPF's 64-bit ALU class, an unknown load size, an unknown ALU op.
    try expectError(error.Invalid, check(&.{ stmt(0x07 | 0x10, 0), stmt(bpf.RET | bpf.K, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.LD | 0x18 | bpf.ABS, 0), stmt(bpf.RET | bpf.K, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.ALU | 0xb0, 0), stmt(bpf.RET | bpf.K, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.RET | 0x18, 0), stmt(bpf.RET | bpf.K, 0) }));
}

test "refused: division by a constant 0, shifts of 32 and more" {
    try expectError(error.Invalid, check(&.{ stmt(bpf.ALU | bpf.DIV | bpf.K, 0), stmt(bpf.RET | bpf.A, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.ALU | bpf.MOD | bpf.K, 0), stmt(bpf.RET | bpf.A, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.ALU | bpf.LSH | bpf.K, 32), stmt(bpf.RET | bpf.A, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.ALU | bpf.RSH | bpf.K, 40), stmt(bpf.RET | bpf.A, 0) }));
    try check(&.{ stmt(bpf.ALU | bpf.LSH | bpf.K, 31), stmt(bpf.RET | bpf.A, 0) });
}

test "refused: jumps past the end or backwards" {
    // A jump's offset counts from the next instruction; past the last is out.
    try expectError(error.Invalid, check(&.{ stmt(bpf.JMP | bpf.JA, 1), stmt(bpf.RET | bpf.K, 0) }));
    try check(&.{ stmt(bpf.JMP | bpf.JA, 0), stmt(bpf.RET | bpf.K, 0) });
    try expectError(error.Invalid, check(&.{ jump(bpf.JMP | bpf.JEQ | bpf.K, 0, 1, 0), stmt(bpf.RET | bpf.K, 0) }));
    try expectError(error.Invalid, check(&.{ jump(bpf.JMP | bpf.JEQ | bpf.K, 0, 0, 1), stmt(bpf.RET | bpf.K, 0) }));
    // A huge `ja` (backwards as a signed number) is past the end too.
    try expectError(error.Invalid, check(&.{ stmt(bpf.JMP | bpf.JA, 0xffff_ffff), stmt(bpf.RET | bpf.K, 0) }));
}

test "scratch memory: in range, written before it is read on every path" {
    try expectError(error.Invalid, check(&.{ stmt(bpf.ST, 16), stmt(bpf.RET | bpf.K, 0) }));
    try expectError(error.Invalid, check(&.{ stmt(bpf.LD | bpf.MEM, 3), stmt(bpf.RET | bpf.A, 0) }));
    try check(&.{ stmt(bpf.ST, 3), stmt(bpf.LD | bpf.MEM, 3), stmt(bpf.RET | bpf.A, 0) });
    // Written on one branch only: refused.
    try expectError(error.Invalid, check(&.{
        jump(bpf.JMP | bpf.JEQ | bpf.K, 0, 0, 1),
        stmt(bpf.ST, 2),
        stmt(bpf.LDX | bpf.MEM, 2),
        stmt(bpf.RET | bpf.K, 0),
    }));
    // Written before the branch: let through.
    try check(&.{
        stmt(bpf.STX, 2),
        jump(bpf.JMP | bpf.JEQ | bpf.K, 0, 0, 1),
        stmt(bpf.ST, 5),
        stmt(bpf.LDX | bpf.MEM, 2),
        stmt(bpf.RET | bpf.K, 0),
    });
}

test "loads in network order, past the end ends the run with 0" {
    const data = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9a };
    try expectEqual(@as(u32, 0x12345678), bpf.run(&.{ stmt(bpf.LD | bpf.W | bpf.ABS, 0), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
    try expectEqual(@as(u32, 0x78563412), bpf.run(&.{ stmt(bpf.LD | bpf.W | bpf.ABS, 0), stmt(bpf.RET | bpf.A, 0) }, &data, .native));
    try expectEqual(@as(u32, 0x789a), bpf.run(&.{ stmt(bpf.LD | bpf.H | bpf.ABS, 3), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
    try expectEqual(@as(u32, 0x9a), bpf.run(&.{ stmt(bpf.LD | bpf.B | bpf.ABS, 4), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
    // One byte past: 0, whatever the program would return after.
    try expectEqual(@as(u32, 0), bpf.run(&.{ stmt(bpf.LD | bpf.W | bpf.ABS, 2), stmt(bpf.RET | bpf.K, 7) }, &data, .network));
    try expectEqual(@as(u32, 0), bpf.run(&.{ stmt(bpf.LD | bpf.B | bpf.ABS, 5), stmt(bpf.RET | bpf.K, 7) }, &data, .network));
    // An ancillary offset (SKF_AD_OFF + SKF_AD_PROTOCOL): nothing to load.
    try expectEqual(@as(u32, 0), bpf.run(&.{ stmt(bpf.LD | bpf.H | bpf.ABS, 0xffff_f000), stmt(bpf.RET | bpf.K, 7) }, &data, .network));
    // Indexed: X + k (added as 32-bit numbers), past the end as any.
    try expectEqual(@as(u32, 0x56), bpf.run(&.{ stmt(bpf.LDX | bpf.IMM, 1), stmt(bpf.LD | bpf.B | bpf.IND, 1), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
    try expectEqual(@as(u32, 0), bpf.run(&.{ stmt(bpf.LDX | bpf.IMM, 0xffff_fff0), stmt(bpf.LD | bpf.B | bpf.IND, 2), stmt(bpf.RET | bpf.K, 9) }, &data, .network));
    // Lengths, and the IP header length of MSH.
    try expectEqual(@as(u32, 5), bpf.run(&.{ stmt(bpf.LD | bpf.W | bpf.LEN, 0), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
    try expectEqual(@as(u32, 4 * 2), bpf.run(&.{ stmt(bpf.LDX | bpf.B | bpf.MSH, 0), stmt(bpf.MISC | bpf.TXA, 0), stmt(bpf.RET | bpf.A, 0) }, &data, .network));
}

test "arithmetic: wrapping, division by a register of 0, shifts by the register's low bits" {
    const r = bpf.run;
    try expectEqual(@as(u32, 1), r(&.{ stmt(bpf.LD | bpf.IMM, 0xffff_ffff), stmt(bpf.ALU | bpf.ADD | bpf.K, 2), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 0xffff_fffe), r(&.{ stmt(bpf.LD | bpf.IMM, 2), stmt(bpf.ALU | bpf.NEG, 0), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 3), r(&.{ stmt(bpf.LD | bpf.IMM, 7), stmt(bpf.ALU | bpf.DIV | bpf.K, 2), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 1), r(&.{ stmt(bpf.LD | bpf.IMM, 7), stmt(bpf.ALU | bpf.MOD | bpf.K, 3), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 0), r(&.{ stmt(bpf.LD | bpf.IMM, 7), stmt(bpf.LDX | bpf.IMM, 0), stmt(bpf.ALU | bpf.DIV | bpf.X, 0), stmt(bpf.RET | bpf.K, 5) }, "", .network));
    try expectEqual(@as(u32, 2), r(&.{ stmt(bpf.LD | bpf.IMM, 1), stmt(bpf.LDX | bpf.IMM, 33), stmt(bpf.ALU | bpf.LSH | bpf.X, 0), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 0x0f), r(&.{ stmt(bpf.LD | bpf.IMM, 0xff), stmt(bpf.ALU | bpf.AND | bpf.K, 0x0f), stmt(bpf.RET | bpf.A, 0) }, "", .network));
    try expectEqual(@as(u32, 0xf0), r(&.{ stmt(bpf.LD | bpf.IMM, 0xff), stmt(bpf.ALU | bpf.XOR | bpf.K, 0x0f), stmt(bpf.RET | bpf.A, 0) }, "", .network));
}

test "conditional jumps compare without sign" {
    const prog = [_]bpf.Insn{
        stmt(bpf.LD | bpf.W | bpf.ABS, 0),
        jump(bpf.JMP | bpf.JGT | bpf.K, 0x7fff_ffff, 0, 1),
        stmt(bpf.RET | bpf.K, 1),
        jump(bpf.JMP | bpf.JSET | bpf.K, 0x10, 0, 1),
        stmt(bpf.RET | bpf.K, 2),
        stmt(bpf.RET | bpf.K, 3),
    };
    try check(&prog);
    try expectEqual(@as(u32, 1), bpf.run(&prog, &.{ 0x80, 0, 0, 0 }, .network));
    try expectEqual(@as(u32, 2), bpf.run(&prog, &.{ 0, 0, 0, 0x10 }, .network));
    try expectEqual(@as(u32, 3), bpf.run(&prog, &.{ 0, 0, 0, 0x01 }, .network));
}

/// The filter systemd's `sd_device_monitor_filter_update` attaches for
/// one subsystem, made here as it makes it: kernel messages (no libudev
/// magic) pass; libudev's pass only with the subsystem's hash.
fn udevFilter(buf: []bpf.Insn, hash: u32) []bpf.Insn {
    const magic_at = 8; // offsetof(monitor_netlink_header, magic)
    const hash_at = 24; // offsetof(..., filter_subsystem_hash)
    var i: usize = 0;
    buf[i] = stmt(bpf.LD | bpf.W | bpf.ABS, magic_at);
    i += 1;
    buf[i] = jump(bpf.JMP | bpf.JEQ | bpf.K, 0xfeedcafe, 1, 0);
    i += 1;
    buf[i] = stmt(bpf.RET | bpf.K, 0xffff_ffff);
    i += 1;
    buf[i] = stmt(bpf.LD | bpf.W | bpf.ABS, hash_at);
    i += 1;
    buf[i] = jump(bpf.JMP | bpf.JEQ | bpf.K, hash, 1, 0);
    i += 1;
    buf[i] = stmt(bpf.RET | bpf.K, 0);
    i += 1;
    buf[i] = stmt(bpf.RET | bpf.K, 0xffff_ffff);
    i += 1;
    return buf[0..i];
}

test "libudev's subsystem filter" {
    var buf: [16]bpf.Insn = undefined;
    const prog = udevFilter(&buf, 0x1234_5678);
    try check(prog);
    var msg: [40]u8 = @splat(0);
    @memcpy(msg[0..8], "libudev\x00");
    std.mem.writeInt(u32, msg[8..12], 0xfeedcafe, .big);
    std.mem.writeInt(u32, msg[24..28], 0x1234_5678, .big);
    try expectEqual(@as(u32, 0xffff_ffff), bpf.run(prog, &msg, .network));
    std.mem.writeInt(u32, msg[24..28], 0x1234_5679, .big);
    try expectEqual(@as(u32, 0), bpf.run(prog, &msg, .network));
    // The kernel's own message: passed.
    try expect(bpf.run(prog, "add@/devices/virtual/input/input0\x00ACTION=add\x00", .network) != 0);
}
