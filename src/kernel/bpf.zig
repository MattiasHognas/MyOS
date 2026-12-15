//! Classic BPF (`struct sock_filter` programs): the checker and the
//! interpreter. A socket's filter (`SO_ATTACH_FILTER`) is one: libudev's
//! monitors attach one that passes only their subsystem's events; and
//! seccomp's filters are the same language over another input.
//!
//! The checker is Linux's (`bpf_check_classic` and
//! `check_load_and_stores` in `net/core/filter.c`): from 1 to 4096
//! instructions, every one of the language's, jumps only forward and
//! inside the program, no division by a constant 0, no shift by 32 or
//! more, the scratch memory's 16 words named in range and each written
//! on every path before it is read, and a return at the end. A program
//! it lets through ends after at most as many steps as it has
//! instructions, so a run is bounded.
//!
//! The interpreter is the old one's meaning: a load past the input's
//! end, and a division by a register that is 0, end the run with 0 (for
//! a socket: the message is dropped); shifts by the register take its
//! low five bits. Linux's ancillary loads (offsets from -4096 up: the
//! protocol, the interface...) have nothing to load here and end the
//! run with 0 as a load past the end does.
//!
//! No kernel dependencies: host-tested (`tests/host/bpf_test.zig`).

const std = @import("std");

/// One instruction, as `struct sock_filter`.
pub const Insn = extern struct {
    code: u16,
    jt: u8,
    jf: u8,
    k: u32,
};

/// Linux's limits: `BPF_MAXINSNS`, `BPF_MEMWORDS`.
pub const MAX_INSNS = 4096;
pub const MEM_WORDS = 16;

// The instruction classes and fields (`linux/bpf_common.h`).
pub const LD: u16 = 0x00;
pub const LDX: u16 = 0x01;
pub const ST: u16 = 0x02;
pub const STX: u16 = 0x03;
pub const ALU: u16 = 0x04;
pub const JMP: u16 = 0x05;
pub const RET: u16 = 0x06;
pub const MISC: u16 = 0x07;

pub const W: u16 = 0x00;
pub const H: u16 = 0x08;
pub const B: u16 = 0x10;

pub const IMM: u16 = 0x00;
pub const ABS: u16 = 0x20;
pub const IND: u16 = 0x40;
pub const MEM: u16 = 0x60;
pub const LEN: u16 = 0x80;
pub const MSH: u16 = 0xa0;

pub const ADD: u16 = 0x00;
pub const SUB: u16 = 0x10;
pub const MUL: u16 = 0x20;
pub const DIV: u16 = 0x30;
pub const OR: u16 = 0x40;
pub const AND: u16 = 0x50;
pub const LSH: u16 = 0x60;
pub const RSH: u16 = 0x70;
pub const NEG: u16 = 0x80;
pub const MOD: u16 = 0x90;
pub const XOR: u16 = 0xa0;

pub const JA: u16 = 0x00;
pub const JEQ: u16 = 0x10;
pub const JGT: u16 = 0x20;
pub const JGE: u16 = 0x30;
pub const JSET: u16 = 0x40;

pub const K: u16 = 0x00;
pub const X: u16 = 0x08;
/// `BPF_RET | BPF_A`.
pub const A: u16 = 0x10;

pub const TAX: u16 = 0x00;
pub const TXA: u16 = 0x80;

/// An instruction with no jump (`BPF_STMT`).
pub fn stmt(code: u16, k: u32) Insn {
    return .{ .code = code, .jt = 0, .jf = 0, .k = k };
}

/// A conditional jump (`BPF_JUMP`).
pub fn jump(code: u16, k: u32, jt: u8, jf: u8) Insn {
    return .{ .code = code, .jt = jt, .jf = jf, .k = k };
}

/// Whether `code` is an instruction of the language (Linux's
/// `chk_code_allowed`).
fn allowed(code: u16) bool {
    return switch (code) {
        ALU | ADD | K,
        ALU | ADD | X,
        ALU | SUB | K,
        ALU | SUB | X,
        ALU | MUL | K,
        ALU | MUL | X,
        ALU | DIV | K,
        ALU | DIV | X,
        ALU | MOD | K,
        ALU | MOD | X,
        ALU | AND | K,
        ALU | AND | X,
        ALU | OR | K,
        ALU | OR | X,
        ALU | XOR | K,
        ALU | XOR | X,
        ALU | LSH | K,
        ALU | LSH | X,
        ALU | RSH | K,
        ALU | RSH | X,
        ALU | NEG,
        LD | W | ABS,
        LD | H | ABS,
        LD | B | ABS,
        LD | W | LEN,
        LD | W | IND,
        LD | H | IND,
        LD | B | IND,
        LD | IMM,
        LD | MEM,
        LDX | W | LEN,
        LDX | B | MSH,
        LDX | IMM,
        LDX | MEM,
        ST,
        STX,
        MISC | TAX,
        MISC | TXA,
        RET | K,
        RET | A,
        JMP | JA,
        JMP | JEQ | K,
        JMP | JEQ | X,
        JMP | JGE | K,
        JMP | JGE | X,
        JMP | JGT | K,
        JMP | JGT | X,
        JMP | JSET | K,
        JMP | JSET | X,
        => true,
        else => false,
    };
}

pub const CheckError = error{Invalid};

/// Whether `prog` may be run (`EINVAL` otherwise), as Linux checks it
/// when it is attached. `masks`: room for the checker, a word for each
/// instruction (from the heap in the kernel: 8 KiB at the most).
pub fn check(prog: []const Insn, masks: []u16) CheckError!void {
    if (prog.len == 0 or prog.len > MAX_INSNS or masks.len < prog.len) return error.Invalid;
    for (prog, 0..) |ins, pc| {
        if (!allowed(ins.code)) return error.Invalid;
        const left = prog.len - pc - 1; // instructions after this one
        switch (ins.code) {
            ALU | DIV | K, ALU | MOD | K => if (ins.k == 0) return error.Invalid,
            ALU | LSH | K, ALU | RSH | K => if (ins.k >= 32) return error.Invalid,
            LD | MEM, LDX | MEM, ST, STX => if (ins.k >= MEM_WORDS) return error.Invalid,
            JMP | JA => if (ins.k >= left) return error.Invalid,
            JMP | JEQ | K,
            JMP | JEQ | X,
            JMP | JGE | K,
            JMP | JGE | X,
            JMP | JGT | K,
            JMP | JGT | X,
            JMP | JSET | K,
            JMP | JSET | X,
            => if (ins.jt >= left or ins.jf >= left) return error.Invalid,
            else => {},
        }
    }
    const last = prog[prog.len - 1].code;
    if (last != RET | K and last != RET | A) return error.Invalid;
    try checkMemory(prog, masks[0..prog.len]);
}

/// Every scratch word read is written first on every path to the read
/// (Linux's `check_load_and_stores`): the words known written are
/// carried forward, and where jumps meet only those written on all of
/// them stay.
fn checkMemory(prog: []const Insn, masks: []u16) CheckError!void {
    @memset(masks, 0xffff);
    var valid: u16 = 0;
    for (prog, 0..) |ins, pc| {
        valid &= masks[pc];
        switch (ins.code) {
            ST, STX => valid |= @as(u16, 1) << @intCast(ins.k),
            LD | MEM, LDX | MEM => if (valid & (@as(u16, 1) << @intCast(ins.k)) == 0) return error.Invalid,
            JMP | JA => {
                masks[pc + 1 + ins.k] &= valid;
                valid = 0xffff;
            },
            JMP | JEQ | K,
            JMP | JEQ | X,
            JMP | JGE | K,
            JMP | JGE | X,
            JMP | JGT | K,
            JMP | JGT | X,
            JMP | JSET | K,
            JMP | JSET | X,
            => {
                masks[pc + 1 + ins.jt] &= valid;
                masks[pc + 1 + ins.jf] &= valid;
                valid = 0xffff;
            },
            else => {},
        }
    }
}

/// How a word or half-word is loaded from the input: a packet's are in
/// network order (sockets), seccomp's data in the machine's.
pub const Order = enum { network, native };

/// What `prog` (checked by `check`) returns for the input `data`: for a
/// socket, how many of the message's bytes to keep (0: none, drop it).
pub fn run(prog: []const Insn, data: []const u8, order: Order) u32 {
    var a: u32 = 0;
    var x: u32 = 0;
    var mem: [MEM_WORDS]u32 = @splat(0);
    var pc: usize = 0;
    while (pc < prog.len) : (pc += 1) {
        const ins = prog[pc];
        const k = ins.k;
        switch (ins.code) {
            LD | W | ABS => a = load(data, k, 4, order) orelse return 0,
            LD | H | ABS => a = load(data, k, 2, order) orelse return 0,
            LD | B | ABS => a = load(data, k, 1, order) orelse return 0,
            LD | W | IND => a = load(data, x +% k, 4, order) orelse return 0,
            LD | H | IND => a = load(data, x +% k, 2, order) orelse return 0,
            LD | B | IND => a = load(data, x +% k, 1, order) orelse return 0,
            LD | W | LEN => a = @intCast(@min(data.len, std.math.maxInt(u32))),
            LDX | W | LEN => x = @intCast(@min(data.len, std.math.maxInt(u32))),
            LD | IMM => a = k,
            LDX | IMM => x = k,
            LD | MEM => a = mem[k],
            LDX | MEM => x = mem[k],
            LDX | B | MSH => x = 4 * ((load(data, k, 1, order) orelse return 0) & 0xf),
            ST => mem[k] = a,
            STX => mem[k] = x,
            ALU | ADD | K => a +%= k,
            ALU | ADD | X => a +%= x,
            ALU | SUB | K => a -%= k,
            ALU | SUB | X => a -%= x,
            ALU | MUL | K => a *%= k,
            ALU | MUL | X => a *%= x,
            ALU | DIV | K => a /= k,
            ALU | DIV | X => {
                if (x == 0) return 0;
                a /= x;
            },
            ALU | MOD | K => a %= k,
            ALU | MOD | X => {
                if (x == 0) return 0;
                a %= x;
            },
            ALU | AND | K => a &= k,
            ALU | AND | X => a &= x,
            ALU | OR | K => a |= k,
            ALU | OR | X => a |= x,
            ALU | XOR | K => a ^= k,
            ALU | XOR | X => a ^= x,
            ALU | LSH | K => a <<= @intCast(k),
            ALU | LSH | X => a <<= @intCast(x & 31),
            ALU | RSH | K => a >>= @intCast(k),
            ALU | RSH | X => a >>= @intCast(x & 31),
            ALU | NEG => a = 0 -% a,
            MISC | TAX => x = a,
            MISC | TXA => a = x,
            RET | K => return k,
            RET | A => return a,
            JMP | JA => pc += k,
            JMP | JEQ | K => pc += if (a == k) ins.jt else ins.jf,
            JMP | JEQ | X => pc += if (a == x) ins.jt else ins.jf,
            JMP | JGT | K => pc += if (a > k) ins.jt else ins.jf,
            JMP | JGT | X => pc += if (a > x) ins.jt else ins.jf,
            JMP | JGE | K => pc += if (a >= k) ins.jt else ins.jf,
            JMP | JGE | X => pc += if (a >= x) ins.jt else ins.jf,
            JMP | JSET | K => pc += if (a & k != 0) ins.jt else ins.jf,
            JMP | JSET | X => pc += if (a & x != 0) ins.jt else ins.jf,
            else => return 0, // (not past `check`)
        }
    }
    return 0; // (not past `check`: it ends with a return)
}

/// `size` bytes at `at` of `data`, or null past its end (and for the
/// ancillary offsets, which are past any input's end as unsigned).
fn load(data: []const u8, at: u32, comptime size: usize, order: Order) ?u32 {
    if (at > data.len or data.len - at < size) return null;
    const bytes = data[at..][0..size];
    const endian: std.builtin.Endian = if (order == .network) .big else .little;
    return switch (size) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes, endian),
        4 => std.mem.readInt(u32, bytes, endian),
        else => unreachable,
    };
}
