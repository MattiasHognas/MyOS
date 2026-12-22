//! The FSP, the GB20x's root of trust, as its driver speaks to it: one
//! message, the Chain of Trust, which names the FMC in system memory, its
//! hash, key and signature, and the boot parameters the FMC is to read;
//! the FSP checks the FMC, loads it onto the GSP and starts it. Messages
//! go through the FSP's external memory (channel 0) as MCTP packets with
//! an NVDM header; the answer comes back the same way. Written from
//! nouveau's `subdev/fsp/gh100.c` and nova-core's `fsp.rs` and `mctp.rs`.
//! Imports std and the I/O layer.
//!
//! No other message is ever built here, and the write path refuses any
//! other at its second word (`nvidia_io.zig`).

const std = @import("std");
const regs = @import("nvidia_regs.zig");
const io = @import("nvidia_io.zig");

pub const Error = io.Error || error{
    /// The FSP's answer was not a good answer to the Chain of Trust.
    FspRejected,
};

/// An MCTP transport header: a single packet (start and end of message),
/// sequence 0, endpoints 0, header version 1.
pub const MCTP_SINGLE: u32 = (1 << 31) | (1 << 30) | 1;
const MCTP_SOM: u32 = 1 << 31;
const MCTP_EOM: u32 = 1 << 30;

/// An NVDM header: vendor-defined over PCI (0x7e), NVIDIA's (0x10de), of
/// the type given.
pub fn nvdmHeader(kind: u32) u32 {
    return (kind << 24) | (@as(u32, regs.VENDOR_NVIDIA) << 8) | 0x7e;
}

pub const NVDM_TYPE_FSP_RESPONSE: u32 = 0x15;
/// The Chain of Trust's version for GB20x.
pub const COT_VERSION: u16 = 2;
pub const FRTS_VIDMEM_SIZE: u32 = 0x10_0000;

/// `NVDM_PAYLOAD_COT`, packed as the FSP reads it.
pub const COT_SIZE: usize = 860;
pub const MESSAGE_SIZE: usize = 8 + COT_SIZE;

pub const Cot = struct {
    /// Where the FMC's image is (bus address).
    fmc_image: u64,
    /// The FRTS's place, counted back from the framebuffer's end.
    frts_offset_from_end: u64,
    hash: *const [48]u8,
    pkey: *const [97]u8,
    sig: *const [96]u8,
    /// Where the FMC's boot parameters are.
    boot_params: u64,
};

/// The whole message, its two headers and the payload, as bytes.
pub fn buildCot(c: Cot) [MESSAGE_SIZE]u8 {
    var m: [MESSAGE_SIZE]u8 = @splat(0);
    std.mem.writeInt(u32, m[0..4], MCTP_SINGLE, .little);
    std.mem.writeInt(u32, m[4..8], nvdmHeader(io.NVDM_TYPE_COT), .little);
    const p = m[8..];
    std.mem.writeInt(u16, p[0..2], COT_VERSION, .little);
    std.mem.writeInt(u16, p[2..4], COT_SIZE, .little);
    std.mem.writeInt(u64, p[4..12], c.fmc_image, .little);
    // The FRTS in system memory: none (offset 12, size 20).
    std.mem.writeInt(u64, p[24..32], c.frts_offset_from_end, .little);
    std.mem.writeInt(u32, p[32..36], FRTS_VIDMEM_SIZE, .little);
    @memcpy(p[36..][0..48], c.hash);
    @memcpy(p[84..][0..97], c.pkey);
    @memcpy(p[468..][0..96], c.sig);
    std.mem.writeInt(u64, p[852..860], c.boot_params, .little);
    return m;
}

/// The FSP's answer: the MCTP and NVDM headers, then the task's id, the
/// type of the command it answers and its error code.
pub const REPLY_SIZE: usize = 20;

/// How long the FSP has to answer, as nova-core waits.
pub const REPLY_TIMEOUT_US: u64 = 2_000_000;
/// How long its queue may stay busy before a message.
pub const QUEUE_TIMEOUT_US: u64 = 2_000_000;

/// Send the Chain of Trust and check the FSP's answer.
pub fn bootFmc(comptime Bus: type, x: *io.Io(Bus), c: Cot) Error!void {
    const msg = buildCot(c);
    try waitQueueEmpty(Bus, x);
    // The message into the external memory, from offset 0, auto-incremented.
    x.w32(regs.FSP_EMEMC, regs.EMEMC_AINCW);
    var i: usize = 0;
    while (i < msg.len) : (i += 4) x.w32(regs.FSP_EMEMD, std.mem.readInt(u32, msg[i..][0..4], .little));
    x.w32(regs.FSP_QUEUE_TAIL, @intCast(msg.len - 4));
    x.w32(regs.FSP_QUEUE_HEAD, 0);
    if (x.refused != 0) return error.WriteGuard;
    try readReply(Bus, x);
}

fn waitQueueEmpty(comptime Bus: type, x: *io.Io(Bus)) Error!void {
    const end = x.nowUs() + QUEUE_TIMEOUT_US;
    while (x.r32(regs.FSP_QUEUE_HEAD) != x.r32(regs.FSP_QUEUE_TAIL)) {
        try x.checkAbort();
        if (x.nowUs() >= end) return error.Timeout;
        x.delayUs(1000);
    }
}

fn readReply(comptime Bus: type, x: *io.Io(Bus)) Error!void {
    const end = x.nowUs() + REPLY_TIMEOUT_US;
    var head: u32 = 0;
    var tail: u32 = 0;
    while (true) {
        head = x.r32(regs.FSP_MSGQ_HEAD);
        tail = x.r32(regs.FSP_MSGQ_TAIL);
        if (head != tail) break;
        try x.checkAbort();
        if (x.nowUs() >= end) return error.Timeout;
        x.delayUs(1000);
    }
    // The answer: its size from the queue's pointers; the two headers and
    // `NVDM_PAYLOAD_COMMAND_RESPONSE` read (the task's id, the type of the
    // command answered, its error).
    const ok_size = tail > head and tail - head + 4 >= REPLY_SIZE and tail - head + 4 <= regs.FSP_EMEM_SIZE;
    var w: [REPLY_SIZE / 4]u32 = @splat(0);
    if (ok_size) {
        x.w32(regs.FSP_EMEMC, regs.EMEMC_AINCR);
        for (&w) |*v| v.* = x.r32(regs.FSP_EMEMD);
    }
    // The queue back emptied, as the FSP expects it.
    x.w32(regs.FSP_MSGQ_TAIL, 0);
    x.w32(regs.FSP_MSGQ_HEAD, 0);
    if (x.refused != 0) return error.WriteGuard;
    if (!ok_size) return error.FspRejected;
    if (w[0] & MCTP_SOM == 0 or w[0] & MCTP_EOM == 0) return error.FspRejected;
    if (io.nvdmType(w[1]) != NVDM_TYPE_FSP_RESPONSE) return error.FspRejected;
    x.last.fsp_error = w[4];
    if (w[3] != io.NVDM_TYPE_COT or w[4] != 0) return error.FspRejected;
}
